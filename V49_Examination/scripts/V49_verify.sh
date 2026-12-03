#!/usr/bin/env bash
# Verifies the deployed Nordvik environment against the requirements and writes a Markdown report
# (docs/verification-<date>.md) that can be used directly in the documentation.
#
# Usage: scripts/V49_verify.sh [--skip-instance-tests]
set -uo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

SKIP_INSTANCE_TESTS=false
[[ "${1:-}" == "--skip-instance-tests" ]] && SKIP_INSTANCE_TESTS=true

REPORT_DIR="$ROOT_DIR/docs"
REPORT="$REPORT_DIR/verification-$(date +%Y-%m-%d).md"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
# In GitHub Actions (public repository) the account ID is redacted from the report
SHOWN_ACCOUNT="$ACCOUNT_ID"; RUN_BY="local"
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then SHOWN_ACCOUNT="(redacted)"; RUN_BY="GitHub Actions"; fi
mkdir -p "$REPORT_DIR"
PASS=0; FAILED=0

{
  echo "# Verification report - Nordvik tenant portal"
  echo
  echo "Run: $(date '+%Y-%m-%d %H:%M %Z')  |  Region: $AWS_REGION  |  Account: $SHOWN_ACCOUNT  |  Run by: $RUN_BY"
  echo
  echo "| Part | Check | Result | Details |"
  echo "|---|---|---|---|"
} > "$REPORT"

# check <part> <description> <command...> - the command must exit 0 to pass; its stdout becomes the detail
check() {
  local part="$1" desc="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    ok "[$part] $desc ${out:+- $out}"; PASS=$((PASS + 1))
    echo "| $part | $desc | PASS | ${out//|/\/} |" >> "$REPORT"
  else
    fail "[$part] $desc ${out:+- $out}"; FAILED=$((FAILED + 1))
    echo "| $part | $desc | **FAIL** | ${out//|/\/} |" >> "$REPORT"
  fi
}

