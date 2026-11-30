#!/usr/bin/env bash
# Static checks before deploying: cfn-lint (if installed), CloudFormation syntax validation
# against the AWS API, and shellcheck for the scripts. Used locally and by GitHub Actions.
#
# Usage: scripts/V49_validate.sh [--offline]   (--offline skips the AWS API validation)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"

OFFLINE=false
[[ "${1:-}" == "--offline" ]] && OFFLINE=true
ERRORS=0

if command -v cfn-lint >/dev/null; then
  info "cfn-lint"
  cfn-lint --regions eu-north-1 -- "$INFRA_DIR"/*.yaml && ok "cfn-lint passed" || ERRORS=$((ERRORS + 1))
else
  warn "cfn-lint not installed (pip install cfn-lint) - skipped"
fi

if [[ "$OFFLINE" == "false" ]]; then
  for template in "$INFRA_DIR"/*.yaml; do
    if aws cloudformation validate-template --region "$AWS_REGION" --template-body "file://$template" >/dev/null; then
      ok "valid: $(basename "$template")"
    else
      fail "invalid: $(basename "$template")"; ERRORS=$((ERRORS + 1))
    fi
  done
fi

if command -v shellcheck >/dev/null; then
  info "shellcheck"
  shellcheck -x "$ROOT_DIR"/scripts/*.sh && ok "shellcheck passed" || ERRORS=$((ERRORS + 1))
else
  warn "shellcheck not installed - skipped"
fi

for script in "$ROOT_DIR"/scripts/*.sh; do
  bash -n "$script" || { fail "syntax error in $script"; ERRORS=$((ERRORS + 1)); }
done

[[ "$ERRORS" -eq 0 ]] && ok "All validations passed" || die "$ERRORS validation step(s) failed"
