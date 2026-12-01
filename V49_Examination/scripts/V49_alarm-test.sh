#!/usr/bin/env bash
# Triggers the monitoring alarms on purpose so the e-mail flow can be verified and documented.
# Runs through Systems Manager Run Command - no SSH and no open ports needed.
#
# Usage:
#   scripts/V49_alarm-test.sh cpu [--wait]      # 12 min of 100 % CPU on one server   -> nordvik-web-cpu-high
#   scripts/V49_alarm-test.sh memory [--wait]   # holds memory at ~88 % for 12 min (swap off) -> nordvik-web-memory-high
#   scripts/V49_alarm-test.sh disk [--wait]     # fills the root disk to ~88 % for 15 min -> nordvik-web-disk-high
#   scripts/V49_alarm-test.sh all [--wait]      # all three at once
#   scripts/V49_alarm-test.sh status            # shows the state of all Nordvik alarms
#
# --wait   watches all alarms at once (max 20 min) and passes each one that went to ALARM, even if it
#          has already recovered (read from the alarm history). Exits non-zero if one never fired.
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

# Holds memory at ~88 % used for 12 minutes. Swap is switched off during the test and back on afterwards:
# with swap the kernel pushes other processes out to disk and memory use levels off around 70 % (seen in
# testing) - good for production, but then the alarm cannot be triggered. 88 % leaves 12 % free, so
# nothing is OOM-killed. Pages are rewritten every few seconds so they stay in RAM.
MEMORY_SCRIPT=$(cat <<'EOS'
cat > /var/tmp/nordvik-mem-test.py <<'PY'
import time
info = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in open("/proc/meminfo")}
total, available = info["MemTotal"], info["MemAvailable"]
need = int(total * 0.88) - (total - available)
block = bytearray(max(need, 0))
end = time.time() + 720
value = 0
while time.time() < end:
    value = (value + 1) % 256
    for i in range(0, len(block), 4096):
        block[i] = value
    time.sleep(3)
PY
setsid nohup sh -c 'swapoff -a; timeout 740 python3 /var/tmp/nordvik-mem-test.py; swapon -a' >/dev/null 2>&1 &
echo "Memory stress started for 12 minutes on $(hostname) (swap off during the test)"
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

# went_to_alarm <alarm-name> <since ISO-8601> - prints the time of the first OK->ALARM change since then.
# Reads the alarm history, so an alarm that fired and has already recovered still counts.
went_to_alarm() {
  aws cloudwatch describe-alarm-history --alarm-name "$1" --history-item-type StateUpdate \
    --start-date "$2" --query "AlarmHistoryItems[?contains(HistorySummary, 'to ALARM')].Timestamp | [-1]" \
    --output text 2>/dev/null
}

# wait_for_alarms <name...> - watches all alarms at the same time (max 20 min)
wait_for_alarms() {
  local name stamp elapsed reason pending=("$@") still
  local started; started=$(date +%s)
  while (( ${#pending[@]} > 0 )); do
    still=()
    elapsed=$(( $(date +%s) - started ))
    for name in "${pending[@]}"; do
      stamp="$(went_to_alarm "$name" "$TEST_START")"
      if [[ -n "$stamp" && "$stamp" != "None" ]]; then
        ok "$name went to ALARM at $stamp (about $((elapsed / 60)) min after start) - e-mail sent to the operations topic"
        [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | PASS | ALARM at $stamp, about $((elapsed / 60)) min after the stress started |" >> "$RESULT_FILE"
      elif (( elapsed > 1200 )); then
        reason="$(aws cloudwatch describe-alarms --alarm-names "$name" --query 'MetricAlarms[0].StateReason' --output text)"
        fail "$name did not go to ALARM within 20 minutes - $reason"
        [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | **FAIL** | no ALARM within 20 min: ${reason//|//} |" >> "$RESULT_FILE"
        FAILED=$((FAILED + 1))
      else
        still+=("$name")
      fi
    done
    pending=("${still[@]+"${still[@]}"}")
    (( ${#pending[@]} > 0 )) && sleep 30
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
TEST_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
info "Running $TEST test on $INSTANCE via Systems Manager Run Command"
run_on_instance "$INSTANCE" "$SCRIPT"
ok "Test started - alarms normally fire within 5-10 minutes"
[[ "$TEST" == "cpu" || "$TEST" == "all" ]] && warn "The CPU test may also make the Auto Scaling group add a server (expected behaviour)."

if [[ "$WAIT" == "true" ]]; then
  FAILED=0
  wait_for_alarms "${ALARMS[@]}"
  exit "$FAILED"
fi
info "Watch with: $0 status"
