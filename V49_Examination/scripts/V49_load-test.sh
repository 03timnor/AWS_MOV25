#!/usr/bin/env bash
# Simulates the month-end peak (about 120 concurrent visitors) and shows how the Auto Scaling group reacts.
# Uses only curl, so it runs from any machine with bash.
#
# Usage: scripts/V49_load-test.sh [concurrency=120] [duration-minutes=15]
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

CONCURRENCY="${1:-120}"
DURATION_MIN="${2:-15}"
URL="$(stack_output app PortalUrl)/"
END=$(( $(date +%s) + DURATION_MIN * 60 ))
RESULTS="$(mktemp)"

info "Load test: $CONCURRENCY concurrent visitors for $DURATION_MIN minutes against $URL"
info "Expect: CPU rises above ${CPU_TARGET:-60} %, target tracking adds servers, the CPU alarm e-mail arrives above 70 %"

worker() {
  while [[ $(date +%s) -lt $END ]]; do
    curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 30 "$URL" >> "$RESULTS" || echo "000 30" >> "$RESULTS"
  done
}

for _ in $(seq 1 "$CONCURRENCY"); do worker & done
trap 'kill $(jobs -p) 2>/dev/null; rm -f "$RESULTS"' EXIT

printf '%-8s %-8s %-10s %-10s %-10s %-8s\n' TIME DESIRED INSERVICE CPU_AVG% REQUESTS ERRORS
while [[ $(date +%s) -lt $END ]]; do
  sleep 60
  read -r desired inservice < <(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PROJECT-web-asg" \
    --query "AutoScalingGroups[0].[DesiredCapacity, length(Instances[?LifecycleState=='InService'])]" --output text)
  cpu="$(aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions Name=AutoScalingGroupName,Value="$PROJECT-web-asg" --statistics Average --period 60 \
    --start-time "$(date -u -d '-5 min' +%FT%TZ 2>/dev/null || date -u -v-5M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
    --query 'sort_by(Datapoints, &Timestamp)[-1].Average' --output text)"
  total="$(wc -l < "$RESULTS" | tr -d ' ')"
  errors="$(grep -cv '^200 ' "$RESULTS" || true)"
  printf '%-8s %-8s %-10s %-10s %-10s %-8s\n' "$(date +%H:%M)" "$desired" "$inservice" "${cpu%.*}" "$total" "$errors"
done

wait
total="$(wc -l < "$RESULTS" | tr -d ' ')"
errors="$(grep -cv '^200 ' "$RESULTS" || true)"
avg="$(awk '{s+=$2} END {if (NR) printf "%.2f", s/NR}' "$RESULTS")"
ok "Done: $total requests, $errors non-200 responses, average response time ${avg}s"
info "Scale-in happens automatically about 15 minutes after the load stops."
