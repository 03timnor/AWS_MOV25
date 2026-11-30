#!/usr/bin/env bash
# Simulates the loss of a whole Availability Zone and measures portal availability meanwhile.
#
#   1. Removes one AZ's subnet from the Auto Scaling group -> its servers are replaced in the other AZ
#   2. Optionally forces an RDS Multi-AZ failover (--with-db-failover)
#   3. Probes the portal every 2 seconds and reports availability
#   4. Restores the original subnets
#
# Usage: scripts/V49_az-failure-test.sh [--with-db-failover]
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASG="$PROJECT-web-asg"
URL="$(stack_output app PortalUrl)/"
PROBES="$(mktemp)"

ORIGINAL_SUBNETS="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].VPCZoneIdentifier' --output text)"
FAILED_SUBNET="${ORIGINAL_SUBNETS%%,*}"
REMAINING_SUBNET="${ORIGINAL_SUBNETS#*,}"
FAILED_AZ="$(aws ec2 describe-subnets --subnet-ids "$FAILED_SUBNET" --query 'Subnets[0].AvailabilityZone' --output text)"

restore() {
  info "Restoring subnets: $ORIGINAL_SUBNETS"
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$ORIGINAL_SUBNETS"
  kill "$PROBE_PID" 2>/dev/null || true
}

probe() {
  while true; do
    printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" >> "$PROBES"
    sleep 2
  done
}

info "Simulating loss of $FAILED_AZ (subnet $FAILED_SUBNET) - probing $URL"
probe & PROBE_PID=$!
trap restore EXIT
sleep 10

aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$REMAINING_SUBNET"
ok "Auto Scaling group now only uses the remaining AZ"

if [[ "${1:-}" == "--with-db-failover" ]]; then
  info "Forcing RDS Multi-AZ failover"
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
sleep 30

total="$(wc -l < "$PROBES" | tr -d ' ')"
good="$(grep -c ' 200$' "$PROBES" || true)"
availability="$(awk -v g="$good" -v t="$total" 'BEGIN { if (t) printf "%.2f", 100*g/t; else print 0 }')"
ok "Probes: $total   HTTP 200: $good   availability during the test: $availability %"
grep -v ' 200$' "$PROBES" | head -20 || true
