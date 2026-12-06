# Sourced by e2e-moto.sh after e2e-pro30d.sh. Six AWS findings and their fixes.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro30e.XXXXXX)
  p30() { q --region "$region" "$@"; }
  scan_pro30e() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -no-history -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  prefix=e2e-pro30e
  account=$(p30 sts get-caller-identity --query Account)
  aurora=$prefix-aurora
  writer=$prefix-writer
  eks=$prefix-eks
  table=$prefix-ddb
  ecs_cluster=$prefix-ecs
  ecs_service=$prefix-service
  emr=$prefix-emr
  emr_serverless=$prefix-emr-serverless

  # Aurora Serverless v2 at a 0.5 ACU floor, with a single writer.
  p30 rds create-db-cluster --db-cluster-identifier "$aurora" --engine aurora-mysql \
    --engine-version 8.0.mysql_aurora.3.08.0 --master-username e2e --master-user-password e2e-password-1 \
    --serverless-v2-scaling-configuration MinCapacity=0.5,MaxCapacity=4 > /dev/null
  p30 rds create-db-instance --db-instance-identifier "$writer" --db-cluster-identifier "$aurora" \
    --engine aurora-mysql --db-instance-class db.serverless > /dev/null

  # EKS must be alone in its VPC. The check looks for any EC2 instance there.
  eks_vpc=$(p30 ec2 create-vpc --cidr-block 10.97.0.0/16 --query Vpc.VpcId)
  eks_a=$(p30 ec2 create-subnet --vpc-id "$eks_vpc" --cidr-block 10.97.1.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  eks_b=$(p30 ec2 create-subnet --vpc-id "$eks_vpc" --cidr-block 10.97.2.0/24 --availability-zone "${region}b" --query Subnet.SubnetId)
  p30 eks create-cluster --name "$eks" --role-arn "arn:aws:iam::$account:role/e2e-eks" \
    --resources-vpc-config "subnetIds=$eks_a,$eks_b" > /dev/null

  p30 dynamodb create-table --table-name "$table" \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --provisioned-throughput ReadCapacityUnits=50,WriteCapacityUnits=50 > /dev/null

  vpc=$(p30 ec2 create-vpc --cidr-block 10.98.0.0/16 --query Vpc.VpcId)
  subnet_a=$(p30 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.98.1.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  subnet_b=$(p30 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.98.2.0/24 --availability-zone "${region}b" --query Subnet.SubnetId)
  sg=$(p30 ec2 create-security-group --group-name "$prefix" --description "$prefix" --vpc-id "$vpc" --query GroupId)
  alb=$(p30 elbv2 create-load-balancer --name "$prefix-alb" --scheme internal --subnets "$subnet_a" "$subnet_b" \
    --security-groups "$sg" --query 'LoadBalancers[0].LoadBalancerArn')
  target=$(p30 elbv2 create-target-group --name "$prefix-target" --protocol HTTP --port 80 --target-type ip \
    --vpc-id "$vpc" --query 'TargetGroups[0].TargetGroupArn')
  p30 elbv2 create-listener --load-balancer-arn "$alb" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$target" > /dev/null
  p30 ecs create-cluster --cluster-name "$ecs_cluster" > /dev/null
  p30 ecs register-task-definition --family "$prefix-task" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 1024 --memory 2048 --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true,"portMappings":[{"containerPort":80}]}]' > /dev/null
  p30 ecs create-service --cluster "$ecs_cluster" --service-name "$ecs_service" --task-definition "$prefix-task" \
    --desired-count 1 --launch-type FARGATE --scheduling-strategy REPLICA \
    --network-configuration "awsvpcConfiguration={subnets=[$subnet_a],securityGroups=[$sg]}" \
    --load-balancers "targetGroupArn=$target,containerName=app,containerPort=80" > /dev/null

  p30 iam create-role --role-name "$prefix-emr-service" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"elasticmapreduce.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p30 iam create-role --role-name "$prefix-emr-ec2" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p30 iam create-instance-profile --instance-profile-name "$prefix-emr-ec2" > /dev/null
  p30 iam add-role-to-instance-profile --instance-profile-name "$prefix-emr-ec2" --role-name "$prefix-emr-ec2" > /dev/null
  emr_id=$(p30 emr create-cluster --name "$emr" --release-label emr-7.0.0 --applications Name=Spark \
    --instance-groups '[{"InstanceGroupType":"MASTER","InstanceType":"m5.xlarge","InstanceCount":1}]' \
    --service-role "$prefix-emr-service" --ec2-attributes "InstanceProfile=$prefix-emr-ec2,SubnetId=$subnet_a" \
    --no-auto-terminate --query ClusterId)

  app_id=$(p30 emr-serverless create-application --name "$emr_serverless" --release-label emr-7.9.0 --type SPARK \
    --initial-capacity '{"DRIVER":{"workerCount":1,"workerConfiguration":{"cpu":"2 vCPU","memory":"4 GB","disk":"30 GB"}}}' \
    --auto-stop-configuration enabled=false --query applicationId)
  p30 emr-serverless start-application --application-id "$app_id" > /dev/null

  python3 - "$dir" "$writer" "$table" "$alb" "$target" "$emr_id" "$app_id" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

