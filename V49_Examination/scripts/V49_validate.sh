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
  # The budget template targets us-east-1 (see V49_08-budget.yaml); everything else eu-north-1
  mapfile -t REGIONAL < <(find "$INFRA_DIR" -name '*.yaml' ! -name 'V49_08-budget.yaml' | sort)
  if cfn-lint --regions "$AWS_REGION" -- "${REGIONAL[@]}" \
     && cfn-lint --regions "$BUDGET_REGION" -- "$INFRA_DIR/V49_08-budget.yaml"; then
    ok "cfn-lint passed"
  else
    ERRORS=$((ERRORS + 1))
  fi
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
  # -x/-P follow "source" of V49_lib.sh; info/style notes are shown but do not fail the build
  if shellcheck -x -P SCRIPTDIR --severity=warning "$ROOT_DIR"/scripts/*.sh; then
    ok "shellcheck passed"
  else
    ERRORS=$((ERRORS + 1))
  fi
else
  warn "shellcheck not installed - skipped"
fi

for script in "$ROOT_DIR"/scripts/*.sh; do
  bash -n "$script" || { fail "syntax error in $script"; ERRORS=$((ERRORS + 1)); }
done

if [[ "$ERRORS" -eq 0 ]]; then
  ok "All validations passed"
else
  die "$ERRORS validation step(s) failed"
fi
