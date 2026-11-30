#!/usr/bin/env bash
# Removes the whole Nordvik environment (reverse dependency order) to stop all costs.
# The RDS instance leaves a final snapshot (DeletionPolicy: Snapshot) - delete it manually if not needed.
# The backup bucket is retained by CloudFormation and is emptied and deleted here.
#
# Usage: scripts/V49_destroy.sh [--yes] [--keep-github] [--delete-snapshots]
#   --yes               no interactive confirmation (used by GitHub Actions)
#   --keep-github       keep stack 07 (the GitHub deploy role) - required when run from GitHub Actions,
#                       since a role cannot delete itself while it is being used
#   --delete-snapshots  also delete the final RDS snapshot(s) (otherwise they are kept and cost storage)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASSUME_YES=false; KEEP_GITHUB=false; DELETE_SNAPSHOTS=false
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=true ;;
    --keep-github) KEEP_GITHUB=true ;;
    --delete-snapshots) DELETE_SNAPSHOTS=true ;;
    *) die "Unknown option: $arg" ;;
  esac
done

if [[ "$ASSUME_YES" != "true" ]]; then
  warn "This deletes ALL Nordvik stacks in $AWS_REGION and the budget in $BUDGET_REGION, including the backup bucket."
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

# IAM groups cannot be deleted while they have members. The users themselves are kept
# (they were created by V49_create-iam-users.sh, not by CloudFormation).
empty_iam_groups() {
  local group user
  for group in "$PROJECT-it-ops" "$PROJECT-consultants"; do
    aws iam get-group --group-name "$group" >/dev/null 2>&1 || continue
    for user in $(aws iam get-group --group-name "$group" --query 'Users[].UserName' --output text); do
      aws iam remove-user-from-group --group-name "$group" --user-name "$user"
      info "Removed $user from $group (the user still exists)"
    done
  done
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

if [[ "$KEEP_GITHUB" == "true" ]]; then
  info "Keeping $(stack_name github) (GitHub deploy role)"
else
  delete_stack github
fi
delete_stack monitoring
delete_stack app
empty_iam_groups
delete_stack iam
delete_stack data
delete_stack security
delete_stack network

# Both buckets are retained by CloudFormation; remove them once the trail has stopped writing
delete_stack foundation
delete_stack budget
[[ -n "$TRAIL_BUCKET" && "$TRAIL_BUCKET" != "None" ]] && empty_and_delete_bucket "$TRAIL_BUCKET" || true
[[ -n "$BACKUP_BUCKET" && "$BACKUP_BUCKET" != "None" ]] && empty_and_delete_bucket "$BACKUP_BUCKET" || true

SNAPSHOTS="$(aws rds describe-db-snapshots --snapshot-type manual \
  --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, '$PROJECT')].DBSnapshotIdentifier" --output text || true)"
if [[ -n "$SNAPSHOTS" && "$SNAPSHOTS" != "None" ]]; then
  if [[ "$DELETE_SNAPSHOTS" == "true" ]]; then
    for snapshot in $SNAPSHOTS; do
      aws rds delete-db-snapshot --db-snapshot-identifier "$snapshot" >/dev/null
      ok "Deleted RDS snapshot $snapshot"
    done
  else
    info "Final RDS snapshot(s) kept - delete when no longer needed (or rerun with --delete-snapshots):"
    printf '  %s\n' $SNAPSHOTS
  fi
fi
ok "Environment removed"
