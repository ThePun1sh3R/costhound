#!/usr/bin/env bash
# Scale probe (opt-in, not part of make test or make e2e): seed moto, a local
# AWS emulator, with a few hundred resources in three regions, run one scan and
# print what it took: wall time, peak memory, API calls per service and
# operation, GetMetricData calls and metrics requested, findings.
# docs/dev/scale.md has the numbers of the last run and what they mean.
#
# It never touches real AWS: every call goes to 127.0.0.1 with dummy
# credentials and no AWS config files, and Cost Explorer is switched off.
# The scan runs with no license key and an empty home, config and cache
# folder, so the numbers don't depend on the machine.
#
# Needs: python3, bin/costhound (make build), the e2e's moto venv.
#   SCALE_PORT    moto port (default 5701)
#   SCALE_FACTOR  multiplies every resource count (default 1); run it with 1
#                 and 2 and compare the call tables to see what grows per resource
#   SCALE_VENV    venv with moto[server] (default .e2e/venv, made on first use)
#   SCALE_OUT     where the report, call table and logs go (default .e2e/scale)
set -euo pipefail
cd "$(dirname "$0")/.."

PORT=${SCALE_PORT:-5701}
FACTOR=${SCALE_FACTOR:-1}
VENV=${SCALE_VENV:-.e2e/venv}
OUT=${SCALE_OUT:-.e2e/scale}
BIN=bin/costhound
REGIONS=us-east-1,eu-west-1,eu-north-1

[ -x "$BIN" ] || { echo "build first: make build" >&2; exit 1; }
if [ ! -x "$VENV/bin/moto_server" ]; then
  python3 -m venv "$VENV"
  "$VENV/bin/pip" install -q "moto[server]==5.2.5"  # the e2e's pin
fi
mkdir -p "$OUT"
rm -f "$OUT/metrics.count"
# The scan's home, config and cache: a fresh folder made here and the only
# thing the exit trap deletes, so no SCALE_OUT value can point it elsewhere.
SCAN_HOME=$(mktemp -d "$OUT/scan-home.XXXXXX")
trap 'rm -rf -- "$SCAN_HOME"' EXIT

# A server already on the port would be seeded and scanned in place of ours.
if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
  echo "port $PORT is in use: stop what listens there or set SCALE_PORT" >&2; exit 1
fi

# Nothing below may read the machine's AWS setup, and no per-service endpoint
# from the caller's shell may send a call anywhere but the one set here.
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN AWS_IGNORE_CONFIGURED_ENDPOINT_URLS
for v in $(compgen -e | grep '^AWS_ENDPOINT_URL_' || true); do unset "$v"; done
export AWS_ACCESS_KEY_ID=testing AWS_SECRET_ACCESS_KEY=testing AWS_DEFAULT_REGION=us-east-1 AWS_REGION=us-east-1 \
  AWS_ENDPOINT_URL=http://127.0.0.1:$PORT AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER="" \
  AWS_EC2_METADATA_DISABLED=true

# Moto, with two changes: everything it creates looks 120 days old (so the
# age gates of the checks pass and the usage reads happen), and it counts the
# metrics each GetMetricData call asks for (AWS bills by that number).
"$VENV/bin/python" - "$PORT" "$OUT/metrics.count" > "$OUT/moto.log" 2>&1 <<'PYMOTO' &
import gzip
import importlib
import json
import sys
from datetime import timedelta

from botocore.parsers import RpcV2CBORParser
from botocore.serialize import RpcV2CBORSerializer
from botocore.session import get_session
from moto.core import utils as core_utils
from moto.moto_server.werkzeug_app import DomainDispatcherApplication
from moto.server import main
from werkzeug.wrappers import Request, Response

real_utcnow = core_utils.utcnow
def old_utcnow():
    return real_utcnow() - timedelta(days=120)
for name in ("moto.ec2.models.elastic_block_store", "moto.ec2.models.instances", "moto.ec2.models.nat_gateways",
             "moto.logs.models", "moto.rds.models", "moto.elbv2.models", "moto.s3.models", "moto.dynamodb.models.table",
             "moto.awslambda.models"):
    module = importlib.import_module(name)
    if hasattr(module, "utcnow"):
        module.utcnow = old_utcnow

