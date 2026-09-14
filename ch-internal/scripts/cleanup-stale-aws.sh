#!/usr/bin/env bash
# Reclaim AWS resources abandoned by pg-ubicloud-ci E2E runs: instances,
# detached ENIs, Elastic IPs, empty VPCs, and retained Postgres timeline
# buckets/IAM policies. Scoped to the Ubicloud=<tag> tag, so resources belonging
# to anyone else in the account are never touched.
#
# Usage: cleanup-stale-aws.sh [--region REGION] [--cutoff-hours N]
#                            [--tag VALUE] [--max-buckets N]

set -uo pipefail

REGION="us-west-2"
TAG_VALUE="true"
CUTOFF_HOURS=2
MAX_BUCKETS=1000
BUCKET_PARALLEL=16

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region) REGION="$2"; shift 2 ;;
    --cutoff-hours) CUTOFF_HOURS="$2"; shift 2 ;;
    --tag) TAG_VALUE="$2"; shift 2 ;;
    --max-buckets) MAX_BUCKETS="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

# Gap between the two idle samples. Anything in flight associates well inside it.
GRACE_SECONDS="${GRACE_SECONDS:-120}"

if ! [[ "$CUTOFF_HOURS" =~ ^[0-9]+$ ]]; then
  echo "--cutoff-hours must be a non-negative integer, got: $CUTOFF_HOURS" >&2
  exit 1
fi

# EC2 expands `*` and `?` inside a filter value, so require a literal.
if [[ -z "$TAG_VALUE" || "$TAG_VALUE" == *"*"* || "$TAG_VALUE" == *"?"* ]]; then
  echo "--tag must be a literal value, got: ${TAG_VALUE:-(empty)}" >&2
  exit 1
fi

AWS=(aws --region "$REGION")
LIST_FAILURES=0
BACKLOG_FAILURES=0
DELETE_FAILURES=0

warn() {
  echo "  WARN: $*" >&2
  DELETE_FAILURES=$((DELETE_FAILURES + 1))
}

# Fatal: without these the sweep cannot see what blocks the next run.
list_failed() {
  echo "::error::cleanup-stale-aws: $*"
  LIST_FAILURES=$((LIST_FAILURES + 1))
}

# Non-fatal: buckets and policies are a growing quota concern, not a blocker,
# so a missing permission here must not fail every run.
backlog_failed() {
  echo "::warning::cleanup-stale-aws: $*"
  BACKLOG_FAILURES=$((BACKLOG_FAILURES + 1))
}

# `aws --output text` returns tab-separated ids, and the literal "None" when
# empty. Emit one id per line, dropping None and blanks.
normalize_ids() {
  tr '\t' '\n' | grep -vE '^(None)?$'
}

# detach_all <arn> <name> <jmespath> <label> <subcommand> <id-flag>
detach_all() {
  local arn="$1" name="$2" query="$3" label="$4" subcommand="$5" flag="$6" out entity
  if ! out=$(aws iam list-entities-for-policy --policy-arn "$arn" --query "$query" --output text 2>&1); then
    backlog_failed "could not list ${label}s attached to $name: $out"
    return
  fi
  for entity in $(echo "$out" | normalize_ids); do
    aws iam "$subcommand" "$flag" "$entity" --policy-arn "$arn" >/dev/null 2>&1 \
      || warn "detach $name from $label $entity"
  done
}

if [ "$CUTOFF_HOURS" -eq 0 ]; then
  CUTOFF=""
else
  CUTOFF=$(date -u -d "${CUTOFF_HOURS} hours ago" +%Y-%m-%dT%H:%M:%S 2>/dev/null \
    || date -u -v-"${CUTOFF_HOURS}"H +%Y-%m-%dT%H:%M:%S)
fi

echo "=== pg-ubicloud-ci AWS sweep ==="
echo "region=$REGION tag=Ubicloud=$TAG_VALUE cutoff=${CUTOFF:-none (all ages)}"

if ! identity=$("${AWS[@]}" sts get-caller-identity --query Arn --output text 2>&1); then
  echo "FAIL: AWS credentials are unusable, refusing to run a sweep that would" >&2
  echo "      silently reclaim nothing:" >&2
  echo "      $identity" >&2
  exit 1
