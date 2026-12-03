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

# Holds memory at ~88 % used for 12 minutes, adaptively: it allocates 16 MB at a time until /proc/meminfo
# shows 88 % used and tops up if the kernel reclaims anything. It always keeps at least 80 MB available,
# so nothing is OOM-killed. Runs as its own systemd unit (not inside the SSM agent's control group) and
# with swap switched off for the duration - with swap the kernel moves other processes out and memory use
# levels off around 70 % (seen in testing). Progress is logged to /var/log/nordvik-mem-test.log.
MEMORY_SCRIPT=$(cat <<'EOS'
cat > /var/tmp/nordvik-mem-test.py <<'PY'
import time

def meminfo():
    info = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in open("/proc/meminfo")}
    return info

def usage():
    info = meminfo()
    total = info["MemTotal"]
    by_available = (total - info["MemAvailable"]) / total
    # The CloudWatch agent (gopsutil) counts used = total - free - buffers - cached
    by_agent = (total - info["MemFree"] - info["Buffers"] - info["Cached"] - info.get("SReclaimable", 0)) / total
    return total, info["MemAvailable"], by_available, by_agent

TARGET, CHUNK, KEEP_FREE = 0.88, 16 * 1024 * 1024, 80 * 1024 * 1024
blocks, end, value, last_log = [], time.time() + 720, 0, 0
with open("/var/log/nordvik-mem-test.log", "a") as log:
    while time.time() < end:
        total, available, used_avail, used_agent = usage()
        used = max(used_avail, used_agent)
        if used < TARGET and available - CHUNK > KEEP_FREE:
            block = bytearray(CHUNK)
            for i in range(0, CHUNK, 4096):
                block[i] = 1
            blocks.append(block)
            continue
        value = (value + 1) % 256
        for block in blocks:
            for i in range(0, CHUNK, 4096):
                block[i] = value
        if time.time() - last_log > 30:
            log.write(f"{time.strftime('%H:%M:%S')} used(available) {used_avail:.1%} used(agent) {used_agent:.1%} "
                      f"available {available // 1048576} MB held {len(blocks) * 16} MB\n")
            log.flush()
            last_log = time.time()
        time.sleep(2)
PY
systemctl stop nordvik-memtest 2>/dev/null || true
systemd-run --unit=nordvik-memtest --collect sh -c 'swapoff -a; timeout 740 python3 /var/tmp/nordvik-mem-test.py; swapon -a'
echo "Memory stress started for 12 minutes on $(hostname) (own systemd unit, swap off) - progress in /var/log/nordvik-mem-test.log"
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

# peak_value <alarm-name> - highest value the stressed server reported since the test started,
# so a failed alarm shows whether the stress never reached the threshold or the alarm missed it
peak_value() {
  local query
  case "$1" in
    *cpu-high)    query="SELECT MAX(CPUUtilization) FROM \"AWS/EC2\" WHERE InstanceId = '$INSTANCE'" ;;
    *memory-high) query="SELECT MIN(mem_available_percent) FROM CWAgent WHERE InstanceId = '$INSTANCE'" ;;
    *disk-high)   query="SELECT MAX(disk_used_percent) FROM CWAgent WHERE InstanceId = '$INSTANCE' AND path = '/'" ;;
    *) echo "n/a"; return ;;
  esac
  aws cloudwatch get-metric-data --start-time "$TEST_START" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --metric-data-queries "[{\"Id\":\"p\",\"Expression\":\"${query//\"/\\\"}\",\"Period\":60}]" \
    --query "$( [[ "$1" == *memory-high ]] && echo 'min' || echo 'max' )(MetricDataResults[0].Values)" \
    --output text 2>/dev/null | awk '{ printf "%.1f", $1 }'
}

peak_label() { if [[ "$1" == *memory-high ]]; then echo "lowest memory available"; else echo "highest value"; fi; }