directory, writer, table, alb, target, emr_id, app_id = sys.argv[1:]
output = Path(directory)
now = datetime.now(timezone.utc)
hour = timedelta(hours=1)
day = timedelta(days=1)
hour_end = now.replace(minute=0, second=0, microsecond=0)
day_end = hour_end.replace(hour=0)


def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()]}


def write(name, points):
    (output / (name + ".json")).write_text(json.dumps(points))


# Three weeks of hourly connections and capacity. The writer is idle by
# night and busy by day, so the cluster is a pause candidate, not an idle DB.
connections, capacity = [], []
for offset in range(21 * 24, 0, -1):
    at = hour_end - offset * hour
    connections.append(point("DatabaseConnections", int(8 <= at.hour < 20), at, DBInstanceIdentifier=writer))
    capacity.append(point("ServerlessDatabaseCapacity", 0.5, at, DBInstanceIdentifier=writer))
write("aurora-connections", connections)
write("aurora-capacity", capacity)
# Changing the minimum alone does not clear the finding. Report a real pause
# in the latest observed hour after setting the minimum to zero.
write("aurora-paused", [point("ServerlessDatabaseCapacity", 0, hour_end - hour, DBInstanceIdentifier=writer)])

# DynamoDB uses a rolling day. Both capacity series must report explicitly.
write("dynamodb", [point(metric, 0, now - 12 * hour, TableName=table)
                   for metric in ("ConsumedReadCapacityUnits", "ConsumedWriteCapacityUnits")])

# ECS and EMR Serverless use full UTC days. Include today's points for a
# scan crossing midnight. The test only reads one full day (-usage-days 0).
days = (day_end - day, day_end)
# Moto's CloudWatch dimension sort can preserve the input order. Match the
# TargetGroup, LoadBalancer order in inventory.ecsTargetQueries.
lb_dims = {"TargetGroup": target.split(":", 5)[-1], "LoadBalancer": alb.split(":loadbalancer/", 1)[1]}
write("alb", [point(metric, value, at, **lb_dims) for at in days
              for metric, value in (("RequestCount", 0), ("HealthyHostCount", 1))])
write("emr-serverless", [point("TotalWorkerCount", 1, at + timedelta(minutes=minute), ApplicationId=app_id,
                               WorkerType="Spark_Driver", CapacityAllocationType="PreInitCapacity")
                         for at in days for minute in range(30)])

