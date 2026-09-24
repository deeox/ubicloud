# frozen_string_literal: true

# Whether a Postgres resource gets its server certificate from a public CA (ACME)
# rather than a per-resource root CA. Load-bearing beyond TLS itself: when this is
# true PostgresResourceNexus never generates root_cert_1/2, so PostgresResource#
# ca_certificates is nil and anything that expected to verify against the resource's
# own CA has to take a different path.
#
# Callers evaluate this both for an existing resource and for one that does not
# exist yet (creation-time validation, and assemble deciding whether to reserve an
# ACME cert), which is why it takes its inputs rather than a resource.
module PostgresCertificateMode
  module_function

  # dns_zone is accepted so an existing resource can pass its memoized lookup;
  # left nil, the zone is resolved here. It is the last condition on purpose: the
  # preceding ones short-circuit it away in the common private-CA case.
  def publicly_signed?(project:, location:, hostname_version:, dns_zone: nil)
    !!(hostname_version == "v3" &&
      Config.acme_email &&
      location.dns_suffix.to_s.empty? &&
      !project.get_ff_postgres_hostname_override &&
      (dns_zone || DnsZone[project_id: Config.postgres_service_project_id, name: Config.postgres_service_hostname_v3]))
  end
end
