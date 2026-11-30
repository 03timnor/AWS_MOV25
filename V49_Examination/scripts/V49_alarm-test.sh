#!/usr/bin/env bash
# Triggers the monitoring alarms on purpose so the e-mail flow can be verified and documented.
# Runs through Systems Manager Run Command - no SSH and no open ports needed.
#
# Usage:
#   scripts/V49_alarm-test.sh cpu      # ~8 min of 100 % CPU on one server  -> nordvik-web-cpu-high
#   scripts/V49_alarm-test.sh disk     # fills the root disk to ~85 % for 10 min -> nordvik-web-disk-high
#   scripts/V49_alarm-test.sh memory   # allocates ~85 % RAM for 8 min    -> nordvik-web-memory-high
#   scripts/V49_alarm-test.sh status   # shows the state of all Nordvik alarms
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

TEST="${1:-status}"
INSTANCE="$(web_instance_ids | awk '{print $1}')"

case "$TEST" in
  cpu)
    SCRIPT=$(cat <<'EOS'
setsid nohup timeout 480 sh -c 'for c in $(seq $(nproc)); do yes > /dev/null & done; wait' >/dev/null 2>&1 &
echo "CPU stress started for 8 minutes on $(hostname)"
EOS
)
    ;;
  disk)
    SCRIPT=$(cat <<'EOS'
FILL=/var/tmp/nordvik-alarm-test.fill
read -r SIZE USED < <(df --output=size,used -B1 / | tail -1)
NEED=$(( SIZE * 85 / 100 - USED ))
[ "$NEED" -gt 0 ] && fallocate -l "$NEED" "$FILL"
setsid nohup sh -c "sleep 600; rm -f $FILL" >/dev/null 2>&1 &
df -h /
echo "Disk filled to about 85 percent for 10 minutes"
EOS
)
    ;;
  memory)
    SCRIPT=$(cat <<'EOS'
setsid nohup timeout 480 python3 -c 'import time; total=int(open("/proc/meminfo").read().split()[1])*1024; block=bytearray(int(total*0.85)); time.sleep(480)' >/dev/null 2>&1 &
echo "Memory stress started for 8 minutes on $(hostname)"
EOS
)
    ;;
  status)
    aws cloudwatch describe-alarms --alarm-name-prefix "$PROJECT-" \
      --query 'MetricAlarms[].[AlarmName,StateValue,StateUpdatedTimestamp]' --output table
    exit 0
    ;;
  *) die "Usage: $0 cpu|disk|memory|status" ;;
esac

info "Running $TEST test on $INSTANCE via Systems Manager Run Command"
run_on_instance "$INSTANCE" "$SCRIPT"
ok "Test started. The alarm normally fires within 5-10 minutes - watch with: $0 status"
[[ "$TEST" == "cpu" ]] && warn "The CPU test may also make the Auto Scaling group add a server (expected behaviour)."
exit 0
