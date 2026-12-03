#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables here are used by the scripts that source this file
# Shared helpers for the Nordvik deployment scripts. Sourced, not executed.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA_DIR="$ROOT_DIR/infra"
CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/config/nordvik.env}"

# Load settings: config file first, then environment variables win (used by GitHub Actions)
if [[ -f "$CONFIG_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  set +a
fi

AWS_REGION="${AWS_REGION:-eu-north-1}"
PROJECT="${PROJECT:-nordvik}"
BUCKET_SUFFIX="${BUCKET_SUFFIX:-03timnor-01}"
MONTHLY_BUDGET_USD="${MONTHLY_BUDGET_USD:-120}"
ENABLE_CLOUDTRAIL="${ENABLE_CLOUDTRAIL:-true}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
MIN_SIZE="${MIN_SIZE:-2}"
MAX_SIZE="${MAX_SIZE:-6}"
MONTH_END_MIN_SIZE="${MONTH_END_MIN_SIZE:-4}"
WORDPRESS_VERSION="${WORDPRESS_VERSION:-latest}"
DB_MULTI_AZ="${DB_MULTI_AZ:-true}"
DB_INSTANCE_CLASS="${DB_INSTANCE_CLASS:-db.t4g.micro}"
DB_BACKUP_RETENTION_DAYS="${DB_BACKUP_RETENTION_DAYS:-1}"
NAT_TYPE="${NAT_TYPE:-Instance}"
NAT_INSTANCE_TYPE="${NAT_INSTANCE_TYPE:-t4g.micro}"
ENABLE_WAF="${ENABLE_WAF:-false}"
REQUIRE_MFA="${REQUIRE_MFA:-true}"
CERTIFICATE_ARN="${CERTIFICATE_ARN:-}"
DOMAIN_NAME="${DOMAIN_NAME:-}"
CONSULTANT_ACCOUNT_ID="${CONSULTANT_ACCOUNT_ID:-}"
CONSULTANT_EXTERNAL_ID="${CONSULTANT_EXTERNAL_ID:-}"
GITHUB_OWNER="${GITHUB_OWNER:-03timnor}"
GITHUB_REPO="${GITHUB_REPO:-AWS_MOV25}"
GITHUB_OWNER_ID="${GITHUB_OWNER_ID:-318544287}"
GITHUB_REPO_ID="${GITHUB_REPO_ID:-1418507376}"
CREATE_OIDC_PROVIDER="${CREATE_OIDC_PROVIDER:-true}"
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

# Stack order matters: later stacks import outputs from earlier ones
# budget is account-wide and lives in us-east-1 (the only region with AWS::Budgets::Budget)
STACK_ORDER=(budget foundation network security data iam app monitoring)
BUDGET_REGION=us-east-1

template_for() {
  case "$1" in
    foundation) echo V49_00-foundation.yaml ;;
    network)    echo V49_01-network.yaml ;;
    security)   echo V49_02-security.yaml ;;
    data)       echo V49_03-data.yaml ;;
    iam)        echo V49_04-iam.yaml ;;
    app)        echo V49_05-app.yaml ;;
    monitoring) echo V49_06-monitoring.yaml ;;
    github)     echo V49_07-github-oidc.yaml ;;
    budget)     echo V49_08-budget.yaml ;;
    *) return 1 ;;
  esac
}

info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
fail()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*"; }
die()   { fail "$*"; exit 1; }

stack_name() { echo "$PROJECT-$1"; }

# Region each stack is deployed to
region_for() { if [[ "$1" == "budget" ]]; then echo "$BUDGET_REGION"; else echo "$AWS_REGION"; fi; }

# stack_output <stack-key> <OutputKey>
stack_output() {
  aws cloudformation describe-stacks --stack-name "$(stack_name "$1")" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text 2>/dev/null
}

# Detect the caller's public IP for the lab admin CIDR
detect_admin_cidr() {
  local ip
  ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')" || return 1
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  echo "$ip/32"
}

resolve_admin_cidr() {
  if [[ -z "${ADMIN_CIDR:-}" ]]; then
    ADMIN_CIDR="$(detect_admin_cidr)" || die "Could not detect your public IP - set ADMIN_CIDR in $CONFIG_FILE"
    info "ADMIN_CIDR not set - using your current public IP: $ADMIN_CIDR"
  fi
  export ADMIN_CIDR
}

require_cli() {
  command -v aws >/dev/null || die "AWS CLI v2 is required"
  aws sts get-caller-identity >/dev/null 2>&1 || die "No valid AWS credentials (run aws configure / aws sso login)"
}

# Web server instance IDs that are InService in the Auto Scaling group
web_instance_ids() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PROJECT-web-asg" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text
}

# Web servers that are healthy behind the load balancer. Auto Scaling reports a server as InService as soon
# as it starts, before the bootstrap has finished; a healthy target has finished it (EFS mounted, WordPress up).
# Tests that run commands on a server use this, so they never pick a half-built one.
healthy_instance_ids() {
  local tg
  tg="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text
}

# run_on_instance <instance-id> <shell script> - runs via SSM Run Command and prints the output.
# The script is base64-encoded so quotes, pipes and $ survive the trip unchanged.
run_on_instance() {
  local id="$1" encoded command_id status=Pending
  encoded="$(printf '%s\n' "$2" | base64 | tr -d '\n')"
  command_id="$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --comment "nordvik script" --parameters "commands=[\"echo $encoded | base64 -d | bash\"]" \
    --query Command.CommandId --output text)"
  for _ in $(seq 1 60); do
    sleep 5
    status="$(aws ssm get-command-invocation --command-id "$command_id" --instance-id "$id" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$status" in Success|Failed|Cancelled|TimedOut) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$command_id" --instance-id "$id" \
    --query '[StandardOutputContent, StandardErrorContent]' --output text
  [[ "$status" == "Success" ]]
}
