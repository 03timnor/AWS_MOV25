#!/usr/bin/env bash
# Runs the backup immediately on one web server, checks the result in S3 and refreshes the
# backup freshness metric. Verifies the backup chain without waiting for the night run.
#
# Usage: scripts/V49_backup-now.sh
#
# PASS when a new, non-empty database dump and the file-sync marker reached S3 in the last 15 minutes.
# With RESULT_FILE set, the result line is appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

INSTANCE="$(healthy_instance_ids | awk '{print $1}')"
BUCKET="$(stack_output data BackupBucketName)"

info "Running backup on $INSTANCE"
run_on_instance "$INSTANCE" "FORCE=1 /usr/local/bin/nordvik-backup.sh; tail -n 5 /var/log/nordvik-backup.log" || true

# Newest object under a prefix: "key<TAB>size<TAB>last-modified"
newest() {
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" \
    --query 'sort_by(Contents, &LastModified)[-1].[Key, Size, LastModified]' --output text 2>/dev/null || true
}
age_minutes() {
  local stamp
  stamp="$(date -u -d "$1" +%s 2>/dev/null || echo 0)"
  echo $(( ( $(date -u +%s) - stamp ) / 60 ))
}

read -r DB_KEY DB_SIZE DB_TIME <<<"$(newest db/)"
read -r _ _ FILES_TIME <<<"$(newest files/last-backup.json)"
DB_AGE="$(age_minutes "${DB_TIME:-1970-01-01}")"
FILES_AGE="$(age_minutes "${FILES_TIME:-1970-01-01}")"

info "Newest database dump: ${DB_KEY:-none} (${DB_SIZE:-0} bytes, $DB_AGE min old)"
info "File sync marker:     files/last-backup.json ($FILES_AGE min old)"

info "Refreshing the backup freshness metric"
OUT="$(mktemp)"
aws lambda invoke --function-name "$PROJECT-backup-check" "$OUT" >/dev/null && cat "$OUT" && echo
rm -f "$OUT"

PASSED=false
[[ "$DB_AGE" -le 15 && "${DB_SIZE:-0}" -gt 0 && "$FILES_AGE" -le 15 ]] && PASSED=true
if [[ -n "${RESULT_FILE:-}" ]]; then
  echo "| Backup | Database dump and file sync reached S3 | $([[ $PASSED == true ]] && echo PASS || echo '**FAIL**') | dump ${DB_SIZE:-0} bytes, $DB_AGE min old; files $FILES_AGE min old |" >> "$RESULT_FILE"
fi
if [[ "$PASSED" == "true" ]]; then
  ok "Backup chain verified"
else
  fail "No fresh backup found in s3://$BUCKET"
  exit 1
fi
