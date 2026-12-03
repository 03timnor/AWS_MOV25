# Verification report - Nordvik tenant portal

Run: 2026-12-03 12:02 UTC  |  Region: eu-north-1  |  Account: (redacted)  |  Run by: GitHub Actions

| Part | Check | Result | Details |
|---|---|---|---|
| IaC | All CloudFormation stacks deployed | PASS | 8 stacks complete |
| IaC | Region is eu-north-1 (data in Sweden) | PASS | eu-north-1 |
| D1 Compute | Portal start page answers | PASS | HTTP 200 |
| D1 Compute | Health endpoint answers | PASS | HTTP 200 |
| D1 Compute | IMDSv2 required on web servers | PASS | HttpTokens: required required |
| D3 Network | wp-config.php is never served | PASS | HTTP 404 |
| D3 Network | wp-admin reachable from your IP (57.154.6.6/32) only if inside ADMIN_CIDR | PASS | HTTP 403 |
| D3 Network | Web servers have no public IP | PASS | public IPs: none |
| D3 Network | No SSH and no open ingress behind the ALB | PASS | no port 22 and no 0.0.0.0/0 ingress behind the ALB |
| D3 Network | Data tier has no route to the internet | PASS | default routes in data tier: 0 |
| D3 Network | Database is not publicly accessible | PASS | PubliclyAccessible=False |
| D4 Storage | Database storage encrypted | PASS | StorageEncrypted=True |
| D4 Storage | Database Multi-AZ matches DB_MULTI_AZ=true | PASS | MultiAZ=True |
| D4 Storage | Backup bucket private and versioned | PASS | nordvik-backup-03timnor-01 public-block=[True	True	True	True] versioning=Enabled |
| D4 Storage | Database dumps expire after 30 days | PASS | db dumps expire after 30 days |
| D6 Scaling | Web servers in at least two AZs | PASS | AZs: eu-north-1a eu-north-1b  |
| D6 Scaling | At least two healthy targets behind the ALB | PASS | healthy targets: 2 |
| D2 IAM | Web role may write backups | PASS | nordvik-web-role s3:PutObject -> allowed |
| D2 IAM | Web role may NOT delete backups | PASS | nordvik-web-role s3:DeleteObject -> explicitDeny |
| D2 IAM | Consultant may list instances | PASS | nordvik-consultant-readonly ec2:DescribeInstances -> allowed |
| D2 IAM | Consultant may read logs | PASS | nordvik-consultant-readonly logs:FilterLogEvents -> allowed |
| D2 IAM | Consultant may NOT read backup data | PASS | nordvik-consultant-readonly s3:GetObject -> explicitDeny |
| D2 IAM | Consultant may NOT stop instances | PASS | nordvik-consultant-readonly ec2:StopInstances -> implicitDeny |
| D2 IAM | IT operations may manage instances | PASS | nordvik-it-ops-admin ec2:StopInstances -> allowed |
| D7 Monitoring | Memory metric from CloudWatch agent | PASS | CWAgent/mem_available_percent series: 25 |
| D7 Monitoring | Disk metric from CloudWatch agent | PASS | CWAgent/disk_used_percent series: 61 |
| D7 Monitoring | Alarm nordvik-web-cpu-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-web-memory-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-web-disk-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-db-cpu-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-db-disk-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-portal-unavailable exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-backup-stale exists | PASS | state ALARM |
| D7 Monitoring | Alert e-mail subscription confirmed | PASS | unconfirmed subscriptions: 0 |
| Cost | Monthly budget with alerts | PASS | limit 120.0 USD |
| D2 IAM | No access keys on the server (instance role in use) | PASS | arn:aws:sts::************:assumed-role/nordvik-web-role/i-08627fbc6a5057247
	 |
| D4 Storage | EFS mounted on the server | PASS | /mnt/efs is a mountpoint
127.0.0.1:/     8.0E     0  8.0E   0% /mnt/efs
	 |
| D2 IAM | Server can write to the backup bucket | PASS | write-ok
	 |
| D2 IAM | Server can NOT delete from the backup bucket | PASS | delete-denied
	 |

**Summary:** 39 passed, 0 failed.
