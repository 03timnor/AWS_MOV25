#!/usr/bin/env bash
# Simulates the month-end peak (about 120 concurrent visitors) and shows how the Auto Scaling group reacts.
# Uses only curl, so it runs from any machine with bash (also from GitHub Actions).
#
# Usage: scripts/V49_load-test.sh [visitors=120] [duration-minutes=20] [think-seconds=5]
#
# Each simulated visitor loads a page, reads it for think-seconds (randomised +-50 %) and loads the next.
#
# Two modes, chosen by think-seconds:
#   think > 0  "month-end" - models real visitors. PASS = fewer than 5 % errors.
#              Scaling out is not required: if the servers cope below the CPU target, staying at the
#              minimum size is the correct (and cheapest) behaviour.
#   think = 0  "stress"    - every visitor reloads without pause, far heavier than real traffic.
#              PASS = Auto Scaling added servers. The error rate is reported for information.
#
# PASS when the group scaled out above its minimum size and fewer than 5 % of requests failed.
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

CONCURRENCY="${1:-120}"
DURATION_MIN="${2:-20}"
THINK="${3:-5}"
URL="$(stack_output app PortalUrl)/"
ASG="$PROJECT-web-asg"
END=$(( $(date +%s) + DURATION_MIN * 60 ))
RESULTS="$(mktemp)"

START_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text)"
MIN_GROUP_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].MinSize" --output text)"
MAX_SEEN="$START_SIZE"

info "Load test: $CONCURRENCY visitors (think time ${THINK}s) for $DURATION_MIN minutes against $URL"
info "Servers in service at start: $START_SIZE (minimum $MIN_GROUP_SIZE)"

worker() {
  while [[ $(date +%s) -lt $END ]]; do
    curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 30 "$URL" >> "$RESULTS" || echo "000 30" >> "$RESULTS"
    if [[ "$THINK" != "0" ]]; then
      sleep "$(awk -v t="$THINK" -v r="$RANDOM" 'BEGIN { printf "%.1f", t * (0.5 + r / 32767) }')"
    fi
  done
}

for _ in $(seq 1 "$CONCURRENCY"); do worker & done
# '|| true': kill fails when the workers have already finished, which must not change the exit code
trap 'kill $(jobs -p) 2>/dev/null || true; rm -f "$RESULTS"' EXIT

printf '%-8s %-8s %-10s %-10s %-10s %-8s\n' TIME DESIRED INSERVICE CPU_AVG% REQUESTS ERRORS
while [[ $(date +%s) -lt $END ]]; do
  sleep 60
  read -r desired inservice < <(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].[DesiredCapacity, length(Instances[?LifecycleState=='InService'])]" --output text)
  (( inservice > MAX_SEEN )) && MAX_SEEN="$inservice"
  cpu="$(aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions Name=AutoScalingGroupName,Value="$ASG" --statistics Average --period 60 \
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
error_pct="$(awk -v e="$errors" -v t="$total" 'BEGIN { if (t) printf "%.1f", 100*e/t; else print 100 }')"
ok "Done: $total requests, $errors non-200 ($error_pct %), average response time ${avg}s, servers $START_SIZE -> max $MAX_SEEN"
CODES="$(awk '{print $1}' "$RESULTS" | sort | uniq -c | sort -rn | awk '{printf "%s:%s ", $2, $1}')"
info "Status codes (000 = no answer within 30 s): $CODES"
info "Scale-in happens automatically about 15 minutes after the load stops."

SCALED=false; [[ "$MAX_SEEN" -gt "$MIN_GROUP_SIZE" ]] && SCALED=true
LOW_ERRORS=false; awk -v p="$error_pct" 'BEGIN { exit !(p < 5) }' && LOW_ERRORS=true
mark() { if [[ "$1" == "true" ]]; then echo PASS; else echo '**FAIL**'; fi; }

if [[ "$THINK" == "0" ]]; then
  # Stress mode: the point is to prove that the group scales out
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Scaling | Stress ($CONCURRENCY visitors without pause): Auto Scaling added servers | $(mark "$SCALED") | $START_SIZE -> max $MAX_SEEN servers; $error_pct % errors, avg ${avg}s, codes: $CODES |" >> "$RESULT_FILE"
  [[ "$SCALED" == "true" ]]
else
  # Month-end mode: the point is that real visitors are served
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Scaling | Month-end peak ($CONCURRENCY visitors, think ${THINK}s): portal served them (< 5 % errors) | $(mark "$LOW_ERRORS") | $total requests, $error_pct % errors, avg ${avg}s; servers $START_SIZE -> max $MAX_SEEN |" >> "$RESULT_FILE"
  [[ "$LOW_ERRORS" == "true" ]]
fi
