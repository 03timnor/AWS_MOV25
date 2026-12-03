#!/usr/bin/env bash
# Runs the behaviour tests against the deployed environment and writes one Markdown report
# (docs/resilience-<date>.md). Unlike V49_verify.sh these tests CHANGE the environment on purpose:
# they create load, stress a server, terminate servers and can fail over the database.
#
# Usage: scripts/V49_resilience-test.sh <all|backup|alarms|load|self-healing|az-failure> [--with-db-failover]
#
#   backup      run the backup now and check it reached S3                       ~2 min
#   alarms      stress CPU, memory and disk; wait for all three alarms (e-mails)  ~10-15 min
#   load        month-end peak (120 real visitors) + stress until it scales out   ~22 min
#   self-healing crash Apache (systemd restarts it) + failing server replaced     ~10-15 min
#   az-failure  lose one AZ (optionally also fail over the database)              ~15-30 min
#   all         everything above, then a full V49_verify.sh                       ~80-100 min
set -uo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

TEST="${1:-}"
DB_FLAG="${2:-}"
SCRIPTS="$(dirname "$0")"
[[ "$TEST" =~ ^(all|backup|alarms|load|self-healing|az-failure)$ ]] || die "Usage: $0 all|backup|alarms|load|self-healing|az-failure [--with-db-failover]"

mkdir -p "$ROOT_DIR/docs"
RESULT_FILE="$ROOT_DIR/docs/resilience-$(date +%Y-%m-%d-%H%M).md"
export RESULT_FILE
{
  echo "# Resilience test report - Nordvik tenant portal"
  echo
  echo "Run: $(date '+%Y-%m-%d %H:%M %Z')  |  Region: $AWS_REGION  |  Test: $TEST ${DB_FLAG}"
  echo
  echo "| Area | Test | Result | Details |"
  echo "|---|---|---|---|"
} > "$RESULT_FILE"

FAILED=0
run() {
  local name="$1"; shift
  echo; info "===== $name ====="
  if "$@"; then ok "$name finished"; else fail "$name failed"; FAILED=$((FAILED + 1)); fi
}

# The environment must be healthy before anything is broken on purpose
info "Pre-check: environment healthy?"
if ! bash "$SCRIPTS/V49_verify.sh" --skip-instance-tests >/dev/null 2>&1; then
  warn "V49_verify.sh reports failures before the tests - results may be misleading"
fi

case "$TEST" in
  backup)     run "Backup" bash "$SCRIPTS/V49_backup-now.sh" ;;
  alarms)     run "Alarms" bash "$SCRIPTS/V49_alarm-test.sh" all --wait ;;
  load)
    run "Month-end peak" bash "$SCRIPTS/V49_load-test.sh" 120 10 5
    run "Scale-out (stress)" bash "$SCRIPTS/V49_load-test.sh" 120 12 0 ;;
  self-healing) run "Self-healing" bash "$SCRIPTS/V49_self-healing-test.sh" ;;
  az-failure) run "AZ failure" bash "$SCRIPTS/V49_az-failure-test.sh" $DB_FLAG ;;
  all)
    run "Backup" bash "$SCRIPTS/V49_backup-now.sh"
    run "Alarms" bash "$SCRIPTS/V49_alarm-test.sh" all --wait
    info "Letting the stressed server recover (5 min) before the load test"
    sleep 300
    run "Month-end peak" bash "$SCRIPTS/V49_load-test.sh" 120 10 5
    run "Scale-out (stress)" bash "$SCRIPTS/V49_load-test.sh" 120 12 0
    info "Letting the servers calm down (5 min) before the self-healing test"
    sleep 300
    run "Self-healing" bash "$SCRIPTS/V49_self-healing-test.sh"
    run "AZ failure" bash "$SCRIPTS/V49_az-failure-test.sh" $DB_FLAG
    info "Final full verification after all tests"
    if bash "$SCRIPTS/V49_verify.sh"; then
      echo "| Verify | All configuration checks after the tests | PASS | see verification report |" >> "$RESULT_FILE"
    else
      echo "| Verify | All configuration checks after the tests | **FAIL** | see verification report |" >> "$RESULT_FILE"
      FAILED=$((FAILED + 1))
    fi
    ;;
esac

{
  echo
  if [[ "$FAILED" -eq 0 ]]; then echo "**Summary:** all tests passed."; else echo "**Summary:** $FAILED test group(s) failed."; fi
} >> "$RESULT_FILE"
info "Report written to ${RESULT_FILE#"$ROOT_DIR"/}"
cat "$RESULT_FILE"
[[ "$FAILED" -eq 0 ]]
