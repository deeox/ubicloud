# frozen_string_literal: true

class Prog::Postgres::Aws::VpcEndpointNexus < Prog::Base
  subject_is :postgres_vpc_endpoint

  State = PostgresVpcEndpoint::State

  RECORD_TTL = 300
  STATE_REFRESH_NAP = 60 * 60
  PAGE_TAG = "PostgresVpcEndpointFailed"
  LIVE_ENDPOINT_STATES = %w[pending pendingAcceptance available].freeze

  def self.validate_service_name(service_name)
    Validation::VpcEndpoint.validate_aws_vpc_endpoint_service_name(service_name)
  end

  def self.check_network_ready(postgres_resource)
    ps_aws = postgres_resource.private_subnet.private_subnet_aws_resource
    if ps_aws.user_security_group_id.nil?
      fail Validation::ValidationFailed.new({service_name: "The database's network is still being provisioned; retry once the database is running"})
    end
  end

  def self.create_provider_resource(vpc_endpoint)
    PostgresVpcEndpointAwsResource.create_with_id(vpc_endpoint, service_region: validate_service_name(vpc_endpoint.service_name))
  end

  def postgres_resource
    postgres_vpc_endpoint.postgres_resource
  end

  def location
    postgres_resource.location
  end

  def aws_resource
    postgres_vpc_endpoint.aws_resource
  end

  def private_subnet
    postgres_resource.private_subnet
  end

  def ps_aws
    private_subnet.private_subnet_aws_resource
  end

  def ec2
    @ec2 ||= location.location_credential_aws.client
  end

  def route53
    @route53 ||= location.location_credential_aws.route53_client
  end

  def cross_region?
    aws_resource.service_region != location.name
  end

  def log(message, details)
    Clog.emit(message, [postgres_vpc_endpoint, {vpc_endpoint: details}])
  end

  # A detach runs inline from whichever label is current, so the row and its
  # zone are consistent before that label continues.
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
    register_deadline("wait", 15 * 60, message: "provision the VPC endpoint")
    hop_create_security_group
  end

  label def create_security_group
    if aws_resource.security_group_id.nil?
      group_id = begin
        ec2.create_security_group({
          group_name: security_group_name,
          description: "VPC endpoint security group for #{postgres_vpc_endpoint.ubid}",
          vpc_id: ps_aws.vpc_id,
          tag_specifications: Util.aws_tag_specifications("security-group", postgres_vpc_endpoint.ubid, postgres_resource: postgres_resource.ubid),
        }).group_id
      rescue Aws::EC2::Errors::InvalidGroupDuplicate
        ec2.describe_security_groups({filters: [{name: "group-name", values: [security_group_name]}, {name: "vpc-id", values: [ps_aws.vpc_id]}]}).security_groups[0].group_id
      end
      aws_resource.update(security_group_id: group_id)
      log("Created endpoint security group", security_group_id: group_id)
    end
    hop_authorize_security_group_ingress
  end

  label def authorize_security_group_ingress
    begin
      ec2.authorize_security_group_ingress({
        group_id: aws_resource.security_group_id,
        ip_permissions: [{ip_protocol: "-1", user_id_group_pairs: source_security_group_ids.map { {group_id: it} }}],
      })
    rescue Aws::EC2::Errors::InvalidPermissionDuplicate
      nil
    end
    log("Authorized endpoint security group ingress", security_group_id: aws_resource.security_group_id, source_security_group_ids:)
    hop_create_endpoint
  end

  label def create_endpoint
    if aws_resource.vpc_endpoint_id.nil?
      subnet_ids = supported_subnet_ids
      fail_with("The service is not available in any availability zone of the database's VPC") if subnet_ids.empty?

      endpoint = ec2.create_vpc_endpoint(create_params(subnet_ids)).vpc_endpoint
      aws_resource.update(vpc_endpoint_id: endpoint.vpc_endpoint_id, vpc_endpoint_state: endpoint.state, subnet_ids: Sequel.pg_array(subnet_ids, :text))
      log("Created VPC endpoint", vpc_endpoint_id: endpoint.vpc_endpoint_id, aws_state: endpoint.state, subnet_ids:, service_region: aws_resource.service_region, cross_region: cross_region?)
    end
    hop_wait_endpoint
  rescue Aws::EC2::Errors::ServiceError => e
    # Throttling is transient; the strand retries it instead of failing.
    raise if e.is_a?(Aws::EC2::Errors::RequestLimitExceeded)
    # AWS messages name the account and role; customers see only the code.
    fail_with("AWS refused the endpoint request (#{e.code})", detail: e.message)
  end

  label def wait_endpoint
    fail_with("The endpoint no longer exists in AWS") unless (endpoint = describe_endpoint)

    aws_resource.update(vpc_endpoint_state: endpoint.state)
    case endpoint.state
    when "pendingAcceptance"
      # Acceptance is a human step on the producer side; no deadline paces it.
      unless postgres_vpc_endpoint.state == State::PENDING_ACCEPTANCE
        postgres_vpc_endpoint.update(state: State::PENDING_ACCEPTANCE)
        unregister_deadline("wait")
        log("VPC endpoint waits for the producer to accept the connection", vpc_endpoint_id: endpoint.vpc_endpoint_id)
      end
      nap 60
    when "pending"
      nap 10
    when "available"
      dns_name = endpoint.dns_entries.first.dns_name
      aws_resource.update(dns_name:)
      postgres_vpc_endpoint.update(state: State::AVAILABLE, error: nil)
      resolve_page
      log("VPC endpoint is available", vpc_endpoint_id: endpoint.vpc_endpoint_id, dns_name:)
      hop_ensure_private_dns
    else
      fail_with("The endpoint is #{endpoint.state}")
    end
  end

  label def ensure_private_dns
    hop_wait unless (zone = postgres_vpc_endpoint.private_dns_zone)

    hosted_zone_id = ensure_hosted_zone(zone)
    desired = postgres_vpc_endpoint.dns_record_names
    rrsets = zone_rrsets(hosted_zone_id)
    unless (conflicts = unreconcilable_records(rrsets, desired)).empty?
      fail_with("Private DNS zone #{zone.name} already holds records this endpoint cannot take over: #{conflicts.join(", ")}")
    end

    stale = endpoint_records(rrsets).except(*desired)
    changes = desired.map { upsert_change(it) }
    changes.concat(stale.map { |name, ttl| delete_change(name, ttl) })
    route53.change_resource_record_sets(hosted_zone_id:, change_batch: {changes:})
    log("Applied private DNS records", zone: zone.name, hosted_zone_id:, upserted: desired, deleted: stale.keys, target: aws_resource.dns_name)
    hop_wait
  end

  label def wait
    when_update_dns_records_set? do
      decr_update_dns_records
      hop_ensure_private_dns
    end
    when_refresh_state_set? do
      decr_refresh_state
      hop_wait_endpoint
    end

    refresh_endpoint_state
    nap STATE_REFRESH_NAP
  end

  # A retry starts over from creation. An endpoint AWS already put in a
  # terminal state (rejected, failed, expired) cannot recover, so it is
  # deleted first and a new one is created.
  label def failed
    when_refresh_state_set? do
      decr_refresh_state
      log("Retrying VPC endpoint creation", previous_error: postgres_vpc_endpoint.error, vpc_endpoint_id: aws_resource.vpc_endpoint_id)
      postgres_vpc_endpoint.update(state: State::CREATING, error: nil)
      register_deadline("wait", 15 * 60, message: "recreate the failed VPC endpoint")
      if (vpc_endpoint_id = aws_resource.vpc_endpoint_id) && !LIVE_ENDPOINT_STATES.include?(aws_resource.vpc_endpoint_state)
        ec2.delete_vpc_endpoints(vpc_endpoint_ids: [vpc_endpoint_id])
        # CreateVpcEndpoint replays a completed request with the same client
        # token, so the replacement must carry a new one.
        strand.stack.first["create_attempt"] = frame["create_attempt"].to_i + 1
        strand.modified!(:stack)
        hop_wait_dead_endpoint
      end
      hop_create_endpoint
    end
    nap STATE_REFRESH_NAP
  end

  label def wait_dead_endpoint
    nap 30 if (endpoint = describe_endpoint) && endpoint.state != "deleted"

    aws_resource.update(vpc_endpoint_id: nil, vpc_endpoint_state: nil, dns_name: nil, subnet_ids: Sequel.pg_array([], :text))
    hop_create_endpoint
  end

  label def destroy
    decr_destroy
    register_deadline(nil, 10 * 60, message: "finish destroying")
    postgres_vpc_endpoint.update(state: State::DELETING)
    log("Destroying VPC endpoint", vpc_endpoint_id: aws_resource.vpc_endpoint_id)
    hop_delete_dns_records
  end

  label def delete_dns_records
    release_private_dns_zone if postgres_vpc_endpoint.private_dns_zone_id
    hop_delete_endpoint
  end

  label def delete_endpoint
    if (vpc_endpoint_id = aws_resource.vpc_endpoint_id)
      ec2.delete_vpc_endpoints(vpc_endpoint_ids: [vpc_endpoint_id])
    end
    hop_wait_endpoint_gone
  end

  # The ENIs must be released before the endpoint's group can be deleted.
  label def wait_endpoint_gone
    if aws_resource.vpc_endpoint_id && (endpoint = describe_endpoint) && endpoint.state != "deleted"
      nap 10
    end

    hop_delete_security_group
  end

  label def delete_security_group
    if (group_id = aws_resource.security_group_id)
      begin
        ec2.delete_security_group({group_id:})
        log("Deleted endpoint security group", security_group_id: group_id)
      rescue Aws::EC2::Errors::DependencyViolation
        nap 10
      rescue Aws::EC2::Errors::InvalidGroupNotFound
        nil
      end
    end

    resolve_page
    postgres_vpc_endpoint.destroy
    pop "vpc endpoint destroyed"
  end

  def security_group_name
    "aws-#{location.name}-#{postgres_vpc_endpoint.ubid}-vpce"
  end

  # Subnets from before the management group have only the user group.
  def source_security_group_ids
    [ps_aws.user_security_group_id, ps_aws.mgmt_security_group_id].compact.uniq
  end

  # A same-region service is reachable only from the zones its producer
  # enabled; cross-region access places the endpoint in any zone of the
  # consumer VPC, with no zone alignment between the two regions.
  def supported_subnet_ids
    subnets = ps_aws.aws_subnets
    unless cross_region?
      zones = ec2.describe_vpc_endpoint_services({service_names: [postgres_vpc_endpoint.service_name]}).service_details.first.availability_zones
      subnets = subnets.select { zones.include?("#{location.name}#{it.az_suffix}") }
    end
    subnets.map(&:subnet_id)
  end

  def create_params(subnet_ids)
    params = {
      vpc_endpoint_type: "Interface",
      vpc_id: ps_aws.vpc_id,
      service_name: postgres_vpc_endpoint.service_name,
      subnet_ids:,
      security_group_ids: [aws_resource.security_group_id],
      private_dns_enabled: false,
      tag_specifications: Util.aws_tag_specifications("vpc-endpoint", postgres_vpc_endpoint.ubid, postgres_resource: postgres_resource.ubid),
      client_token: [postgres_vpc_endpoint.ubid, frame["create_attempt"]].compact.join("-"),
    }
    params[:service_region] = aws_resource.service_region if cross_region?
    params
  end

  def describe_endpoint
    ec2.describe_vpc_endpoints(vpc_endpoint_ids: [aws_resource.vpc_endpoint_id]).vpc_endpoints.first
  rescue Aws::EC2::Errors::InvalidVpcEndpointIdNotFound
    nil
  end

  def refresh_endpoint_state
    fail_with("The endpoint no longer exists in AWS") unless (endpoint = describe_endpoint)

    if endpoint.state != aws_resource.vpc_endpoint_state
      log("VPC endpoint state changed", from: aws_resource.vpc_endpoint_state, to: endpoint.state)
      aws_resource.update(vpc_endpoint_state: endpoint.state)
    end
    fail_with("The endpoint is #{endpoint.state}") unless endpoint.state == "available"
  end

  # message is customer-visible; detail stays in the log and the page.
  def fail_with(message, detail: nil)
    log("VPC endpoint failed", error: message, detail:, label: strand.label)
    postgres_vpc_endpoint.update(state: State::FAILED, error: message)
    unregister_deadline("wait")
    Prog::PageNexus.assemble("PostgreSQL VPC endpoint #{postgres_vpc_endpoint.ubid} to #{postgres_vpc_endpoint.service_name} failed: #{message}",
      [PAGE_TAG, postgres_vpc_endpoint.ubid], postgres_vpc_endpoint.ubid, resource_id: postgres_vpc_endpoint.id, extra_data: {error: message, detail:})
    hop_failed
  end

  def resolve_page
    Page.from_tag_parts(PAGE_TAG, postgres_vpc_endpoint.ubid)&.incr_resolve
  end

  # Adopts a private zone of the same name already bound to the VPC
  def ensure_hosted_zone(zone)
    zone.lock!
    aws_zone_resource = zone.aws_resource
    return aws_zone_resource.hosted_zone_id if aws_zone_resource.hosted_zone_id

    existing = route53.list_hosted_zones_by_vpc(vpc_id: ps_aws.vpc_id, vpc_region: location.name).hosted_zone_summaries.find { it.name == "#{zone.name}." }
    hosted_zone_id = existing&.hosted_zone_id || route53.create_hosted_zone(
      name: zone.name,
      caller_reference: zone.ubid,
      vpc: {vpc_region: location.name, vpc_id: ps_aws.vpc_id},
      hosted_zone_config: {private_zone: true, comment: "PostgreSQL #{postgres_resource.ubid} private endpoints"},
    ).hosted_zone.id.delete_prefix("/hostedzone/")
    aws_zone_resource.update(hosted_zone_id:)
    log(existing ? "Adopted private hosted zone already on the VPC" : "Created private hosted zone", zone: zone.name, hosted_zone_id:, vpc_id: ps_aws.vpc_id)
    hosted_zone_id
  end

  def zone_rrsets(hosted_zone_id)
    route53.list_resource_record_sets(hosted_zone_id:).flat_map(&:resource_record_sets)
  end

  # Records at a desired name that this endpoint will not take over: anything
  # but a CNAME, since a CNAME excludes all other data at its name. Only an
  # adopted zone can hold them, since this code writes CNAMEs.
  def unreconcilable_records(rrsets, desired)
    rrsets.filter_map do |rrset|
      name = rrset.name.delete_suffix(".")
      "#{name} (#{rrset.type})" if desired.include?(name) && rrset.type != "CNAME"
    end
  end

  # CNAMEs that point at this endpoint, by value rather than by the row's
  # list, so names left behind by an earlier run are found too.
  def endpoint_records(rrsets)
    target = aws_resource.dns_name
    rrsets.select { it.type == "CNAME" && it.resource_records.any? { |rr| rr.value == target } }.to_h { [it.name.delete_suffix("."), it.ttl] }
  end

  def upsert_change(name)
    {action: "UPSERT", resource_record_set: {name: "#{name}.", type: "CNAME", ttl: RECORD_TTL, resource_records: [{value: aws_resource.dns_name}]}}
  end

  def delete_change(name, ttl)
    {action: "DELETE", resource_record_set: {name: "#{name}.", type: "CNAME", ttl:, resource_records: [{value: aws_resource.dns_name}]}}
  end

  def release_private_dns_zone
    zone = postgres_vpc_endpoint.private_dns_zone
    zone.lock!
    hosted_zone_id = zone.aws_resource.hosted_zone_id
    last = !zone.used_by_other_endpoints?(postgres_vpc_endpoint)

    if hosted_zone_id
      records = endpoint_records(zone_rrsets(hosted_zone_id))
      unless records.empty?
        route53.change_resource_record_sets(hosted_zone_id:, change_batch: {changes: records.map { |name, ttl| delete_change(name, ttl) }})
        log("Removed private DNS records", zone: zone.name, hosted_zone_id:, deleted: records.keys)
      end
      delete_hosted_zone(hosted_zone_id) if last
    end

    postgres_vpc_endpoint.update(private_dns_zone_id: nil, dns_records: Sequel.pg_array([], :text))
    zone.destroy if last
    log("Released private DNS zone", zone: zone.name, hosted_zone_id:, zone_deleted: last)
  end

  def delete_hosted_zone(hosted_zone_id)
    route53.delete_hosted_zone(id: hosted_zone_id)
    log("Deleted private hosted zone", hosted_zone_id:)
  rescue Aws::Route53::Errors::HostedZoneNotEmpty
    log("Leaving private hosted zone with records of another owner", hosted_zone_id:)
  rescue Aws::Route53::Errors::NoSuchHostedZone
    nil
  end
end