# The Go SDK talks to CloudWatch in Smithy RPC v2 CBOR, which this moto answers
# with 404. Answer the three reads the scan makes here: no alarms, no listed
# metrics, and for GetMetricData one complete, empty series per query (an
# account whose resources did nothing), counting the metrics asked for.
count_file = sys.argv[2]
cw_model = get_session().get_service_model("cloudwatch")
cw_parser, cw_serializer = RpcV2CBORParser(), RpcV2CBORSerializer()
cw_path = "/service/GraniteServiceVersion20100801/operation/"
dispatch = DomainDispatcherApplication.__call__
def scale_dispatch(self, environ, start_response):
    request = Request(environ)
    if request.path.startswith(cw_path) and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor":
        operation = request.path.removeprefix(cw_path)
        data = request.get_data()
        if request.content_encoding == "gzip":
            data = gzip.decompress(data)
        params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(data)) if data else {}
        result = None
        if operation == "GetMetricData":
            queries = params.get("MetricDataQueries", [])
            names = [q.get("MetricStat", {}).get("Metric", {}) for q in queries]
            with open(count_file, "a") as f:
                f.write(json.dumps([f"{m.get('Namespace')} {m.get('MetricName')}" for m in names]) + "\n")
            result = {"MetricDataResults": [
                {"Id": q.get("Id"), "Label": q.get("Id"), "Values": [], "Timestamps": [], "StatusCode": "Complete"}
                for q in queries]}
        elif operation == "ListMetrics":
            result = {"Metrics": []}
        elif operation == "DescribeAlarms":
            result = {"MetricAlarms": [], "CompositeAlarms": []}
        if result is not None:
            body = cw_serializer._serialize_body_params(result, cw_model.operation_model(operation).output_shape)
            return Response(body, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)
    return dispatch(self, environ, start_response)
DomainDispatcherApplication.__call__ = scale_dispatch

main(["-H", "127.0.0.1", "-p", sys.argv[1]])
PYMOTO
MOTO=$!
trap 'kill $MOTO 2>/dev/null; wait $MOTO 2>/dev/null || true; rm -rf -- "$SCAN_HOME"' EXIT
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$PORT/moto-api/" && break; sleep 0.25; done
curl -s -o /dev/null "http://127.0.0.1:$PORT/moto-api/" && kill -0 "$MOTO" 2>/dev/null \
  || { echo "moto did not start: see $OUT/moto.log" >&2; exit 1; }

echo "seeding moto (factor $FACTOR)..."
"$VENV/bin/python" - "$PORT" "$FACTOR" "$REGIONS" <<'PYSEED'
import io
import sys
import zipfile

import boto3

port, factor, regions = sys.argv[1], int(sys.argv[2]), sys.argv[3].split(",")
endpoint = f"http://127.0.0.1:{port}"
def client(service, region):
    return boto3.client(service, region_name=region, endpoint_url=endpoint,
                        aws_access_key_id="testing", aws_secret_access_key="testing")

code = io.BytesIO()
with zipfile.ZipFile(code, "w") as z:
    z.writestr("index.py", "def handler(event, context):\n    return 1\n")
role = client("iam", "us-east-1").create_role(
    RoleName="scale-lambda", AssumeRolePolicyDocument="{}")["Role"]["Arn"]

total = {}
def made(kind, n=1):
    total[kind] = total.get(kind, 0) + n

