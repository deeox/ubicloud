# clickgres-workers

![Version: 0.1.0](https://img.shields.io/badge/Version-0.1.0-informational?style=flat-square) ![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square) ![AppVersion: 1.16.0](https://img.shields.io/badge/AppVersion-1.16.0-informational?style=flat-square)

A Helm chart for Clickgres Workers

## Maintainers

| Name | Email | Url |
| ---- | ------ | --- |
| Postgres Team | <postgres-team@clickhouse.com> |  |

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| buildInfo | object | `{"pgAmisRunNumber":"302","ubicloudVersionTag":"dev"}` | Provenance of the image and AMIs this chart deploys. Stamped at chart-package time by ch-internal-reusable-build-and-push-helm.yml (ubicloudVersionTag) and by the AMI-bump PR from ch-internal-pg-amis-latest.yml (pgAmisRunNumber). Defaults are placeholders for local renders. |
| clickgresWorkers.config.env.CLOVER_DATABASE_RDS_IAM_AUTH_ENABLED | bool | `true` |  |
| clickgresWorkers.config.env.CLOVER_DATABASE_URL | string | `nil` | DB connection string, add ?aws_rds_iam_auth_token_generator=default for rds iam auth |
| clickgresWorkers.config.env.MAX_METRICS_EXPORT_THREADS | int | `128` | Number of threads per monitor pod for pulling metrics, default used to be 32. With a smaller SSH keepalive, it caused SSH failures because of large number of servers to query per thread |
| clickgresWorkers.config.env.POSTGRES_SERVICE_HOSTNAME | string | `nil` |  |
| clickgresWorkers.config.env.POSTGRES_TIMESERIES_MATCH_NAME_EXPORT_REGEX | string | `"node_cpu_seconds_total|node_load1|node_load5|node_load15|node_memory_MemAvailable_bytes|node_memory_MemTotal_bytes|node_memory_Cached_bytes|node_memory_Buffers_bytes|node_memory_Committed_AS_bytes|node_memory_CommitLimit_bytes|node_filesystem_avail_bytes|node_filesystem_size_bytes|node_disk_reads_completed_total|node_disk_writes_completed_total|node_network_receive_bytes_total|node_network_transmit_bytes_total|pg_stat_activity_count|pg_stat_database_blks_hit|pg_stat_database_blks_read|pg_stat_database_tup_fetched|pg_stat_database_tup_inserted|pg_stat_database_tup_updated|pg_stat_database_tup_deleted|pg_stat_database_deadlocks|pg_database_size_bytes|pg_stat_database_xact_commit|pg_stat_database_xact_rollback|ubicloud_pg_archival_backlog|ubicloud_pg_wal_lsn_bytes|ubicloud_pg_last_xact_replay_timestamp_seconds|pg_up|pg_stat_database_numbackends|pg_replication_is_replica|pg_replication_lag_seconds"` | These patterns are used to only scrape specific series from Postgres Servers to reduce cardinality of metrics being pushed to VictoriaMetrics |
| clickgresWorkers.config.env.RACK_ENV | string | `"production"` |  |
| clickgresWorkers.config.envFromSecret.CLOVER_COLUMN_ENCRYPTION_KEY | string | `nil` | generate via `head -c 32 /dev/random | base64` |
| clickgresWorkers.config.vmEndpointType | string | `"single"` | - Can be either single or proxy |
| clickgresWorkers.enabled | bool | `true` |  |
| clickgresWorkers.extraEnvVars | list | `[]` |  |
| clickgresWorkers.image.pullPolicy | string | `"IfNotPresent"` |  |
| clickgresWorkers.image.registry | string | `nil` |  |
| clickgresWorkers.image.tag | string | `nil` |  |
| clickgresWorkers.pods.tolerations[0].effect | string | `"NoSchedule"` |  |
| clickgresWorkers.pods.tolerations[0].key | string | `"node_architecture"` |  |
| clickgresWorkers.pods.tolerations[0].operator | string | `"Equal"` |  |
| clickgresWorkers.pods.tolerations[0].value | string | `"arm64"` |  |
| clickgresWorkers.quotas.enabled | bool | `true` |  |
| clickgresWorkers.replicaCount | int | `3` | If using Deployment, set this to 1 as workers use ordered partitioning, which is not possible in Deployments |
| clickgresWorkers.resources.limits.cpu | string | `"1"` |  |
| clickgresWorkers.resources.limits.memory | string | `"2Gi"` |  |
| clickgresWorkers.resources.requests.cpu | string | `"0.2"` |  |
| clickgresWorkers.resources.requests.memory | string | `"512Mi"` |  |
| clickgresWorkers.serviceAccount.enabled | bool | `true` |  |
| clickgresWorkers.strategy.type | string | `"Recreate"` |  |
| clickgresWorkers.topologySpreadConstraints | object | `{"enabled":true,"hostname":{"maxSkew":1,"whenUnsatisfiable":"ScheduleAnyway"},"zone":{"maxSkew":1,"whenUnsatisfiable":"DoNotSchedule"}}` | HA spread for StatefulSet workers only (Deployment-mode workers are skipped). nodeTaintsPolicy: Honor drops unreachable nodes from the topology calc, so on an AZ outage replacement pods can land in surviving zones (this still requires the stuck Terminating pods on the dead AZ to be cleared via `kubectl delete pod --force --grace-period=0` in case the autoscaler does not reap the unreachable nodes quickly enough). Pairs with min-1-node-per-AZ in the cluster autoscaler config; without that, fresh deploys may pack into existing AZs since empty zones are invisible to the scheduler. minDomains is intentionally not used: it would conflict with the AZ-outage behavior above (replacements would stay Pending waiting for the dead zone). |
| clickgresWorkers.topologySpreadConstraints.hostname | object | `{"maxSkew":1,"whenUnsatisfiable":"ScheduleAnyway"}` | Best-effort node spread. Defaults to soft (ScheduleAnyway) because co-locating workers on the same node is acceptable; only AZ spread matters for HA. |
| clickgresWorkers.topologySpreadConstraints.zone | object | `{"maxSkew":1,"whenUnsatisfiable":"DoNotSchedule"}` | Hard-balances pods across AZs (no zone can have more than maxSkew extra pods vs any other zone). This is the load-bearing constraint for HA. |
| clickgresWorkers.type.monitor.args[0] | string | `"exec"` |  |
| clickgresWorkers.type.monitor.args[1] | string | `"bin/monitor"` |  |
| clickgresWorkers.type.monitor.enabled | bool | `true` |  |
| clickgresWorkers.type.monitor.entrypoint | string | `"bundle"` |  |
| clickgresWorkers.type.monitor.mode | string | `"statefulset"` |  |
| clickgresWorkers.type.respirate.args[0] | string | `"exec"` |  |
| clickgresWorkers.type.respirate.args[1] | string | `"bin/respirate"` |  |
| clickgresWorkers.type.respirate.enabled | bool | `true` |  |
| clickgresWorkers.type.respirate.entrypoint | string | `"bundle"` |  |
| clickgresWorkers.type.respirate.mode | string | `"statefulset"` |  |
| clickgresWorkers.type.sleeper.args[0] | string | `"infinity"` |  |
| clickgresWorkers.type.sleeper.enabled | bool | `true` | allows execing and running bin/pry when other things might crash |
| clickgresWorkers.type.sleeper.entrypoint | string | `"sleep"` |  |
| clickgresWorkers.type.sleeper.mode | string | `"deployment"` |  |
| clickgresWorkers.type.sleeper.replicaCount | int | `1` |  |
| imageRegistry | string | `nil` | - We override this from the wrapper to allow for the base region specific ECR repository to be set only once |
| nameOverride | string | `nil` |  |
| serviceAccount.nameOverride | string | `nil` |  |
| victoriaMetricsProxy.additionalArgs | object | `{}` |  |
| victoriaMetricsProxy.config.remoteWriteUrl | string | `"http://http-web.tcp.prometheus-operated.lighthouse.svc.cluster.local:9090/api/v1/write"` |  |
| victoriaMetricsProxy.enabled | bool | `true` |  |
| victoriaMetricsProxy.extraEnvVars | list | `[]` |  |
| victoriaMetricsProxy.image.pullPolicy | string | `"IfNotPresent"` |  |
| victoriaMetricsProxy.image.registry | string | `"victoriametrics/vmagent"` |  |
| victoriaMetricsProxy.image.tag | string | `"v1.113.0"` |  |
| victoriaMetricsProxy.pods.tolerations | list | `[]` |  |
| victoriaMetricsProxy.replicaCount | int | `2` |  |
| victoriaMetricsProxy.resources.limits.cpu | string | `"200m"` |  |
| victoriaMetricsProxy.resources.limits.memory | string | `"512Mi"` |  |
| victoriaMetricsProxy.resources.requests.cpu | string | `"100m"` |  |
| victoriaMetricsProxy.resources.requests.memory | string | `"256Mi"` |  |
| victoriaMetricsProxy.service.enabled | bool | `true` |  |
| victoriaMetricsProxy.service.http.containerPort | int | `8429` |  |
| victoriaMetricsProxy.service.http.containerPortName | string | `"http"` |  |
| victoriaMetricsProxy.service.http.port | int | `80` |  |
| victoriaMetricsProxy.service.type | string | `"ClusterIP"` |  |
| victoriaMetricsSingle.additionalArgs | list | `[]` |  |
| victoriaMetricsSingle.config.retentionPeriod | string | `"1d"` | - 1 day is minimum retention period allowed |
| victoriaMetricsSingle.config.searchLogSlowQueryDuration | string | `"10s"` | - Federation queries take 5-8s, adjust threshold to avoid false alarms |
| victoriaMetricsSingle.config.searchMaxConcurrentRequests | int | `1` | - There are 2 prometheus instances scraping the metrics (statefulset replicas=2), so we limit the number of concurrent requests to 1 so that both queries do not run at the same time and can re-use the same cache |
| victoriaMetricsSingle.enabled | bool | `true` | - This can expose the metrics at the /federate endpoint which can then be scraped by multiple prometheus instances When using Thanos, metrics are deduplicated at read time, but alertmanager can round-robin requests causing flappy alerts |
| victoriaMetricsSingle.extraEnvVars | list | `[]` |  |
| victoriaMetricsSingle.image.pullPolicy | string | `"IfNotPresent"` |  |
| victoriaMetricsSingle.image.registry | string | `"victoriametrics/victoria-metrics"` |  |
| victoriaMetricsSingle.image.tag | string | `"v1.113.0"` |  |
| victoriaMetricsSingle.pods.tolerations | list | `[]` |  |
| victoriaMetricsSingle.resources.limits.cpu | string | `"1000m"` |  |
| victoriaMetricsSingle.resources.limits.memory | string | `"1Gi"` |  |
| victoriaMetricsSingle.resources.requests.cpu | string | `"500m"` |  |
| victoriaMetricsSingle.resources.requests.memory | string | `"512Mi"` |  |
| victoriaMetricsSingle.service.enabled | bool | `true` |  |
| victoriaMetricsSingle.service.http.containerPort | int | `8428` |  |
| victoriaMetricsSingle.service.http.containerPortName | string | `"http"` |  |
| victoriaMetricsSingle.service.http.port | int | `80` |  |
| victoriaMetricsSingle.service.type | string | `"ClusterIP"` |  |
| victoriaMetricsSingle.serviceMonitor.enabled | bool | `true` |  |
| victoriaMetricsSingle.serviceMonitor.honorLabels | bool | `true` | - Use labels from the EC2 PG node as it is |
| victoriaMetricsSingle.serviceMonitor.interval | string | `"30s"` | - scrapeTimeout must be <= interval, so interval is raised alongside it. |
| victoriaMetricsSingle.serviceMonitor.matchPattern | string | `"{__name__=~\".+\"}"` |  |
| victoriaMetricsSingle.serviceMonitor.scrapeTimeout | string | `"25s"` |  |

----------------------------------------------
Autogenerated from chart metadata using [helm-docs v1.14.2](https://github.com/norwoodj/helm-docs/releases/v1.14.2)