# EMR classic needs five-minute IsIdle observations across the rolling day
# and a separate HDFS reading. Leave one recent slot for a busy observation.
slot = now.replace(minute=now.minute // 5 * 5, second=0, microsecond=0)
write("emr", [point("IsIdle", 1, slot - timedelta(minutes=5 * interval), JobFlowId=emr_id)
              for interval in range(2, 302)]
      + [point("HDFSUtilization", 0, now - 12 * hour, JobFlowId=emr_id)])
write("emr-busy", [point("IsIdle", 0, slot - timedelta(minutes=5), JobFlowId=emr_id)])
PY

  put_metrics() { p30 cloudwatch put-metric-data --namespace "$1" --metric-data "file://$dir/$2.json" > /dev/null; }
  put_metrics AWS/RDS aurora-connections
  put_metrics AWS/RDS aurora-capacity
  put_metrics AWS/DynamoDB dynamodb
  put_metrics AWS/ApplicationELB alb
  put_metrics AWS/ElasticMapReduce emr
  put_metrics AWS/EMRServerless emr-serverless

  assert_findings() {
    python3 - "$dir" "$1" "$region" "$account" "$aurora" "$eks" "$table" \
      "$ecs_service ($ecs_cluster)" "$emr_id ($emr)" "$emr_serverless" <<'PY'
from pathlib import Path
import json
import sys

directory, stage, region, account, aurora, eks, table, ecs, emr, emr_serverless = sys.argv[1:]
output = Path(directory)
run = json.loads((output / f"{stage}.json").read_text())
assert (run.get("plan"), run.get("regions"), run.get("account")) == ("team", [region], account)
reads = {c["operation"] for c in (run.get("run") or {}).get("calls", []) if c.get("outcome") == "ok"}
required = {"DescribeDBClusters", "DescribeDBInstances", "ListNodegroups", "ListFargateProfiles", "ListCapabilities",
            "DescribeTable", "DescribeServices", "DescribeCluster", "ListSteps", "ListApplications", "GetMetricData"}
assert required <= reads, (stage, required - reads, run.get("skipped"))

fixtures = {"aurora-serverless-pause": aurora, "empty-eks-cluster": eks, "idle-dynamodb": table,
            "idle-ecs-service": ecs, "idle-emr": emr, "idle-emr-serverless-app": emr_serverless}
findings = run.get("findings") or []
for check, resource in fixtures.items():
    matches = [f for f in findings if (f.get("check"), f.get("resource"), f.get("region")) == (check, resource, region)]
    if stage == "before":
        assert len(matches) == 1 and matches[0].get("id"), (check, resource, matches, run.get("skipped"), run.get("unjudged"))
        (output / (check + ".id")).write_text(matches[0]["id"])
    else:
        original_id = (output / (check + ".id")).read_text()
        assert not matches and not any(f.get("id") == original_id for f in findings), (check, resource, matches)
PY
  }

  scan_pro30e before
  assert_findings before

  p30 rds modify-db-cluster --db-cluster-identifier "$aurora" \
    --serverless-v2-scaling-configuration MinCapacity=0,MaxCapacity=4,SecondsUntilAutoPause=300 > /dev/null
  put_metrics AWS/RDS aurora-paused
  p30 eks create-nodegroup --cluster-name "$eks" --nodegroup-name "$prefix-ng" --subnets "$eks_a" "$eks_b" \
    --node-role "arn:aws:iam::$account:role/e2e-node" > /dev/null
  p30 dynamodb update-table --table-name "$table" --billing-mode PAY_PER_REQUEST > /dev/null
  p30 ecs update-service --cluster "$ecs_cluster" --service "$ecs_service" --desired-count 0 > /dev/null
  put_metrics AWS/ElasticMapReduce emr-busy
  p30 emr-serverless stop-application --application-id "$app_id" > /dev/null

  scan_pro30e fixed
  assert_findings fixed
  echo "E2E PASS (pro 12-03e): aurora-serverless-pause, empty-eks-cluster, idle-dynamodb, idle-ecs-service, idle-emr, idle-emr-serverless-app"
)