for region in regions:
    ec2, logs, elb = client("ec2", region), client("logs", region), client("elbv2", region)
    rds, s3, ddb, lam = client("rds", region), client("s3", region), client("dynamodb", region), client("lambda", region)
    ami = ec2.describe_images(Owners=["amazon"])["Images"][0]["ImageId"]
    vpc = ec2.describe_vpcs(Filters=[{"Name": "is-default", "Values": ["true"]}])["Vpcs"][0]["VpcId"]
    subnets = [s["SubnetId"] for s in ec2.describe_subnets(Filters=[{"Name": "vpc-id", "Values": [vpc]}])["Subnets"]][:2]

    # EC2: 20 instances, 8 of them stopped (each brings its own root volume).
    kinds = ["t3.micro", "m5.large", "c5.xlarge", "t4g.small", "r5.large"]
    ids = []
    for i in range(20 * factor):
        ids += [x["InstanceId"] for x in ec2.run_instances(
            ImageId=ami, InstanceType=kinds[i % len(kinds)], MinCount=1, MaxCount=1)["Instances"]]
    ec2.stop_instances(InstanceIds=ids[: 8 * factor])
    made("EC2 instances", len(ids))
    made("EBS volumes", len(ids))

    # EBS: 60 more volumes (20 attached, 40 loose), 40 snapshots.
    volumes = []
    for i in range(60 * factor):
        volumes.append(ec2.create_volume(AvailabilityZone=region + "a", Size=20 + i % 5 * 40,
                                         VolumeType=["gp2", "gp3", "io1"][i % 3], **({"Iops": 3000} if i % 3 == 2 else {}))["VolumeId"])
    running = ids[8 * factor:]
    for i, volume in enumerate(volumes[: 20 * factor]):
        ec2.attach_volume(VolumeId=volume, InstanceId=running[i % len(running)], Device=f"/dev/sd{chr(102 + i // len(running))}")
    made("EBS volumes", len(volumes))
    for i in range(40 * factor):
        ec2.create_snapshot(VolumeId=volumes[i % len(volumes)])
    made("EBS snapshots", 40 * factor)

    for i in range(10 * factor):
        ec2.allocate_address(Domain="vpc")
    made("Elastic IPs", 10 * factor)
    for i in range(2 * factor):
        eip = ec2.allocate_address(Domain="vpc")["AllocationId"]
        ec2.create_nat_gateway(SubnetId=subnets[0], AllocationId=eip)
    made("NAT gateways", 2 * factor)

    # Log groups: 60, a third with retention.
    for i in range(60 * factor):
        name = f"/scale/{region}/app-{i}"
        logs.create_log_group(logGroupName=name)
        if i % 3 == 0:
            logs.put_retention_policy(logGroupName=name, retentionInDays=30)
    made("log groups", 60 * factor)

    # Load balancers: 4 ALBs, each with a listener and an empty target group.
    for i in range(4 * factor):
        lb = elb.create_load_balancer(Name=f"scale-alb-{i}", Subnets=subnets)["LoadBalancers"][0]["LoadBalancerArn"]
        tg = elb.create_target_group(Name=f"scale-tg-{i}", Protocol="HTTP", Port=80, VpcId=vpc)["TargetGroups"][0]["TargetGroupArn"]
        elb.create_listener(LoadBalancerArn=lb, Protocol="HTTP", Port=80, DefaultActions=[{"Type": "forward", "TargetGroupArn": tg}])
    made("load balancers", 4 * factor)

    # RDS: 5 instances, 3 manual snapshots.
    for i in range(5 * factor):
        rds.create_db_instance(DBInstanceIdentifier=f"scale-db-{i}", DBInstanceClass=["db.t3.medium", "db.m5.large"][i % 2],
                               Engine=["postgres", "mysql"][i % 2], AllocatedStorage=100, StorageType="gp2",
                               MasterUsername="scale", MasterUserPassword="not-a-real-password")
    for i in range(3 * factor):
        rds.create_db_snapshot(DBInstanceIdentifier=f"scale-db-{i % (5 * factor)}", DBSnapshotIdentifier=f"scale-snap-{i}")
    made("RDS instances", 5 * factor)
    made("RDS snapshots", 3 * factor)

    # S3: 14 buckets in each region.
    for i in range(14 * factor):
        name = f"scale-{region}-{i}"
        if region == "us-east-1":
            s3.create_bucket(Bucket=name)
        else:
            s3.create_bucket(Bucket=name, CreateBucketConfiguration={"LocationConstraint": region})
        s3.put_object(Bucket=name, Key="a", Body=b"x")
    made("S3 buckets", 14 * factor)

    for i in range(5 * factor):
        ddb.create_table(TableName=f"scale-table-{i}", KeySchema=[{"AttributeName": "id", "KeyType": "HASH"}],
                         AttributeDefinitions=[{"AttributeName": "id", "AttributeType": "S"}],
                         BillingMode="PROVISIONED", ProvisionedThroughput={"ReadCapacityUnits": 50, "WriteCapacityUnits": 50})
    made("DynamoDB tables", 5 * factor)
    for i in range(10 * factor):
        lam.create_function(FunctionName=f"scale-fn-{i}", Runtime="python3.12", Role=role, Handler="index.handler",
                            Code={"ZipFile": code.getvalue()}, MemorySize=1024)
    made("Lambda functions", 10 * factor)