fi
echo "identity=$identity"

idle_enis() {
  "${AWS[@]}" ec2 describe-network-interfaces \
    --filters "Name=status,Values=available" "Name=tag:Ubicloud,Values=${TAG_VALUE}" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>&1
}

idle_eips() {
  "${AWS[@]}" ec2 describe-addresses --filters "Name=tag:Ubicloud,Values=${TAG_VALUE}" \
    --query 'Addresses[?AssociationId==null].AllocationId' --output text 2>&1
}

echo
echo "=== Terminating stale instances ==="
if [ -z "$CUTOFF" ]; then
  instance_query='Reservations[].Instances[].InstanceId'
else
  instance_query="Reservations[].Instances[?LaunchTime<'${CUTOFF}'].InstanceId"
fi
if ! instances=$("${AWS[@]}" ec2 describe-instances \
  --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    "Name=tag:Ubicloud,Values=${TAG_VALUE}" \
  --query "$instance_query" --output text 2>&1); then
  list_failed "could not list instances: $instances"
  instances=""
fi

# First idle sample, before the terminations below change anything.
START_TS=$(date -u +%s)
if ! enis_before=$(idle_enis); then
  list_failed "could not take the initial ENI sample: $enis_before"
  enis_before=""
fi
if ! eips_before=$(idle_eips); then
  list_failed "could not take the initial Elastic IP sample: $eips_before"
  eips_before=""
fi
enis_before=$(echo "$enis_before" | normalize_ids | sort)
eips_before=$(echo "$eips_before" | normalize_ids | sort)
instances=$(echo "$instances" | normalize_ids | tr '\n' ' ')
INSTANCE_COUNT=$(echo "$instances" | wc -w | tr -d ' ')
ours_enis=""
ours_eips=""
if [ "$INSTANCE_COUNT" -gt 0 ]; then
  echo "  terminating $INSTANCE_COUNT instance(s): $instances"
  # Claim their ENIs and EIPs while the attachments still exist to be queried.
  instance_csv=$(echo "$instances" | tr -s ' ' ',')
  instance_csv="${instance_csv%,}"
  instance_csv="${instance_csv#,}"
  ours_enis=$("${AWS[@]}" ec2 describe-network-interfaces \
    --filters "Name=attachment.instance-id,Values=${instance_csv}" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null | normalize_ids | sort)
  ours_eips=$("${AWS[@]}" ec2 describe-addresses \
    --filters "Name=instance-id,Values=${instance_csv}" \
    --query 'Addresses[].AllocationId' --output text 2>/dev/null | normalize_ids | sort)
  # shellcheck disable=SC2086 -- deliberate word splitting, the ids are a list
  if ! out=$("${AWS[@]}" ec2 terminate-instances --instance-ids $instances 2>&1); then
    warn "terminate-instances failed: $out"
  fi
  # An EIP stays associated until the instance is gone. This wait also serves as
  # the gap between the two idle samples.
  # shellcheck disable=SC2086
  if ! out=$("${AWS[@]}" ec2 wait instance-terminated --instance-ids $instances 2>&1); then
    warn "wait instance-terminated failed (EIP release may reclaim less): $out"
  fi
else
  echo "  no stale instances"
fi

# ENIs before EIPs: an EIP on a detached ENI still counts as associated.
echo
echo "=== Deleting detached ENIs ==="
if [ -n "$enis_before$eips_before" ]; then
  elapsed=$(($(date -u +%s) - START_TS))
  if [ "$elapsed" -lt "$GRACE_SECONDS" ]; then
    wait_more=$((GRACE_SECONDS - elapsed))
    echo "  waiting ${wait_more}s so in-flight allocations are not mistaken for leaks"
    sleep "$wait_more"
  fi
fi
if ! enis_now=$(idle_enis); then
  list_failed "could not list network interfaces: $enis_now"
  enis=""
else
  enis=$(printf '%s\n%s\n' \
    "$(comm -12 <(echo "$enis_before") <(echo "$enis_now" | normalize_ids | sort))" \
    "$ours_enis" | normalize_ids | sort -u)
fi

