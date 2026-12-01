#!/usr/bin/env bash
# Changes the administrative network everywhere it is enforced:
#   - ALB listener rules for /wp-admin and /wp-login.php   (stack app)
#   - IAM trust policy of the IT operations role           (stack iam)
#   - IAM deny of Session Manager / Run Command outside it  (stack iam)
#
# Lab:        scripts/V49_set-admin-cidr.sh                    (your current public IP/32)
# Handover:   scripts/V49_set-admin-cidr.sh 198.51.100.0/24    (Nordvik office network)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

if [[ $# -ge 1 ]]; then
  ADMIN_CIDR="$1"
else
  ADMIN_CIDR="$(detect_admin_cidr)" || die "Could not detect your public IP - pass a CIDR as argument"
fi
[[ "$ADMIN_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "Not a valid IPv4 CIDR: $ADMIN_CIDR"

info "Setting the administrative network to $ADMIN_CIDR"
export ADMIN_CIDR
bash "$(dirname "$0")/V49_deploy.sh" iam app

# Keep the config file in sync so the next full deploy does not revert the change
if [[ -f "$CONFIG_FILE" ]]; then
  if grep -q '^ADMIN_CIDR=' "$CONFIG_FILE"; then
    sed -i.bak "s|^ADMIN_CIDR=.*|ADMIN_CIDR=$ADMIN_CIDR|" "$CONFIG_FILE" && rm -f "$CONFIG_FILE.bak"
  else
    echo "ADMIN_CIDR=$ADMIN_CIDR" >> "$CONFIG_FILE"
  fi
  ok "Updated ADMIN_CIDR in ${CONFIG_FILE#"$ROOT_DIR"/}"
fi
