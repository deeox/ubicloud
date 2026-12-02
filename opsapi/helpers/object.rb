# frozen_string_literal: true

class Opsapi::App
  # Each class names the classes that hold its cloud-specific row under the
  # same id, which no id of their own can reach.
  OBJECT_CLASSES = {
    "AssignedVmAddress" => [],
    "AwsSubnet" => [],
    "BillingRecord" => [],
    "DnsRecord" => [],
    "DnsZone" => [],
    "Firewall" => [],
    "FirewallRule" => [],
    "GcpVpc" => [],
    "Location" => [],
    "LocationAz" => [],
    "Nic" => %w[NicAwsResource NicGcpResource],
    "Page" => [],
    "PostgresServer" => [],
    "PostgresTimeline" => [],
    "PostgresVpcEndpoint" => %w[PostgresVpcEndpointAwsResource PostgresVpcEndpointGcpResource],
    "PostgresWalListener" => [],
    "PostgresWalShadow" => [],
    "PrivateLinkService" => %w[PrivateLinkServiceAwsResource],
    "PrivateSubnet" => %w[PrivateSubnetAwsResource],
    "Project" => [],
    "Semaphore" => [],
    "Vm" => %w[AwsInstance VmGcpResource],
    "VmStorageVolume" => [],
    "VpcPeering" => %w[VpcPeeringAwsResource VpcPeeringGcpResource],
  }.each_value(&:freeze).freeze

  def object_get(ubid)
    uuid = UBID.to_uuid(ubid)
    check_found_object(uuid)

    model = UBID.class_for_ubid(ubid)
    if (companions = OBJECT_CLASSES[model&.name])
      if (object = object_row(model, uuid))
        status = "found"
        provider = companions.to_h { [it, object_row(Object.const_get(it), uuid)] }.compact
      else
        status = "not_found"
      end
    else
      status = "not_exposed"
    end

    {ubid:, uuid:, prefix: ubid[0, 2], model: model&.name, status:, object:, provider:}
  end

  def object_row(model, uuid)
    row = model.dataset.naked.select(*(model.columns - model.redacted_columns)).first(id: uuid)
    row&.transform_values { object_value(it) }
  end

  def object_value(value)
    case value
    when Time then value.getutc.iso8601
    when NetAddr::IPv4, NetAddr::IPv6, NetAddr::IPv4Net, NetAddr::IPv6Net then value.to_s
    when BigDecimal then value.to_s("F")
    when Sequel::Postgres::PGArray then value.map { object_value(it) }
    when Sequel::Postgres::PGRange
      {begin: object_value(value.begin), end: object_value(value.end), exclude_begin: value.exclude_begin?, exclude_end: value.exclude_end?}
    else value
    end
  end
end
