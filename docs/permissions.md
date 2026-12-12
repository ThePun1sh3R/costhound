# Permissions and safety

## Give it access

costhound uses the credentials already on your machine and sends only read calls: the binary refuses anything else, whatever your role allows. A permission you leave out skips that one check, and the report lists it under "Couldn't check". Nothing gets installed in your account, and no vendor gets a role in it.

### AWS

Fastest: open **AWS CloudShell** in the AWS console, run the [install command](install.md#linux-macos-and-aws-cloudshell), then `costhound`. It uses your console login.

On your own machine, give it a read-only policy of its own:

```
curl -fsSLO https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/iam-policy.json
aws iam create-policy --policy-name costhound-readonly --policy-document file://iam-policy.json
aws iam attach-role-policy --role-name <your-role> --policy-arn arn:aws:iam::<account-id>:policy/costhound-readonly
costhound -check -profile <your-profile>
costhound -profile <your-profile>
```

`-check` reads one thing per service and prints OK, NOTE or FIX for each, with no findings and no license needed; a FIX line for a denied read names the policy file to add (a FIX for the login or for a `-regions` name says what to correct instead).

- An IAM user instead of a role: `aws iam attach-user-policy --user-name <user> --policy-arn …`. With IAM Identity Center (SSO): add `iam-policy.json` as the inline policy of a permission set, then `aws sso login --profile <your-profile>`.
- Every check (the official release, with or without a key): also attach [`iam-policy-pro-services.json`](../iam-policy-pro-services.json). AWS caps one policy at 6,144 characters, so some reads live in this second one.
- Three kinds of read cost a little, billed by AWS to the scanned account: CloudWatch GetMetricData ($0.01 per 1,000 metrics in US East), usually one to seven Cost Explorer requests per scan ($0.01 each; more only when results run to extra pages; see [plans](plans.md#plans-and-checks)), and the per-bucket S3 reads (S3 request prices, fractions of a cent per 1,000; under a cent for most accounts). `-no-cost-explorer` skips the Cost Explorer requests.
- Whole AWS Organization (Team): see [organization permissions](#aws-organizations-team).

### Azure and Google Cloud (preview, every plan)

- [Azure access and setup](azure.md#2-least-privilege-access)
- [Google Cloud access and setup](gcp.md#2-least-privilege-access)

## Permissions

costhound needs read-only access. Use the minimal policy in [`iam-policy.json`](../iam-policy.json). It grants no API whose job is to return object data, secret values, VPN tunnel keys, Direct Connect BGP keys, user data or log contents. Its last statement works only through EC2's AMI reference check (`aws:CalledVia ec2-images.amazonaws.com`): EC2 can look at launch templates, SSM parameters and Image Builder recipes for costhound, but costhound can't read them itself. costhound reads Route 53 records only to match health checks, and keeps only the health check IDs.

For the checks covering underused Savings Plans and Reserved Instances and data-transfer charges (Cost Explorer), non-production Spot candidates, Comprehend endpoints, EMR previous-generation instances, EMR Serverless, Neptune Analytics, Keyspaces, RDS Proxies, DAX, Redshift snapshots and WAFv2 web ACLs, attach [`iam-policy-pro-services.json`](../iam-policy-pro-services.json) alongside the base policy. AWS limits each managed policy to 6,144 characters. Keyspaces listings use `cassandra:Select` scoped to AWS system keyspaces. Spot pricing uses `ec2:DescribeSpotPriceHistory`, and EKS node group capacity and tags use `eks:DescribeNodegroup`. WAF asks each service that can sit behind a regional web ACL for its own list permission, so the policy also carries `elasticloadbalancing:DescribeWebACLAssociation`, `elasticloadbalancing:ListProxyWafAssociations`, `appsync:ListResourcesForWebACL`, `cognito-idp:ListResourcesForWebACL`, `apprunner:ListAssociatedServicesForWebAcl`, `ec2:DescribeVerifiedAccessInstanceWebAclAssociations`, `bedrock-agentcore:GatewayListResourcesForWebACL` and `amplify:ListResourcesForWebACL`; without one of them a regional web ACL stays unjudged instead of being reported as unused.

The supplemental policy also supports the Fargate ECS off-hours check. It uses `ecs:DescribeClusters` to read cluster tags and `application-autoscaling:DescribeScheduledActions` to check for existing schedules.
The base and strict policies grant `ce:GetAnomalyMonitors` and `ce:GetAnomalies` for the Pro `cost-anomalies` check. Use `-no-cost-explorer` to skip Cost Explorer requests and their charges.

The supplemental policy also supports the Team Fargate ECS off-hours check. It uses `ecs:DescribeClusters` to read cluster tags and `application-autoscaling:DescribeScheduledActions` to check for existing schedules.

```sh
aws iam create-policy --policy-name costhound-pro-services --policy-document file://iam-policy-pro-services.json
```

To keep even settings that can hold secrets away from costhound (see [Safety](#safety)), use [`iam-policy-strict.json`](../iam-policy-strict.json) instead of the base policy. It omits `lambda:ListFunctions`, `lambda:ListEventSourceMappings`, `elasticmapreduce:DescribeCluster`, `elasticmapreduce:ListSteps`, `emr-serverless:GetApplication`, `ecs:DescribeServices`, `ecs:DescribeTaskDefinition`, `bedrock:GetKnowledgeBase`, `transfer:DescribeServer`, `dms:DescribeReplicationInstances`, `dms:DescribeReplicationTasks`, `dms:DescribeReplicationConfigs`, `dms:DescribeReplications`, `elasticloadbalancing:DescribeListeners`, `elasticloadbalancing:DescribeRules`, `ec2:DescribeSpotFleetRequests`, `apprunner:DescribeService` and API Gateway's stage reads. The Lambda x86, Lambda errors, Lambda timeouts, API Gateway cache, idle EMR, idle ECS services, Fargate sizing, Transfer and DMS checks then list what they couldn't read; Lambda provisioned concurrency may miss idle configs and goes unpriced; an Application Load Balancer with no targets is medium, since its listeners can't be read; orphan alarms on Lambda functions aren't reported; a Spot Fleet's detailed-monitoring finding stays unresolved while that call is denied; idle OpenSearch Serverless collections don't name their Bedrock knowledge base, and idle App Runner services can be reported without a price.

For the supplemental permissions in strict mode, attach [`iam-policy-strict-pro-services.json`](../iam-policy-strict-pro-services.json). The EMR Serverless check needs the application configuration omitted in strict mode.

```sh
aws iam create-policy --policy-name costhound-readonly-strict --policy-document file://iam-policy-strict.json
aws iam create-policy --policy-name costhound-pro-services-strict --policy-document file://iam-policy-strict-pro-services.json
```

For `-creators` (Pro), also attach [`iam-policy-creators.json`](../iam-policy-creators.json). Its one permission, `cloudtrail:LookupEvents`, reads your account's audit log, so it lives in its own policy.

### AWS Organizations (Team)

For an AWS Organization, deploy [`deploy/costhound-readonly-role.yaml`](../deploy/costhound-readonly-role.yaml) to every account with one CloudFormation StackSet (instructions inside), then run `costhound -org` from the management account or a delegated administrator account. Cost Optimization Hub's advice for every account needs the management account or the hub's own delegated administrator.

### Missing permissions

If a permission is missing, costhound skips only that check and lists what it couldn't read at the end of the report. Without `tag:GetResources`, findings outside EC2, Secrets Manager, API Gateway stages, Global Accelerator, EMR Serverless and Neptune Analytics show no owner, and don't count as unowned.

## Safety

- **Read-only, enforced.** costhound calls only read APIs (`Describe`, `List`, `Get`, `Head`, `BatchGet`, `Lookup` and `Search`, plus `sts:AssumeRole` for `-org` scans), and refuses any other call inside the binary before it is sent. It also refuses the reads that return secret values or data (`GetSecretValue`, `GetObject`, `GetLogEvents`, `GetParameter`, `DescribeVpnConnections`, `DescribeVirtualInterfaces` and the like), whatever your permissions allow.
- **Settings that can hold secrets are dropped on arrival.** A few describe calls the checks need also answer with settings where people sometimes paste passwords: Lambda `ListFunctions` (environment variables, and a container image's command), API Gateway `GetStages` (stage variables), EC2 `DescribeSpotFleetRequests` (a Spot Fleet launch specification's user data; costhound keeps only the request ID and state), and on Pro plans EMR `DescribeCluster` (configurations) and `ListSteps` (step arguments), Lambda `ListEventSourceMappings` (event filters), ECS `DescribeServices` (a Service Connect log driver's options, such as a Splunk token), `DescribeTaskDefinition` (container environment variables) and Bedrock `GetKnowledgeBase` (a vector store's connection string and database user; costhound keeps only the knowledge base's ID, name and OpenSearch Serverless collection). DMS reads can include Kerberos configuration, replication settings and failure messages. Load balancer `DescribeListeners` and `DescribeRules` answer with OIDC login settings and fixed response bodies: costhound keeps only each action's type. Transfer `DescribeServer` can include custom identity provider URLs and login banners. EMR Serverless `GetApplication` returns runtime configuration, which costhound discards. App Runner `DescribeService` can include runtime environment variables and build configuration. Costhound keeps only the instance memory and auto scaling configuration ARN. costhound drops those settings as each answer arrives: they are never stored, printed, logged or sent, and tests plant a secret in each to prove it. With `iam-policy-strict.json`, AWS refuses those calls, so nothing comes back at all.
- **CloudTrail only when you ask.** With `-creators` (Pro), costhound reads CloudTrail's event history, your account's audit log, for findings with no owner tag, to name who created each resource, and for empty hosted zones, to leave out the ones made in the last 24 hours (CreateHostedZone, zone IDs only). It keeps the creating event's name, date and caller, and drops the rest of each event as it arrives (request parameters, source IP addresses, access keys). The creator sits next to "no owner tag" and never counts as an owner. Without the flag, costhound refuses `LookupEvents` itself. With `-creators`, saved runs hold people's names; `-redact` hides them.
- **Every run says what it did.** The report lists each AWS call it made (`run` in `-json`), and its run ID is in every request's user agent, so your own CloudTrail can confirm it: the text report gives the `aws cloudtrail lookup-events` command, which should print `[]`.
- **The fix commands, and the Pro fix bundles, are for you to review and run** (or pick in `costhound apply`, which lists them and asks twice before running any script). Where AWS allows a backup, a destructive fix starts with one (a snapshot before deleting a volume, an AMI before terminating an instance, a 30-day recovery window before deleting a secret). Commands never overwrite existing lifecycle rules.
- **It only reports what's yours.** Snapshots and AMIs are read with the owner set to your own account, and costhound drops anything another account owns.
- **It knows what's in use.** It never reports snapshots behind any of your AMIs (including deprecated and disabled ones), or snapshots managed by AWS Backup or Data Lifecycle Manager.
- **Reports stay on your machine by default.** No telemetry, no account, no server. With a Slack webhook, Team sends a summary to the webhook you supply.
