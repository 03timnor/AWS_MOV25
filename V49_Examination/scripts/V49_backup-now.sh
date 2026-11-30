#!/usr/bin/env bash
# Runs the backup immediately on one web server, lists the result in S3 and refreshes the
# backup freshness metric. Useful to verify the backup chain without waiting for the night run.
#
# Usage: scripts/V49_backup-now.sh
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

INSTANCE="$(web_instance_ids | awk '{print $1}')"
BUCKET="$(stack_output data BackupBucketName)"

info "Running backup on $INSTANCE"
run_on_instance "$INSTANCE" "FORCE=1 /usr/local/bin/nordvik-backup.sh; tail -n 5 /var/log/nordvik-backup.log"

info "Newest database dumps in s3://$BUCKET/db/"
aws s3 ls "s3://$BUCKET/db/" --recursive --human-readable | sort | tail -5

info "File backup marker"
aws s3 ls "s3://$BUCKET/files/last-backup.json" --human-readable

info "Refreshing the backup freshness metric"
OUT="$(mktemp)"
aws lambda invoke --function-name "$PROJECT-backup-check" "$OUT" >/dev/null && cat "$OUT" && echo
rm -f "$OUT"
ok "Backup chain verified"
