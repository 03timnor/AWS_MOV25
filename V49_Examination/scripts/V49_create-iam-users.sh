#!/usr/bin/env bash
# Creates the people who use the environment and places them in the right group.
# Users get no permissions of their own - the group only allows assuming the matching role
# (nordvik-it-ops-admin or nordvik-consultant-readonly), which requires MFA.
#
# Usage:
#   scripts/V49_create-iam-users.sh it-ops anna.lind erik.berg sara.nyberg
#   scripts/V49_create-iam-users.sh consultant consultant.extern
#
# Each user gets a one-time console password that must be changed at first sign-in.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

[[ $# -ge 2 ]] || die "Usage: $0 <it-ops|consultant> <username> [username...]"
case "$1" in
  it-ops)     GROUP="$PROJECT-it-ops" ;;
  consultant) GROUP="$PROJECT-consultants" ;;
  *) die "Group must be it-ops or consultant" ;;
esac
shift

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

# Account-wide password policy (applies to all IAM users in the account)
aws iam update-account-password-policy \
  --minimum-password-length 14 --require-symbols --require-numbers \
  --require-uppercase-characters --require-lowercase-characters \
  --allow-users-to-change-password --password-reuse-prevention 5 --max-password-age 90
ok "Account password policy set (14+ characters, 90 days)"

for user in "$@"; do
  if aws iam get-user --user-name "$user" >/dev/null 2>&1; then
    warn "$user already exists - only adding to $GROUP"
  else
    aws iam create-user --user-name "$user" --path "/$PROJECT/" \
      --tags Key=Project,Value="$PROJECT" Key=Group,Value="$GROUP" >/dev/null
    password="$(openssl rand -hex 8)Aa1!"
    aws iam create-login-profile --user-name "$user" --password "$password" --password-reset-required >/dev/null
    ok "Created $user - one-time password: $password"
  fi
  aws iam add-user-to-group --user-name "$user" --group-name "$GROUP"
  ok "$user is a member of $GROUP"
done

echo
info "Console sign-in:  https://$ACCOUNT_ID.signin.aws.amazon.com/console"
info "Each user must: 1) change password  2) add an MFA device (IAM > Security credentials)"
info "Then switch role: $(stack_output iam "$([[ $GROUP == *it-ops ]] && echo ItOpsSwitchRoleUrl || echo ConsultantSwitchRoleUrl)")"
