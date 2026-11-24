# frozen_string_literal: true

require "netaddr"

# GCP side of a PostgresVpcEndpoint: a Private Service Connect endpoint (a
# reserved internal address and a forwarding rule to the producer's service
# attachment) in the resource's VPC, and A records in a Cloud DNS private
# zone shared with the resource's other endpoints. The endpoint must be in
# the attachment's region; when that is not the resource's region it gets a
# subnet there, reached through the VPC's own routing, plus an egress allow
# rule in the VPC's firewall policy.
class Prog::Postgres::Gcp::VpcEndpointNexus < Prog::Base
  include GcpLro
  include GcpFirewallPolicy

  subject_is :postgres_vpc_endpoint

  State = PostgresVpcEndpoint::State

  RECORD_TTL = 300
  STATE_REFRESH_NAP = 60 * 60
  PAGE_TAG = "PostgresVpcEndpointFailed"
  ENDPOINT_SUBNET_RANGE = NetAddr::IPv4Net.parse("100.65.0.0/16")
  ENDPOINT_SUBNET_PREFIX = 28
  # Below the Ubicloud-managed bands (1000+ per subnet, 10000+ per firewall).
  EGRESS_RULE_PRIORITIES = (9000..9999)
  LIVE_CONNECTION_STATUSES = %w[PENDING ACCEPTED].freeze

  def self.validate_service_name(service_name)
    Validation::VpcEndpoint.validate_gcp_service_attachment(service_name)
  end

  # The address goes into the resource's own subnet or a new one in its VPC,
  # so both must exist.
  def self.check_network_ready(postgres_resource)
    ps = postgres_resource.private_subnet
    unless ps.gcp_vpc && ps.strand.label == "wait"
      fail Validation::ValidationFailed.new({service_name: "The database's network is still being provisioned; retry once the database is running"})
    end
  end

  def self.create_provider_resource(vpc_endpoint)
    region = validate_service_name(vpc_endpoint.service_name)
    postgres_resource = vpc_endpoint.postgres_resource
    gcp_subnet = PostgresVpcEndpointGcpSubnet.find_or_create(postgres_resource, region) if region != postgres_resource.location.name.delete_prefix("gcp-")
    PostgresVpcEndpointGcpResource.create_with_id(vpc_endpoint, region:, gcp_subnet_id: gcp_subnet&.id)
  end

  def postgres_resource
    postgres_vpc_endpoint.postgres_resource
  end

  def location
    postgres_resource.location
  end

  def gcp_resource
    postgres_vpc_endpoint.gcp_resource
  end

  def private_subnet
    postgres_resource.private_subnet
  end

  def gcp_vpc
    private_subnet.gcp_vpc
  end

  def credential
    @credential ||= location.location_credential_gcp
  end

  def gcp_project_id
    @gcp_project_id ||= credential.project_id
  end

  def region
    gcp_resource.region
  end

  def cross_region?
    !gcp_resource.gcp_subnet_id.nil?
  end

  def resource_name
    "ubicloud-#{postgres_vpc_endpoint.ubid}"
  end

  def network_path
    "projects/#{gcp_project_id}/global/networks/#{gcp_vpc.name}"
  end

  def subnetwork_path
    name = cross_region? ? gcp_resource.gcp_subnet.name : "ubicloud-#{private_subnet.ubid}"
    "projects/#{gcp_project_id}/regions/#{region}/subnetworks/#{name}"
  end

  # A PSC forwarding rule takes the reserved address by resource path, not
  # by literal IP.
  def address_path
    "projects/#{gcp_project_id}/regions/#{region}/addresses/#{resource_name}"
  end

  def firewall_policy_name
    gcp_vpc.name
  end

  def gcp_labels
    {"ubicloud" => Config.provider_resource_tag_value}
  end

  def log(message, details)
    Clog.emit(message, [postgres_vpc_endpoint, {vpc_endpoint: details}])
  end

  def before_run
    super
    when_detach_private_dns_zone_set? do
      unless destroying_set?
        release_private_dns_zone
        decr_detach_private_dns_zone
      end
    end
  end

  label def start
    register_deadline("wait", 20 * 60, message: "provision the PSC endpoint")
    hop_ensure_subnet
  end

  # The subnet row is shared by every endpoint of the resource in this
  # region; whichever strand finds it unready creates it, the others wait.
  label def ensure_subnet
    hop_reserve_address unless cross_region?

    subnet = gcp_resource.gcp_subnet
    subnet.lock!
    hop_reserve_address if subnet.ready
    hop_wait_subnet if frame["create_subnet"]
    nap 5 if subnet.cidr

    cidr = allocate_subnet_cidr
    subnet.update(cidr:)
    begin
      op = credential.subnetworks_client.insert(
        project: gcp_project_id,
        region:,
        subnetwork_resource: Google::Cloud::Compute::V1::Subnetwork.new(
          name: subnet.name,
          description: "Ubicloud PSC endpoints of #{postgres_resource.ubid} in #{region} [Ubicloud=#{Config.provider_resource_tag_value}]",
          ip_cidr_range: cidr,
          network: network_path,
          private_ip_google_access: false,
        ),
      )
    rescue Google::Cloud::AlreadyExistsError
      subnet.update(ready: true)
      hop_reserve_address
    end
    save_gcp_op("create_subnet", op_name: op.name, scope: "region", scope_value: region)
    log("Creating PSC endpoint subnet", subnet: subnet.name, region:, cidr:)
    hop_wait_subnet
  end

  label def wait_subnet
    subnet = gcp_resource.gcp_subnet
    poll_and_clear_gcp_op("create_subnet") do |op|
      credential.subnetworks_client.get(project: gcp_project_id, region:, subnetwork: subnet.name)
    rescue Google::Cloud::NotFoundError
      raise "GCE subnet #{subnet.name} creation failed: #{op_error_message(op)}"
    end
    subnet.update(ready: true)
    hop_reserve_address
  end

  label def reserve_address
    hop_create_forwarding_rule if gcp_resource.address

    begin
      op = credential.addresses_client.insert(
        project: gcp_project_id,
        region:,
        address_resource: Google::Cloud::Compute::V1::Address.new(
          name: resource_name,
          description: "Ubicloud PSC endpoint address for #{postgres_vpc_endpoint.ubid}",
          address_type: "INTERNAL",
          purpose: "GCE_ENDPOINT",
          subnetwork: subnetwork_path,
          labels: gcp_labels,
        ),
      )
    rescue Google::Cloud::AlreadyExistsError
      record_address
      hop_create_forwarding_rule
    end
    save_gcp_op("reserve_address", op_name: op.name, scope: "region", scope_value: region)
    hop_wait_address
  end

  label def wait_address
    poll_and_clear_gcp_op("reserve_address") do |op|
      credential.addresses_client.get(project: gcp_project_id, region:, address: resource_name)
    rescue Google::Cloud::NotFoundError
      raise "GCP address #{resource_name} creation failed: #{op_error_message(op)}"
    end
    record_address
    hop_create_forwarding_rule
  end

  label def create_forwarding_rule
    begin
      op = credential.forwarding_rules_client.insert(
        project: gcp_project_id,
        region:,
        forwarding_rule_resource: Google::Cloud::Compute::V1::ForwardingRule.new(
          name: resource_name,
          description: "Ubicloud PSC endpoint for #{postgres_vpc_endpoint.ubid}",
          network: network_path,
          I_p_address: address_path,
          target: postgres_vpc_endpoint.service_name,
          # The database VMs are in the resource's region, the endpoint may not be.
          # PSC forwarding rules reject labels; the address carries them.
          allow_psc_global_access: true,
        ),
      )
    rescue Google::Cloud::AlreadyExistsError
      hop_ensure_egress_rule
    rescue Google::Cloud::InvalidArgumentError, Google::Cloud::PermissionDeniedError, Google::Cloud::NotFoundError => e
      fail_with("GCP refused the endpoint request (#{e.class.name.split("::").last})", detail: e.message)
    end
    save_gcp_op("create_forwarding_rule", op_name: op.name, scope: "region", scope_value: region)
    hop_wait_forwarding_rule
  end

  label def wait_forwarding_rule
    poll_and_clear_gcp_op("create_forwarding_rule") do |op|
      credential.forwarding_rules_client.get(project: gcp_project_id, region:, forwarding_rule: resource_name)
    rescue Google::Cloud::NotFoundError
      fail_with("GCP refused the endpoint request", detail: op_error_message(op))
    end
    log("Created PSC endpoint", forwarding_rule: resource_name, region:, address: gcp_resource.address, cross_region: cross_region?)
    hop_ensure_egress_rule
  end

  # The VPC policy only allows egress within the resource's own subnet, so an
  # endpoint in another subnet needs a rule for its address.
  label def ensure_egress_rule
    hop_wait_connection unless cross_region?

    gcp_resource.update(firewall_rule_priority: allocate_egress_rule_priority) unless gcp_resource.firewall_rule_priority
    ensure_firewall_policy_rule(
      priority: gcp_resource.firewall_rule_priority,
      direction: "EGRESS",
      action: "allow",
      dest_ip_ranges: [egress_rule_destination],
      layer4_configs: [{ip_protocol: "tcp"}],
    )
    log("Allowed egress to the PSC endpoint", priority: gcp_resource.firewall_rule_priority, destination: egress_rule_destination)
    hop_wait_connection
  end

  label def wait_connection
    fail_with("The endpoint no longer exists in GCP") unless (rule = describe_forwarding_rule)

    status = rule.psc_connection_status.to_s
    gcp_resource.update(psc_connection_id: rule.psc_connection_id.to_s, psc_connection_status: status)
    case status
    when "PENDING"
      # Acceptance is a human step on the producer side; no deadline paces it.
      unless postgres_vpc_endpoint.state == State::PENDING_ACCEPTANCE
        postgres_vpc_endpoint.update(state: State::PENDING_ACCEPTANCE)
        unregister_deadline("wait")
        log("PSC endpoint waits for the producer to accept the connection", psc_connection_id: rule.psc_connection_id.to_s)
      end
      nap 60
    when "ACCEPTED"
      postgres_vpc_endpoint.update(state: State::AVAILABLE, error: nil)
      resolve_page
      log("PSC endpoint is available", psc_connection_id: rule.psc_connection_id.to_s, address: gcp_resource.address)
      hop_ensure_private_dns
    else
      fail_with("The connection is #{status}")
    end
  end

  label def ensure_private_dns
    hop_wait unless (zone = postgres_vpc_endpoint.private_dns_zone)

    managed_zone = ensure_managed_zone(zone)
    desired = postgres_vpc_endpoint.dns_record_names
    rrsets = zone_rrsets(managed_zone)
    unless (conflicts = unreconcilable_records(rrsets, desired)).empty?
      fail_with("Private DNS zone #{zone.name} already holds records this endpoint cannot take over: #{conflicts.join(", ")}")
    end

    current = a_records(rrsets)
    additions = desired.reject { current[it]&.rrdatas == [gcp_resource.address] }.map { record_set(it) }
    # Cloud DNS replaces an rrset only as a deletion plus an addition, so a
    # desired name that points elsewhere is deleted first. A name of ours
    # that is no longer desired is deleted, or trimmed to its other values
    # when it is shared.
    deletions = []
    current.each do |name, rrset|
      if desired.include?(name)
        deletions << rrset unless rrset.rrdatas == [gcp_resource.address]
      elsif rrset.rrdatas.include?(gcp_resource.address)
        deletions << rrset
        additions << without_address(rrset) if rrset.rrdatas.length > 1
      end
    end
    unless additions.empty? && deletions.empty?
      credential.dns_client.create_change(gcp_project_id, managed_zone, Google::Apis::DnsV1::Change.new(additions:, deletions:))
    end
    log("Applied private DNS records", zone: zone.name, managed_zone:, upserted: additions.map(&:name), deleted: deletions.map(&:name), target: gcp_resource.address)
    hop_wait
  end

  label def wait
    when_update_dns_records_set? do
      decr_update_dns_records
      hop_ensure_private_dns
    end
    when_refresh_state_set? do
      decr_refresh_state
      hop_wait_connection
    end

    refresh_connection_status
    nap STATE_REFRESH_NAP
  end

  # A retry starts over from the forwarding rule. A connection the producer
  # rejected or closed cannot recover, so the rule is deleted first.
  label def failed
    when_refresh_state_set? do
      decr_refresh_state
      log("Retrying PSC endpoint creation", previous_error: postgres_vpc_endpoint.error, psc_connection_id: gcp_resource.psc_connection_id)
      if gcp_resource.psc_connection_id && !LIVE_CONNECTION_STATUSES.include?(gcp_resource.psc_connection_status)
        delete_forwarding_rule_op
        gcp_resource.update(psc_connection_id: nil, psc_connection_status: nil)
      end
      postgres_vpc_endpoint.update(state: State::CREATING, error: nil)
      register_deadline("wait", 20 * 60, message: "recreate the failed PSC endpoint")
      hop_wait_forwarding_rule_deleted
    end
    nap STATE_REFRESH_NAP
  end

  label def destroy
    decr_destroy
    register_deadline(nil, 15 * 60, message: "finish destroying")
    postgres_vpc_endpoint.update(state: State::DELETING)
    log("Destroying PSC endpoint", psc_connection_id: gcp_resource.psc_connection_id)
    hop_delete_dns_records
  end

  label def delete_dns_records
    release_private_dns_zone if postgres_vpc_endpoint.private_dns_zone_id
    hop_delete_forwarding_rule
  end

  label def delete_forwarding_rule
    delete_forwarding_rule_op
    hop_wait_forwarding_rule_deleted
  end

  # Shared by destroy and retry: without a pending delete it falls through.
  label def wait_forwarding_rule_deleted
    if frame["delete_forwarding_rule"]
      poll_and_clear_gcp_op("delete_forwarding_rule") do |op|
        if describe_forwarding_rule
          forget_failed_delete("delete_forwarding_rule", op, "forwarding rule")
          delete_forwarding_rule_op
          nap 30
        end
      end
    end
    hop_create_forwarding_rule unless destroying_set?
    hop_release_address
  end

  label def release_address
    if gcp_resource.address
      begin
        op = credential.addresses_client.delete(project: gcp_project_id, region:, address: resource_name)
        save_gcp_op("release_address", op_name: op.name, scope: "region", scope_value: region)
        hop_wait_address_released
      rescue Google::Cloud::NotFoundError
        nil
      rescue Google::Cloud::InvalidArgumentError => e
        raise unless e.message.include?("in use")
        nap 10
      end
    end
    hop_delete_egress_rule
  end

  label def wait_address_released
    hop_release_address unless frame["release_address"]

    poll_and_clear_gcp_op("release_address") do |op|
      forget_failed_delete("release_address", op, "address")
      nap 30
    end
    hop_delete_egress_rule
  end

  label def delete_egress_rule
    if (priority = gcp_resource.firewall_rule_priority)
      begin
        existing = credential.network_firewall_policies_client.get_rule(project: gcp_project_id, firewall_policy: firewall_policy_name, priority:)
        if existing.match.dest_ip_ranges.include?(egress_rule_destination)
          credential.network_firewall_policies_client.remove_rule(project: gcp_project_id, firewall_policy: firewall_policy_name, priority:)
        end
      rescue Google::Cloud::NotFoundError, Google::Cloud::InvalidArgumentError
        nil
      end
    end
    hop_release_subnet
  end

  # The endpoint subnet goes when the last endpoint in its region does. An
  # endpoint that is not last drops its reference under the same lock, so
  # concurrent releases cannot each take the other for a remaining user.
  label def release_subnet
    if cross_region?
      subnet = gcp_resource.gcp_subnet
      subnet.lock!
      if subnet.used_by_other_endpoints?(gcp_resource)
        gcp_resource.update(gcp_subnet_id: nil)
        log("Left PSC endpoint subnet to its other endpoints", subnet: subnet.name, region:)
      else
        if subnet.cidr
          begin
            op = credential.subnetworks_client.delete(project: gcp_project_id, region:, subnetwork: subnet.name)
            save_gcp_op("delete_subnet", op_name: op.name, scope: "region", scope_value: region)
            hop_wait_subnet_deleted
          rescue Google::Cloud::NotFoundError
            nil
          rescue Google::Cloud::InvalidArgumentError => e
            raise unless e.message.include?("being used by")
            nap 10
          end
        end
        finish_subnet_release(subnet)
      end
    end
    hop_finish_destroy
  end

  label def wait_subnet_deleted
    hop_release_subnet unless frame["delete_subnet"]

    poll_and_clear_gcp_op("delete_subnet") do |op|
      forget_failed_delete("delete_subnet", op, "subnet")
      nap 30
    end
    finish_subnet_release(gcp_resource.gcp_subnet)
    hop_finish_destroy
  end

  # A delete operation that finished with an error is forgotten so the
  # delete is resubmitted after a nap; raising would keep the finished
  # operation in the frame and poll the same failure forever. The destroy
  # deadline bounds a delete that keeps failing.
  def forget_failed_delete(op_name, op, what)
    log("GCP #{what} deletion failed, resubmitting", error: op_error_message(op))
    clear_gcp_op(op_name)
  end

  label def finish_destroy
    resolve_page
    postgres_vpc_endpoint.destroy
    pop "vpc endpoint destroyed"
  end

  def finish_subnet_release(subnet)
    gcp_resource.update(gcp_subnet_id: nil)
    subnet.destroy
    log("Deleted PSC endpoint subnet", subnet: subnet.name, region:)
  end

  # A /28 of 100.65.0.0/16 that no subnet of the VPC overlaps. Secondary
  # ranges count too.
  def allocate_subnet_cidr
    used = vpc_subnet_cidrs.map { NetAddr::IPv4Net.parse(it) }
    count = 2**(ENDPOINT_SUBNET_PREFIX - ENDPOINT_SUBNET_RANGE.netmask.prefix_len)
    candidate = (0...count).lazy.map { ENDPOINT_SUBNET_RANGE.nth_subnet(ENDPOINT_SUBNET_PREFIX, it) }.find { |c| used.none? { |u| u.rel(c) } }
    raise "No free PSC endpoint subnet range left in #{gcp_vpc.name}" unless candidate
    candidate.to_s
  end

  def vpc_subnet_cidrs
    credential.subnetworks_client.aggregated_list(project: gcp_project_id).flat_map { |_, scoped| scoped.subnetworks.to_a }
      .select { it.network.end_with?("/networks/#{gcp_vpc.name}") }
      .flat_map { [it.ip_cidr_range, *it.secondary_ip_ranges.map(&:ip_cidr_range)] }
  end

  def allocate_egress_rule_priority
    used = credential.network_firewall_policies_client.get(project: gcp_project_id, firewall_policy: firewall_policy_name).rules.map(&:priority)
    EGRESS_RULE_PRIORITIES.find { !used.include?(it) } || raise("No free firewall priority left for PSC endpoints in #{firewall_policy_name}")
  end

  def egress_rule_destination
    "#{gcp_resource.address}/32"
  end

  def record_address
    address = credential.addresses_client.get(project: gcp_project_id, region:, address: resource_name).address
    gcp_resource.update(address:)
    log("Reserved PSC endpoint address", address:, subnetwork: subnetwork_path)
  end

  def describe_forwarding_rule
    credential.forwarding_rules_client.get(project: gcp_project_id, region:, forwarding_rule: resource_name)
  rescue Google::Cloud::NotFoundError
    nil
  end

  def delete_forwarding_rule_op
    op = credential.forwarding_rules_client.delete(project: gcp_project_id, region:, forwarding_rule: resource_name)
    save_gcp_op("delete_forwarding_rule", op_name: op.name, scope: "region", scope_value: region)
  rescue Google::Cloud::NotFoundError
    nil
  end

  def refresh_connection_status
    fail_with("The endpoint no longer exists in GCP") unless (rule = describe_forwarding_rule)

    status = rule.psc_connection_status.to_s
    if status != gcp_resource.psc_connection_status
      log("PSC connection status changed", from: gcp_resource.psc_connection_status, to: status)
      gcp_resource.update(psc_connection_status: status)
    end
    fail_with("The connection is #{status}") unless status == "ACCEPTED"
  end

  # message is customer-visible; detail stays in the log and the page.
  def fail_with(message, detail: nil)
    log("PSC endpoint failed", error: message, detail:, label: strand.label)
    postgres_vpc_endpoint.update(state: State::FAILED, error: message)
    unregister_deadline("wait")
    Prog::PageNexus.assemble("PostgreSQL VPC endpoint #{postgres_vpc_endpoint.ubid} to #{postgres_vpc_endpoint.service_name} failed: #{message}",
      [PAGE_TAG, postgres_vpc_endpoint.ubid], postgres_vpc_endpoint.ubid, resource_id: postgres_vpc_endpoint.id, extra_data: {error: message, detail:})
    hop_failed
  end

  def resolve_page
    Page.from_tag_parts(PAGE_TAG, postgres_vpc_endpoint.ubid)&.incr_resolve
  end

  def network_url
    "https://www.googleapis.com/compute/v1/#{network_path}"
  end

  # Adopts a private zone of the same name already bound to the VPC
  def ensure_managed_zone(zone)
    zone.lock!
    gcp_zone_resource = zone.gcp_resource
    return gcp_zone_resource.managed_zone if gcp_zone_resource.managed_zone

    dns = credential.dns_client
    existing = dns.list_managed_zones(gcp_project_id, dns_name: "#{zone.name}.").managed_zones&.find do |mz|
      mz.visibility == "private" && mz.private_visibility_config.networks.any? { it.network_url.end_with?("/networks/#{gcp_vpc.name}") }
    end
    managed_zone = if existing
      existing.name
    else
      dns.create_managed_zone(gcp_project_id, Google::Apis::DnsV1::ManagedZone.new(
        name: "ubicloud-#{zone.ubid}",
        dns_name: "#{zone.name}.",
        description: "PostgreSQL #{postgres_resource.ubid} private endpoints",
        visibility: "private",
        private_visibility_config: Google::Apis::DnsV1::ManagedZonePrivateVisibilityConfig.new(
          networks: [Google::Apis::DnsV1::ManagedZonePrivateVisibilityConfigNetwork.new(network_url:)],
        ),
        labels: gcp_labels,
      )).name
    end
    gcp_zone_resource.update(managed_zone:)
    log(existing ? "Adopted private managed zone already on the VPC" : "Created private managed zone", zone: zone.name, managed_zone:)
    managed_zone
  end

  # The zone's A rrsets by name. The objects are reused as deletions, which
  # Cloud DNS matches on every field including the TTL.
  def zone_rrsets(managed_zone)
    dns = credential.dns_client
    dns.fetch_all(items: :rrsets) { |token| dns.list_resource_record_sets(gcp_project_id, managed_zone, page_token: token) }.to_a
  end

  def a_records(rrsets)
    rrsets.select { it.type == "A" }.to_h { [it.name.delete_suffix("."), it] }
  end

  # Records at a desired name that this endpoint will not take over: a
  # CNAME, which excludes any other data at its name, or an A rrset with
  # several values, which belongs to more than one owner. Only an adopted
  # zone can hold them, since this code writes single-value A records.
  def unreconcilable_records(rrsets, desired)
    rrsets.filter_map do |rrset|
      name = rrset.name.delete_suffix(".")
      next unless desired.include?(name)

      if rrset.type == "CNAME"
        "#{name} (CNAME)"
      elsif rrset.type == "A" && rrset.rrdatas.length > 1
        "#{name} (A with #{rrset.rrdatas.length} values)"
      end
    end
  end

  # A records in the zone that point at this endpoint, by value rather than
  # by the row's list, so names left behind by an earlier run are found too.
  def endpoint_records(managed_zone)
    a_records(zone_rrsets(managed_zone)).select { |_, rrset| rrset.rrdatas.include?(gcp_resource.address) }
  end

  def record_set(name)
    Google::Apis::DnsV1::ResourceRecordSet.new(name: "#{name}.", type: "A", ttl: RECORD_TTL, rrdatas: [gcp_resource.address])
  end

  # The rrset as it should read without this endpoint's address.
  def without_address(rrset)
    Google::Apis::DnsV1::ResourceRecordSet.new(name: rrset.name, type: "A", ttl: rrset.ttl, rrdatas: rrset.rrdatas - [gcp_resource.address])
  end

  # Removes this endpoint's A records and, when no other endpoint references
  # the zone, the managed zone, then clears the row's zone reference and
  # records together. The zone row lock serializes this with sibling endpoints.
  def release_private_dns_zone
    zone = postgres_vpc_endpoint.private_dns_zone
    zone.lock!
    managed_zone = zone.gcp_resource.managed_zone
    last = !zone.used_by_other_endpoints?(postgres_vpc_endpoint)

    if managed_zone
      records = endpoint_records(managed_zone)
      unless records.empty?
        # A shared record keeps its other values.
        trimmed = records.values.select { it.rrdatas.length > 1 }.map { without_address(it) }
        credential.dns_client.create_change(gcp_project_id, managed_zone, Google::Apis::DnsV1::Change.new(additions: trimmed, deletions: records.values))
        log("Removed private DNS records", zone: zone.name, managed_zone:, deleted: records.keys, trimmed: trimmed.map(&:name))
      end
      delete_managed_zone(managed_zone) if last
    end

    postgres_vpc_endpoint.update(private_dns_zone_id: nil, dns_records: Sequel.pg_array([], :text))
    zone.destroy if last
    log("Released private DNS zone", zone: zone.name, managed_zone:, zone_deleted: last)
  end

  # Records that are not ours mean another owner (Terraform) still uses the
  # zone, so it stays; Cloud DNS keeps the NS and SOA records itself.
  def delete_managed_zone(managed_zone)
    credential.dns_client.delete_managed_zone(gcp_project_id, managed_zone)
    log("Deleted private managed zone", managed_zone:)
  rescue Google::Apis::ClientError => e
    raise unless [400, 404].include?(e.status_code)
    log("Leaving private managed zone with records of another owner", managed_zone:) if e.status_code == 400
  end
end
