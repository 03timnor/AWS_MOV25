#!/usr/bin/env bash
# Triggers the monitoring alarms on purpose so the e-mail flow can be verified and documented.
# Runs through Systems Manager Run Command - no SSH and no open ports needed.
#
# Usage:
#   scripts/V49_alarm-test.sh cpu [--wait]      # 12 min of 100 % CPU on one server   -> nordvik-web-cpu-high
#   scripts/V49_alarm-test.sh memory [--wait]   # holds memory at ~88 % for 12 min     -> nordvik-web-memory-high
#   scripts/V49_alarm-test.sh disk [--wait]     # fills the root disk to ~88 % for 15 min -> nordvik-web-disk-high
#   scripts/V49_alarm-test.sh all [--wait]      # all three at once
#   scripts/V49_alarm-test.sh status            # shows the state of all Nordvik alarms
#
# --wait   waits (max 20 min) until each alarm reaches ALARM and exits non-zero if one never does.
#          With RESULT_FILE set, one line per alarm is appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

TEST="${1:-status}"
WAIT=false
[[ "${2:-}" == "--wait" ]] && WAIT=true

CPU_SCRIPT=$(cat <<'EOS'
setsid nohup timeout 720 sh -c 'for c in $(seq $(nproc)); do yes > /dev/null & done; wait' >/dev/null 2>&1 &
echo "CPU stress started for 12 minutes on $(hostname)"
EOS
)

# Allocates (and touches) enough memory to reach ~88 % used - never more, so the server is not OOM-killed
MEMORY_SCRIPT=$(cat <<'EOS'
cat > /var/tmp/nordvik-mem-test.py <<'PY'
import time
info = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in open("/proc/meminfo")}
total, available = info["MemTotal"], info["MemAvailable"]
need = int(total * 0.88) - (total - available)
if need > 0:
    block = bytearray(need)
    for i in range(0, need, 4096):
        block[i] = 1
time.sleep(720)
PY
setsid nohup timeout 740 python3 /var/tmp/nordvik-mem-test.py >/dev/null 2>&1 &
echo "Memory stress started for 12 minutes on $(hostname)"
EOS
)

DISK_SCRIPT=$(cat <<'EOS'
FILL=/var/tmp/nordvik-alarm-test.fill
read -r SIZE USED < <(df --output=size,used -B1 / | tail -1)
NEED=$(( SIZE * 88 / 100 - USED ))
[ "$NEED" -gt 0 ] && fallocate -l "$NEED" "$FILL"
setsid nohup sh -c "sleep 900; rm -f $FILL" >/dev/null 2>&1 &
df -h /
echo "Disk filled to about 88 percent for 15 minutes on $(hostname)"
EOS
)

alarm_state() {
  aws cloudwatch describe-alarms --alarm-names "$1" --query 'MetricAlarms[0].StateValue' --output text
}

# wait_for_alarm <alarm-name> - polls until ALARM (max 20 min)
wait_for_alarm() {
  local name="$1" state started elapsed
  started=$(date +%s)
  while true; do
    state="$(alarm_state "$name")"
    elapsed=$(( $(date +%s) - started ))
    if [[ "$state" == "ALARM" ]]; then
      ok "$name reached ALARM after $((elapsed / 60)) min $((elapsed % 60)) s - e-mail sent to the operations topic"
      [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | PASS | ALARM after $((elapsed / 60)) min $((elapsed % 60)) s |" >> "$RESULT_FILE"
      return 0
    fi
    if (( elapsed > 1200 )); then
      fail "$name did not reach ALARM within 20 minutes (state: $state)"
      [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | **FAIL** | still $state after 20 min |" >> "$RESULT_FILE"
      return 1
    fi
    sleep 30
  done
}

case "$TEST" in
  status)
    aws cloudwatch describe-alarms --alarm-name-prefix "$PROJECT-" \
      --query 'MetricAlarms[].[AlarmName,StateValue,StateUpdatedTimestamp]' --output table
    exit 0
    ;;
  cpu)    SCRIPT="$CPU_SCRIPT";    ALARMS=("$PROJECT-web-cpu-high") ;;
  memory) SCRIPT="$MEMORY_SCRIPT"; ALARMS=("$PROJECT-web-memory-high") ;;
  disk)   SCRIPT="$DISK_SCRIPT";   ALARMS=("$PROJECT-web-disk-high") ;;
  all)    SCRIPT="$CPU_SCRIPT
$MEMORY_SCRIPT
$DISK_SCRIPT"
          ALARMS=("$PROJECT-web-cpu-high" "$PROJECT-web-memory-high" "$PROJECT-web-disk-high") ;;
  *) die "Usage: $0 cpu|memory|disk|all|status [--wait]" ;;
esac

INSTANCE="$(web_instance_ids | awk '{print $1}')"
[[ -n "$INSTANCE" && "$INSTANCE" != "None" ]] || die "No web server in service"
info "Running $TEST test on $INSTANCE via Systems Manager Run Command"
run_on_instance "$INSTANCE" "$SCRIPT"
ok "Test started - alarms normally fire within 5-10 minutes"
[[ "$TEST" == "cpu" || "$TEST" == "all" ]] && warn "The CPU test may also make the Auto Scaling group add a server (expected behaviour)."

if [[ "$WAIT" == "true" ]]; then
  FAILED=0
  for alarm in "${ALARMS[@]}"; do
    wait_for_alarm "$alarm" || FAILED=$((FAILED + 1))
  done
  exit "$FAILED"
fi
info "Watch with: $0 status"