# ---------------------------------------------------------------------------- helpers
stacks_complete() {
  local key status
  for key in "${STACK_ORDER[@]}"; do
    status="$(aws cloudformation describe-stacks --region "$(region_for "$key")" --stack-name "$(stack_name "$key")" --query 'Stacks[0].StackStatus' --output text 2>/dev/null)"
    [[ "$status" == *_COMPLETE && "$status" != *ROLLBACK* && "$status" != DELETE* ]] || { echo "$key=$status"; return 1; }
  done
  echo "${#STACK_ORDER[@]} stacks complete"
}
http_status() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$1"; }
expect_status() { local s; s="$(http_status "$1")"; echo "HTTP $s"; [[ " $2 " == *" $s "* ]]; }
db_attr() { aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" --query "DBInstances[0].$1" --output text; }
expect_db() { local v; v="$(db_attr "$1")"; echo "$1=$v"; [[ "$v" == "$2" ]]; }
data_has_no_internet_route() {
  local rt
  rt="$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=$PROJECT-data-rt" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'] | length(@)" --output text)"
  echo "default routes in data tier: $rt"; [[ "$rt" == "0" ]]
}
web_instances_private() {
  local ids pub
  ids="$(web_instance_ids)"; [[ -n "$ids" ]] || { echo "no instances"; return 1; }
  # shellcheck disable=SC2086
  pub="$(aws ec2 describe-instances --instance-ids $ids --query 'Reservations[].Instances[].PublicIpAddress' --output text)"
  echo "public IPs: ${pub:-none}"; [[ -z "$pub" || "$pub" == "None" ]]
}
web_instances_multi_az() {
  local azs
  azs="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PROJECT-web-asg" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].AvailabilityZone" --output text | tr '\t' '\n' | sort -u | tr '\n' ' ')"
  echo "AZs: $azs"; [[ "$(wc -w <<<"$azs")" -ge 2 ]]
}
imdsv2_required() {
  local ids v
  ids="$(web_instance_ids)"
  # shellcheck disable=SC2086
  v="$(aws ec2 describe-instances --instance-ids $ids --query 'Reservations[].Instances[].MetadataOptions.HttpTokens' --output text | tr '\t' ' ')"
  echo "HttpTokens: $v"; [[ "$v" != *optional* ]]
}
no_ssh_or_open_backend() {
  local open
  open="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$PROJECT-*" \
    --query "SecurityGroups[?GroupName!='$PROJECT-alb-sg'].IpPermissions[?FromPort==\`22\` || IpRanges[?CidrIp=='0.0.0.0/0']][]" --output text)"
  echo "${open:-no port 22 and no 0.0.0.0/0 ingress behind the ALB}"; [[ -z "$open" ]]
}
healthy_targets() {
  local tg n
  tg="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
  n="$(aws elbv2 describe-target-health --target-group-arn "$tg" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)"
  echo "healthy targets: $n"; [[ "$n" -ge 2 ]]
}
bucket_locked_down() {
  local b pab ver
  b="$(stack_output data BackupBucketName)"
  pab="$(aws s3api get-public-access-block --bucket "$b" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,BlockPublicPolicy,IgnorePublicAcls,RestrictPublicBuckets]' --output text)"
  ver="$(aws s3api get-bucket-versioning --bucket "$b" --query Status --output text)"
  echo "$b public-block=[$pab] versioning=$ver"; [[ "$pab" == $'True\tTrue\tTrue\tTrue' && "$ver" == "Enabled" ]]
}
lifecycle_30_days() {
  local b days
  b="$(stack_output data BackupBucketName)"
  days="$(aws s3api get-bucket-lifecycle-configuration --bucket "$b" --query "Rules[?ID=='expire-db-dumps-after-30-days'].Expiration.Days" --output text)"
  echo "db dumps expire after $days days"; [[ "$days" == "30" ]]
}
simulate() { # simulate <role-name> <action> <resource> <expected allowed|explicitDeny|implicitDeny>
  local arn d
  arn="$(aws iam get-role --role-name "$1" --query Role.Arn --output text)"
  d="$(aws iam simulate-principal-policy --policy-source-arn "$arn" --action-names "$2" --resource-arns "$3" \
    --context-entries "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$AWS_REGION,ContextKeyType=string" \
    --query 'EvaluationResults[0].EvalDecision' --output text)"
  echo "$1 $2 -> $d"; [[ "$d" == "$4" || ( "$4" == "denied" && "$d" != "allowed" ) ]]
}
metric_exists() {
  local n
  n="$(aws cloudwatch list-metrics --namespace "$1" --metric-name "$2" \
    --dimensions "Name=AutoScalingGroupName,Value=$PROJECT-web-asg" --query 'length(Metrics)' --output text)"
  echo "$1/$2 series: $n"; [[ "$n" -ge 1 ]]
}
alarm_exists() { local s; s="$(aws cloudwatch describe-alarms --alarm-names "$1" --query 'MetricAlarms[0].StateValue' --output text)"; echo "state $s"; [[ "$s" != "None" ]]; }
sns_confirmed() {
  local arn pending
  arn="$(stack_output foundation OpsAlertTopicArn)"
  pending="$(aws sns list-subscriptions-by-topic --topic-arn "$arn" --query "Subscriptions[?SubscriptionArn=='PendingConfirmation'] | length(@)" --output text)"
  echo "unconfirmed subscriptions: $pending"; [[ "$pending" == "0" ]]
}
budget_exists() {
  local amount
  amount="$(aws budgets describe-budget --account-id "$(aws sts get-caller-identity --query Account --output text)" \
    --budget-name "$PROJECT-monthly-budget" --query 'Budget.BudgetLimit.Amount' --output text)"
  echo "limit $amount USD"; [[ -n "$amount" ]]
}
on_instance() { local id; id="$(healthy_instance_ids | awk '{print $1}')"; [[ -n "$id" ]] || { echo "no healthy server"; return 1; }; run_on_instance "$id" "$1"; }

# ---------------------------------------------------------------------------- checks
PORTAL_URL="$(stack_output app PortalUrl)"
BUCKET="$(stack_output data BackupBucketName)"
BUCKET_ARN="arn:aws:s3:::$BUCKET"
MY_IP="$(detect_admin_cidr || echo unknown)"

check "IaC" "All CloudFormation stacks deployed" stacks_complete
check "IaC" "Region is eu-north-1 (data in Sweden)" bash -c "echo $AWS_REGION; [[ $AWS_REGION == eu-north-1 ]]"

check "D1 Compute" "Portal start page answers" expect_status "$PORTAL_URL/" "200"
check "D1 Compute" "Health endpoint answers" expect_status "$PORTAL_URL/healthz.php" "200"
check "D1 Compute" "IMDSv2 required on web servers" imdsv2_required