# Claim the EIPs on those ENIs now. Deleting an ENI only leaves its EIP
# unassociated, which the two-sample rule alone would skip for a whole sweep.
if [ -n "$enis" ]; then
  eni_csv=$(echo "$enis" | tr '\n' ',')
  eni_csv="${eni_csv%,}"
  freed_eips=$("${AWS[@]}" ec2 describe-addresses \
    --filters "Name=network-interface-id,Values=${eni_csv}" \
    --query 'Addresses[].AllocationId' --output text 2>/dev/null | normalize_ids | sort)
  ours_eips=$(printf '%s\n%s\n' "$ours_eips" "$freed_eips" | normalize_ids | sort -u)
fi

eni_count=0
for eni in $enis; do
  echo "  deleting ENI $eni"
  if ! out=$("${AWS[@]}" ec2 delete-network-interface --network-interface-id "$eni" 2>&1); then
    warn "delete ENI $eni failed: $out"
  else
    eni_count=$((eni_count + 1))
  fi
done
[ -z "$enis" ] && echo "  none"

echo
echo "=== Releasing unassociated Elastic IPs ==="
if ! allocs_now=$(idle_eips); then
  list_failed "could not list addresses: $allocs_now"
  allocs=""
else
  allocs=$(printf '%s\n%s\n' \
    "$(comm -12 <(echo "$eips_before") <(echo "$allocs_now" | normalize_ids | sort))" \
    "$ours_eips" | normalize_ids | sort -u)
fi
eip_count=0
for alloc in $allocs; do
  echo "  releasing $alloc"
  if ! out=$("${AWS[@]}" ec2 release-address --allocation-id "$alloc" 2>&1); then
    warn "release $alloc failed: $out"
  else
    eip_count=$((eip_count + 1))
  fi
done
[ -z "$allocs" ] && echo "  none"

if remaining=$("${AWS[@]}" ec2 describe-addresses --query 'length(Addresses)' --output text 2>&1); then
  echo "  Elastic IPs still allocated in $REGION: $remaining"
else
  list_failed "could not re-count addresses: $remaining"
fi

echo
echo "=== Deleting empty VPCs (no running instances) ==="
if ! vpcs=$("${AWS[@]}" ec2 describe-vpcs --filters "Name=isDefault,Values=false" \
  --query 'Vpcs[].VpcId' --output text 2>&1); then
  list_failed "could not list VPCs: $vpcs"
  vpcs=""
fi
vpcs=$(echo "$vpcs" | normalize_ids)
for vpc_id in $vpcs; do
  if ! active=$("${AWS[@]}" ec2 describe-instances \
    --filters "Name=vpc-id,Values=$vpc_id" "Name=instance-state-name,Values=pending,running" \
    --query 'Reservations[].Instances[] | length(@)' --output text 2>&1); then
    echo "  skipping $vpc_id (could not check for active instances)"
    continue
  fi
  if ! [[ "$active" =~ ^[0-9]+$ ]]; then
    echo "  skipping $vpc_id (unexpected instance count: $active)"
    continue
  fi
  if [ "$active" != "0" ]; then
    echo "  skipping $vpc_id ($active active instance(s))"
    continue
  fi
  echo "  deleting empty VPC $vpc_id"
  for igw in $("${AWS[@]}" ec2 describe-internet-gateways \
    --filters "Name=attachment.vpc-id,Values=$vpc_id" \
    --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null | normalize_ids); do
    "${AWS[@]}" ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$vpc_id" >/dev/null 2>&1 \
      || warn "detach IGW $igw"
    "${AWS[@]}" ec2 delete-internet-gateway --internet-gateway-id "$igw" >/dev/null 2>&1 \
      || warn "delete IGW $igw"
  done
  for subnet in $("${AWS[@]}" ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null | normalize_ids); do
    "${AWS[@]}" ec2 delete-subnet --subnet-id "$subnet" >/dev/null 2>&1 || warn "delete subnet $subnet"
  done
  for sg in $("${AWS[@]}" ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null | normalize_ids); do
    "${AWS[@]}" ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1 || warn "delete SG $sg"
  done
  for rt in $("${AWS[@]}" ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'RouteTables[?Associations[0].Main!=`true`].RouteTableId' --output text 2>/dev/null | normalize_ids); do
    "${AWS[@]}" ec2 delete-route-table --route-table-id "$rt" >/dev/null 2>&1 || warn "delete RT $rt"
  done
  "${AWS[@]}" ec2 delete-vpc --vpc-id "$vpc_id" >/dev/null 2>&1 || warn "delete VPC $vpc_id"
