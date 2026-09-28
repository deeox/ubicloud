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
| buildInfo | object | `{"pgAmisRunNumber":"395","ubicloudVersionTag":"dev"}` | Provenance of the image and AMIs this chart deploys. Stamped at chart-package time by ch-internal-reusable-build-and-push-helm.yml (ubicloudVersionTag) and by the AMI-bump PR from ch-internal-pg-amis-latest.yml (pgAmisRunNumber). Defaults are placeholders for local renders. |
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
| clickgresApi.config.setup.dns_server_amis | object | `{"ap-northeast-1":{"arch_arm64":"ami-03feee0aca5e4f4f6","arch_x64":"ami-0722c84b91d123e55"},"ap-northeast-2":{"arch_arm64":"ami-023e3d73642a1a077","arch_x64":"ami-0d222b26b6fb4eeed"},"ap-south-1":{"arch_arm64":"ami-0e376d2aa9c2a801a","arch_x64":"ami-007b1f3fdea0383d9"},"ap-southeast-1":{"arch_arm64":"ami-051604a378ded6cfc","arch_x64":"ami-0c8eea4e9e5c38034"},"ap-southeast-2":{"arch_arm64":"ami-0da8007d942cd1875","arch_x64":"ami-090b1140798d2d006"},"eu-central-1":{"arch_arm64":"ami-0d9429f78b33241cd","arch_x64":"ami-0b8a830d6339a9758"},"eu-west-1":{"arch_arm64":"ami-0ca276f7bcfb65da3","arch_x64":"ami-00bf3d24573e7276a"},"eu-west-2":{"arch_arm64":"ami-0bf902ea61e64608b","arch_x64":"ami-05a81b93a249716f9"},"sa-east-1":{"arch_arm64":"ami-08e81295ccd0b0d36","arch_x64":"ami-0fbbf4651c5af5e4c"},"us-east-1":{"arch_arm64":"ami-0bec8cef5313300ad","arch_x64":"ami-0045d7fc2ad003464"},"us-east-2":{"arch_arm64":"ami-0dcc74e3bca0f40dc","arch_x64":"ami-0fa99aa8f97f9e30b"},"us-west-2":{"arch_arm64":"ami-06c11807f6c511068","arch_x64":"ami-07a134137a631b892"}}` | This is automatically updated by the ch-internal-pg-amis-latest workflow |
| clickgresApi.config.setup.email | string | `nil` |  |
| clickgresApi.config.setup.enabled | bool | `false` |  |
| clickgresApi.config.setup.locations | list | `[]` | Looks like:        - account_name: "dev-us-west-2-cell0-clickgres"          name: "us-west-2-cell-0"          region: "us-west-2"          role: "arn:aws:iam::423535493707:role/ClickgresCellManagementAccessRole"          dns_suffix: "c0.us-west-2.aws"          # -- DEPRECATED: use `otel_otlp_destination` instead          otel_otlp_export_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"          # -- Allows separate otel destination based on pipeline in the otel-agent on the Postgres Instance          otel_otlp_destination:            # -- Destination for generic data received through the OTLP receiver            otlp_data_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for arrow data received through the OTLP receiver (pg_stat_ch)            otlp_arrow_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Logs scraped            logs_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Destination for Metrics data scraped            metrics_endpoint: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443"            # -- Audience used to generate the JWT token which will be accepted by downstream otel collectors            auth_audience: "https://datagres-otelcol-ext.us-west-2.aws.clickhouse.cloud:443" |
| clickgresApi.config.setup.oidc_providers | object | `{}` |  |
| clickgresApi.config.setup.password | string | `nil` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_arm64 | string | `"ami-00c02a25fb7d44be8"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg16.arch_x64 | string | `"ami-0f57251b5b5c06cdf"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_arm64 | string | `"ami-00c02a25fb7d44be8"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg17.arch_x64 | string | `"ami-0f57251b5b5c06cdf"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_arm64 | string | `"ami-00c02a25fb7d44be8"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-1.pg18.arch_x64 | string | `"ami-0f57251b5b5c06cdf"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_arm64 | string | `"ami-0fef9a6c7a6ecf064"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg16.arch_x64 | string | `"ami-0b7016044e72b1d81"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_arm64 | string | `"ami-0fef9a6c7a6ecf064"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg17.arch_x64 | string | `"ami-0b7016044e72b1d81"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_arm64 | string | `"ami-0fef9a6c7a6ecf064"` |  |
| clickgresApi.config.setup.pg_amis.ap-northeast-2.pg18.arch_x64 | string | `"ami-0b7016044e72b1d81"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_arm64 | string | `"ami-0c0da995d9e586d8b"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg16.arch_x64 | string | `"ami-0310925f918843f51"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_arm64 | string | `"ami-0c0da995d9e586d8b"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg17.arch_x64 | string | `"ami-0310925f918843f51"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_arm64 | string | `"ami-0c0da995d9e586d8b"` |  |
| clickgresApi.config.setup.pg_amis.ap-south-1.pg18.arch_x64 | string | `"ami-0310925f918843f51"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_arm64 | string | `"ami-06c8af33c0f07e947"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg16.arch_x64 | string | `"ami-02f9440a6f016a6da"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_arm64 | string | `"ami-06c8af33c0f07e947"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg17.arch_x64 | string | `"ami-02f9440a6f016a6da"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_arm64 | string | `"ami-06c8af33c0f07e947"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-1.pg18.arch_x64 | string | `"ami-02f9440a6f016a6da"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_arm64 | string | `"ami-0674ea1340973f2c9"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg16.arch_x64 | string | `"ami-0d4fd0267fe4909b6"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_arm64 | string | `"ami-0674ea1340973f2c9"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg17.arch_x64 | string | `"ami-0d4fd0267fe4909b6"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_arm64 | string | `"ami-0674ea1340973f2c9"` |  |
| clickgresApi.config.setup.pg_amis.ap-southeast-2.pg18.arch_x64 | string | `"ami-0d4fd0267fe4909b6"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_arm64 | string | `"ami-0e41dd80e208a9572"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg16.arch_x64 | string | `"ami-0a7d9762396c00a0c"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_arm64 | string | `"ami-0e41dd80e208a9572"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg17.arch_x64 | string | `"ami-0a7d9762396c00a0c"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_arm64 | string | `"ami-0e41dd80e208a9572"` |  |
| clickgresApi.config.setup.pg_amis.eu-central-1.pg18.arch_x64 | string | `"ami-0a7d9762396c00a0c"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_arm64 | string | `"ami-02bc65eb48d3162c0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg16.arch_x64 | string | `"ami-0dc370c8d039f722e"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_arm64 | string | `"ami-02bc65eb48d3162c0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg17.arch_x64 | string | `"ami-0dc370c8d039f722e"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_arm64 | string | `"ami-02bc65eb48d3162c0"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-1.pg18.arch_x64 | string | `"ami-0dc370c8d039f722e"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_arm64 | string | `"ami-0c432bacdfa5f90dc"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg16.arch_x64 | string | `"ami-027b0f475e39f9417"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_arm64 | string | `"ami-0c432bacdfa5f90dc"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg17.arch_x64 | string | `"ami-027b0f475e39f9417"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_arm64 | string | `"ami-0c432bacdfa5f90dc"` |  |
| clickgresApi.config.setup.pg_amis.eu-west-2.pg18.arch_x64 | string | `"ami-027b0f475e39f9417"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_arm64 | string | `"ami-02ac437ff0b80b85d"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg16.arch_x64 | string | `"ami-086db3151c21c4365"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_arm64 | string | `"ami-02ac437ff0b80b85d"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg17.arch_x64 | string | `"ami-086db3151c21c4365"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_arm64 | string | `"ami-02ac437ff0b80b85d"` |  |
| clickgresApi.config.setup.pg_amis.sa-east-1.pg18.arch_x64 | string | `"ami-086db3151c21c4365"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_arm64 | string | `"ami-07e0990f39ce81151"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg16.arch_x64 | string | `"ami-0391619d257822828"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_arm64 | string | `"ami-07e0990f39ce81151"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg17.arch_x64 | string | `"ami-0391619d257822828"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_arm64 | string | `"ami-07e0990f39ce81151"` |  |
| clickgresApi.config.setup.pg_amis.us-east-1.pg18.arch_x64 | string | `"ami-0391619d257822828"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_arm64 | string | `"ami-0b9b4d68664c95b04"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg16.arch_x64 | string | `"ami-04ee6baab2def300f"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_arm64 | string | `"ami-0b9b4d68664c95b04"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg17.arch_x64 | string | `"ami-04ee6baab2def300f"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_arm64 | string | `"ami-0b9b4d68664c95b04"` |  |
| clickgresApi.config.setup.pg_amis.us-east-2.pg18.arch_x64 | string | `"ami-04ee6baab2def300f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_arm64 | string | `"ami-07a9388b3ad37169f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg16.arch_x64 | string | `"ami-05e26d71d449ca7ea"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_arm64 | string | `"ami-07a9388b3ad37169f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg17.arch_x64 | string | `"ami-05e26d71d449ca7ea"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_arm64 | string | `"ami-07a9388b3ad37169f"` |  |
| clickgresApi.config.setup.pg_amis.us-west-2.pg18.arch_x64 | string | `"ami-05e26d71d449ca7ea"` |  |
| clickgresApi.config.setup.pg_gce_images | list | `[{"arch":"arm64","gce_image_name":"postgres-ubuntu-2204-arm64-2026-09-28-182047-main-560f6dc","pg_versions":["16","17","18"]},{"arch":"x64","gce_image_name":"postgres-ubuntu-2204-x64-2026-09-28-182047-main-560f6dc","pg_versions":["16","17","18"]}]` | PostgreSQL GCE images (GCP analogue of pg_amis). GCE images are global, so this is a flat list with no region dimension. This is automatically updated by the ch-internal-pg-amis-latest workflow. |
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
| clickgresApi.service.metrics | object | `{"containerPort":9394,"containerPortName":"metrics","port":9394}` | Prometheus exposition port. The app always listens here (second puma bind); the Service port only renders when serviceMonitor.enabled is true, and the istio gateway never routes it, so it stays cluster-internal. |
| clickgresApi.service.type | string | `"ClusterIP"` |  |
| clickgresApi.serviceAccount.enabled | bool | `true` |  |
| clickgresApi.serviceMonitor | object | `{"enabled":false,"interval":"30s"}` | Renders the metrics Service port and a ServiceMonitor scraped by the cluster's Lighthouse Prometheus. Recording is gated separately: without config.env API_METRICS_REPORT_ENABLED "true" the scrape succeeds with no samples. Changes no container spec, but the pod-template values checksum still triggers a rolling restart when flipped. |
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
