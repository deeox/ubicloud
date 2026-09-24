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
    │ PG replica    │              │           │ (EKS, multi-AZ)              │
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
                        │               S3 bucket                │
                        │        basebackup + WAL archive        │
                        └────────────────────────────────────────┘
```

Primary + streaming standby + an EKS-hosted wal-listener as the durable `ANY 1` sync acker.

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