print("seeded: " + ", ".join(f"{n} {kind}" for kind, n in total.items()) + f" = {sum(total.values())} resources")
PYSEED

echo "scanning $REGIONS..."
# The scan runs as a child of this python so its wall time and peak memory
# (ru_maxrss, the number /usr/bin/time -v prints) come from the kernel. It gets
# no license key, no chat webhook and an empty home, config and cache folder.
"$VENV/bin/python" - "$BIN" "$REGIONS" "$OUT" "$SCAN_HOME" <<'PYRUN'
import json
import os
import subprocess
import sys
import time

binary, regions, out, home = sys.argv[1:5]
cmd = [binary, "-json", "-regions", regions, "-no-cost-explorer", "-no-history", "-ignore-file", "none"]
start = time.monotonic()
with open(f"{out}/report.json", "wb") as report, open(f"{out}/scan.err", "wb") as err:
    env = {k: v for k, v in os.environ.items() if k not in ("COSTHOUND_LICENSE", "COSTHOUND_SLACK_WEBHOOK")}
    home = os.path.abspath(home)
    env.update(HOME=home, XDG_CONFIG_HOME=f"{home}/config", XDG_CACHE_HOME=f"{home}/cache")
    proc = subprocess.Popen(cmd, stdout=report, stderr=err, env=env)
    _, status, usage = os.wait4(proc.pid, 0)
wall = time.monotonic() - start
rc = os.waitstatus_to_exitcode(status)

try:
    doc = json.load(open(f"{out}/report.json"))
except ValueError:
    sys.exit(f"scan rc {rc}: no JSON report, see {out}/scan.err")
calls = doc.get("run", {}).get("calls", [])
by_op, by_service, by_outcome = {}, {}, {}
for c in calls:
    key = (c["service"], c["operation"])
    by_op[key] = by_op.get(key, 0) + c["count"]
    by_service[c["service"]] = by_service.get(c["service"], 0) + c["count"]
    by_outcome[c["outcome"]] = by_outcome.get(c["outcome"], 0) + c["count"]
with open(f"{out}/calls.tsv", "w") as f:
    for (service, op), n in sorted(by_op.items(), key=lambda kv: (-kv[1], kv[0])):
        f.write(f"{n}\t{service}\t{op}\n")
by_region, by_metric, batches = {}, {}, []
for c in calls:
    by_region[c["region"]] = by_region.get(c["region"], 0) + c["count"]
try:
    for line in open(f"{out}/metrics.count"):
        names = json.loads(line)
        batches.append(len(names))
        for name in names:
            by_metric[name] = by_metric.get(name, 0) + 1
except FileNotFoundError:
    pass
findings = doc.get("findings") or []
by_check = {}
for finding in findings:
    by_check[finding.get("check", "?")] = by_check.get(finding.get("check", "?"), 0) + 1

print(f"scan rc {rc}")
print(f"wall time            {wall:.1f} s (moto on this machine, not AWS)")
# ru_maxrss is in bytes on macOS and in KiB on Linux.
rss_mib = usage.ru_maxrss / (1024 * 1024 if sys.platform == "darwin" else 1024)
print(f"peak memory (RSS)    {rss_mib:.0f} MiB")
print(f"API calls            {sum(by_op.values())} in {len(by_op)} operations of {len(by_service)} services; by outcome {by_outcome}")
print("calls by region      " + ", ".join(f"{region or 'global'} {n}" for region, n in sorted(by_region.items())))
print(f"GetMetricData        {len(batches)} calls, {sum(batches)} metrics requested, biggest call {max(batches, default=0)}")
for name, n in sorted(by_metric.items(), key=lambda kv: (-kv[1], kv[0])):
    print(f"  {n:6d}  {name}")
print(f"findings             {len(findings)} in {len(by_check)} checks; {len(doc.get('skipped') or [])} reads skipped (mostly services moto lacks)")
print("top operations (calls, service, operation); all of them in " + f"{out}/calls.tsv")
for (service, op), n in sorted(by_op.items(), key=lambda kv: (-kv[1], kv[0]))[:40]:
    print(f"  {n:6d}  {service}  {op}")
PYRUN
