#!/usr/bin/env bash
# Self-healing test - shows that the environment repairs itself without anyone doing anything.
#
#   1. Process crash: kills Apache on one server (SIGKILL to the whole service).
#      systemd (Restart=always) must start it again within seconds - the server stays healthy.
#   2. Failing server: disables the health endpoint on one server while it keeps running.
#      The ALB must mark it unhealthy and stop sending it traffic, and Auto Scaling (HealthCheckType ELB)
#      must terminate it and launch a healthy replacement - while the portal keeps answering.
#
# Usage: scripts/V49_self-healing-test.sh
#
# PASS: Apache restarted, the server was taken out of service within 2 min, it was replaced within
# 15 min, and the portal answered at least 95 % of the probes meanwhile.
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASG="$PROJECT-web-asg"
URL="$(stack_output app PortalUrl)/"
TG_ARN="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
PROBES="$(mktemp)"
FAILED=0
mark() { if [[ "$1" == "true" ]]; then echo PASS; else echo '**FAIL**'; fi; }
report() { [[ -n "${RESULT_FILE:-}" ]] && echo "| Self-healing | $1 | $(mark "$2") | $3 |" >> "$RESULT_FILE"; return 0; }

target_state() {
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" --targets "Id=$1" \
    --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text 2>/dev/null || echo "gone"
}
healthy_count() {
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text
}
in_service_ids() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text
}

# The oldest server is past the 10-minute health check grace period, so Auto Scaling acts on its health
# shellcheck disable=SC2046
VICTIM="$(aws ec2 describe-instances --instance-ids $(healthy_instance_ids) \
  --query 'sort_by(Reservations[].Instances[], &LaunchTime)[0].InstanceId' --output text)"
MIN_GROUP_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].MinSize' --output text)"
info "Test server: $VICTIM (oldest in the group)   healthy targets now: $(healthy_count)"

# ---------------------------------------------------------------------------- 1. process crash
echo; info "1/2 Killing Apache on $VICTIM - systemd should restart it"
CRASH_OUT="$(run_on_instance "$VICTIM" "BEFORE=\$(systemctl show -p NRestarts --value httpd); systemctl kill -s SIGKILL httpd; for i in \$(seq 1 30); do sleep 1; if systemctl is-active --quiet httpd && [ \"\$(systemctl show -p NRestarts --value httpd)\" -gt \"\$BEFORE\" ]; then echo \"RESTARTED_AFTER=\$i\"; break; fi; done; systemctl is-active httpd" || true)"
echo "$CRASH_OUT"
RESTART_S="$(grep -o 'RESTARTED_AFTER=[0-9]*' <<<"$CRASH_OUT" | cut -d= -f2 || true)"
sleep 20
STATE_AFTER_CRASH="$(target_state "$VICTIM")"
if [[ -n "$RESTART_S" && "$STATE_AFTER_CRASH" == "healthy" ]]; then
  ok "Apache restarted after ${RESTART_S} s and the server stayed healthy"
  report "Crashed Apache restarted automatically (systemd)" true "back after ${RESTART_S} s, target still $STATE_AFTER_CRASH"
else
  fail "Apache was not restarted as expected (restart: ${RESTART_S:-none}, target: $STATE_AFTER_CRASH)"
  report "Crashed Apache restarted automatically (systemd)" false "restart: ${RESTART_S:-none}, target: $STATE_AFTER_CRASH"
  FAILED=$((FAILED + 1))
fi

# ---------------------------------------------------------------------------- 2. failing server
echo; info "2/2 Disabling the health check on $VICTIM - the ALB and Auto Scaling should replace it"
BEFORE_IDS="$(in_service_ids)"
probe() {
  while true; do
    printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" >> "$PROBES"
    sleep 2
  done
}
probe & PROBE_PID=$!
restore() {
  kill "$PROBE_PID" 2>/dev/null || true
  # If the test stops early and the server still exists, give it its health endpoint back
  if [[ "$(target_state "$VICTIM")" =~ ^(healthy|unhealthy|initial)$ ]]; then
    run_on_instance "$VICTIM" "[ -f /var/www/html/healthz.php.disabled ] && mv /var/www/html/healthz.php.disabled /var/www/html/healthz.php; true" >/dev/null 2>&1 || true
  fi
  rm -f "$PROBES"
}
trap restore EXIT

T0=$(date +%s)
run_on_instance "$VICTIM" "mv /var/www/html/healthz.php /var/www/html/healthz.php.disabled && echo health-check-disabled"

UNHEALTHY_S=""
for _ in $(seq 1 36); do                       # max 3 min
  sleep 5
  state="$(target_state "$VICTIM")"
  if [[ "$state" == "unhealthy" || "$state" == "draining" || "$state" == "unused" || "$state" == "gone" ]]; then
    UNHEALTHY_S=$(( $(date +%s) - T0 )); break
  fi
done
info "ALB marked $VICTIM unhealthy after ${UNHEALTHY_S:-?} s"

REPLACED_S=""; NEW_ID=""
for _ in $(seq 1 90); do                       # max 15 min
  sleep 10
  current="$(in_service_ids)"
  victim_left=true; grep -qw "$VICTIM" <<<"$current" && victim_left=false
  NEW_ID="$(comm -13 <(tr '\t' '\n' <<<"$BEFORE_IDS" | sort) <(tr '\t' '\n' <<<"$current" | sort) | head -1)"
  if [[ "$victim_left" == "true" && -n "$NEW_ID" && "$(target_state "$NEW_ID")" == "healthy" && "$(healthy_count)" -ge "$MIN_GROUP_SIZE" ]]; then
    REPLACED_S=$(( $(date +%s) - T0 )); break
  fi
  info "waiting: $VICTIM in group: $([[ $victim_left == true ]] && echo no || echo yes)   new server: ${NEW_ID:-none}   healthy: $(healthy_count)"
done
sleep 10
kill "$PROBE_PID" 2>/dev/null || true

total="$(wc -l < "$PROBES" | tr -d ' ')"
good="$(grep -c ' 200$' "$PROBES" || true)"
availability="$(awk -v g="$good" -v t="$total" 'BEGIN { if (t) printf "%.2f", 100*g/t; else print 0 }')"

DETECTED=false; [[ -n "$UNHEALTHY_S" && "$UNHEALTHY_S" -le 120 ]] && DETECTED=true
REPLACED=false; [[ -n "$REPLACED_S" ]] && REPLACED=true
AVAILABLE=false; awk -v a="$availability" 'BEGIN { exit !(a >= 95) }' && AVAILABLE=true

report "ALB took the failing server out of service (<= 2 min)" "$DETECTED" "$VICTIM unhealthy after ${UNHEALTHY_S:-n/a} s"
report "Auto Scaling replaced the failing server (<= 15 min)" "$REPLACED" "replacement ${NEW_ID:-none} healthy after $(( ${REPLACED_S:-0} / 60 )) min $(( ${REPLACED_S:-0} % 60 )) s"
report "Portal answered during the failure (>= 95 %)" "$AVAILABLE" "$availability % of $total probes"

for result in "$DETECTED" "$REPLACED" "$AVAILABLE"; do [[ "$result" == "true" ]] || FAILED=$((FAILED + 1)); done
ok "Unhealthy after ${UNHEALTHY_S:-n/a} s, replaced after ${REPLACED_S:-n/a} s, availability $availability %"
exit "$FAILED"
