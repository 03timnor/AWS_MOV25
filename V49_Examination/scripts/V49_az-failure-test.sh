#!/usr/bin/env bash
# Simulates the loss of a whole Availability Zone and measures portal availability meanwhile.
#
#   1. Removes one AZ's subnet from the Auto Scaling group -> its servers are replaced in the other AZ
#   2. Optionally forces an RDS Multi-AZ failover at the same time (--with-db-failover)
#   3. Probes the portal every 2 seconds and reports availability
#   4. Restores the original subnets and waits until servers run in both AZs again
#
# Usage: scripts/V49_az-failure-test.sh [--with-db-failover]
#
# PASS when availability stays at or above 95 % (90 % with a database failover, which takes 1-2 minutes).
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASG="$PROJECT-web-asg"
URL="$(stack_output app PortalUrl)/"
PROBES="$(mktemp)"
WITH_DB=false
[[ "${1:-}" == "--with-db-failover" ]] && WITH_DB=true
THRESHOLD=95; [[ "$WITH_DB" == "true" ]] && THRESHOLD=90

ORIGINAL_SUBNETS="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].VPCZoneIdentifier' --output text)"
FAILED_SUBNET="${ORIGINAL_SUBNETS%%,*}"
REMAINING_SUBNET="${ORIGINAL_SUBNETS#*,}"
FAILED_AZ="$(aws ec2 describe-subnets --subnet-ids "$FAILED_SUBNET" --query 'Subnets[0].AvailabilityZone' --output text)"
RESTORED=false

restore() {
  if [[ "$RESTORED" != "true" ]]; then
    info "Restoring subnets: $ORIGINAL_SUBNETS"
    aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$ORIGINAL_SUBNETS"
    RESTORED=true
  fi
  kill "$PROBE_PID" 2>/dev/null || true
}

probe() {
  while true; do
    printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" >> "$PROBES"
    sleep 2
  done
}

azs_in_service() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].AvailabilityZone" --output text \
    | tr '\t' '\n' | sort -u | wc -l | tr -d ' '
}

DB_AZ_BEFORE="$(aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" \
  --query 'DBInstances[0].AvailabilityZone' --output text)"

info "Simulating loss of $FAILED_AZ (subnet $FAILED_SUBNET) - probing $URL"
probe & PROBE_PID=$!
trap restore EXIT
sleep 10

aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$REMAINING_SUBNET"
ok "Auto Scaling group now only uses the remaining AZ"

if [[ "$WITH_DB" == "true" ]]; then
  info "Forcing RDS Multi-AZ failover (database currently in $DB_AZ_BEFORE)"
  aws rds reboot-db-instance --db-instance-identifier "$PROJECT-db" --force-failover >/dev/null
fi

info "Waiting until no server is left in $FAILED_AZ (normally 5-10 minutes)"
for _ in $(seq 1 60); do
  sleep 20
  left="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "length(AutoScalingGroups[0].Instances[?AvailabilityZone=='$FAILED_AZ'])" --output text)"
  inservice="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text)"
  info "servers left in $FAILED_AZ: $left   in service: $inservice   last probe: $(tail -1 "$PROBES")"
  [[ "$left" == "0" ]] && break
done

if [[ "$WITH_DB" == "true" ]]; then
  # The reboot starts asynchronously - wait until it has really begun, then until it is finished
  for _ in $(seq 1 24); do
    status="$(aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" --query 'DBInstances[0].DBInstanceStatus' --output text)"
    [[ "$status" != "available" ]] && break
    sleep 5
  done
  info "Database status during failover: $status"
  aws rds wait db-instance-available --db-instance-identifier "$PROJECT-db"
fi
DB_AZ_AFTER="$(aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" \
  --query 'DBInstances[0].AvailabilityZone' --output text)"
sleep 30
kill "$PROBE_PID" 2>/dev/null || true

total="$(wc -l < "$PROBES" | tr -d ' ')"
good="$(grep -c ' 200$' "$PROBES" || true)"
availability="$(awk -v g="$good" -v t="$total" 'BEGIN { if (t) printf "%.2f", 100*g/t; else print 0 }')"
ok "Probes: $total   HTTP 200: $good   availability during the AZ loss: $availability %"
grep -v ' 200$' "$PROBES" | head -20 || true

restore
info "Waiting until servers run in both AZs again (rebalancing, max 20 min)"
for _ in $(seq 1 40); do
  [[ "$(azs_in_service)" -ge 2 ]] && break
  sleep 30
done
BOTH_AZS=false; [[ "$(azs_in_service)" -ge 2 ]] && BOTH_AZS=true
ok "Servers in service in $(azs_in_service) AZ(s) after restore"

PASSED=false; awk -v a="$availability" -v t="$THRESHOLD" 'BEGIN { exit !(a >= t) }' && PASSED=true

if [[ -n "${RESULT_FILE:-}" ]]; then
  echo "| Availability | Portal answered while $FAILED_AZ was lost (>= $THRESHOLD %) | $([[ $PASSED == true ]] && echo PASS || echo '**FAIL**') | $availability % of $total probes |" >> "$RESULT_FILE"
  if [[ "$WITH_DB" == "true" ]]; then
    DB_OK=false; [[ "$DB_AZ_AFTER" != "$DB_AZ_BEFORE" ]] && DB_OK=true
    echo "| Availability | Database failed over to the standby AZ | $([[ $DB_OK == true ]] && echo PASS || echo '**FAIL**') | $DB_AZ_BEFORE -> $DB_AZ_AFTER |" >> "$RESULT_FILE"
  fi
  echo "| Availability | Servers back in both AZs after the test | $([[ $BOTH_AZS == true ]] && echo PASS || echo '**FAIL**') | rebalanced by Auto Scaling |" >> "$RESULT_FILE"
fi
[[ "$PASSED" == "true" ]]
