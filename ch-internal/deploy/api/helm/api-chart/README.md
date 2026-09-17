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
| buildInfo | object | `{"pgAmisRunNumber":"366","ubicloudVersionTag":"dev"}` | Provenance of the image and AMIs this chart deploys. Stamped at chart-package time by ch-internal-reusable-build-and-push-helm.yml (ubicloudVersionTag) and by the AMI-bump PR from ch-internal-pg-amis-latest.yml (pgAmisRunNumber). Defaults are placeholders for local renders. |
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
| clickgresApi.config.setup.dns_server_amis | object | `{"ap-northeast-1":{"arch_arm64":"ami-035b34dd324e9a1d5","arch_x64":"ami-0879aeb9a3801dce6"},"ap-northeast-2":{"arch_arm64":"ami-0c00138a007c968d8","arch_x64":"ami-086a43496cb46286c"},"ap-south-1":{"arch_arm64":"ami-004fef5ef59c0175f","arch_x64":"ami-0c0fd09cfe77b59dc"},"ap-southeast-1":{"arch_arm64":"ami-0f78fc0711eeb6f28","arch_x64":"ami-0ba4172b23e57d5a8"},"ap-southeast-2":{"arch_arm64":"ami-07b7ab56e8a10b038","arch_x64":"ami-07bd72d5b149cf982"},"eu-central-1":{"arch_arm64":"ami-0e79e661e73ddfac9","arch_x64":"ami-03f92a7a8a26c81af"},"eu-west-1":{"arch_arm64":"ami-066d16f7e8255df5a","arch_x64":"ami-0526a6499f6470118"},"eu-west-2":{"arch_arm64":"ami-00bc88c618a427116","arch_x64":"ami-03cf5768bcc686a8c"},"sa-east-1":{"arch_arm64":"ami-0e9cd7a3c92963878","arch_x64":"ami-0a3c776dfe8c38625"},"us-east-1":{"arch_arm64":"ami-0246d714afcc1d494","arch_x64":"ami-025d99823a4caad37"},"us-east-2":{"arch_arm64":"ami-03e774c3214166a53","arch_x64":"ami-00adec9774170bad2"},"us-west-2":{"arch_arm64":"ami-05c117a6593f02954","arch_x64":"ami-04678417fc39d7171"}}` | This is automatically updated by the ch-internal-pg-amis-latest workflow |
| clickgresApi.config.setup.email | string | `nil` |  |
| clickgresApi.config.setup.enabled | bool | `false` |  |
| clickgresApi.config.setup.locations | list | `[]` | Looks like:        - account_name: "dev-us-west-2-cell0-clickgres"          name: "us-west-2-cell-0"          region: "us-west-2"          role: "arn:aws:iam::423535493707:role/ClickgresCellManagementAccessRole"          dns_suffix: "c0.us-west-2.aws"          # -- DEPRECATED: use `otel_otlp_destination` instead          otel_otlp_export_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"          # -- Allows separate otel destination based on pipeline in the otel-agent on the Postgres Instance          otel_otlp_destination:            # -- Destination for generic data received through the OTLP receiver            otlp_data_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for arrow data received through the OTLP receiver (pg_stat_ch)            otlp_arrow_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Logs scraped            logs_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Metrics data scraped            metrics_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Audience used to generate the JWT token which will be accepted by downstream otel collectors            auth_audience: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443" |
| clickgresApi.config.setup.oidc_providers | object | `{}` |  |
| clickgresApi.config.setup.password | string | `nil` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_arm64 | string | `"ami-02a8b27858f5b8477"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_x64 | string | `"ami-01c96be427de5cea5"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_arm64 | string | `"ami-02a8b27858f5b8477"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_x64 | string | `"ami-01c96be427de5cea5"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_arm64 | string | `"ami-02a8b27858f5b8477"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_x64 | string | `"ami-01c96be427de5cea5"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_arm64 | string | `"ami-0796dd9db04714c4f"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_x64 | string | `"ami-0af1bda9fbaf9b04e"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_arm64 | string | `"ami-0796dd9db04714c4f"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_x64 | string | `"ami-0af1bda9fbaf9b04e"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_arm64 | string | `"ami-0796dd9db04714c4f"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_x64 | string | `"ami-0af1bda9fbaf9b04e"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_arm64 | string | `"ami-0d2959cf4885ebb97"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_x64 | string | `"ami-01d1f893df18df019"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_arm64 | string | `"ami-0d2959cf4885ebb97"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_x64 | string | `"ami-01d1f893df18df019"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_arm64 | string | `"ami-0d2959cf4885ebb97"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_x64 | string | `"ami-01d1f893df18df019"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_arm64 | string | `"ami-04220b2abf17d32dd"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_x64 | string | `"ami-0dc9bc807809e5ce3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_arm64 | string | `"ami-04220b2abf17d32dd"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_x64 | string | `"ami-0dc9bc807809e5ce3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_arm64 | string | `"ami-04220b2abf17d32dd"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_x64 | string | `"ami-0dc9bc807809e5ce3"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_arm64 | string | `"ami-0a87168616d849664"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_x64 | string | `"ami-05a936f761e580da4"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_arm64 | string | `"ami-0a87168616d849664"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_x64 | string | `"ami-05a936f761e580da4"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_arm64 | string | `"ami-0a87168616d849664"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_x64 | string | `"ami-05a936f761e580da4"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_arm64 | string | `"ami-0520ff03afc3814a4"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_x64 | string | `"ami-06923559e13aa5013"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_arm64 | string | `"ami-0520ff03afc3814a4"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_x64 | string | `"ami-06923559e13aa5013"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_arm64 | string | `"ami-0520ff03afc3814a4"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_x64 | string | `"ami-06923559e13aa5013"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_arm64 | string | `"ami-0d8c5e7b5bd2df9a0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_x64 | string | `"ami-075bfed6c32384e48"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_arm64 | string | `"ami-0d8c5e7b5bd2df9a0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_x64 | string | `"ami-075bfed6c32384e48"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_arm64 | string | `"ami-0d8c5e7b5bd2df9a0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_x64 | string | `"ami-075bfed6c32384e48"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_arm64 | string | `"ami-0c0f91222fb42a112"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_x64 | string | `"ami-0a02e601cf4285a89"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_arm64 | string | `"ami-0c0f91222fb42a112"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_x64 | string | `"ami-0a02e601cf4285a89"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_arm64 | string | `"ami-0c0f91222fb42a112"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_x64 | string | `"ami-0a02e601cf4285a89"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_arm64 | string | `"ami-05d1e2383d02c68eb"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_x64 | string | `"ami-08b436e4ec0018039"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_arm64 | string | `"ami-05d1e2383d02c68eb"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_x64 | string | `"ami-08b436e4ec0018039"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_arm64 | string | `"ami-05d1e2383d02c68eb"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_x64 | string | `"ami-08b436e4ec0018039"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_arm64 | string | `"ami-08b9a4682f94e8336"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_x64 | string | `"ami-0d5f784f101ad274b"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_arm64 | string | `"ami-08b9a4682f94e8336"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_x64 | string | `"ami-0d5f784f101ad274b"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_arm64 | string | `"ami-08b9a4682f94e8336"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_x64 | string | `"ami-0d5f784f101ad274b"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_arm64 | string | `"ami-097a174e177afb467"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_x64 | string | `"ami-0a8ba1b8b05e4f848"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_arm64 | string | `"ami-097a174e177afb467"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_x64 | string | `"ami-0a8ba1b8b05e4f848"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_arm64 | string | `"ami-097a174e177afb467"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_x64 | string | `"ami-0a8ba1b8b05e4f848"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_arm64 | string | `"ami-0e2d2941c482ee8be"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_x64 | string | `"ami-0f3d11235772505a6"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_arm64 | string | `"ami-0e2d2941c482ee8be"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_x64 | string | `"ami-0f3d11235772505a6"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_arm64 | string | `"ami-0e2d2941c482ee8be"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_x64 | string | `"ami-0f3d11235772505a6"` |  |
| clickgresApi.config.setup.pg_gce_images | list | `[{"arch":"arm64","gce_image_name":"postgres-ubuntu-2204-arm64-2026-09-17-045422-main-58bd893","pg_versions":["16","17","18"]},{"arch":"x64","gce_image_name":"postgres-ubuntu-2204-x64-2026-09-17-045422-main-58bd893","pg_versions":["16","17","18"]}]` | PostgreSQL GCE images (GCP analogue of pg_amis). GCE images are global, so this is a flat list with no region dimension. This is automatically updated by the ch-internal-pg-amis-latest workflow. |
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
