# Sourced by e2e-moto.sh after e2e-pro30e.sh. Must not fire: resources that
# look like waste and are not. Each one has a twin that IS waste (the
# control), found in the same scan, so a quiet look-alike is the check's own
# guard at work and not a check that never ran.
#
# Two scans of the same plant:
#   loose   every threshold at zero (-usage-days 0 -snapshot-age 0
#           -stopped-days 0 -secret-days 0): only what a resource IS keeps a
#           check quiet. The controls must be found here.
#   strict  the thresholds a user gets with no flags (14 / 90 / 7 / 90 days):
#           everything is minutes old, so every usage and age check must stay
#           quiet although two weeks of planted zeros say "idle".
# The controls of unattached-ebs and idle-load-balancer are tagged e2e-age=old
# (the moto shim reads them as 30 days old): their minutes-old twins are
# look-alikes of their own (a volume mid-restore, a load balancer mid-deploy),
# reported at low confidence with no delete that runs.
# Where a check reports a look-alike on purpose (a warm standby, a
# PersistentVolume), the assertion is that no line of its fix can run, and
# that the fix bundle's apply.sh refuses and leaves the resource alone.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro31a.XXXXXX)
  p31() { q --region "$region" "$@"; }
  scan_pro31a() {
    local name=$1
    shift
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -no-history \
      -min-usd 0 -min-log-gib 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json "$@" > "$dir/$name.json" 2> "$dir/$name.err"
  }

  prefix=e2e-pro31a
  account=$(p31 sts get-caller-identity --query Account)
  tags="{Key=e2e-fixture,Value=pro31a}"
  ami=$(p31 ec2 describe-images --owners amazon --query 'Images[0].ImageId')
  vpc=$(p31 ec2 create-vpc --cidr-block 10.103.0.0/16 --query Vpc.VpcId)
  subnet_a=$(p31 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.103.1.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  subnet_b=$(p31 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.103.2.0/24 --availability-zone "${region}b" --query Subnet.SubnetId)
  sg=$(p31 ec2 create-security-group --group-name "$prefix" --description "$prefix" --vpc-id "$vpc" --query GroupId)
  # Graviton and gp3 where it runs, so the type and disk checks have nothing to say.
  run_instance() {
    p31 ec2 run-instances --image-id "$ami" --instance-type t4g.micro --count 1 --subnet-id "$subnet_a" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$1},$tags]" --query 'Instances[0].InstanceId'
  }
  volume() {
    p31 ec2 create-volume --availability-zone "${region}a" --size "$1" --volume-type gp3 \
      --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=$2},$tags${3:+,$3}]" --query VolumeId
  }
  snapshot_of_new_volume() { # name, description: a snapshot whose source volume is gone
    local v s
    v=$(volume 8 "$1-src")
    s=$(p31 ec2 create-snapshot --volume-id "$v" --description "$2" \
      --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=$1},$tags]" --query SnapshotId)
    p31 ec2 delete-volume --volume-id "$v" > /dev/null
    echo "$s"
  }

  # --- old-snapshots (fix: delete-snapshot) --------------------------------
  # Control: a hand-made snapshot of a deleted volume.
  snap_ctl=$(snapshot_of_new_volume "$prefix-snap-ctl" "manual copy before the migration")
  # AWS Backup's recovery point: the vault's lifecycle deletes it, and
  # deleting it by hand breaks the backup plan's restore points.
  snap_backup=$(snapshot_of_new_volume "$prefix-snap-backup" "This snapshot is created by the AWS Backup service.")
  # Data Lifecycle Manager's: its policy expires it on schedule.
  snap_dlm=$(snapshot_of_new_volume "$prefix-snap-dlm" "Created for policy: policy-0e2e31a0000000000 schedule: Daily")
  p31 ec2 create-tags --resources "$snap_dlm" --tags Key=aws:dlm:lifecycle-policy-id,Value=policy-0e2e31a0000000000 > /dev/null
  # The snapshot behind a registered AMI: deleting it breaks every launch.
  ami_src=$(run_instance "$prefix-ami-src")
  image=$(p31 ec2 create-image --instance-id "$ami_src" --name "$prefix-golden" --query ImageId)
  snap_ami=$(p31 ec2 describe-images --image-ids "$image" --query 'Images[0].BlockDeviceMappings[0].Ebs.SnapshotId')

  # --- idle-ip (fix: release-address) --------------------------------------
  read -r eip_ctl_alloc eip_ctl <<< "$(p31 ec2 allocate-address --domain vpc --query '[AllocationId,PublicIp]')"
  read -r eip_used_alloc eip_used <<< "$(p31 ec2 allocate-address --domain vpc --query '[AllocationId,PublicIp]')"
  p31 ec2 associate-address --allocation-id "$eip_used_alloc" --instance-id "$ami_src" > /dev/null

  # --- unattached-ebs (fix: snapshot, delete-volume) -----------------------
  vol_ctl=$(volume 20 "$prefix-vol-ctl" "{Key=e2e-age,Value=old}")
  # The same disk made minutes ago: a restore or a provisioning run leaves a
  # volume "available" until something attaches it.
  vol_new=$(volume 20 "$prefix-vol-new")
  # A PersistentVolume of a running EKS cluster whose StatefulSet is scaled
  # to zero: "available" in EC2, and the cluster still points at it.
  eks=$prefix-eks
  p31 eks create-cluster --name "$eks" --role-arn "arn:aws:iam::$account:role/e2e-eks" \
    --resources-vpc-config "subnetIds=$subnet_a,$subnet_b" > /dev/null
  p31 eks create-nodegroup --cluster-name "$eks" --nodegroup-name "$prefix-ng" --subnets "$subnet_a" "$subnet_b" \
    --node-role "arn:aws:iam::$account:role/e2e-node" > /dev/null
  vol_pv=$(volume 50 "$prefix-vol-pv" "{Key=kubernetes.io/cluster/$eks,Value=owned},{Key=kubernetes.io/created-for/pv/name,Value=pvc-31a},{Key=kubernetes.io/created-for/pvc/name,Value=data-db-0},{Key=kubernetes.io/created-for/pvc/namespace,Value=prod},{Key=ebs.csi.aws.com/cluster,Value=true}")

  # --- stopped-instance (fix: create-image, terminate-instances) -----------
  stopped_ctl=$(run_instance "$prefix-stopped-ctl")
  p31 ec2 stop-instances --instance-ids "$stopped_ctl" > /dev/null
  # An Auto Scaling warm pool keeps its instances stopped on purpose: the
  # group starts them on scale-out, and replaces any that are terminated.
  p31 ec2 create-launch-template --launch-template-name "$prefix-lt" \
    --launch-template-data "{\"ImageId\":\"$ami\",\"InstanceType\":\"t4g.micro\"}" > /dev/null
  p31 autoscaling create-auto-scaling-group --auto-scaling-group-name "$prefix-warm" \
    --launch-template "LaunchTemplateName=$prefix-lt" --min-size 0 --max-size 2 --desired-capacity 1 \
    --vpc-zone-identifier "$subnet_a" --tags "Key=e2e-fixture,Value=pro31a,PropagateAtLaunch=true"
  p31 autoscaling put-warm-pool --auto-scaling-group-name "$prefix-warm" --pool-state Stopped --min-size 1 > /dev/null
  warm=$(p31 autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$prefix-warm" \
    --query 'AutoScalingGroups[0].Instances[0].InstanceId')
  p31 ec2 stop-instances --instance-ids "$warm" > /dev/null

  # --- idle-load-balancer (fix: delete-load-balancer) ----------------------
  target=$(run_instance "$prefix-blue")
  alb() {
    p31 elbv2 create-load-balancer --name "$1" --scheme internal --subnets "$subnet_a" "$subnet_b" \
      --security-groups "$sg" ${2:+--tags "$2"} --query 'LoadBalancers[0].LoadBalancerArn'
  }
  target_group() {
    p31 elbv2 create-target-group --name "$1" --protocol HTTP --port 80 --vpc-id "$vpc" --query 'TargetGroups[0].TargetGroupArn'
  }
  lb_ctl=$(alb "$prefix-lb-ctl" Key=e2e-age,Value=old)
  tg_ctl=$(target_group "$prefix-tg-ctl")
  p31 elbv2 create-listener --load-balancer-arn "$lb_ctl" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$tg_ctl" > /dev/null
  # The same load balancer made minutes ago: mid-deploy it exists before its
  # targets are registered.
  lb_new=$(alb "$prefix-lb-new")
  tg_new=$(target_group "$prefix-tg-new")
  p31 elbv2 create-listener --load-balancer-arn "$lb_new" --protocol HTTP --port 80 \
    --default-actions "Type=forward,TargetGroupArn=$tg_new" > /dev/null
  # Blue/green: blue serves, green is empty until the next deploy registers
  # its targets. One empty target group does not make the load balancer idle.
  lb_bg=$(alb "$prefix-lb-bg")
  tg_blue=$(target_group "$prefix-tg-blue")
  tg_green=$(target_group "$prefix-tg-green")
  p31 elbv2 register-targets --target-group-arn "$tg_blue" --targets "Id=$target" > /dev/null
  p31 elbv2 create-listener --load-balancer-arn "$lb_bg" --protocol HTTP --port 80 \
    --default-actions "Type=forward,ForwardConfig={TargetGroups=[{TargetGroupArn=$tg_blue,Weight=100},{TargetGroupArn=$tg_green,Weight=0}]}" > /dev/null

  # --- nat-no-routes, idle-nat (fix: delete-nat-gateway) -------------------
  nat() {
    local ip
    ip=$(p31 ec2 allocate-address --domain vpc --query AllocationId)
    p31 ec2 create-nat-gateway --subnet-id "$1" --allocation-id "$ip" \
      --tag-specifications "ResourceType=natgateway,Tags=[{Key=Name,Value=$2},$tags]" --query NatGateway.NatGatewayId
  }
  nat_ctl=$(nat "$subnet_a" "$prefix-nat-ctl") # no route: nat-no-routes' control
  # The standby zone's NAT of a warm-standby pair: routed, and silent until
  # a failover. It is the only way out for its subnet.
  nat_standby=$(nat "$subnet_b" "$prefix-nat-standby")
  rt=$(p31 ec2 create-route-table --vpc-id "$vpc" --query RouteTable.RouteTableId)
  p31 ec2 create-route --route-table-id "$rt" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$nat_standby" > /dev/null
  p31 ec2 associate-route-table --route-table-id "$rt" --subnet-id "$subnet_b" > /dev/null
  # nat-no-s3-endpoint: this VPC has the free gateway endpoint already.
  p31 ec2 create-vpc-endpoint --vpc-id "$vpc" --vpc-endpoint-type Gateway --service-name "com.amazonaws.$region.s3" \
    --route-table-ids "$rt" > /dev/null

  # --- idle-endpoint (fix: delete-vpc-endpoints) ---------------------------
  endpoint=$(p31 ec2 create-vpc-endpoint --vpc-id "$vpc" --vpc-endpoint-type Interface --service-name "com.amazonaws.$region.ssm" \
    --subnet-ids "$subnet_a" --security-group-ids "$sg" --query VpcEndpoint.VpcEndpointId)

  # --- unused-secret (fix: delete-secret) ----------------------------------
  secret=$prefix/new-and-unread
  p31 secretsmanager create-secret --name "$secret" --secret-string x > /dev/null

  # --- dynamodb-no-autoscaling, idle-dynamodb (fix: PAY_PER_REQUEST) -------
  table() {
    p31 dynamodb create-table --table-name "$1" --attribute-definitions AttributeName=id,AttributeType=S \
      --key-schema AttributeName=id,KeyType=HASH --provisioned-throughput ReadCapacityUnits=100,WriteCapacityUnits=50 > /dev/null
  }
  table_ctl=$prefix-ddb-ctl       # in use, no auto scaling: dynamodb-no-autoscaling's control
  table_scaled=$prefix-ddb-scaled # in use, auto scaling on both dimensions
  table_new=$prefix-ddb-new       # unused, and minutes old
  table "$table_ctl"
  table "$table_scaled"
  table "$table_new"
  for dimension in ReadCapacityUnits WriteCapacityUnits; do
    p31 application-autoscaling register-scalable-target --service-namespace dynamodb --resource-id "table/$table_scaled" \
      --scalable-dimension "dynamodb:table:$dimension" --min-capacity 5 --max-capacity 100 > /dev/null
  done

  # --- idle-kinesis (fix: delete-stream) -----------------------------------
  stream=$prefix-stream
  p31 kinesis create-stream --stream-name "$stream" --shard-count 1

  # --- idle-rds, idle-rds-replica, rds-multiaz-nonprod ---------------------
  db() { # id, then extra create-db-instance arguments
    local id=$1
    shift
    p31 rds create-db-instance --db-instance-identifier "$id" --db-instance-class db.t4g.small --engine mysql \
      --engine-version 8.4.7 --allocated-storage 20 --storage-type gp3 --master-username e2e \
      --master-user-password e2e-password-1 "$@" > /dev/null
  }
  db_ctl=$prefix-db-ctl # nobody connects: idle-rds' control
  db "$db_ctl" --tags Key=e2e-fixture,Value=pro31a
  # A primary that only replicates: no client connects to it, and its
  # replica serves the readers. Deleting it deletes the data's only writer.
  db_source=$prefix-db-source
  db_reader=$prefix-db-reader
  db "$db_source" --tags Key=e2e-fixture,Value=pro31a
  p31 rds create-db-instance-read-replica --db-instance-identifier "$db_reader" \
    --source-db-instance-identifier "$db_source" --db-instance-class db.t4g.small > /dev/null
  # A DR standby replica: nobody reads from it until the failover. It is
  # reported on purpose (review), and none of its fix may run.
  db_dr_source=$prefix-db-dr-source
  db_dr=$prefix-db-dr
  db "$db_dr_source" --tags Key=e2e-fixture,Value=pro31a
  p31 rds create-db-instance-read-replica --db-instance-identifier "$db_dr" \
    --source-db-instance-identifier "$db_dr_source" --db-instance-class db.t4g.small \
    --tags Key=e2e-fixture,Value=pro31a Key=purpose,Value=dr-standby > /dev/null
  # Multi-AZ: a nonproduction tag is the check's whole case. Production
  # keeps its standby, and a production tag beats a stray nonproduction one.
  db_maz_ctl=$prefix-maz-dev
  db_maz_prod=$prefix-maz-prod
  db_maz_both=$prefix-maz-both
  db "$db_maz_ctl" --multi-az --tags Key=Environment,Value=dev
  db "$db_maz_prod" --multi-az --tags Key=Environment,Value=production
  db "$db_maz_both" --multi-az --tags Key=env,Value=prod Key=stage,Value=test

  python3 - "$dir" "$nat_standby" "$nat_ctl" "$endpoint" "$vpc" "$region" "$lb_bg" "$stream" \
    "$table_ctl" "$table_scaled" "$table_new" \
    "$db_ctl" "$db_source" "$db_reader" "$db_dr_source" "$db_dr" "$db_maz_ctl" "$db_maz_prod" "$db_maz_both" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(directory, nat_standby, nat_ctl, endpoint, vpc, region, lb_bg, stream, table_ctl, table_scaled, table_new,
 db_ctl, db_source, db_reader, db_dr_source, db_dr, db_maz_ctl, db_maz_prod, db_maz_both) = sys.argv[1:]
output = Path(directory)
now = datetime.now(timezone.utc)
# Fifteen daily samples, the newest twelve hours old: both the one-day
# window of the loose scan and the 14 days of the strict one are covered.
stamps = [now - timedelta(hours=12) - timedelta(days=d) for d in range(15)]


def series(metric, value, **dims):
    return [{"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
             "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()]} for at in stamps]


def write(name, points):
    for i in range(0, len(points), 250):
        (output / f"cw-{name}-{i}.json").write_text(json.dumps(points[i:i + 250]))


# Two weeks of zeros for everything a usage check reads: by the numbers
# alone, each of these is idle.
write("nat", series("BytesOutToDestination", 0, NatGatewayId=nat_standby)
      + series("BytesOutToDestination", 0, NatGatewayId=nat_ctl))
write("endpoint", series("BytesProcessed", 0, **{"Endpoint Type": "Interface", "Service Name": f"com.amazonaws.{region}.ssm",
                                                 "VPC Endpoint Id": endpoint, "VPC Id": vpc}))
lb_dim = lb_bg.split(":loadbalancer/", 1)[1]
write("alb", [p for m in ("RequestCount", "HTTP_Redirect_Count", "HTTP_Fixed_Response_Count")
              for p in series(m, 0, LoadBalancer=lb_dim)])
write("kinesis", [p for m in ("IncomingRecords", "GetRecords.Records") for p in series(m, 0, StreamName=stream)])
write("dynamodb", [p for t, used in ((table_ctl, 900), (table_scaled, 900), (table_new, 0))
                   for m in ("ConsumedReadCapacityUnits", "ConsumedWriteCapacityUnits") for p in series(m, used, TableName=t)])
rds = []
for db in (db_ctl, db_source, db_dr):
    rds += series("CPUUtilization", 4.0, DBInstanceIdentifier=db)
    for m in ("DatabaseConnections", "ConnectionAttempts", "IamDbAuthConnectionRequests"):
        rds += series(m, 0, DBInstanceIdentifier=db)
# The serving reader, the standby's source and the Multi-AZ databases are in use.
for db in (db_reader, db_dr_source, db_maz_ctl, db_maz_prod, db_maz_both):
    rds += series("CPUUtilization", 20.0, DBInstanceIdentifier=db) + series("DatabaseConnections", 6, DBInstanceIdentifier=db)
write("rds", rds)
PY
  put_metrics() {
    local batch
    for batch in "$dir"/cw-"$2"-*.json; do
      p31 cloudwatch put-metric-data --namespace "$1" --metric-data "file://$batch" > /dev/null
    done
  }
  put_metrics AWS/NATGateway nat
  put_metrics AWS/PrivateLinkEndpoints endpoint
  put_metrics AWS/ApplicationELB alb
  put_metrics AWS/Kinesis kinesis
  put_metrics AWS/DynamoDB dynamodb
  put_metrics AWS/RDS rds

  scan_pro31a loose -usage-days 0 -snapshot-age 0 -stopped-days 0 -secret-days 0
  scan_pro31a strict

  # The fix bundle of the loose scan: the last line of defence. A reported
  # look-alike's apply.sh must refuse (exit 4, NEEDS A DECISION) when it is
  # run for real, and a control's must be ready to go (--check, exit 0).
  "$BIN" plan -from "$dir/loose.json" -out "$dir/fixes" -license "$KEY" > "$dir/plan.out"
  fix_folder() { # check, resource needle: prints the fix's folder, or nothing
    python3 - "$dir/fixes/plan.json" "$1" "$2" <<'PY'
import json
import sys

path, check, needle = sys.argv[1:]
print(next((f["folder"] for f in json.load(open(path))["fixes"] if f["check"] == check and needle in f["resource"]), ""))
PY
  }
  run_fix() { # label, check, resource needle, then apply.sh's arguments
    local label=$1 folder
    folder=$(fix_folder "$2" "$3")
    shift 3
    if [ -z "$folder" ]; then
      echo none > "$dir/fix-$label.code"
      : > "$dir/fix-$label.out"
      return
    fi
    set +e
    COSTHOUND_CONFIRM=yes "$dir/fixes/$folder/apply.sh" "$@" > "$dir/fix-$label.out" 2>&1
    echo $? > "$dir/fix-$label.code"
    set -e
  }
  run_fix vol-ctl unattached-ebs "$vol_ctl" --check
  run_fix lb-ctl idle-load-balancer "$prefix-lb-ctl" --check
  run_fix vol-new unattached-ebs "$vol_new"
  run_fix lb-new idle-load-balancer "$prefix-lb-new"
  run_fix vol-pv unattached-ebs "$vol_pv"
  run_fix nat-standby idle-nat "$nat_standby"
  run_fix nat-ctl nat-no-routes "$nat_ctl"
  run_fix warm stopped-instance "$warm"
  run_fix db-dr idle-rds-replica "$db_dr"

  # What is still there after those runs, read back from the API.
  {
    echo "vol_pv=$(p31 ec2 describe-volumes --volume-ids "$vol_pv" --query 'Volumes[0].State')"
    echo "vol_new=$(p31 ec2 describe-volumes --volume-ids "$vol_new" --query 'Volumes[0].State')"
    echo "lb_new=$(p31 elbv2 describe-load-balancers --load-balancer-arns "$lb_new" --query 'LoadBalancers[0].State.Code')"
    echo "nat_standby=$(p31 ec2 describe-nat-gateways --nat-gateway-ids "$nat_standby" --query 'NatGateways[0].State')"
    echo "nat_standby_route=$(p31 ec2 describe-route-tables --route-table-ids "$rt" --query "length(RouteTables[0].Routes[?NatGatewayId=='$nat_standby'])")"
    echo "nat_ctl=$(p31 ec2 describe-nat-gateways --nat-gateway-ids "$nat_ctl" --query 'NatGateways[0].State')"
    echo "warm=$(p31 ec2 describe-instances --instance-ids "$warm" --query 'Reservations[0].Instances[0].State.Name')"
    echo "db_dr=$(p31 rds describe-db-instances --db-instance-identifier "$db_dr" --query 'DBInstances[0].DBInstanceStatus')"
    echo "db_source=$(p31 rds describe-db-instances --db-instance-identifier "$db_source" --query 'DBInstances[0].DBInstanceStatus')"
    echo "snap_backup=$(p31 ec2 describe-snapshots --snapshot-ids "$snap_backup" --query 'Snapshots[0].State')"
    echo "snap_dlm=$(p31 ec2 describe-snapshots --snapshot-ids "$snap_dlm" --query 'Snapshots[0].State')"
    echo "snap_ami=$(p31 ec2 describe-snapshots --snapshot-ids "$snap_ami" --query 'Snapshots[0].State')"
    echo "eip_used=$(p31 ec2 describe-addresses --allocation-ids "$eip_used_alloc" --query 'Addresses[0].InstanceId')"
  } > "$dir/kept.txt"

  cat > "$dir/names.json" <<JSON
{"snap_ctl": "$snap_ctl", "snap_backup": "$snap_backup", "snap_dlm": "$snap_dlm", "snap_ami": "$snap_ami",
 "eip_ctl": "$eip_ctl", "eip_used": "$eip_used", "vol_ctl": "$vol_ctl", "vol_pv": "$vol_pv", "vol_new": "$vol_new",
 "stopped_ctl": "$stopped_ctl", "warm": "$warm", "ami_src": "$ami_src", "target": "$target",
 "lb_ctl": "$prefix-lb-ctl", "lb_bg": "$prefix-lb-bg", "lb_new": "$prefix-lb-new",
 "nat_ctl": "$nat_ctl", "nat_standby": "$nat_standby", "vpc": "$vpc", "endpoint": "$endpoint", "secret": "$secret",
 "table_ctl": "$table_ctl", "table_scaled": "$table_scaled", "table_new": "$table_new", "stream": "$stream",
 "db_ctl": "$db_ctl", "db_source": "$db_source", "db_reader": "$db_reader", "db_dr_source": "$db_dr_source", "db_dr": "$db_dr",
 "db_maz_ctl": "$db_maz_ctl", "db_maz_prod": "$db_maz_prod", "db_maz_both": "$db_maz_both"}
JSON

  python3 - "$dir" "$region" "$account" <<'PY'
from pathlib import Path
import json
import sys

directory, region, account = sys.argv[1:]
output = Path(directory)
n = json.loads((output / "names.json").read_text())
assert all(n.values()), ("a planted resource has no ID", n)
runs = {stage: json.loads((output / f"{stage}.json").read_text()) for stage in ("loose", "strict")}
bad = []

for stage, run in runs.items():
    assert (run.get("plan"), run.get("regions"), run.get("account")) == ("team", [region], account), stage
    reads = {c["operation"] for c in (run.get("run") or {}).get("calls", []) if c.get("outcome") == "ok"}
    # A check that could not read its inventory is quiet for the wrong reason.
    required = {"DescribeVolumes", "DescribeSnapshots", "DescribeImages", "DescribeInstances", "DescribeAddresses",
                "DescribeNatGateways", "DescribeRouteTables", "DescribeVpcEndpoints", "DescribeLoadBalancers",
                "DescribeTargetGroups", "DescribeTargetHealth", "DescribeAutoScalingGroups", "ListSecrets", "ListTables",
                "DescribeTable", "DescribeScalableTargets", "ListStreams", "DescribeStreamSummary", "DescribeDBInstances",
                "ListClusters", "GetMetricData"}
    assert required <= reads, (stage, sorted(required - reads))
    waiting = [u for u in run.get("unjudged") or [] if any(v in u for v in n.values())]
    assert not waiting, (stage, "a planted resource went unjudged (no metrics), so its silence proves nothing", waiting)


def found(stage, check, needle):
    """Findings of that check that name the resource anywhere (label, facts, fix)."""
    return [f for f in runs[stage].get("findings") or [] if f.get("check") == check and needle in json.dumps(f)]


def runnable(finding):
    """Fix lines that change something when pasted: not comments, not reads."""
    lines = [l.strip() for l in finding.get("fix") or []]
    return [l for l in lines if l and not l.startswith("#") and " describe-" not in l]


def fires(stage, check, key, armed=True):
    hits = found(stage, check, n[key])
    if len(hits) != 1:
        bad.append(f"{stage}: {check} must report the control {key} ({n[key]}) once, got {len(hits)}: "
                   "without it the look-alike's silence proves nothing")
    elif armed and not runnable(hits[0]):
        bad.append(f"{stage}: the control {key} of {check} must carry a fix that runs: {hits[0].get('fix')}")
    return hits[0] if len(hits) == 1 else {}


def quiet(stage, check, key, why):
    hits = found(stage, check, n[key])
    if hits:
        bad.append(f"{stage}: {check} FIRED on {key} ({n[key]}), {why}: "
                   f"{hits[0].get('confidence')} confidence, fix {hits[0].get('fix')}")


def disarmed(stage, check, key, why, confidence):
    """Reported on purpose, but nothing in it may run and it must not read as certain."""
    hits = found(stage, check, n[key])
    if len(hits) != 1:
        bad.append(f"{stage}: {check} should report {key} ({n[key]}) once for review, got {len(hits)}")
        return {}
    f = hits[0]
    if runnable(f):
        bad.append(f"{stage}: {check} hands out a command that runs for {key} ({n[key]}), {why}: {runnable(f)}")
    if f.get("confidence") not in confidence:
        bad.append(f"{stage}: {check} on {key} must be {' or '.join(confidence)} confidence, {why}: got {f.get('confidence')}")
    return f


def waits(stage, check, key, why):
    """Under a day old: reported at low confidence, priced, and no line of its fix deletes anything."""
    hits = found(stage, check, n[key])
    if len(hits) != 1:
        bad.append(f"{stage}: {check} should report {key} ({n[key]}) once for review, got {len(hits)}")
        return
    f = hits[0]
    cuts = [l for l in runnable(f) if any(d in l for d in ("delete-", "terminate-", "release-", "deregister-"))]
    if cuts:
        bad.append(f"{stage}: {check} hands out a delete that runs for {key} ({n[key]}), {why}: {cuts}")
    if f.get("confidence") != "low" or "created less than a day ago" not in (f.get("why") or ""):
        bad.append(f"{stage}: {check} on {key} must be low confidence and say it is under a day old, {why}: "
                   f"{f.get('confidence')} {f.get('why')!r}")
    if not f.get("priced") or not f.get("monthly_usd"):
        bad.append(f"{stage}: {check} on {key} keeps its price (only the confidence and the delete change): {f.get('monthly_usd')}")


both = ("loose", "strict")

# old-snapshots: owned by a backup service, or behind an AMI.
fires("loose", "old-snapshots", "snap_ctl")
for stage in both:
    quiet(stage, "old-snapshots", "snap_backup", "an AWS Backup recovery point")
    quiet(stage, "old-snapshots", "snap_dlm", "a Data Lifecycle Manager snapshot")
    quiet(stage, "old-snapshots", "snap_ami", "the snapshot behind a registered AMI")
# ... and younger than -snapshot-age (the control is its own look-alike here).
quiet("strict", "old-snapshots", "snap_ctl", "a snapshot made minutes ago (-snapshot-age 90)")

# idle-ip: an address on a running instance.
for stage in both:
    fires(stage, "idle-ip", "eip_ctl")
    quiet(stage, "idle-ip", "eip_used", "an Elastic IP on a running instance")

# unattached-ebs: a PersistentVolume of a live cluster is for review only,
# and so is a volume made minutes ago (mid-restore). The control is a day old.
for stage in both:
    f = fires(stage, "unattached-ebs", "vol_ctl")
    if f and f.get("confidence") != "high":
        bad.append(f"{stage}: the control disk is 30 days old, so high confidence: {f.get('confidence')} {f.get('why')!r}")
    waits(stage, "unattached-ebs", "vol_new", "a volume made minutes ago (it may be mid-restore)")
    f = disarmed(stage, "unattached-ebs", "vol_pv", "a PersistentVolume of a running EKS cluster", ("medium", "low"))
    if f and (f.get("priced") or f.get("monthly_usd")):
        bad.append(f"{stage}: a PersistentVolume of a running cluster must not count as savings: {f.get('monthly_usd')}")

# stopped-instance: a warm pool's stopped instance; and one stopped minutes ago.
fires("loose", "stopped-instance", "stopped_ctl")
for stage in both:
    quiet(stage, "stopped-instance", "warm", "a stopped Auto Scaling warm-pool instance (the group replaces it)")
quiet("strict", "stopped-instance", "stopped_ctl", "an instance stopped minutes ago (-stopped-days 7)")

# idle-load-balancer: blue serves, green waits empty; and one made minutes
# ago may be mid-deploy. The control is a day old.
for stage in both:
    f = fires(stage, "idle-load-balancer", "lb_ctl")
    if f and f.get("confidence") != "high":
        bad.append(f"{stage}: the control load balancer is 30 days old, so high confidence: {f.get('confidence')} {f.get('why')!r}")
    waits(stage, "idle-load-balancer", "lb_new", "a load balancer made minutes ago (its targets may be on the way)")
    quiet(stage, "idle-load-balancer", "lb_bg", "a blue/green load balancer whose green target group is empty")
    # Under a day old it has no full day of metrics to be judged on.
    quiet(stage, "quiet-load-balancer", "lb_bg", "a load balancer made minutes ago")

# NAT gateways: the unrouted one is a day-one review; the routed standby is
# never nat-no-routes', and idle-nat's only at low confidence with no delete.
for stage in both:
    disarmed(stage, "nat-no-routes", "nat_ctl", "a NAT gateway made minutes ago (its routes may be on the way)", ("low",))
    quiet(stage, "nat-no-routes", "nat_standby", "a NAT gateway a route table points at")
    quiet(stage, "nat-no-s3-endpoint", "vpc", "a VPC that has the S3 gateway endpoint")
f = disarmed("loose", "idle-nat", "nat_standby", "its VPC's only routed NAT gateway", ("low",))
if f and (f.get("facts") or {}).get("sole_egress") != "true":
    bad.append(f"loose: idle-nat must mark the standby NAT as the sole egress: {f.get('facts')}")
quiet("strict", "idle-nat", "nat_standby", "a NAT gateway made minutes ago (-usage-days 14)")
quiet("loose", "idle-nat", "nat_ctl", "an unrouted NAT gateway, which nat-no-routes reports")

# Usage checks: two weeks of zeros on a resource that is minutes old.
for check, key in (("idle-endpoint", "endpoint"), ("idle-kinesis", "stream"), ("idle-dynamodb", "table_new")):
    fires("loose", check, key)
    quiet("strict", check, key, "made minutes ago (-usage-days 14), whatever its metrics say")
fires("loose", "unused-secret", "secret")
quiet("strict", "unused-secret", "secret", "a secret made minutes ago (-secret-days 90)")

# dynamodb-no-autoscaling: a table that does scale.
for stage in both:
    fires(stage, "dynamodb-no-autoscaling", "table_ctl")
    quiet(stage, "dynamodb-no-autoscaling", "table_scaled", "a table with auto scaling on reads and writes")
    quiet(stage, "idle-dynamodb", "table_scaled", "a table in use")

# idle-rds: a primary nobody connects to because its replica serves the readers.
fires("loose", "idle-rds", "db_ctl", armed=False)
quiet("strict", "idle-rds", "db_ctl", "a database made minutes ago (-usage-days 14)")
for stage in both:
    quiet(stage, "idle-rds", "db_source", "the source of a read replica")
    for key in ("db_reader", "db_dr", "db_dr_source"):
        quiet(stage, "idle-rds", key, "a replica or its source, which idle-rds never judges")
    quiet(stage, "idle-rds-replica", "db_reader", "a read replica with connections")
# A DR standby replica is a review at most: nothing in it may run.
disarmed("loose", "idle-rds-replica", "db_dr", "a replica kept for promotion looks the same", ("medium", "low"))
quiet("strict", "idle-rds-replica", "db_dr", "a replica made minutes ago (-usage-days 14)")

# rds-multiaz-nonprod: production keeps its standby, and a production tag wins.
for stage in both:
    fires(stage, "rds-multiaz-nonprod", "db_maz_ctl", armed=False)
    quiet(stage, "rds-multiaz-nonprod", "db_maz_prod", "a Multi-AZ database tagged Environment=production")
    quiet(stage, "rds-multiaz-nonprod", "db_maz_both", "tagged env=prod and stage=test: production wins")
    for key in ("db_maz_ctl", "db_maz_prod", "db_maz_both"):
        quiet(stage, "idle-rds", key, "a database with connections")

# The strict scan as a whole: the only findings a default scan may hand a
# runnable delete for in this plant are the three controls no age can excuse
# (the disk and the load balancer are a day old; an Elastic IP has no age).
allowed = {("idle-ip", "eip_ctl"), ("unattached-ebs", "vol_ctl"), ("idle-load-balancer", "lb_ctl")}
destructive = ("delete-", "terminate-", "release-", "deregister-")
for f in runs["strict"].get("findings") or []:
    blob = json.dumps(f)
    keys = [k for k, v in n.items() if k != "vpc" and v in blob]
    cuts = [l for l in runnable(f) if any(d in l for d in destructive)]
    if keys and cuts and not any((f["check"], k) in allowed for k in keys):
        bad.append(f"strict: {f['check']} hands out a destructive command for {keys}: {cuts}")

# The fix bundle. Exit 4 is NEEDS A DECISION: apply.sh changed nothing.
code = lambda label: (output / f"fix-{label}.code").read_text().strip()
out = lambda label: (output / f"fix-{label}.out").read_text()
kept = dict(l.split("=", 1) for l in (output / "kept.txt").read_text().splitlines())
for label, what in (("vol-ctl", "disk"), ("lb-ctl", "load balancer")):
    if code(label) != "0" or "STILL WASTE" not in out(label):
        bad.append(f"bundle: the control {what}'s fix must be ready (--check): exit {code(label)}\n{out(label)[-400:]}")
for label, says in (("vol-pv", "Kubernetes PersistentVolume tags"), ("nat-standby", "route(s) in VPC"),
                    ("nat-ctl", "created less than a day ago"), ("vol-new", "created less than a day ago"),
                    ("lb-new", "created less than a day ago")):
    if code(label) != "4" or "NEEDS A DECISION" not in out(label) or says not in out(label):
        bad.append(f"bundle: apply.sh for {label} must refuse with a decision ({says!r}): exit {code(label)}\n{out(label)[-600:]}")
for label, what in (("warm", "a warm-pool instance"), ("db-dr", "a DR standby replica")):
    if code(label) != "none":
        bad.append(f"bundle: {what} must get no fix script at all: apply.sh exit {code(label)}\n{out(label)[-400:]}")
want_kept = {"vol_pv": "available", "vol_new": "available", "lb_new": "active", "nat_standby": "available", "nat_standby_route": "1", "nat_ctl": "available",
             "warm": "stopped", "db_dr": "available", "db_source": "available", "snap_backup": "completed",
             "snap_dlm": "completed", "snap_ami": "completed", "eip_used": n["ami_src"]}
for key, state in want_kept.items():
    if kept.get(key) != state:
        bad.append(f"after the fix scripts ran, {key} must still be {state!r}: {kept.get(key)!r}")

if bad:
    print("E2E FAIL (pro 12-19a, must not fire):\n  " + "\n  ".join(bad))
    sys.exit(1)
PY
  echo "E2E PASS (pro 12-19a, must not fire): look-alikes quiet or disarmed across old-snapshots, idle-ip, unattached-ebs, stopped-instance, idle-load-balancer, quiet-load-balancer, nat-no-routes, nat-no-s3-endpoint, idle-nat, idle-endpoint, idle-kinesis, idle-dynamodb, dynamodb-no-autoscaling, unused-secret, idle-rds, idle-rds-replica, rds-multiaz-nonprod; every control found; the fix scripts refused the PersistentVolume, both NAT gateways, and the volume and load balancer made minutes ago"
)
