#!/usr/bin/env bash
# Deploys (creates or updates) the Nordvik tenant portal from the CloudFormation templates in infra/.
#
# Usage:
#   scripts/V49_deploy.sh                 # all stacks in dependency order (08 budget, then 00 -> 06)
#   scripts/V49_deploy.sh app monitoring  # only the named stacks
#   scripts/V49_deploy.sh github          # optional GitHub Actions OIDC role (stack 07)
#
# Settings come from config/nordvik.env (see config/nordvik.env.example) or environment variables.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"

require_cli
[[ -n "${ALERT_EMAIL:-}" && "$ALERT_EMAIL" != "you@example.com" ]] || die "Set ALERT_EMAIL in $CONFIG_FILE"
resolve_admin_cidr

# Parameters for each stack - only what differs from the template defaults
stack_parameters() {
  case "$1" in
    foundation)
      echo "ProjectName=$PROJECT AlertEmail=$ALERT_EMAIL BucketSuffix=$BUCKET_SUFFIX EnableCloudTrail=$ENABLE_CLOUDTRAIL" ;;
    budget)
      echo "ProjectName=$PROJECT AlertEmail=$ALERT_EMAIL MonthlyBudgetUsd=$MONTHLY_BUDGET_USD" ;;
    network)
      echo "ProjectName=$PROJECT NatType=$NAT_TYPE NatInstanceType=$NAT_INSTANCE_TYPE" ;;
    security)
      echo "ProjectName=$PROJECT" ;;
    data)
      echo "ProjectName=$PROJECT BucketSuffix=$BUCKET_SUFFIX DbMultiAZ=$DB_MULTI_AZ DbInstanceClass=$DB_INSTANCE_CLASS" \
           "DbBackupRetentionDays=$DB_BACKUP_RETENTION_DAYS" ;;
    iam)
      echo "ProjectName=$PROJECT AdminCidr=$ADMIN_CIDR RequireMfa=$REQUIRE_MFA ConsultantAccountId=$CONSULTANT_ACCOUNT_ID" \
           "ConsultantExternalId=$CONSULTANT_EXTERNAL_ID" ;;
    app)
      echo "ProjectName=$PROJECT AdminCidr=$ADMIN_CIDR AlertEmail=$ALERT_EMAIL InstanceType=$INSTANCE_TYPE" \
           "MinSize=$MIN_SIZE MaxSize=$MAX_SIZE MonthEndMinSize=$MONTH_END_MIN_SIZE" \
           "WordPressVersion=$WORDPRESS_VERSION EnableWaf=$ENABLE_WAF" \
           "CertificateArn=$CERTIFICATE_ARN DomainName=$DOMAIN_NAME" ;;
    monitoring)
      # Passed explicitly: "cloudformation deploy" keeps a stack's previous parameter values,
      # so a changed template default alone would never reach an existing stack.
      echo "ProjectName=$PROJECT DbFreeMemoryThresholdBytes=${DB_FREE_MEMORY_THRESHOLD_BYTES:-67108864}" ;;
    github)
      echo "ProjectName=$PROJECT GitHubOwner=$GITHUB_OWNER GitHubRepo=$GITHUB_REPO CreateOidcProvider=$CREATE_OIDC_PROVIDER" \
           "GitHubOwnerId=$GITHUB_OWNER_ID GitHubRepoId=$GITHUB_REPO_ID" ;;
  esac
}

deploy_stack() {
  local key="$1" template name
  template="$INFRA_DIR/$(template_for "$key")" || die "Unknown stack: $key"
  name="$(stack_name "$key")"
  info "Deploying $name ($(basename "$template")) in $(region_for "$key")"

  # A stack whose first creation failed is stuck in ROLLBACK_COMPLETE and cannot be updated - remove it first
  local status
  status="$(aws cloudformation describe-stacks --region "$(region_for "$key")" --stack-name "$name" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
  if [[ "$status" == "ROLLBACK_COMPLETE" ]]; then
    warn "$name is in ROLLBACK_COMPLETE after a failed first create - deleting it before retrying"
    aws cloudformation delete-stack --region "$(region_for "$key")" --stack-name "$name"
    aws cloudformation wait stack-delete-complete --region "$(region_for "$key")" --stack-name "$name"
  fi

  # The backup bucket has DeletionPolicy Retain, so a failed first create of the data stack leaves it
  # behind and the next attempt fails with "already exists". Remove it only if it is empty.
  if [[ "$key" == "data" && ( -z "$status" || "$status" == "ROLLBACK_COMPLETE" ) ]]; then
    local bucket="$PROJECT-backup-$BUCKET_SUFFIX" objects
    if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
      objects="$(aws s3api list-object-versions --bucket "$bucket" --no-paginate --max-keys 1 \
        --query 'length(not_null(Versions, `[]`))' --output text 2>/dev/null || echo 1)"
      if [[ "$objects" == "0" ]]; then
        warn "Removing empty bucket $bucket left behind by an earlier failed attempt"
        aws s3api delete-bucket --bucket "$bucket"
      else
        die "Bucket $bucket already exists and is not empty - change BUCKET_SUFFIX or empty it first"
      fi
    fi
  fi

  # shellcheck disable=SC2046
  aws cloudformation deploy \
    --region "$(region_for "$key")" \
    --stack-name "$name" \
    --template-file "$template" \
    --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset \
    --parameter-overrides $(stack_parameters "$key") \
    --tags Project="$PROJECT" Company="Nordvik Fastigheter AB" Owner=03timnor ManagedBy=CloudFormation Stack="$key"
  ok "$name is up to date"
}

if [[ $# -gt 0 ]]; then
  STACKS=("$@")
else
  STACKS=("${STACK_ORDER[@]}")
fi

info "Region: $AWS_REGION   Project: $PROJECT   Admin network: $ADMIN_CIDR"
for key in "${STACKS[@]}"; do
  deploy_stack "$key"
done

echo
ok "Deployment finished"
PORTAL_URL="$(stack_output app PortalUrl || true)"
[[ -n "$PORTAL_URL" && "$PORTAL_URL" != "None" ]] && info "Portal:     $PORTAL_URL"
DASHBOARD="$(stack_output monitoring DashboardUrl || true)"
[[ -n "$DASHBOARD" && "$DASHBOARD" != "None" ]] && info "Dashboard:  $DASHBOARD"
info "Remember to confirm the SNS subscription e-mail sent to $ALERT_EMAIL"
info "Verify the environment with: scripts/V49_verify.sh"
