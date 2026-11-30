#!/usr/bin/env bash
# Removes the whole Nordvik environment (reverse dependency order) to stop all costs.
# The RDS instance leaves a final snapshot (DeletionPolicy: Snapshot) - delete it manually if not needed.
# The backup bucket is retained by CloudFormation and is emptied and deleted here.
#
# Usage: scripts/V49_destroy.sh [--yes]
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

if [[ "${1:-}" != "--yes" ]]; then
  warn "This deletes ALL Nordvik stacks in $AWS_REGION, including the backup bucket."
  read -r -p "Type the project name ($PROJECT) to continue: " answer
  [[ "$answer" == "$PROJECT" ]] || die "Aborted"
fi

# Deletes every object version and delete marker in a versioned bucket, then the bucket itself
empty_and_delete_bucket() {
  local bucket="$1" kind batch
  aws s3api head-bucket --bucket "$bucket" 2>/dev/null || return 0
  info "Emptying bucket $bucket"
  for kind in Versions DeleteMarkers; do
    while true; do
      batch="$(aws s3api list-object-versions --bucket "$bucket" --no-paginate \
        --query "{Objects: ${kind}[:1000].{Key: Key, VersionId: VersionId}, Quiet: \`true\`}" --output json)"
      grep -q '"Key"' <<<"$batch" || break
      aws s3api delete-objects --bucket "$bucket" --delete "$batch" >/dev/null
    done
  done
  aws s3api delete-bucket --bucket "$bucket"
  ok "Deleted bucket $bucket"
}

delete_stack() {
  local name region
  name="$(stack_name "$1")"
  region="$(region_for "$1")"
  aws cloudformation describe-stacks --region "$region" --stack-name "$name" >/dev/null 2>&1 || { info "$name does not exist"; return 0; }
  info "Deleting $name ($region)"
  aws cloudformation delete-stack --region "$region" --stack-name "$name"
  aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$name"
  ok "$name deleted"
}

BACKUP_BUCKET="$(stack_output data BackupBucketName || true)"
TRAIL_BUCKET="$(stack_output foundation TrailBucketName || true)"

delete_stack github
delete_stack monitoring
delete_stack app
delete_stack iam
delete_stack data
delete_stack security
delete_stack network

# Both buckets are retained by CloudFormation; remove them once the trail has stopped writing
delete_stack foundation
delete_stack budget
[[ -n "$TRAIL_BUCKET" && "$TRAIL_BUCKET" != "None" ]] && empty_and_delete_bucket "$TRAIL_BUCKET" || true
[[ -n "$BACKUP_BUCKET" && "$BACKUP_BUCKET" != "None" ]] && empty_and_delete_bucket "$BACKUP_BUCKET" || true

info "Final RDS snapshots kept (delete when no longer needed):"
aws rds describe-db-snapshots --snapshot-type manual \
  --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, '$PROJECT')].[DBSnapshotIdentifier,SnapshotCreateTime]" --output table || true
ok "Environment removed"