done

# Timeline buckets and IAM policies are named after the timeline ubid and
# retained when a database is dropped, so nothing above touches them. Capped and
# parallelized because the backlog runs into the thousands.
echo
echo "=== Deleting stale Postgres timeline S3 buckets (max $MAX_BUCKETS) ==="
if ! buckets=$(aws s3api list-buckets \
  --query "Buckets[?CreationDate<'${CUTOFF}'].Name" --output text 2>&1); then
  backlog_failed "could not list buckets: $buckets"
  buckets=""
fi
selected=$(echo "$buckets" | tr '\t' '\n' | grep -E '^pt[a-tv-z0-9]{24}$' | head -n "$MAX_BUCKETS")
n=$(echo "$selected" | grep -c . || true)
if [ "${n:-0}" -gt 0 ]; then
  total=$(echo "$buckets" | tr '\t' '\n' | grep -cE '^pt[a-tv-z0-9]{24}$' || true)
  echo "  deleting $n of $total stale timeline bucket(s), $BUCKET_PARALLEL at a time"
  # S3 cannot delete a non-empty bucket, so `rb --force` empties first.
  echo "$selected" | xargs -P "$BUCKET_PARALLEL" -I{} \
    sh -c 'aws s3 rb "s3://{}" --force >/dev/null 2>&1 || echo "  WARN: delete bucket {} failed" >&2'
  remaining_buckets=$((total - n))
  [ "$remaining_buckets" -gt 0 ] && echo "  $remaining_buckets stale bucket(s) left for the next sweep"
else
  echo "  none"
fi

echo
echo "=== Deleting stale Postgres timeline IAM policies ==="
if ! arns=$(aws iam list-policies --scope Local \
  --query "Policies[?CreateDate<'${CUTOFF}'].Arn" --output text 2>&1); then
  backlog_failed "could not list IAM policies: $arns"
  arns=""
fi
arns=$(echo "$arns" | normalize_ids)
pol_count=0
for arn in $arns; do
  name="${arn##*/}"
  [[ "$name" =~ ^pt[a-tv-z0-9]{24}$ ]] || continue
  echo "  deleting policy $name"
  # Detach and drop non-default versions first; delete-policy fails otherwise.
  # These listings must surface their errors: swallowing them turns a missing
  # iam:ListEntitiesForPolicy into an unexplained DeleteConflict below.
  detach_all "$arn" "$name" 'PolicyUsers[].UserName' user detach-user-policy --user-name
  detach_all "$arn" "$name" 'PolicyRoles[].RoleName' role detach-role-policy --role-name
  detach_all "$arn" "$name" 'PolicyGroups[].GroupName' group detach-group-policy --group-name
  if ! vers=$(aws iam list-policy-versions --policy-arn "$arn" \
    --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text 2>&1); then
    backlog_failed "could not list versions of $name: $vers"
    vers=""
  fi
  for ver in $(echo "$vers" | normalize_ids); do
    aws iam delete-policy-version --policy-arn "$arn" --version-id "$ver" >/dev/null 2>&1 \
      || warn "delete $name version $ver"
  done
  if ! out=$(aws iam delete-policy --policy-arn "$arn" 2>&1); then
    warn "delete policy $name failed: $out"
  else
    pol_count=$((pol_count + 1))
  fi
done
echo "  deleted $pol_count policy/policies"

echo
echo "=== Sweep summary ==="
echo "  instances terminated: $INSTANCE_COUNT"
echo "  ENIs deleted:         $eni_count"
echo "  EIPs released:        $eip_count"
echo "  listing failures:     $LIST_FAILURES"
echo "  backlog failures:     $BACKLOG_FAILURES"
echo "  deletion warnings:    $DELETE_FAILURES"

if [ "$LIST_FAILURES" -gt 0 ]; then
  echo "FAIL: $LIST_FAILURES listing call(s) failed — the sweep did not see the" >&2
  echo "      full account and has almost certainly left resources behind." >&2
  exit 1
fi
echo "=== Sweep complete ==="