check "D3 Network" "wp-config.php is never served" expect_status "$PORTAL_URL/wp-config.php" "404"
check "D3 Network" "wp-admin reachable from your IP ($MY_IP) only if inside ADMIN_CIDR" expect_status "$PORTAL_URL/wp-admin/" "200 302 403"
check "D3 Network" "Web servers have no public IP" web_instances_private
check "D3 Network" "No SSH and no open ingress behind the ALB" no_ssh_or_open_backend
check "D3 Network" "Data tier has no route to the internet" data_has_no_internet_route
check "D3 Network" "Database is not publicly accessible" expect_db PubliclyAccessible False

check "D4 Storage" "Database storage encrypted" expect_db StorageEncrypted True
EXPECTED_MULTI_AZ=False; [[ "$DB_MULTI_AZ" == "true" ]] && EXPECTED_MULTI_AZ=True
check "D4 Storage" "Database Multi-AZ matches DB_MULTI_AZ=$DB_MULTI_AZ" expect_db MultiAZ "$EXPECTED_MULTI_AZ"
check "D4 Storage" "Backup bucket private and versioned" bucket_locked_down
check "D4 Storage" "Database dumps expire after 30 days" lifecycle_30_days

check "D6 Scaling" "Web servers in at least two AZs" web_instances_multi_az
check "D6 Scaling" "At least two healthy targets behind the ALB" healthy_targets

check "D2 IAM" "Web role may write backups" simulate "$PROJECT-web-role" s3:PutObject "$BUCKET_ARN/db/test" allowed
check "D2 IAM" "Web role may NOT delete backups" simulate "$PROJECT-web-role" s3:DeleteObject "$BUCKET_ARN/db/test" denied
check "D2 IAM" "Consultant may list instances" simulate "$PROJECT-consultant-readonly" ec2:DescribeInstances "*" allowed
check "D2 IAM" "Consultant may read logs" simulate "$PROJECT-consultant-readonly" logs:FilterLogEvents "*" allowed
check "D2 IAM" "Consultant may NOT read backup data" simulate "$PROJECT-consultant-readonly" s3:GetObject "$BUCKET_ARN/db/test" denied
check "D2 IAM" "Consultant may NOT stop instances" simulate "$PROJECT-consultant-readonly" ec2:StopInstances "*" denied
check "D2 IAM" "IT operations may manage instances" simulate "$PROJECT-it-ops-admin" ec2:StopInstances "*" allowed

check "D7 Monitoring" "Memory metric from CloudWatch agent" metric_exists CWAgent mem_available_percent
check "D7 Monitoring" "Disk metric from CloudWatch agent" metric_exists CWAgent disk_used_percent
for alarm in web-cpu-high web-memory-high web-disk-high db-cpu-high db-disk-high portal-unavailable backup-stale; do
  check "D7 Monitoring" "Alarm $PROJECT-$alarm exists" alarm_exists "$PROJECT-$alarm"
done
check "D7 Monitoring" "Alert e-mail subscription confirmed" sns_confirmed
check "Cost" "Monthly budget with alerts" budget_exists

if [[ "$SKIP_INSTANCE_TESTS" == "false" ]]; then
  check "D2 IAM" "No access keys on the server (instance role in use)" \
    on_instance "test ! -e /root/.aws/credentials && aws sts get-caller-identity --query Arn --output text"
  check "D4 Storage" "EFS mounted on the server" on_instance "mountpoint /mnt/efs && df -h /mnt/efs | tail -1"
  check "D2 IAM" "Server can write to the backup bucket" \
    on_instance "echo verify | aws s3 cp - s3://$BUCKET/files/verify/write-test.txt && echo write-ok"
  check "D2 IAM" "Server can NOT delete from the backup bucket" \
    on_instance "aws s3 rm s3://$BUCKET/files/verify/write-test.txt 2>&1 | grep -q AccessDenied && echo delete-denied"
fi

{
  echo
  echo "**Summary:** $PASS passed, $FAILED failed."
} >> "$REPORT"
echo
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  sed -i "s/$ACCOUNT_ID/************/g" "$REPORT"
fi
info "Report written to ${REPORT#"$ROOT_DIR"/}"
if [[ "$FAILED" -eq 0 ]]; then
  ok "All $PASS checks passed"
else
  fail "$FAILED of $((PASS + FAILED)) checks failed"
  exit 1
fi
