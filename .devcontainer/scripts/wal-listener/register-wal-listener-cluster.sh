#!/bin/bash
# register-wal-listener-cluster.sh — seed the per-location `wal_listener_cluster`
# row for a dev datagres cell.
#
# Usage: register-wal-listener-cluster.sh REGION [options]
#   REGION      Ubicloud location name: an AWS region (us-west-2) or a GCP
#               location (gcp-us-east1)
#
# Options:
#   --context <ctx>   kube context to read zones from (default: per-region below; AWS only)
#   --zones <csv>     skip discovery, use these zones (physical zone IDs on AWS,
#                     zone names on GCP; default $WAL_LISTENER_ZONES)
#   --egress <csv>    override the cell's egress CIDRs
#   --dry-run         print what would be seeded, touch nothing
#
# WHAT IS HARD-CODED vs DISCOVERED
#
# Hard-coded: the cell inventory below. These are properties of long-lived dev
# infrastructure, not of this container, and looking them up costs an API round
# trip per run for a value that changes maybe once a year. Note the two cells
# live in DIFFERENT AWS accounts, so both role ARNs are derived per region.
#
# Discovered: the wal-listener node pool's availability zones, because they are
# the one field that is both load-bearing and genuinely variable.
#
# NOT here at all: the API endpoint, the cluster CA, and any bearer token. The
# control plane resolves the endpoint and CA through eks:DescribeCluster and
# mints a short-lived STS token per request, so there is nothing durable to
# seed. Only the cluster NAME is stored.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

# region | cluster name | kube context | SSO profile | account | egress CIDRs
# Egress is the set of source addresses the listener pods reach Postgres from
# (the cell's NAT gateways). Empty means "not recorded": the nexus logs and
# skips the firewall open rather than failing, so the listener will not connect
# until someone fills this in or passes --egress.
cell_for() {
  case "$1" in
    us-west-2)
      CLUSTER="dev-us-west-2-cell0-datagres"
      CONTEXT_DEFAULT="dev-uw2-datagres"
      PROFILE="dev-us-west-2-cell0-clickgres-postgresqlreadonly"
      ACCOUNT="423535493707"
      EGRESS_DEFAULT="44.254.143.99/32,54.202.167.134/32,44.253.194.180/32,184.32.204.103/32"
      ;;
    us-east-1)
      CLUSTER="dev-us-east-1-cell0-datagres"
      CONTEXT_DEFAULT="dev-ue1-datagres"
      PROFILE="dev-us-east-1-cell0-clickgres-postgresqlreadonly"
      ACCOUNT="069372914117"
      EGRESS_DEFAULT=""
      ;;
    *)
      return 1
      ;;
  esac
}

REGION="${1:-}"
if [ -z "$REGION" ]; then
  grep '^#' "$0" | cut -c3- | head -28
  exit 1
fi
shift

CONTEXT=""
ZONES="${WAL_LISTENER_ZONES:-}"
EGRESS=""
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --context) CONTEXT="$2"; shift 2 ;;
    --zones)   ZONES="$2";   shift 2 ;;
    --egress)  EGRESS="$2";  shift 2 ;;
    --dry-run) DRY_RUN=1;    shift ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
done

# GCP cells.
gcp_cell_for() {
  case "$1" in
    gcp-us-east1)
      CLUSTER="dev-us-east1-cell0-datagres"
      GCP_PROJECT="clickgres-dev-us-east1-cell0"
      GCP_PROJECT_NUMBER="453540005615"
      # Cloud NAT addresses.
      EGRESS_DEFAULT="34.139.32.6/32,104.196.53.138/32,34.74.119.58/32,34.24.34.101/32,34.73.34.66/32"
      ;;
    *)
      return 1
      ;;
  esac
}