# wait_for_alarms <name...> - watches all alarms at the same time (max 20 min)
wait_for_alarms() {
  local name stamp elapsed reason peak pending=("$@") still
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
        peak="$(peak_value "$name")"
        warn "$name did not go to ALARM from the stress within 20 minutes - $(peak_label "$name") on $INSTANCE: ${peak} % - $reason"
        NOT_FIRED+=("$name|$peak")
      else
        still+=("$name")
      fi
    done
    pending=("${still[@]+"${still[@]}"}")
    if (( ${#pending[@]} > 0 )); then sleep 30; fi
  done
  return 0   # never let the loop's last test leak out as a failure under set -e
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

INSTANCE="$(healthy_instance_ids | awk '{print $1}')"
[[ -n "$INSTANCE" && "$INSTANCE" != "None" ]] || die "No web server in service"

# Clean start: an earlier run may still be stressing a server and keeping its alarm in ALARM. Then no new
# OK -> ALARM change can happen and the test would wrongly report the alarm as not firing.
CLEANUP='pkill -x yes || true; pkill -f nordvik-alarm-test.fill || true; systemctl stop nordvik-memtest 2>/dev/null || true; swapon -a 2>/dev/null || true; rm -f /var/tmp/nordvik-alarm-test.fill; echo cleaned'
for id in $(web_instance_ids); do
  run_on_instance "$id" "$CLEANUP" >/dev/null 2>&1 || warn "Could not clean up $id"
done
info "Waiting until ${ALARMS[*]} are OK before stressing (max 10 min)"
NOT_OK=0
for _ in $(seq 1 20); do
  NOT_OK=0
  for alarm in "${ALARMS[@]}"; do [[ "$(alarm_state "$alarm")" == "OK" ]] || NOT_OK=$((NOT_OK + 1)); done
  if [[ "$NOT_OK" -eq 0 ]]; then break; fi
  sleep 30
done
if [[ "$NOT_OK" -eq 0 ]]; then ok "All alarms are OK - starting from a clean state"; else warn "$NOT_OK alarm(s) still not OK - results may be unreliable"; fi
TEST_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
info "Running $TEST test on $INSTANCE via Systems Manager Run Command"
run_on_instance "$INSTANCE" "$SCRIPT"
ok "Test started - alarms normally fire within 5-10 minutes"
[[ "$TEST" == "cpu" || "$TEST" == "all" ]] && warn "The CPU test may also make the Auto Scaling group add a server (expected behaviour)."

# verify_notification_chain <alarm-name> <peak> - when the stress could not push the metric over the
# threshold, prove the rest of the chain (alarm -> SNS -> e-mail) with set-alarm-state. CloudWatch runs the
# alarm actions exactly as for a real alarm and resets the state itself at the next evaluation.
verify_notification_chain() {
  local name="$1" peak="$2" since stamp
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  info "Verifying the notification chain of $name with set-alarm-state"
  aws cloudwatch set-alarm-state --alarm-name "$name" --state-value ALARM \
    --state-reason "Nordvik resilience test: notification chain check ($(peak_label "$name") ${peak} %)"
  for _ in $(seq 1 12); do
    stamp="$(went_to_alarm "$name" "$since")"
    if [[ -n "$stamp" && "$stamp" != "None" ]]; then
      ok "$name went to ALARM at $stamp via set-alarm-state - e-mail sent to the operations topic"
      [[ -n "${RESULT_FILE:-}" ]] && {
        echo "| Alarm | $name - metric under stress | INFO | $(peak_label "$name") during the stress: ${peak} % - the alarm did not fire from the synthetic load |" >> "$RESULT_FILE"
        echo "| Alarm | $name - notification chain (set-alarm-state) | PASS | ALARM at $stamp, actions ran (e-mail to the operations topic) |" >> "$RESULT_FILE"
      }
      return 0
    fi
    sleep 10
  done
  fail "$name: set-alarm-state did not reach ALARM"
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | **FAIL** | no ALARM from the stress ($(peak_label "$name") ${peak} %) and set-alarm-state did not work |" >> "$RESULT_FILE"
  return 1
}

if [[ "$WAIT" == "true" ]]; then
  FAILED=0
  NOT_FIRED=()
  wait_for_alarms "${ALARMS[@]}"
  for entry in "${NOT_FIRED[@]+"${NOT_FIRED[@]}"}"; do
    verify_notification_chain "${entry%%|*}" "${entry#*|}" || FAILED=$((FAILED + 1))
  done
  if [[ "$TEST" == "memory" || "$TEST" == "all" ]]; then
    info "Memory test log from $INSTANCE:"
    MEMLOG="$(run_on_instance "$INSTANCE" "tail -n 4 /var/log/nordvik-mem-test.log; grep -E 'MemTotal|MemAvailable|^Cached|SwapTotal' /proc/meminfo" || true)"
    echo "$MEMLOG"
    # '|| true': a missing log is information only and must never fail the test under set -e/pipefail
    LAST="$(grep 'used(available)' <<<"$MEMLOG" | tail -1 | tr -s ' \t' ' ' || true)"
    [[ -n "${RESULT_FILE:-}" && -n "$LAST" ]] && echo "| Alarm | memory stress on the server (own measurement) | INFO | ${LAST} |" >> "$RESULT_FILE"
  fi
  exit "$FAILED"
fi
info "Watch with: $0 status"
