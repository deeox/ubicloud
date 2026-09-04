# clickgres-api

![Version: 0.1.0](https://img.shields.io/badge/Version-0.1.0-informational?style=flat-square) ![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square) ![AppVersion: 1.16.0](https://img.shields.io/badge/AppVersion-1.16.0-informational?style=flat-square)

A Helm chart for Clickgres API

## Maintainers

| Name | Email | Url |
| ---- | ------ | --- |
| Postgres Team | <postgres-team@clickhouse.com> |  |

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| buildInfo | object | `{"pgAmisRunNumber":"302","ubicloudVersionTag":"dev"}` | Provenance of the image and AMIs this chart deploys. Stamped at chart-package time by ch-internal-reusable-build-and-push-helm.yml (ubicloudVersionTag) and by the AMI-bump PR from ch-internal-pg-amis-latest.yml (pgAmisRunNumber). Defaults are placeholders for local renders. |
| clickgresApi.config.env.ALLOW_WEB_SSH | bool | `true` | Permit synchronous SSH from the web process. See ubicloud lib/net_ssh.rb WEB_SSH_DISABLED. |
| clickgresApi.config.env.CLOVER_ADMIN_LINKS_TO_CLOVER | bool | `true` |  |
| clickgresApi.config.env.CLOVER_DATABASE_RDS_IAM_AUTH_ENABLED | bool | `true` |  |
| clickgresApi.config.env.CLOVER_DATABASE_URL | string | `nil` | DB connection string, add ?aws_rds_iam_auth_token_generator=default for rds iam auth |
| clickgresApi.config.env.POSTGRES_SERVICE_HOSTNAME | string | `nil` |  |
| clickgresApi.config.env.RACK_ENV | string | `"production"` |  |
| clickgresApi.config.env.VICTORIA_METRICS_ENDPOINT_OVERRIDE | string | `"http://thanos-query.lighthouse.svc.cluster.local:9090"` |  |
| clickgresApi.config.envFromSecret.CLOVER_COLUMN_ENCRYPTION_KEY | string | `nil` | generate via `head -c 32 /dev/random | base64` |
| clickgresApi.config.envFromSecret.CLOVER_SESSION_SECRET | string | `nil` | generate via `head -c 64 /dev/random | base64` |
| clickgresApi.config.migrations.backoffLimit | int | `100` |  |
| clickgresApi.config.setup.bot_accounts | object | `{}` | Map keyed by name, email in plaintext values, password from SOPS secrets:   bot_accounts:     automation-bot:       email: automation-bot@clickhouse.com       password: ""  # from secrets |
| clickgresApi.config.setup.cleanup_default_locations | bool | `false` |  |
| clickgresApi.config.setup.dns_server_amis | object | `{"ap-northeast-1":{"arch_arm64":"ami-09622c1e0425a0066","arch_x64":"ami-0e239f7f4b3226722"},"ap-northeast-2":{"arch_arm64":"ami-04e3ca2324a305ad0","arch_x64":"ami-05fa22e12f2cb12aa"},"ap-south-1":{"arch_arm64":"ami-03f419e5dee7ea8f3","arch_x64":"ami-07e5ce642bbc48c0d"},"ap-southeast-1":{"arch_arm64":"ami-07223aabff83f4c2b","arch_x64":"ami-0ed6a65b84536f6ce"},"ap-southeast-2":{"arch_arm64":"ami-0a271ea31efe7b551","arch_x64":"ami-0eb87ec7ecb669408"},"eu-central-1":{"arch_arm64":"ami-0c355ec49d386672d","arch_x64":"ami-04bc554a9635a77c8"},"eu-west-1":{"arch_arm64":"ami-03660664b2768d9d6","arch_x64":"ami-08c7a4b4f234dfa77"},"eu-west-2":{"arch_arm64":"ami-0a1212a771d1c046f","arch_x64":"ami-01029182857b20417"},"sa-east-1":{"arch_arm64":"ami-0d56235b5f496a743","arch_x64":"ami-031a45ebb21af623a"},"us-east-1":{"arch_arm64":"ami-02c4144237becae44","arch_x64":"ami-052355af2a014bd2c"},"us-east-2":{"arch_arm64":"ami-0b8036e155c098b06","arch_x64":"ami-0dc6aa44dbcdd872e"},"us-west-2":{"arch_arm64":"ami-0d81b5e3fc6de11fe","arch_x64":"ami-0ac74609c6396bed3"}}` | This is automatically updated by the ch-internal-pg-amis-latest workflow |
| clickgresApi.config.setup.email | string | `nil` |  |
| clickgresApi.config.setup.enabled | bool | `false` |  |
| clickgresApi.config.setup.locations | list | `[]` | Looks like:        - account_name: "dev-us-west-2-cell0-clickgres"          name: "us-west-2-cell-0"          region: "us-west-2"          role: "arn:aws:iam::423535493707:role/ClickgresCellManagementAccessRole"          dns_suffix: "c0.us-west-2.aws"          # -- DEPRECATED: use `otel_otlp_destination` instead          otel_otlp_export_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"          # -- Allows separate otel destination based on pipeline in the otel-agent on the Postgres Instance          otel_otlp_destination:            # -- Destination for generic data received through the OTLP receiver            otlp_data_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for arrow data received through the OTLP receiver (pg_stat_ch)            otlp_arrow_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Logs scraped            logs_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Metrics data scraped            metrics_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Audience used to generate the JWT token which will be accepted by downstream otel collectors            auth_audience: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443" |
| clickgresApi.config.setup.oidc_providers | object | `{}` |  |
| clickgresApi.config.setup.password | string | `nil` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_arm64 | string | `"ami-0b6fca704793ad4bc"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_x64 | string | `"ami-0527bf698dae0c217"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_arm64 | string | `"ami-0b6fca704793ad4bc"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_x64 | string | `"ami-0527bf698dae0c217"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_arm64 | string | `"ami-0b6fca704793ad4bc"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_x64 | string | `"ami-0527bf698dae0c217"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_arm64 | string | `"ami-0e0bf6332f00d29f9"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_x64 | string | `"ami-0e6e547ea7c5aeb80"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_arm64 | string | `"ami-0e0bf6332f00d29f9"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_x64 | string | `"ami-0e6e547ea7c5aeb80"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_arm64 | string | `"ami-0e0bf6332f00d29f9"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_x64 | string | `"ami-0e6e547ea7c5aeb80"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_arm64 | string | `"ami-0ada08943058c8b0d"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_x64 | string | `"ami-0767055e57ff13d0b"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_arm64 | string | `"ami-0ada08943058c8b0d"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_x64 | string | `"ami-0767055e57ff13d0b"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_arm64 | string | `"ami-0ada08943058c8b0d"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_x64 | string | `"ami-0767055e57ff13d0b"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_arm64 | string | `"ami-00412fa71bd8a4ab3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_x64 | string | `"ami-00eedd95eee7d504d"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_arm64 | string | `"ami-00412fa71bd8a4ab3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_x64 | string | `"ami-00eedd95eee7d504d"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_arm64 | string | `"ami-00412fa71bd8a4ab3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_x64 | string | `"ami-00eedd95eee7d504d"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_arm64 | string | `"ami-0fe96c722a12e409c"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_x64 | string | `"ami-0b72df97ef44ea54f"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_arm64 | string | `"ami-0fe96c722a12e409c"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_x64 | string | `"ami-0b72df97ef44ea54f"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_arm64 | string | `"ami-0fe96c722a12e409c"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_x64 | string | `"ami-0b72df97ef44ea54f"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_arm64 | string | `"ami-0b8f19c933841fe7b"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_x64 | string | `"ami-0fffca794b4b919fc"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_arm64 | string | `"ami-0b8f19c933841fe7b"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_x64 | string | `"ami-0fffca794b4b919fc"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_arm64 | string | `"ami-0b8f19c933841fe7b"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_x64 | string | `"ami-0fffca794b4b919fc"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_arm64 | string | `"ami-02b6097c66d159e27"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_x64 | string | `"ami-0870684b088e46404"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_arm64 | string | `"ami-02b6097c66d159e27"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_x64 | string | `"ami-0870684b088e46404"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_arm64 | string | `"ami-02b6097c66d159e27"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_x64 | string | `"ami-0870684b088e46404"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_arm64 | string | `"ami-0b06869a194e739e6"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_x64 | string | `"ami-08452f72fbf75c01e"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_arm64 | string | `"ami-0b06869a194e739e6"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_x64 | string | `"ami-08452f72fbf75c01e"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_arm64 | string | `"ami-0b06869a194e739e6"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_x64 | string | `"ami-08452f72fbf75c01e"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_arm64 | string | `"ami-08b85e15eb6961b2f"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_x64 | string | `"ami-010cffd7f1ea32fba"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_arm64 | string | `"ami-08b85e15eb6961b2f"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_x64 | string | `"ami-010cffd7f1ea32fba"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_arm64 | string | `"ami-08b85e15eb6961b2f"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_x64 | string | `"ami-010cffd7f1ea32fba"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_arm64 | string | `"ami-0fc2011c3a4adc643"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_x64 | string | `"ami-06b57c8e356066fe0"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_arm64 | string | `"ami-0fc2011c3a4adc643"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_x64 | string | `"ami-06b57c8e356066fe0"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_arm64 | string | `"ami-0fc2011c3a4adc643"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_x64 | string | `"ami-06b57c8e356066fe0"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_arm64 | string | `"ami-0fb76cc586592acb9"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_x64 | string | `"ami-0d283fdd3a0bd7ce1"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_arm64 | string | `"ami-0fb76cc586592acb9"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_x64 | string | `"ami-0d283fdd3a0bd7ce1"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_arm64 | string | `"ami-0fb76cc586592acb9"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_x64 | string | `"ami-0d283fdd3a0bd7ce1"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_arm64 | string | `"ami-020ff28814a634f1b"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_x64 | string | `"ami-0f8545f937c54429f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_arm64 | string | `"ami-020ff28814a634f1b"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_x64 | string | `"ami-0f8545f937c54429f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_arm64 | string | `"ami-020ff28814a634f1b"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_x64 | string | `"ami-0f8545f937c54429f"` |  |
| clickgresApi.config.setup.pg_gce_images | list | `[{"arch":"arm64","gce_image_name":"postgres-ubuntu-2204-arm64-2026-07-31-114452-main-7b796da","pg_versions":["16","17","18"]},{"arch":"x64","gce_image_name":"postgres-ubuntu-2204-x64-2026-07-31-114452-main-7b796da","pg_versions":["16","17","18"]}]` | PostgreSQL GCE images (GCP analogue of pg_amis). GCE images are global, so this is a flat list with no region dimension. This is automatically updated by the ch-internal-pg-amis-latest workflow. |
| clickgresApi.config.setup.project_name | string | `nil` |  |
| clickgresApi.config.setupJob.backoffLimit | int | `100` |  |
| clickgresApi.enabled | bool | `true` |  |
| clickgresApi.extraEnvVars | list | `[]` |  |
| clickgresApi.image.pullPolicy | string | `"IfNotPresent"` |  |
| clickgresApi.image.registry | string | `nil` |  |
| clickgresApi.image.tag | string | `nil` |  |
| clickgresApi.pods.tolerations[0].effect | string | `"NoSchedule"` |  |
| clickgresApi.pods.tolerations[0].key | string | `"node_architecture"` |  |
| clickgresApi.pods.tolerations[0].operator | string | `"Equal"` |  |
| clickgresApi.pods.tolerations[0].value | string | `"arm64"` |  |
| clickgresApi.quotas.enabled | bool | `true` |  |
| clickgresApi.replicaCount | int | `3` |  |
| clickgresApi.resources.limits.cpu | string | `"2"` |  |
| clickgresApi.resources.limits.memory | string | `"2Gi"` |  |
| clickgresApi.resources.requests.cpu | string | `"0.5"` |  |
| clickgresApi.resources.requests.memory | string | `"512Mi"` |  |
| clickgresApi.service.enabled | bool | `true` |  |
| clickgresApi.service.http.containerPort | int | `3000` |  |
| clickgresApi.service.http.containerPortName | string | `"http"` |  |
| clickgresApi.service.http.port | int | `80` |  |
| clickgresApi.service.type | string | `"ClusterIP"` |  |
| clickgresApi.serviceAccount.enabled | bool | `true` |  |
| clickgresApi.topologySpreadConstraints.enabled | bool | `true` |  |
| clickgresApi.topologySpreadConstraints.hostname | object | `{"maxSkew":1,"whenUnsatisfiable":"ScheduleAnyway"}` | Best-effort node spread. Defaults to soft (ScheduleAnyway) because co-locating api pods on the same node is acceptable; only AZ spread matters for HA. |
| clickgresApi.topologySpreadConstraints.zone | object | `{"maxSkew":1,"whenUnsatisfiable":"DoNotSchedule"}` | Hard-balances pods across AZs (no zone can have more than maxSkew extra pods vs any other zone). This is the load-bearing constraint for HA. |
| imageRegistry | string | `nil` | We override this from the wrapper to allow for the base region specific ECR repository to be set only once |
| istioGateway.baseDomain | string | `nil` |  |
| istioGateway.enabled | bool | `false` |  |
| istioGateway.hosts.api-external.destination.portNumber | string | `"{{ $.Values.clickgresApi.service.http.port }}"` |  |
| istioGateway.hosts.api-external.destination.serviceName | string | `"clickgres-api"` |  |
| istioGateway.hosts.api-external.host | string | `"api.clickgres-external"` | this is prepended to baseDomain |
| istioGateway.hosts.api-external.is_internal | bool | `false` |  |
| istioGateway.hosts.api-external.useClickgresCert | bool | `true` |  |
| istioGateway.hosts.api-external.whitelistSourceRanges | list | `[]` |  |
| nameOverride | string | `nil` |  |
| serviceAccount.nameOverride | string | `nil` |  |

----------------------------------------------
Autogenerated from chart metadata using [helm-docs v1.14.2](https://github.com/norwoodj/helm-docs/releases/v1.14.2)