if [[ "$REGION" == gcp-* ]]; then
  if ! gcp_cell_for "$REGION"; then
    echo "no dev datagres cell known for location '$REGION' (have: gcp-us-east1); add it to gcp_cell_for()" >&2
    exit 1
  fi
  [ -n "$EGRESS" ] || EGRESS="$EGRESS_DEFAULT"
  # Workload Identity principal of the listener KSA (chart: listener.sharedServiceAccount.name).
  GCS_PRINCIPAL="principal://iam.googleapis.com/projects/${GCP_PROJECT_NUMBER}/locations/global/workloadIdentityPools/${GCP_PROJECT}.svc.id.goog/subject/ns/wal-listeners/sa/wal-listener"

  if [ -z "$ZONES" ]; then
    ZONES="$(gcloud container node-pools describe wal-listener --project "$GCP_PROJECT" \
      --cluster "$CLUSTER" --region "${REGION#gcp-}" --format 'value(locations)' | tr ';' ',')"
    [ -n "$ZONES" ] || { echo "FATAL: no zones for the wal-listener node pool of $CLUSTER; pass --zones" >&2; exit 1; }
  fi

  echo ">>> location=$REGION cluster=$CLUSTER cluster_project_id=$GCP_PROJECT zones=$ZONES"
  echo ">>> gcs_principal=$GCS_PRINCIPAL"
  [ -n "$EGRESS" ] && echo ">>> egress=$EGRESS" || echo ">>> egress=<none recorded: firewall open will be skipped>"

  if [ "$DRY_RUN" = 1 ]; then
    echo ">>> --dry-run: no DB row touched."
    exit 0
  fi

  cd "$ROOT"
  exec bundle exec ruby .devcontainer/scripts/wal-listener/seed-wal-listener-cluster.rb \
    "$REGION" "$CLUSTER" "zones=$ZONES" "egress_cidr=$EGRESS" \
    "cluster_project_id=$GCP_PROJECT" "gcs_principal=$GCS_PRINCIPAL"
fi

if ! cell_for "$REGION"; then
  echo "no dev datagres cell known for region '$REGION' (have: us-west-2, us-east-1)" >&2
  echo "add it to cell_for() above if a new cell was deployed." >&2
  exit 1
fi

[ -n "$CONTEXT" ] || CONTEXT="$CONTEXT_DEFAULT"
[ -n "$EGRESS" ]  || EGRESS="$EGRESS_DEFAULT"

# Both roles live in the cell's own account. cluster_role_arn is what the control
# plane assumes to reach the cluster at all: the location's own role provisions
# Postgres into a different account, and cluster APIs are account-scoped.
CLUSTER_ROLE_ARN="arn:aws:iam::${ACCOUNT}:role/ClickgresCellManagementAccessRole"
S3_PRINCIPAL_ARN="arn:aws:iam::${ACCOUNT}:role/non-prod-development-${REGION}-EKSDatagresWalListenerNodesRole"

# Zones must be the AZs the pool can REACH, as physical zone IDs (usw2-az1), not
# the AZs that happen to hold a running node. The pool is one node group per AZ
# at minSize 0 and the autoscaler idles them to zero, so `get nodes -l
# wal-listener=true` under-reports. Seeding an under-report makes
# listener_zone_deny_list's "would this deny every AZ I can run in?" guard fire
# and return [], silently disabling the anti-affinity. So enumerate node GROUPS
# from the autoscaler status, which lists scaled-to-zero groups too, and map each
# AZ letter to its physical ID using whatever nodes are up.
discover_zones() {
  local kc=(kubectl --context "$CONTEXT") status letter logical ids=()
  declare -A ZONE_ID
  while read -r logical physical; do
    [ -n "$logical" ] && [ -n "$physical" ] && ZONE_ID["$logical"]="$physical"
  done < <("${kc[@]}" get nodes -L topology.kubernetes.io/zone,topology.k8s.aws/zone-id --no-headers 2>/dev/null \
           | awk 'NF>=2 {print $(NF-1), $NF}' | sort -u)

  status="$("${kc[@]}" -n kube-system get cm cluster-autoscaler-status -o jsonpath='{.data}' 2>/dev/null || true)"
  if [ -z "$status" ]; then
    echo "WARN: cluster-autoscaler-status not readable; falling back to running labelled nodes." >&2
    echo "WARN: scaled-to-zero AZs will be MISSED -- check the result before trusting it." >&2
    "${kc[@]}" get nodes -l wal-listener=true -L topology.k8s.aws/zone-id --no-headers 2>/dev/null \
      | awk '{print $NF}' | sort -u | paste -sd, -
    return
  fi

  while read -r letter; do
    [ -n "$letter" ] || continue
    logical=""
    for l in "${!ZONE_ID[@]}"; do [ "${l: -1}" = "$letter" ] && logical="$l"; done
    if [ -z "$logical" ]; then
      echo "WARN: node group suffix '-$letter' matches no live AZ; skipping." >&2
      continue
    fi
    ids+=("${ZONE_ID[$logical]}")
  done < <(printf '%s' "$status" | grep -oE 'wal-listener-[a-z]-' | awk -F- '{print $3}' | sort -u)
  [ ${#ids[@]} -gt 0 ] && printf '%s\n' "${ids[@]}" | sort -u | paste -sd, -
}

# ~/.kube is not persisted across container rebuilds, so create the default
# context on first use. A context that already exists is left untouched.
if [ -z "$ZONES" ] && [ "$CONTEXT" = "$CONTEXT_DEFAULT" ] \
   && ! kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1; then
  echo ">>> creating kube context $CONTEXT via profile $PROFILE"
  aws --profile "$PROFILE" --region "$REGION" eks update-kubeconfig \
    --name "$CLUSTER" --alias "$CONTEXT" >/dev/null
fi

if [ -z "$ZONES" ]; then
  ZONES="$(discover_zones || true)"
  if [ -z "$ZONES" ]; then
    echo "FATAL: discovered no wal-listener pool AZs via context '$CONTEXT'." >&2
    echo "       check 'kubectl --context $CONTEXT get nodes', or pass --zones." >&2
    exit 1
  fi
  echo ">>> discovered pool AZs: $ZONES"
else
  echo ">>> zones (supplied): $ZONES"
fi

echo ">>> location=$REGION cluster=$CLUSTER account=$ACCOUNT"
echo ">>> cluster_role=$CLUSTER_ROLE_ARN"
echo ">>> s3_principal=$S3_PRINCIPAL_ARN"
[ -n "$EGRESS" ] && echo ">>> egress=$EGRESS" || echo ">>> egress=<none recorded: firewall open will be skipped>"

if [ "$DRY_RUN" = 1 ]; then
  echo ">>> --dry-run: no DB row touched."
  exit 0
fi

cd "$ROOT"
bundle exec ruby .devcontainer/scripts/wal-listener/seed-wal-listener-cluster.rb \
  "$REGION" "$CLUSTER" "zones=$ZONES" "egress_cidr=$EGRESS" \
  "cluster_role_arn=$CLUSTER_ROLE_ARN" "s3_principal_arn=$S3_PRINCIPAL_ARN"
