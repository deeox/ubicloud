# sync_wal_listener HA Postgres

## Overview

```
                                 writes
                                   │
                                   ▼
                        ┌────────────────────┐   synchronous_standby_names =
                        │   Primary  (AZ1)   │   ANY 1(standby, listener) —
                        │   accepts writes   │   commit fsync'd by either
                        └─┬────────┬───────┬─┘
              stream+ack  │        │       │  stream + fsync ack
            ┌─────────────┘        │       └─────────────┐
            │                      │ WAL                 │
            │                      │ archive             │
            ▼                      │                     ▼
    ┌───────────────┐              │           ┌──────────────────────────────┐
    │ Standby (AZ2) │              │           │ Wal-Listener cluster         │
    │ PG replica    │              │           │ (EKS/GKE, multi-AZ)          │
    │ failover tgt  │              │           │  ┌────────────────────────┐  │
    └───────────────┘              │           │  │  wal-g Pod  (AZ3)      │  │
                                   │           │  │  durable sync acker    │  │
                                   │           │  └───────────┬────────────┘  │
                                   │           │        fsync │               │
                                   │           │              ▼               │
                                   │           │  ┌────────────────────────┐  │
                                   │           │  │   NVMe disk (local)    │  │
                                   │           │  └────────────────────────┘  │
                                   │           └──────────────┬───────────────┘
                                   │                          │
                                   │      dr-tail (fallback:  │
                                   │           primary down)  │
                                   ▼                          ▼
                        ┌────────────────────────────────────────┐
                        │          S3 / GCS bucket               │
                        │        basebackup + WAL archive        │
                        └────────────────────────────────────────┘
```

Primary + streaming standby + a wal-listener hosted on the location's regional EKS (AWS) or GKE (GCP) cluster as the durable `ANY 1` sync acker.

## What's in

### Wal-listener

- Streaming wal and fsync's to local disk and reports back to primary
- API endpoint for control plane
   - Archive missing wal AND uploads partial file
   - Re-connect to the new primary
   - Get status (lastAcceptedLsn)
- Streaming batch mode (reading batch from network protocol):
   - Steady batching mode trading off 1-2msec latency for less iops. 
   - Switch to fsync every packet if other standby falls behind.

### Wal-listener operator

- Dockerfile
- Operator POC to run as a stateful pod
- API gateway

### Ubicloud

- PostgresWalListener resource
- K8s Client and WalReceiver API client
- SYNC_WAL_LISTENER HA mode
- Failover logic changes in rhizome and control plane code

### Cloud differences

| | EKS | GKE |
|---|---|---|
| Control plane identity | Assumes `cluster_role_arn`, else the location's role (or its static keys) | Impersonates the location's service account from the process's ADC (no JSON keys) |
| Cluster project/account | The assumed role's account | `cluster_project_id`, else the location credential's project |
| Kubernetes token | STS-presigned `GetCallerIdentity` URL, minted per call (local, no network) | OAuth2 access token with the `cloud-platform` + `userinfo.email` scopes; without `userinfo.email` GKE names the SA by numeric id and email RBAC subjects never match |
| Credential caching | Assumed-role credentials cached per process, keyed by role ARN | Impersonated credentials cached per process, keyed by SA email, so the token is reused until near expiry |
| Endpoint and CA | `eks:DescribeCluster`, cached per process | `container.projects.locations.clusters.get`, cached per process |
| Kubernetes RBAC | Access entry maps the role to group `ubicloud-control-plane` | RoleBinding subject `User: <SA email>`; SA needs `container.clusters.get` |
| Listener object store identity | Node role (IMDS) | Workload Identity Federation: the pod runs as the KSA the operator is given with `--listener-service-account` (chart value `listener.sharedServiceAccount.name`), whose principal (`gcs_principal`) is granted directly, with no GSA or `iam.gke.io` annotation. A GSA-bound KSA (`serviceAccount:<gsa>`) works too |
| Timeline bucket grant | Bucket policy for `s3_principal_arn`: create-only `wal_005/*` (`If-None-Match` required), put `dr-tail/*`, get/put/delete `listener-state.json`; no list or other read/delete | Conditional bucket IAM for `gcs_principal`: `roles/storage.objectCreator` on `wal_005/` (create-only), `roles/storage.objectUser` on `dr-tail/` and `listener-state.json`; no list and no access to any other key, but unlike AWS the listener can read and delete within `dr-tail/` (GCS needs delete to overwrite an object). Set at bucket creation and at listener provisioning |
| CR `objectStore` | `provider: s3` + region, endpoint, path-style | `provider: gcs`, prefix only (setting an endpoint puts the GCS client in emulator mode, which skips auth) |
| Failover dr-tail restore | `WALG_S3_PREFIX` rooted at `<prefix>/dr-tail` | `WALG_GS_PREFIX` rooted at `<prefix>/dr-tail` |
| Zone labels (`zones`, `zoneDenyList`) | Physical zone IDs (`usw2-az1`) | Zone names (`us-east1-b`) |

Register a dev cell with `.devcontainer/scripts/wal-listener/register-wal-listener-cluster.sh <location>` (`us-west-2`, `gcp-us-east1`, ...).

## Pros and Trade-offs

**Pros**

- Sync-HA data durability, maintains NVMe speed and throughput
- At most 2.1 Instances Cost (most conservative model)
- 2 Zones with Primary Capacity enough
- Fallback wal archival 
- Multi-tenant entry point for further downstream processing

**Trade-offs (compared to Sync-HA)**

- **Primary + Standby** loss cause - full downtime.
- **Primary loss with Standby behind(or lost)** - logical replication slots loss
- **Added infrastructure complexity** — adds a Kubernetes control surface and cross-system failure modes, need additional effort to support private connectivity.
- **More moving parts on failover** — promotion is control-plane-orchestrated over mTLS (status → dr-catchup → re-target) vs. simple standby promotion.