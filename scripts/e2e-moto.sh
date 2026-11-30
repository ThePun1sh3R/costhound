#!/usr/bin/env bash
# End-to-end test: run the real costhound binary against moto, a local AWS
# emulator, seeded with known waste. It never touches real AWS: every call goes
# to 127.0.0.1 with dummy credentials and no AWS config files.
#
# Needs: python3, aws CLI v2, bin/costhound (make build).
set -euo pipefail
cd "$(dirname "$0")/.."

PORT=${E2E_PORT:-5055}
VENV=.e2e/venv
BIN=bin/costhound
R=eu-west-1

[ -x "$BIN" ] || { echo "build first: make build" >&2; exit 1; }
if [ ! -x "$VENV/bin/moto_server" ]; then
  python3 -m venv "$VENV"
  # 5.2.6 broke this script (CertificateAuthority.to_json).
  "$VENV/bin/pip" install -q "moto[server]==5.2.5"
fi

# Moto can't stop Transfer servers. Seed the stopped state through its model.
# Its DMS model emits ISO dates where AWS JSON 1.1 expects epoch seconds.
# Backdate only the planted DMS instance so Free can judge it without waiting.
# Backdate a Private CA tagged e2e-age=old past the 30-day free trial.
# Backdate only the old SageMaker notebook fixture past the review cutoff.
# Backdate the running Synthetics fixture and return REST JSON epoch timestamps.
# Moto does not advance the planted InfluxDB instance beyond CREATING.
"$VENV/bin/python" - "$PORT" > .e2e/moto.log 2>&1 <<'PYMOTO' &
import gzip
import json
import sys
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from io import BytesIO
from urllib.parse import parse_qs

from botocore.parsers import RpcV2CBORParser
from botocore.serialize import RpcV2CBORSerializer
from botocore.session import get_session
from moto.acmpca.models import CertificateAuthority, acmpca_backends
from moto.cloudwatch.models import cloudwatch_backends
from moto.dms.models import FakeReplicationInstance
from moto.efs.models import efs_backends
from moto.awslambda.models import lambda_backends
from moto.ecs.models import Service
from moto.ec2.models.nat_gateways import NatGateway
from moto.core.responses import ActionResult
from moto.ec2.models import ec2_backends
from moto.elasticache.models import CacheCluster, elasticache_backends
from moto.ec2.responses.instances import InstanceResponse
from moto.ec2.responses.reserved_instances import ReservedInstances
from moto.ec2.responses.spot_instances import SpotInstances
from moto.emrserverless.models import Application, EMRServerlessBackend
from moto.moto_server.werkzeug_app import DomainDispatcherApplication
from moto.rds.models import rds_backends
from moto.server import main
from moto.sagemaker.models import FakeSagemakerNotebookInstance
from moto.synthetics.models import Canary
from moto.timestreaminfluxdb.models import InstanceStatus, TimestreamInfluxDBBackend
from moto.transfer.types import Server, ServerState
from werkzeug.wrappers import Request, Response

init_server = Server.__post_init__
def init_fixture_server(self):
    init_server(self)
    if {"Key": "e2e-state", "Value": "stopped"} in self.tags:
        self.state = ServerState.OFFLINE
Server.__post_init__ = init_fixture_server

instance_dict = FakeReplicationInstance.to_dict
def dms_fixture_dict(self):
    response = instance_dict(self)
    created = self.creation_date
    if created.tzinfo is None:
        created = created.replace(tzinfo=timezone.utc)
    if self.id == "e2e-dms-idle":
        created -= timedelta(days=8)
    response["InstanceCreateTime"] = created.timestamp()
    return response
FakeReplicationInstance.to_dict = dms_fixture_dict

ca_to_json = CertificateAuthority.to_json
def pca_fixture_json(self):
    response = ca_to_json(self)
    backend = acmpca_backends[self.account_id][self.region_name]
    tags = backend.tagger.get_tag_dict_for_resource(self.arn)
    if tags.get("e2e-age") == "old":
        response["CreatedAt"] = (datetime.now(timezone.utc) - timedelta(days=40)).timestamp()
        response["UsageMode"] = "GENERAL_PURPOSE"  # moto hardcodes SHORT_LIVED_CERTIFICATE; AWS defaults to this
    return response
CertificateAuthority.to_json = pca_fixture_json

init_notebook = FakeSagemakerNotebookInstance.__init__
def init_fixture_notebook(self, *args, **kwargs):
    init_notebook(self, *args, **kwargs)
    if self.notebook_instance_name == "e2e-old-notebook":
        self.creation_time -= timedelta(days=40)
        self.last_modified_time -= timedelta(days=40)
FakeSagemakerNotebookInstance.__init__ = init_fixture_notebook

canary_dict = Canary.to_dict
def canary_fixture_dict(self):
    response = canary_dict(self)
    if self.name == "e2e-running-canary":
        old = (datetime.now(timezone.utc) - timedelta(days=40)).timestamp()
        response["Status"] = {"State": "RUNNING"}
        response["Timeline"] = {"Created": old, "LastModified": old, "LastStarted": old}
    return response
Canary.to_dict = canary_fixture_dict

create_influx = TimestreamInfluxDBBackend.create_db_instance
def create_fixture_influx(self, *args, **kwargs):
    instance = create_influx(self, *args, **kwargs)
    if instance.name == "e2e-no-influx-metrics":
        instance.status = InstanceStatus.AVAILABLE
    return instance
TimestreamInfluxDBBackend.create_db_instance = create_fixture_influx

init_ecs_service = Service.__init__
def init_fixture_ecs_service(self, *args, **kwargs):
    init_ecs_service(self, *args, **kwargs)
    if self.name == "e2e-web":
        self.created_at = datetime.now(timezone.utc) - timedelta(days=40)
        self.running_count = 2
        self.pending_count = 0
Service.__init__ = init_fixture_ecs_service

init_emr_app = Application.__init__
def init_fixture_emr_app(self, *args, **kwargs):
    init_emr_app(self, *args, **kwargs)
    if self.name == "e2e-emr-serverless-warm":
        self.created_at -= timedelta(days=40)
        self.updated_at = self.created_at
        self.runtime_configuration = [{"classification": "spark-defaults", "properties": {"test.setting": "e2e-emr-serverless-settings-marker"}}]
Application.__init__ = init_fixture_emr_app

# Moto treats an application with no job_runs entry as missing. AWS lists
# an empty page for an existing application with no jobs.
create_emr_app = EMRServerlessBackend.create_application
def create_fixture_emr_app(self, *args, **kwargs):
    app = create_emr_app(self, *args, **kwargs)
    self.job_runs.setdefault(app.id, [])
    return app
EMRServerlessBackend.create_application = create_fixture_emr_app

# For the Pro 11-29 fixtures, expose moto's CloudWatch store over CBOR for
# the Go SDK's reads and AWS CLI versions that use CBOR to plant metrics.
fixture_region = "us-east-1"
fixture_account = "123456789012"
cw_model = get_session().get_service_model("cloudwatch")
cw_parser = RpcV2CBORParser()
cw_serializer = RpcV2CBORSerializer()
cw_path = "/service/GraniteServiceVersion20100801/operation/"

# CBOR timestamps arrive timezone-aware; moto keeps naive UTC and can't
# compare the two.
def naive_utc(v):
    if isinstance(v, datetime) and v.tzinfo is not None:
        return v.astimezone(timezone.utc).replace(tzinfo=None)
    return v
dispatch = DomainDispatcherApplication.__call__
ddb_table_class = {}  # e2e-pro29e table -> (class, epoch of the change)
pro29j_pc = {}  # (function, qualifier) -> provisioned concurrency config for pro 11-29j
efs_fixture_sizes = {  # GiB Standard storage moto never accrues; names from the Name tag
    "e2e-pro29g-idle": 100,
    "e2e-pro29g-nomount": 100,
    "e2e-pro29g-prov": 1024,
}


def pro29f_fixture():
    # Any EC2 resource tagged e2e-fixture=pro29f (moto's tag store: id -> {key: value}).
    return any(t.get("e2e-fixture") == "pro29f" for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro29h_fixture():
    ec = elasticache_backends[fixture_account][fixture_region]
    if any(cid.startswith("e2e-pro29h-") for cid in ec.cache_clusters):
        return True
    return any(rid.startswith("e2e-pro29h-") for rid in ec.replication_groups)

def pro29i_fixture():
    rds = rds_backends[fixture_account][fixture_region]
    if any(iid.startswith("e2e-pro29i-") for iid in rds.databases):
        return True
    return "e2e-pro29i-cluster" in rds.clusters

def pro29j_fixture():
    lam = lambda_backends[fixture_account][fixture_region]
    return any(name.startswith("e2e-pro29j-") for name in lam._lambdas._functions)

def pro29j_pc_arn(fn, q):
    return f"arn:aws:lambda:{fixture_region}:{fixture_account}:function:{fn}:{q}"

def pro29j_pc_json(fn, q, cfg):
    return {
        "FunctionArn": pro29j_pc_arn(fn, q),
        "RequestedProvisionedConcurrentExecutions": cfg["allocated"],
        "AvailableProvisionedConcurrentExecutions": cfg["allocated"],
        "AllocatedProvisionedConcurrentExecutions": cfg["allocated"],
        "Status": cfg["status"],
        "LastModified": cfg["modified"],
    }

def pro29h_modify_clusters(backend, body):
    # Moto lists a replication group's member clusters but DescribeCacheClusters never returns them, so the part creates them itself; copy the group's changes onto them.
    params = parse_qs(body.decode())
    rg_id = params.get("ReplicationGroupId", [""])[0]
    if not rg_id.startswith("e2e-pro29h-"):
        return
    rg = backend.replication_groups.get(rg_id)
    if not rg:
        return
    if params.get("CacheNodeType"):
        rg.cache_node_type = params["CacheNodeType"][0]
    if params.get("Engine"):
        rg.engine = params["Engine"][0]
    if params.get("EngineVersion"):
        rg.engine_version = params["EngineVersion"][0]
    for cid in rg.member_clusters:
        cl = backend.cache_clusters.get(cid)
        if not cl:
            continue
        if params.get("CacheNodeType"):
            cl.cache_node_type = params["CacheNodeType"][0]
        if params.get("Engine"):
            cl.engine = params["Engine"][0]
        if params.get("EngineVersion"):
            cl.engine_version = params["EngineVersion"][0]

def fixture_dispatch(self, environ, start_response):
    request = Request(environ)
    authorization = request.headers.get("Authorization", "")
    operation = request.path.removeprefix(cw_path)
    if (request.path.startswith(cw_path) and operation in ("PutMetricData", "GetMetricData", "ListMetrics")
            and f"/{fixture_region}/monitoring/" in authorization
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
        backend = cloudwatch_backends[fixture_account][fixture_region]
        data = request.get_data()
        if request.content_encoding == "gzip":
            data = gzip.decompress(data)
        params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(data))
        if operation == "PutMetricData":
            for m in params["MetricData"]:
                if "Timestamp" in m:
                    m["Timestamp"] = naive_utc(m["Timestamp"])
            backend.put_metric_data(params["Namespace"], params["MetricData"])
            body = b"\xa0"  # empty CBOR map
            return Response(body, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)
        if operation == "GetMetricData":
            for md in backend.get_all_metrics():
                md.timestamp = naive_utc(md.timestamp)
            # Moto computes no percentiles (a pNN value comes back None and breaks the
            # CBOR reply). The pro 11-29j part plants one point per period for its
            # functions, so any percentile is that point: ask moto for the Maximum.
            for q in params["MetricDataQueries"]:
                ms = q.get("MetricStat") or {}
                dims = ms.get("Metric", {}).get("Dimensions", [])
                if (str(ms.get("Stat", "")).startswith("p")
                        and any(d.get("Name") == "FunctionName" and str(d.get("Value", "")).startswith("e2e-pro29j-") for d in dims)):
                    ms["Stat"] = "Maximum"
            rows = backend.get_metric_data(params["MetricDataQueries"], naive_utc(params["StartTime"]), naive_utc(params["EndTime"]),
                                           params.get("ScanBy", "TimestampDescending"))
            result = {"MetricDataResults": [{"Id": row["id"], "Label": row["label"], "Values": row["values"],
                                             "Timestamps": row["timestamps"], "StatusCode": row["status_code"]}
                                            for row in rows]}
        else:
            token, metrics = backend.list_metrics(params.get("NextToken"), params.get("Namespace"),
                                                   params.get("MetricName"), params.get("Dimensions", []))
            result = {"NextToken": token, "Metrics": [
                {"Namespace": m.namespace, "MetricName": m.name,
                 "Dimensions": [{"Name": d.name, "Value": d.value} for d in m.dimensions]}
                for m in metrics]}
        body = cw_serializer._serialize_body_params(result, cw_model.operation_model(operation).output_shape)
        return Response(body, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)

    # Moto can't answer the Go SDK's CBOR Network Firewall calls (404), and
    # nat-share-nonprod judges nothing until the firewalls are read. The
    # fixture account has none: an empty CBOR map.
    if (request.path == "/service/NetworkFirewall_20201112/operation/ListFirewalls"
            and f"/{fixture_region}/network-firewall/" in authorization
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
        return Response(b"\xa0", content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)

    # Moto has no EKS ListCapabilities (404), and a cluster whose capabilities
    # can't be read isn't judged. The fixture clusters have none.
    parts = request.path.split("/")
    if (request.method == "GET" and len(parts) == 4 and parts[1] == "clusters" and parts[3] == "capabilities"
            and f"/{fixture_region}/eks/" in authorization):
        return Response('{"capabilities": []}', content_type="application/json")(environ, start_response)

    # Moto has no Savings Plans service. The fixture account has no plans.
    seeded = cloudwatch_backends[fixture_account][fixture_region].metric_data
    if request.path == "/DescribeSavingsPlans" and "/savingsplans/" in authorization and seeded:
        return Response('{"savingsPlans": []}', content_type="application/json")(environ, start_response)

    if (request.path == "/" and request.method == "POST" and f"/{fixture_region}/rds/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        rds = rds_backends[fixture_account][fixture_region]
        resize = rds.databases.get("e2e-pro29d-resize")
        aurora = rds.clusters.get("e2e-pro29d-aurora")
        pro29i = pro29i_fixture()
        if resize is not None or aurora is not None or pro29i:
            body = request.get_data()
            action = parse_qs(body.decode()).get("Action", [""])[0]
            # Leave Moto's own Query parser the original request body.
            environ["wsgi.input"] = BytesIO(body)
            if action == "DescribeDBInstances" and resize is not None:
                # Moto gives every DB the same DbiResourceId. The resize
                # ledger uses it as the key, so this fixture needs its own.
                resize.dbi_resource_id = "db-e2e-pro29d-resize"
            if action == "DescribeDBInstances" and pro29i:
                for iid, db in rds.databases.items():
                    if iid.startswith("e2e-pro29i-"):
                        db.instance_create_time = db.created - timedelta(days=7)
                        # Moto gives every instance the same DbiResourceId; the ledger keys
                        # on it, so the idle DB and the replica would count as one saving.
                        db.dbi_resource_id = "db-" + iid.upper()
            if action == "DescribeDBClusters" and aurora is not None:
                # The cluster must predate the full UTC day of planted data.
                aurora.cluster_create_time = aurora.created - timedelta(days=7)
            idle_cl = rds.clusters.get("e2e-pro29i-cluster")
            if action == "DescribeDBClusters" and idle_cl is not None:
                idle_cl.cluster_create_time = idle_cl.created - timedelta(days=7)
            if action == "DescribeReservedDBInstances" and (resize is not None or pro29i):
                # Moto lacks this operation. The fixtures have no RI.
                body = (
                    '<DescribeReservedDBInstancesResponse xmlns="http://rds.amazonaws.com/doc/2014-10-31/">'
                    "<DescribeReservedDBInstancesResult><ReservedDBInstances/></DescribeReservedDBInstancesResult>"
                    "</DescribeReservedDBInstancesResponse>")
                return Response(body, content_type="application/xml")(environ, start_response)
            # Moto has no DescribeDBMajorEngineVersions; rds-extended-support needs it.
            if action == "DescribeDBMajorEngineVersions" and pro29i:
                params = parse_qs(body.decode())
                engine = params.get("Engine", [""])[0]
                xml = (
                    '<DescribeDBMajorEngineVersionsResponse xmlns="http://rds.amazonaws.com/doc/2014-10-31/">'
                    "<DescribeDBMajorEngineVersionsResult><DBMajorEngineVersions>")
                # The real end dates (describe-db-major-engine-versions, checked 2026-11-29).
                majors = []
                if engine == "postgres":
                    majors = [("12", "2025-02-28T00:00:00Z", "2028-02-29T00:00:00Z"),
                              ("16", "2029-02-28T00:00:00Z", "2032-02-29T00:00:00Z")]
                if engine == "mysql":
                    majors = [("8.0", "2026-07-31T00:00:00Z", "2029-07-31T00:00:00Z"),
                              ("8.4", "2029-07-31T00:00:00Z", "2032-07-31T00:00:00Z")]
                for maj, std_end, ext_end in majors:
                    xml += (
                        "<DBMajorEngineVersion><MajorEngineVersion>" + maj + "</MajorEngineVersion>"
                        "<SupportedEngineLifecycles>"
                        "<SupportedEngineLifecycle><LifecycleSupportName>open-source-rds-standard-support</LifecycleSupportName>"
                        "<LifecycleSupportEndDate>" + std_end + "</LifecycleSupportEndDate></SupportedEngineLifecycle>"
                        "<SupportedEngineLifecycle><LifecycleSupportName>open-source-rds-extended-support</LifecycleSupportName>"
                        "<LifecycleSupportEndDate>" + ext_end + "</LifecycleSupportEndDate></SupportedEngineLifecycle>"
                        "</SupportedEngineLifecycles></DBMajorEngineVersion>")
                xml += "</DBMajorEngineVersions></DescribeDBMajorEngineVersionsResult></DescribeDBMajorEngineVersionsResponse>"
                environ["wsgi.input"] = BytesIO(body)
                return Response(xml, content_type="application/xml")(environ, start_response)

    # Moto has no Price List service. Serve test offers through
    # GetProducts with the normal filters and AWS's JSON-in-JSON wire shape.
    if seeded and request.headers.get("X-Amz-Target") == "AWSPriceListService.GetProducts":
        params = request.get_json(force=True)
        filters = params.get("Filters", [])
        pro29d = "e2e-pro29d-resize" in rds_backends[fixture_account][fixture_region].databases
        pro29i = pro29i_fixture()
        if (params["ServiceCode"] == "AmazonEC2"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # Live Price List us-east-1, checked 2026-11-29 (t4g.medium 0.0336, r6g.large 0.1008).
            offers = [
                ({"regionCode": fixture_region, "instanceType": "t4g.medium", "operation": "RunInstances",
                  "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                  "preInstalledSw": "NA", "usagetype": "BoxUsage:t4g.medium"}, "Hrs", "0.0336"),
            ]
            if pro29d:
                offers.append(({"regionCode": fixture_region, "instanceType": "r6g.large", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:r6g.large",
                                "dedicatedEbsThroughput": "Up to 4500 Mbps"}, "Hrs", "0.1008"))
            if pro29f_fixture():
                # Live Price List us-east-1, checked 2026-11-29 (burstable-surplus-credits).
                offers.append(({"regionCode": fixture_region, "instanceType": "t3.large", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:t3.large"}, "Hrs", "0.0832"))
                offers.append(({"regionCode": fixture_region, "instanceType": "m7i.large", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:m7i.large"}, "Hrs", "0.1008"))
                offers.append(({"regionCode": fixture_region, "productFamily": "CPU Credits",
                                "usagetype": "CPUCredits:t3", "operation": "T3CPUCredits"}, "vCPU-Hours", "0.05"))
            prices = []
            for attrs, unit, rate in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": rate}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # The us-east-1 AmazonS3 rows the S3 Standard and Intelligent-Tiering
        # readers ask for, at the live list prices (checked 2026-11-29), so the
        # S3 checks price from the Price List path, not a fallback (pro 11-29c).
        if (params["ServiceCode"] == "AmazonS3"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            def s3_offer(attrs, unit, *dims):
                attrs = {"regionCode": fixture_region, **attrs}
                return attrs, {f"d{i}": {"unit": unit, "beginRange": lo, "endRange": hi, "pricePerUnit": {"USD": usd}}
                               for i, (lo, hi, usd) in enumerate(dims)}
            offers = [
                s3_offer({"productFamily": "Storage", "volumeType": "Standard", "usagetype": "TimedStorage-ByteHrs"}, "GB-Mo",
                         ("0", "51200", "0.0230000000"), ("51200", "512000", "0.0220000000"), ("512000", "Inf", "0.0210000000")),
                s3_offer({"productFamily": "Storage", "volumeType": "Intelligent-Tiering Infrequent Access",
                          "usagetype": "TimedStorage-INT-IA-ByteHrs"}, "GB-Mo", ("0", "Inf", "0.0125000000")),
                s3_offer({"feeCode": "S3-Monitoring and Automation-ObjectCount", "usagetype": "Monitoring-Automation-INT"},
                         "Objects", ("0", "Inf", "0.0000025000")),
                s3_offer({"operation": "S3-INTTransition", "usagetype": "Requests-Tier4"}, "Requests", ("0", "Inf", "0.0000100000")),
            ]
            prices = [json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {"fixture": {"priceDimensions": dims}}}})
                      for attrs, dims in offers
                      if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters)]
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # Regional On-Demand rows from the AmazonRDS us-east-1 catalog
        # published 2026-11-27. Enable them once the pro29d fixtures exist.
        if ((pro29d or pro29i) and params["ServiceCode"] == "AmazonRDS"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = []
            for engine, deployment, cls, usage, vcpu, memory, usd in (
                ("PostgreSQL", "Single-AZ", "db.r6g.large", "InstanceUsage:db.r6g.large", "2", "16 GiB", "0.225"),
                ("PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsage:db.r6g.xl", "4", "32 GiB", "0.450"),
                ("PostgreSQL", "Single-AZ", "db.t4g.medium", "InstanceUsage:db.t4g.medium", "2", "4 GiB", "0.065"),
                ("PostgreSQL", "Multi-AZ", "db.t4g.medium", "Multi-AZUsage:db.t4g.medium", "2", "4 GiB", "0.129"),
                ("Aurora PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsage:db.r6g.xl", "4", "32 GiB", "0.519"),
                ("Aurora PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsageIOOptimized:db.r6g.xl", "4", "32 GiB", "0.675"),
            ):
                attrs = {"regionCode": fixture_region, "productFamily": "Database Instance",
                         "databaseEngine": engine, "licenseModel": "No license required", "deploymentOption": deployment,
                         "instanceType": cls, "usagetype": usage, "vcpu": vcpu, "memory": memory, "currentGeneration": "Yes"}
                offers.append((attrs, "Hrs", usd))
            if pro29i:
                # Live AmazonRDS us-east-1 instance rows, checked 2026-11-29, for pro 11-29i.
                for engine, deployment, cls, usage, vcpu, memory, usd in (
                    ("PostgreSQL", "Single-AZ", "db.t4g.small", "InstanceUsage:db.t4g.small", "2", "2 GiB", "0.032"),
                    ("MySQL", "Single-AZ", "db.t4g.small", "InstanceUsage:db.t4g.small", "2", "2 GiB", "0.032"),
                    ("Aurora PostgreSQL", "Single-AZ", "db.t4g.medium", "InstanceUsage:db.t4g.medium", "2", "4 GiB", "0.073"),
                ):
                    attrs = {"regionCode": fixture_region, "productFamily": "Database Instance",
                             "databaseEngine": engine, "licenseModel": "No license required", "deploymentOption": deployment,
                             "instanceType": cls, "usagetype": usage, "vcpu": vcpu, "memory": memory, "currentGeneration": "Yes"}
                    offers.append((attrs, "Hrs", usd))
            for family, usage, unit, usd in (
                ("Database Storage", "Aurora:StorageUsage", "GB-Mo", "0.100"),
                ("Database Storage", "Aurora:IO-OptimizedStorageUsage", "GB-Mo", "0.225"),
                ("System Operation", "Aurora:StorageIOUsage", "IOs", "0.0000002"),
                ("Database Storage", "RDS:PIOPS-Storage", "GB-Mo", "0.125"),
                ("Provisioned IOPS", "RDS:PIOPS", "IOPS-Mo", "0.10"),
                ("Database Storage", "RDS:GP3-Storage", "GB-Mo", "0.115"),
                ("Provisioned IOPS", "RDS:GP3-PIOPS", "IOPS-Mo", "0.02"),
                ("Provisioned Throughput", "RDS:GP3-Throughput", "MBPS-Mo", "0.08"),
                ("Database Storage", "RDS:Multi-AZ-GP3-Storage", "GB-Mo", "0.230"),
            ):
                offers.append(({"regionCode": fixture_region, "productFamily": family, "usagetype": usage}, unit, usd))

            def rds_matches(attrs, f):
                value = attrs.get(f["Field"], "")
                return (f["Type"] == "TERM_MATCH" and value == f["Value"]
                        or f["Type"] == "CONTAINS" and f["Value"] in value)

            prices = []
            for attrs, unit, usd in offers:
                if all(rds_matches(attrs, f) for f in filters):
                    dim = {"unit": unit, "beginRange": "0", "endRange": "Inf", "pricePerUnit": {"USD": usd}}
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": dim}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # us-east-1 DynamoDB rows for pro 11-29e (ddbTestPrices, list checked 2026-11-29).
        if (params["ServiceCode"] == "AmazonDynamoDB"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            ddb = [
                ("TimedStorage-ByteHrs", "GB-Mo", "0.2500000000"),
                ("IA-TimedStorage-ByteHrs", "GB-Mo", "0.1000000000"),
                ("ReadRequestUnits", "ReadRequestUnits", "0.0000001250"),
                ("WriteRequestUnits", "WriteRequestUnits", "0.0000006250"),
                ("IA-ReadRequestUnits", "ReadRequestUnits", "0.0000001550"),
                ("IA-WriteRequestUnits", "WriteRequestUnits", "0.0000007800"),
                ("ReadCapacityUnit-Hrs", "ReadCapacityUnit-Hrs", "0.0001300000"),
                ("WriteCapacityUnit-Hrs", "WriteCapacityUnit-Hrs", "0.0006500000"),
                ("IA-ReadCapacityUnit-Hrs", "ReadCapacityUnit-Hrs", "0.0001600000"),
                ("IA-WriteCapacityUnit-Hrs", "WriteCapacityUnit-Hrs", "0.0008100000"),
            ]
            prices = []
            for usagetype, unit, usd in ddb:
                attrs = {"regionCode": fixture_region, "usagetype": usagetype}
                offer = json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                    "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                }}})
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(offer)
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # us-east-1 AmazonEFS rows for pro 11-29g (live Price List, checked 2026-11-29).
        if (params["ServiceCode"] == "AmazonEFS"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            efs_rows = [
                ({"regionCode": fixture_region, "usagetype": "USE1-ProvisionedTP-MiBpsHrs"}, "MiBps-Mo", "6.0000000000"),
                ({"regionCode": fixture_region, "usagetype": "USE1-ETDataAccess-Bytes", "operation": "Read"}, "GB", "0.0300000000"),
                ({"regionCode": fixture_region, "usagetype": "USE1-ETDataAccess-Bytes", "operation": "Write"}, "GB", "0.0600000000"),
            ]
            prices = []
            for attrs, unit, usd in efs_rows:
                offer = json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                    "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                }}})
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(offer)
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AmazonElastiCache rows for pro 11-29h (live Price List us-east-1, checked 2026-11-29).
        if (pro29h_fixture() and params["ServiceCode"] == "AmazonElastiCache"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = []
            for engine, typ, mem, vcpu, rate in (
                ("Redis", "cache.t4g.small", "1.37 GiB", "2", "0.0320"),
                ("Redis", "cache.r7g.xlarge", "26.32 GiB", "4", "0.4370"),
                ("Redis", "cache.r7g.large", "13.07 GiB", "2", "0.2190"),
                ("Redis", "cache.m5.large", "6.38 GiB", "2", "0.1560"),
                ("Valkey", "cache.r7g.large", "13.07 GiB", "2", "0.1752"),
            ):
                attrs = {
                    "regionCode": fixture_region, "productFamily": "Cache Instance", "cacheEngine": engine,
                    "instanceType": typ, "usagetype": f"NodeUsage:{typ}", "memory": mem, "vcpu": vcpu,
                }
                offers.append((attrs, "Hrs", rate))
            offers.append((
                {"regionCode": fixture_region, "productFamily": "Cache Instance", "cacheEngine": "Redis",
                 "instanceType": "cache.m5.large", "usagetype": f"USE1-ExtendedSupportYr1_Yr2-NodeUsage:cache.m5.large",
                 "memory": "6.38 GiB", "vcpu": "2"},
                "Hrs", "0.1250",
            ))
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AWSLambda us-east-1 rows for pro 11-29j idle-provisioned-concurrency.
        # Live us-east-1 list prices, checked 2026-11-29 (the same as internal/pricing/longtail_pro.go).
        if (pro29j_fixture() and params["ServiceCode"] == "AWSLambda"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "Lambda-Provisioned-Concurrency"}, "Lambda-GB-Second", "0.0000041667"),
                ({"regionCode": fixture_region, "usagetype": "Lambda-Provisioned-Concurrency-ARM"}, "Lambda-GB-Second", "0.0000033334"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # Other services in the fixture region have no test offer: answer "no
        # offer" (as AWS does for an unknown product) instead of moto's error,
        # so checks use their built-in list prices and the ledger doesn't take
        # a failed Price List read for a check that couldn't see (pro 11-29b).
        if any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters):
            return Response(json.dumps({"PriceList": []}), content_type="application/x-amz-json-1.1")(environ, start_response)

    # Moto 5.2.5 lacks ListBucketMetricsConfigurations and
    # ListBucketIntelligentTieringConfigurations; s3-cold-standard-bucket needs
    # both reads (path-style GET /{bucket}?… against AWS_ENDPOINT_URL).
    if request.method == "GET":
        bucket = request.path.lstrip("/").partition("/")[0]
        if bucket.startswith("e2e-pro29c"):
            qs = request.query_string.decode()
            if "metrics" in qs and "ListBucketMetricsConfigurations" in qs:
                body = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<ListMetricsConfigurationsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    "<MetricsConfiguration><Id>EntireBucket</Id></MetricsConfiguration>"
                    "<IsTruncated>false</IsTruncated>"
                    "</ListMetricsConfigurationsResult>")
                return Response(body, content_type="application/xml")(environ, start_response)
            if "intelligent-tiering" in qs and "ListBucketIntelligentTieringConfigurations" in qs:
                body = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<ListBucketIntelligentTieringConfigurationsOutput xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
                    "<IsTruncated>false</IsTruncated>"
                    "</ListBucketIntelligentTieringConfigurationsOutput>")
                return Response(body, content_type="application/xml")(environ, start_response)

    amz = request.headers.get("X-Amz-Target", "")
    # Moto 5.2.5 accepts UpdateTable's TableClass and drops it; pro 11-29e's
    # fix needs it kept, so remember it (DescribeTable below reports it).
    if amz == "DynamoDB_20120810.UpdateTable" and f"/{fixture_region}/dynamodb/" in authorization:
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body)
        if params.get("TableName", "").startswith("e2e-pro29e-") and params.get("TableClass"):
            ddb_table_class[params["TableName"]] = (params["TableClass"], datetime.now(timezone.utc).timestamp())
    # Brand-new moto tables fail age and size gates for pro 11-29e; patch DescribeTable only.
    if (seeded and amz == "DynamoDB_20120810.DescribeTable"
            and f"/{fixture_region}/dynamodb/" in authorization):
        body = request.get_data()
        # Leave moto's own parser the original request body.
        environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body)
        name = params.get("TableName", "")
        sizes = {"e2e-pro29e-archive": 500 * (1 << 30), "e2e-pro29e-stale": 10 * (1 << 30)}
        if name.startswith("e2e-pro29e-"):
            old_created = (datetime.now(timezone.utc) - timedelta(days=400)).timestamp()
            status_chunks, header_chunks, body_holder = [], [], []

            def capture_sr(status, headers, exc_info=None):
                status_chunks.append(status)
                header_chunks.extend(headers)

            app_iter = dispatch(self, environ, capture_sr)
            if hasattr(app_iter, "__iter__"):
                body_holder.append(b"".join(app_iter))
            if status_chunks and body_holder:
                doc = json.loads(body_holder[0])
                table = doc.get("Table") or {}
                table["CreationDateTime"] = old_created
                if name in sizes:
                    table["TableSizeBytes"] = sizes[name]
                if name in ddb_table_class:
                    cls, at = ddb_table_class[name]
                    table["TableClassSummary"] = {"TableClass": cls, "LastUpdateDateTime": at}
                doc["Table"] = table
                return Response(
                    json.dumps(doc).encode(),
                    status=status_chunks[0],
                    content_type="application/x-amz-json-1.0",
                )(environ, start_response)

    # Brand-new moto instances and volumes fail age gates for pro 11-29f; patch
    # Describe* only for resources tagged e2e-fixture=pro29f.
    if (seeded and request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/ec2/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        action = parse_qs(body.decode()).get("Action", [""])[0]
        if action in ("DescribeInstances", "DescribeVolumes"):
            old_created = (datetime.now(timezone.utc) - timedelta(days=30)).replace(microsecond=0)
            status_chunks, header_chunks, body_holder = [], [], []

            def capture_sr(status, headers, exc_info=None):
                status_chunks.append(status)
                header_chunks.extend(headers)

            app_iter = dispatch(self, environ, capture_sr)
            if hasattr(app_iter, "__iter__"):
                body_holder.append(b"".join(app_iter))
            if status_chunks and body_holder:
                root = ET.fromstring(body_holder[0])
                # Moto's EC2 XML has a default namespace: match on local names,
                # and keep that namespace as the default when writing it back.
                ns = root.tag[1:].split("}")[0] if root.tag.startswith("{") else ""
                q = (lambda name: f"{{{ns}}}{name}") if ns else (lambda name: name)
                if ns:
                    ET.register_namespace("", ns)
                stamp = old_created.strftime("%Y-%m-%dT%H:%M:%S.000Z")

                def is_pro29f(item):
                    tag_set = item.find(q("tagSet"))
                    return tag_set is not None and any(
                        t.findtext(q("key")) == "e2e-fixture" and t.findtext(q("value")) == "pro29f"
                        for t in tag_set.findall(q("item")))

                def set_child(item, name, text):
                    el = item.find(q(name))
                    if el is None:
                        el = ET.SubElement(item, q(name))
                    el.text = text

                for item in root.iter(q("item")):
                    if not is_pro29f(item):
                        continue
                    if action == "DescribeInstances" and item.find(q("instanceId")) is not None:
                        set_child(item, "launchTime", stamp)
                        # Moto sends no billing code; a Linux On-Demand instance has these.
                        set_child(item, "usageOperation", "RunInstances")
                        set_child(item, "platformDetails", "Linux/UNIX")
                    elif action == "DescribeVolumes" and item.find(q("volumeId")) is not None:
                        set_child(item, "createTime", stamp)
                patched = ET.tostring(root, encoding="unicode").encode()
                return Response(
                    patched,
                    status=status_chunks[0],
                    content_type="text/xml; charset=utf-8",
                )(environ, start_response)

    # ElastiCache Query API: reserved nodes, member-cluster fields after ModifyReplicationGroup,
    # and DescribeCacheClusters age for pro 11-29h (rightsizing wants 30 full UTC days).
    if (seeded and request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/elasticache/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        action = parse_qs(body.decode()).get("Action", [""])[0]
        ec = elasticache_backends[fixture_account][fixture_region]
        if action == "DescribeReservedCacheNodes" and pro29h_fixture():
            body_xml = (
                '<DescribeReservedCacheNodesResponse xmlns="http://elasticache.amazonaws.com/doc/2015-02-02/">'
                "<DescribeReservedCacheNodesResult><ReservedCacheNodes/></DescribeReservedCacheNodesResult>"
                "</DescribeReservedCacheNodesResponse>")
            return Response(body_xml, content_type="text/xml")(environ, start_response)
        if action == "ModifyReplicationGroup" and pro29h_fixture():
            status_chunks, header_chunks, body_holder = [], [], []

            def capture_sr(status, headers, exc_info=None):
                status_chunks.append(status)
                header_chunks.extend(headers)

            app_iter = dispatch(self, environ, capture_sr)
            if hasattr(app_iter, "__iter__"):
                body_holder.append(b"".join(app_iter))
            pro29h_modify_clusters(ec, body)
            if status_chunks and body_holder:
                ctype = next((h[1] for h in header_chunks if h[0].lower() == "content-type"), "text/xml")
                return Response(body_holder[0], status=status_chunks[0], content_type=ctype)(environ, start_response)
        if action == "DescribeCacheClusters" and pro29h_fixture():
            old_created = (datetime.now(timezone.utc) - timedelta(days=40)).replace(microsecond=0)
            status_chunks, header_chunks, body_holder = [], [], []

            def capture_sr(status, headers, exc_info=None):
                status_chunks.append(status)
                header_chunks.extend(headers)

            app_iter = dispatch(self, environ, capture_sr)
            if hasattr(app_iter, "__iter__"):
                body_holder.append(b"".join(app_iter))
            if status_chunks and body_holder:
                root = ET.fromstring(body_holder[0])
                ns = root.tag[1:].split("}")[0] if root.tag.startswith("{") else ""
                q = (lambda name: f"{{{ns}}}{name}") if ns else (lambda name: name)
                if ns:
                    ET.register_namespace("", ns)
                stamp = old_created.strftime("%Y-%m-%dT%H:%M:%S.000Z")

                def set_child(item, name, text):
                    el = item.find(q(name))
                    if el is None:
                        el = ET.SubElement(item, q(name))
                    el.text = text

                for item in root.iter(q("CacheCluster")):
                    cid = item.findtext(q("CacheClusterId")) or ""
                    if not cid.startswith("e2e-pro29h-"):
                        continue
                    set_child(item, "CacheClusterCreateTime", stamp)
                patched = ET.tostring(root, encoding="unicode").encode()
                ctype = next((h[1] for h in header_chunks if h[0].lower() == "content-type"), "text/xml")
                return Response(patched, status=status_chunks[0], content_type=ctype)(environ, start_response)

    # EFS speaks REST-JSON (no X-Amz-Target). Brand-new moto file systems fail
    # the age and size gates of pro 11-29g, and moto 5.2.5 has no
    # UpdateFileSystem: change moto's own model for e2e-pro29g file systems.
    if (request.path.startswith("/2015-02-01/file-systems")
            and f"/{fixture_region}/elasticfilesystem/" in authorization):
        efs = efs_backends[fixture_account][fixture_region]

        def pro29g_name(fs):
            return next((t["Value"] for t in efs.list_tags_for_resource(fs.file_system_id) if t["Key"] == "Name"), "")

        if request.method == "GET":
            old_created = (datetime.now(timezone.utc) - timedelta(days=400)).timestamp()
            for fs in efs.file_systems_by_id.values():
                name = pro29g_name(fs)
                if name.startswith("e2e-pro29g-"):
                    fs.creation_time = old_created
                    fs._size_value = int(efs_fixture_sizes.get(name, 0) * (1 << 30))
        parts = request.path.strip("/").split("/")
        if request.method == "PUT" and len(parts) == 3:
            fs = efs.file_systems_by_id.get(parts[2])
            if fs is not None and pro29g_name(fs).startswith("e2e-pro29g-"):
                params = json.loads(request.get_data() or b"{}")
                if params.get("ThroughputMode"):
                    fs.throughput_mode = params["ThroughputMode"]
                    if fs.throughput_mode != "provisioned":
                        fs.provisioned_throughput_in_mibps = None
                if params.get("ProvisionedThroughputInMibps") is not None:
                    fs.provisioned_throughput_in_mibps = params["ProvisionedThroughputInMibps"]
                return Response(json.dumps(fs.info_json()), status=202, content_type="application/json")(environ, start_response)

    # Moto 5.2.5 has no provisioned-concurrency API; serve it for e2e-pro29j- only.
    if (f"/{fixture_region}/lambda/" in authorization and request.path.startswith("/2019-09-30/functions/")
            and request.path.endswith("/provisioned-concurrency")):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        parts = request.path.strip("/").split("/")
        if len(parts) == 4 and parts[1] == "functions" and parts[2].startswith("e2e-pro29j-"):
            fn = parts[2]
            qual = request.args.get("Qualifier")
            stamp = (datetime.now(timezone.utc) - timedelta(days=40)).strftime("%Y-%m-%dT%H:%M:%S.000+0000")

            def pc_for(fn_name, q):
                cfg = pro29j_pc.get((fn_name, q))
                if cfg is None:
                    return None
                return pro29j_pc_json(fn_name, q, cfg)

            if request.method == "GET" and qual:
                item = pc_for(fn, qual)
                if item is None:
                    return Response(
                        json.dumps({"message": "Provisioned concurrency configuration not found"}),
                        status=404, content_type="application/json",
                    )(environ, start_response)
                return Response(json.dumps(item), content_type="application/json")(environ, start_response)
            if request.method == "GET":
                items = [pro29j_pc_json(fn, q, cfg) for (n, q), cfg in pro29j_pc.items() if n == fn]
                return Response(
                    json.dumps({"ProvisionedConcurrencyConfigs": items, "TotalCount": len(items)}),
                    content_type="application/json",
                )(environ, start_response)
            if request.method == "PUT" and qual:
                params = json.loads(body or b"{}")
                n = int(params.get("ProvisionedConcurrentExecutions", 0))
                pro29j_pc[(fn, qual)] = {
                    "allocated": n, "status": "READY", "modified": stamp,
                }
                return Response(
                    json.dumps(pro29j_pc_json(fn, qual, pro29j_pc[(fn, qual)])),
                    status=202, content_type="application/json",
                )(environ, start_response)
            if request.method == "DELETE" and qual:
                pro29j_pc.pop((fn, qual), None)
                return Response("", status=204)(environ, start_response)

    return dispatch(self, environ, start_response)

DomainDispatcherApplication.__call__ = fixture_dispatch

# Moto has no DescribeReservedInstances. The fixture account has none; other
# regions keep the gap the older parts expect.
describe_reserved = ReservedInstances.describe_reserved_instances
def fixture_reserved(self):
    if self.region == fixture_region:
        return ActionResult({"ReservedInstances": []})
    return describe_reserved(self)
ReservedInstances.describe_reserved_instances = fixture_reserved

# Moto omits the EC2 billing fields. All tagged fixture AMIs are plain Linux.
describe_instances = InstanceResponse.describe_instances
def fixture_describe_instances(self):
    response = describe_instances(self)
    if self.region == fixture_region:
        for reservation in response.result["Reservations"]:
            for instance in reservation.instances:
                if any(t["key"] == "e2e-fixture" and t["value"] == "pro29" for t in instance.get_tags()):
                    instance.platform_details = "Linux/UNIX"
                    instance.usage_operation = "RunInstances"
    return response
InstanceResponse.describe_instances = fixture_describe_instances

# Moto's Spot response always uses the legacy EC2-Classic/VPC naming and
# a fixed 2006 timestamp, even for a Linux/UNIX query for the current week.
describe_spot_history = SpotInstances.describe_spot_price_history
def fixture_spot_history(self):
    response = describe_spot_history(self)
    if self.region == fixture_region and self._get_param("ProductDescriptions", []) == ["Linux/UNIX"]:
        for row in response.result["SpotPriceHistory"]:
            row["ProductDescription"] = "Linux/UNIX"
            row["Timestamp"] = datetime.now(timezone.utc).isoformat()
    return response
SpotInstances.describe_spot_price_history = fixture_spot_history

# These NATs already served traffic for the back-dated metrics window.
init_nat = NatGateway.__init__
def init_fixture_nat(self, backend, subnet_id, allocation_id, tags=None, connectivity_type="public"):
    init_nat(self, backend, subnet_id, allocation_id, tags, connectivity_type)
    if (tags or {}).get("e2e-fixture") == "pro29":
        self._created_at -= timedelta(days=7)
NatGateway.__init__ = init_fixture_nat

init_ec_cluster = CacheCluster.__init__
def init_pro29h_cache_cluster(self, *args, **kwargs):
    init_ec_cluster(self, *args, **kwargs)
    if getattr(self, "cache_cluster_id", "").startswith("e2e-pro29h-"):
        self.cache_cluster_create_time = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(days=40)
CacheCluster.__init__ = init_pro29h_cache_cluster

main(["-H", "127.0.0.1", "-p", sys.argv[1]])
PYMOTO
MOTO=$!
trap 'kill $MOTO 2>/dev/null; wait $MOTO 2>/dev/null || true' EXIT
for _ in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:$PORT/moto-api/" && break; sleep 0.25; done

unset AWS_PROFILE
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=$R AWS_REGION=$R \
  AWS_ENDPOINT_URL=http://127.0.0.1:$PORT AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=""
q() { aws "$@" --output text; }

echo "seeding moto with known waste..."
VOL=$(q ec2 create-volume --availability-zone ${R}a --size 100 --volume-type gp2 --tag-specifications 'ResourceType=volume,Tags=[{Key=Team,Value=payments}]' --query VolumeId)
V=$(q ec2 create-volume --availability-zone ${R}a --size 8 --volume-type gp3 --query VolumeId)
SNAP=$(q ec2 create-snapshot --volume-id "$V" --query SnapshotId)
aws ec2 delete-volume --volume-id "$V"
AMI=$(q ec2 describe-images --owners amazon --query 'Images[0].ImageId')
OLD=$(q ec2 run-instances --image-id "$AMI" --instance-type t2.micro --count 1 --query 'Instances[0].InstanceId')
STOPPED=$(q ec2 run-instances --image-id "$AMI" --instance-type m5.large --count 1 --query 'Instances[0].InstanceId')
# Detailed monitoring on (Graviton, so nothing else flags it).
MONITORED=$(q ec2 run-instances --image-id "$AMI" --instance-type t4g.micro --count 1 --monitoring Enabled=true --query 'Instances[0].InstanceId')
aws ec2 stop-instances --instance-ids "$STOPPED" > /dev/null
EIP=$(q ec2 allocate-address --domain vpc --query AllocationId)
aws logs create-log-group --log-group-name /e2e/never-expires
aws logs create-log-group --log-group-name /e2e/has-retention
aws logs put-retention-policy --log-group-name /e2e/has-retention --retention-in-days 14
# EKS control-plane logs: of a cluster EKS no longer has (left behind), and of e2e-busy-eks (still running).
aws logs create-log-group --log-group-name /aws/eks/e2e-deleted-eks/cluster
aws logs create-log-group --log-group-name /aws/eks/e2e-busy-eks/cluster
VPC=$(q ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
read -r SUB1 SUB2 _ <<< "$(q ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" --query 'Subnets[0:2].SubnetId')"
LB=$(q elbv2 create-load-balancer --name e2e-idle-alb --subnets "$SUB1" "$SUB2" --query 'LoadBalancers[0].LoadBalancerArn')
TG=$(q elbv2 create-target-group --name e2e-empty --protocol HTTP --port 80 --vpc-id "$VPC" --query 'TargetGroups[0].TargetGroupArn')
aws elbv2 create-listener --load-balancer-arn "$LB" --protocol HTTP --port 80 --default-actions Type=forward,TargetGroupArn="$TG" > /dev/null
NAT_EIP=$(q ec2 allocate-address --domain vpc --query AllocationId)
NATGW=$(q ec2 create-nat-gateway --subnet-id "$SUB1" --allocation-id "$NAT_EIP" --query NatGateway.NatGatewayId)
# A second NAT gateway that a route uses (nat-no-routes must stay quiet about it).
NAT2_EIP=$(q ec2 allocate-address --domain vpc --query AllocationId)
NATGW2=$(q ec2 create-nat-gateway --subnet-id "$SUB2" --allocation-id "$NAT2_EIP" --query NatGateway.NatGatewayId)
RT=$(q ec2 create-route-table --vpc-id "$VPC" --query RouteTable.RouteTableId)
aws ec2 create-route --route-table-id "$RT" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$NATGW2" > /dev/null

# More free checks: an io1 disk that fits gp3, a secret nobody reads, an ECR
# repo with no lifecycle policy, an x86 Lambda, a bucket with no rules.
IO1=$(q ec2 create-volume --availability-zone ${R}a --size 100 --volume-type io1 --iops 4000 --query VolumeId)
aws ec2 attach-volume --volume-id "$IO1" --instance-id "$OLD" --device /dev/sdf > /dev/null
# A Multi-Attach io1 disk over 32,000 IOPS: gp3 can't take it, io2 costs less.
IO1MA=$(q ec2 create-volume --availability-zone ${R}a --size 1000 --volume-type io1 --iops 40000 --multi-attach-enabled --query VolumeId)
aws ec2 attach-volume --volume-id "$IO1MA" --instance-id "$OLD" --device /dev/sdg > /dev/null
# A REST API with two cached stages: caching off everywhere ("cold": billed
# for nothing) and on ("warm"). The stage variable must never be read.
APIID=$(q apigateway create-rest-api --name e2e-cached-api --query id)
APIROOT=$(q apigateway get-resources --rest-api-id "$APIID" --query 'items[0].id')
aws apigateway put-method --rest-api-id "$APIID" --resource-id "$APIROOT" --http-method GET --authorization-type NONE > /dev/null
aws apigateway put-integration --rest-api-id "$APIID" --resource-id "$APIROOT" --http-method GET --type MOCK > /dev/null
APIDEP=$(q apigateway create-deployment --rest-api-id "$APIID" --query id)
for st in cold warm; do
  aws apigateway create-stage --rest-api-id "$APIID" --stage-name $st --deployment-id "$APIDEP" --cache-cluster-enabled --cache-cluster-size 0.5 \
    --variables db_password=e2e-stage-variable-secret > /dev/null
done
aws apigateway update-stage --rest-api-id "$APIID" --stage-name cold --patch-operations 'op=replace,path=/*/*/caching/enabled,value=false' > /dev/null
aws apigateway update-stage --rest-api-id "$APIID" --stage-name warm --patch-operations 'op=replace,path=/*/*/caching/enabled,value=true' > /dev/null
# An EMR cluster with a password in its configuration, a step's arguments and
# its Kerberos settings: the paid scans read it and must keep none of them.
# An ECS Fargate service; its task definition holds a secret in a container's
# environment, which costhound must never keep (moto needs securityGroups).
ECSSG=$(q ec2 create-security-group --group-name e2e-ecs --description e2e --vpc-id "$VPC" --query GroupId)
ECSTG=$(q elbv2 create-target-group --name e2e-ecs --protocol HTTP --port 8080 --target-type ip --vpc-id "$VPC" --query 'TargetGroups[0].TargetGroupArn')
aws elbv2 create-listener --load-balancer-arn "$LB" --protocol HTTP --port 8080 --default-actions Type=forward,TargetGroupArn="$ECSTG" > /dev/null
aws ecs create-cluster --cluster-name e2e-ecs > /dev/null
aws ecs register-task-definition --family e2e-web --requires-compatibilities FARGATE --network-mode awsvpc --cpu 1024 --memory 4096 \
  --runtime-platform cpuArchitecture=X86_64,operatingSystemFamily=LINUX \
  --container-definitions '[{"name":"web","image":"nginx","essential":true,"environment":[{"name":"DB_PASSWORD","value":"e2e-ecs-env-secret-value"}]}]' > /dev/null
aws ecs create-service --cluster e2e-ecs --service-name e2e-web --task-definition e2e-web --desired-count 2 --launch-type FARGATE \
  --load-balancers "targetGroupArn=$ECSTG,containerName=web,containerPort=8080" \
  --network-configuration "awsvpcConfiguration={subnets=[$SUB1],securityGroups=[$ECSSG]}" > /dev/null
[[ $(q ecs describe-services --cluster e2e-ecs --services e2e-web --query 'services[0].runningCount') == 2 ]]
[[ $(q ecs describe-services --cluster e2e-ecs --services e2e-web --query 'services[0].createdAt') != None ]]
aws emr create-cluster --name e2e-emr --release-label emr-7.0.0 --instance-type m5.xlarge --instance-count 1 --applications Name=Spark \
  --configurations '[{"Classification":"hive-site","Properties":{"javax.jdo.option.ConnectionPassword":"e2e-hive-secret-value"}}]' \
  --steps 'Type=CUSTOM_JAR,Name=load,ActionOnFailure=CONTINUE,Jar=command-runner.jar,Args=[echo,e2e-step-secret-value]' \
  --kerberos-attributes Realm=EC2.INTERNAL,KdcAdminPassword=e2e-kdc-secret-value \
  --service-role EMR_DefaultRole --ec2-attributes InstanceProfile=EMR_EC2_DefaultRole --no-auto-terminate > /dev/null
# Two trails copying the same management events here: the single-Region one pays.
aws s3api create-bucket --bucket e2e-trail-logs --create-bucket-configuration LocationConstraint=$R > /dev/null
aws cloudtrail create-trail --name e2e-all-regions --s3-bucket-name e2e-trail-logs --is-multi-region-trail > /dev/null
aws cloudtrail create-trail --name e2e-trail-copy --s3-bucket-name e2e-trail-logs > /dev/null
for t in e2e-all-regions e2e-trail-copy; do
  aws cloudtrail put-event-selectors --trail-name $t --event-selectors '[{"ReadWriteType":"All","IncludeManagementEvents":true}]' > /dev/null
  aws cloudtrail start-logging --name $t
done
aws secretsmanager create-secret --name e2e/never-read --secret-string x > /dev/null
aws ecr create-repository --repository-name e2e-app > /dev/null
ROLE=$(q iam create-role --role-name e2e-lambda --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' --query Role.Arn)
python3 -c "import zipfile; z=zipfile.ZipFile('.e2e/fn.zip','w'); z.writestr('index.py','def handler(e,c): return 1'); z.close()"
aws lambda create-function --function-name e2e-x86 --runtime python3.12 --handler index.handler --role "$ROLE" --zip-file fileb://.e2e/fn.zip --architectures x86_64 \
  --environment 'Variables={DB_PASSWORD=e2e-lambda-env-secret-value}' > /dev/null
aws s3api create-bucket --bucket e2e-no-rules --create-bucket-configuration LocationConstraint=$R > /dev/null
aws dynamodb create-table --tags Key=owner,Value=data-eng --table-name e2e-orders --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH --provisioned-throughput ReadCapacityUnits=100,WriteCapacityUnits=50 > /dev/null
aws elasticache create-cache-cluster --cache-cluster-id e2e-old-cache --engine memcached --cache-node-type cache.t2.micro --num-cache-nodes 1 > /dev/null
S3IFACE=$(q ec2 create-vpc-endpoint --vpc-id "$VPC" --vpc-endpoint-type Interface --service-name com.amazonaws.$R.s3 --subnet-ids "$SUB1" --query VpcEndpoint.VpcEndpointId)

# Long-tail free checks: an AMI nothing launches (and one a running instance
# uses, which must stay quiet), an empty Dedicated Host, a disabled KMS key
# (and an enabled one), and a snapshot of a database that was deleted.
UNUSED_AMI=$(q ec2 create-image --instance-id "$OLD" --name e2e-unused-ami --query ImageId)
TPL_AMI=$(q ec2 create-image --instance-id "$OLD" --name e2e-used-ami --query ImageId)
aws ec2 run-instances --image-id "$TPL_AMI" --instance-type t3.micro --count 1 > /dev/null
DHOST=$(q ec2 allocate-hosts --instance-family m5 --availability-zone ${R}a --quantity 1 --query 'HostIds[0]')
KMSKEY=$(q kms create-key --description e2e-disabled --query KeyMetadata.KeyId)
aws kms disable-key --key-id "$KMSKEY"
KMSON=$(q kms create-key --description e2e-enabled --query KeyMetadata.KeyId)
aws rds create-db-instance --db-instance-identifier e2e-gone --db-instance-class db.t3.micro --engine postgres --allocated-storage 20 --master-username e2e --master-user-password e2e-password-1 > /dev/null
aws rds create-db-snapshot --db-instance-identifier e2e-gone --db-snapshot-identifier e2e-gone-final > /dev/null
aws rds delete-db-instance --db-instance-identifier e2e-gone --skip-final-snapshot > /dev/null
# A Classic Load Balancer with no instances (the old-class database is planted further down).
# A versioned bucket that keeps every old version, and one with a rule that expires them (quiet).
aws s3api create-bucket --bucket e2e-versioned --create-bucket-configuration LocationConstraint=$R > /dev/null
aws s3api put-bucket-versioning --bucket e2e-versioned --versioning-configuration Status=Enabled
aws s3api create-bucket --bucket e2e-versioned-ok --create-bucket-configuration LocationConstraint=$R > /dev/null
aws s3api put-bucket-versioning --bucket e2e-versioned-ok --versioning-configuration Status=Enabled
aws s3api put-bucket-lifecycle-configuration --bucket e2e-versioned-ok --lifecycle-configuration '{"Rules":[{"ID":"old","Status":"Enabled","Filter":{},"NoncurrentVersionExpiration":{"NoncurrentDays":30}}]}'
# Route 53: a health check nothing uses, and one a record routes on (quiet).
HC=$(q route53 create-health-check --caller-reference e2e-hc-1 --health-check-config Type=HTTPS,FullyQualifiedDomainName=unused.e2e.example,Port=443,ResourcePath=/ --query HealthCheck.Id)
HC2=$(q route53 create-health-check --caller-reference e2e-hc-2 --health-check-config Type=HTTP,FullyQualifiedDomainName=used.e2e.example,Port=80 --query HealthCheck.Id)
ZONE=$(q route53 create-hosted-zone --name e2e.example --caller-reference e2e-zone --query HostedZone.Id)
aws route53 change-resource-record-sets --hosted-zone-id "$ZONE" --change-batch '{"Changes":[{"Action":"CREATE","ResourceRecordSet":{"Name":"www.e2e.example","Type":"A","SetIdentifier":"primary","Failover":"PRIMARY","TTL":60,"ResourceRecords":[{"Value":"192.0.2.10"}],"HealthCheckId":"'"$HC2"'"}}]}' > /dev/null
# An empty public zone (only NS and SOA), and an empty private one (quiet: it answers NXDOMAIN in its VPC).
EMPTYZONE=$(q route53 create-hosted-zone --name e2e-empty.example --caller-reference e2e-empty-zone --query HostedZone.Id)
PRIVZONE=$(q route53 create-hosted-zone --name e2e-private.example --caller-reference e2e-private-zone --vpc VPCRegion=$R,VPCId=$VPC --hosted-zone-config PrivateZone=true --query HostedZone.Id)
aws elb create-load-balancer --load-balancer-name e2e-clb --listeners Protocol=HTTP,LoadBalancerPort=80,InstanceProtocol=HTTP,InstancePort=80 --subnets "$SUB1" > /dev/null
# Paid long tail: an Elasticsearch 7.4 domain (in extended support, which
# costs its instance price again since 2026-11-07), and a SageMaker endpoint,
# a Redshift cluster and a Transit Gateway attachment, so their loaders run.
aws opensearch create-domain --domain-name e2e-old-search --engine-version Elasticsearch_7.4 --cluster-config InstanceType=r6g.large.search,InstanceCount=2 --ebs-options EBSEnabled=true,VolumeType=gp3,VolumeSize=20 > /dev/null
aws sagemaker create-model --model-name e2e-model --execution-role-arn arn:aws:iam::123456789012:role/e2e-sm --primary-container Image=123456789012.dkr.ecr.$R.amazonaws.com/e2e:latest > /dev/null
aws sagemaker create-endpoint-config --endpoint-config-name e2e-cfg --production-variants VariantName=AllTraffic,ModelName=e2e-model,InstanceType=ml.m5.large,InitialInstanceCount=1 > /dev/null
aws sagemaker create-endpoint --endpoint-name e2e-endpoint --endpoint-config-name e2e-cfg > /dev/null
for notebook in e2e-old-notebook e2e-new-notebook; do
  aws sagemaker create-notebook-instance --notebook-instance-name "$notebook" --instance-type ml.t3.medium \
    --role-arn arn:aws:iam::123456789012:role/e2e-sm --volume-size-in-gb 10 > /dev/null
done
aws synthetics create-canary --name e2e-running-canary --code S3Bucket=e2e-canary-code,S3Key=fixture.zip,Handler=index.handler \
  --artifact-s3-location s3://e2e-canary-artifacts --execution-role-arn arn:aws:iam::123456789012:role/e2e-canary \
  --schedule Expression='rate(5 minutes)' --runtime-version syn-nodejs-puppeteer-11.0 > /dev/null
aws redshift create-cluster --cluster-identifier e2e-wh --node-type ra3.xlplus --number-of-nodes 2 --master-username e2eadmin --master-user-password E2epassw0rd > /dev/null
TGW=$(q ec2 create-transit-gateway --query TransitGateway.TransitGatewayId)
aws ec2 create-transit-gateway-vpc-attachment --transit-gateway-id "$TGW" --vpc-id "$VPC" --subnet-ids "$SUB1" > /dev/null
# Moto serves the EMR Serverless REST JSON inventory. The CloudWatch gap
# keeps this old STARTED app with warm workers unresolved.
aws emr-serverless create-application --name e2e-emr-serverless-warm --release-label emr-7.9.0 --type SPARK \
  --initial-capacity '{"DRIVER":{"workerCount":1,"workerConfiguration":{"cpu":"2 vCPU","memory":"4 GB","disk":"30 GB"}}}' \
  --auto-stop-configuration enabled=false > /dev/null

# An EKS cluster with nothing to run on (and one with a node group, which must stay quiet).
aws eks create-cluster --name e2e-empty-eks --role-arn arn:aws:iam::123456789012:role/e2e-eks --resources-vpc-config subnetIds="$SUB1","$SUB2" > /dev/null
aws eks create-cluster --name e2e-busy-eks --role-arn arn:aws:iam::123456789012:role/e2e-eks --resources-vpc-config subnetIds="$SUB1","$SUB2" > /dev/null
aws eks create-nodegroup --cluster-name e2e-busy-eks --nodegroup-name ng --node-role arn:aws:iam::123456789012:role/e2e-node --subnets "$SUB1" > /dev/null

# Seed the read-only Transfer and DMS inventory with the real Moto create APIs.
TRANSFER=$(q transfer create-server --domain S3 --endpoint-type PUBLIC --identity-provider-type SERVICE_MANAGED \
  --protocols SFTP --tags Key=e2e-state,Value=stopped --query ServerId)
aws transfer create-user --server-id "$TRANSFER" --user-name e2e-transfer-user --role "$ROLE" > /dev/null
DMS=$(q dms create-replication-instance --replication-instance-identifier e2e-dms-idle \
  --replication-instance-class dms.r5.large --allocated-storage 100 --no-multi-az --no-publicly-accessible \
  --query ReplicationInstance.ReplicationInstanceArn)
# moto has create/describe file systems (no Lifecycle/CreationTime); it lacks DescribeVolumes and DescribeDataRepositoryAssociations.
aws fsx create-file-system --file-system-type LUSTRE --storage-capacity 1200 --subnet-ids "$SUB1" \
  --lustre-configuration DeploymentType=SCRATCH_2 > /dev/null
# moto serves describe_connections; CloudWatch CBOR still blocks the idle finding (proven in unit tests).
aws directconnect create-connection --location EqDC2 --bandwidth 1Gbps --connection-name e2e-idle-dx > /dev/null || true
PCA=$(q acm-pca create-certificate-authority --certificate-authority-type ROOT \
  --certificate-authority-configuration 'KeyAlgorithm=RSA_2048,SigningAlgorithm=SHA256WITHRSA,Subject={CommonName=e2e-pca}' \
  --tags Key=e2e-age,Value=old --query CertificateAuthorityArn)

echo "running costhound..."
# Setup check: read-only, no findings, no history; JSON says ready and every probe ran.
"$BIN" -check -regions $R > .e2e/check.txt 2> /dev/null || { echo "E2E FAIL (aws -check): exit $?"; cat .e2e/check.txt; exit 1; }
"$BIN" -check -regions $R -json > .e2e/check.json 2> /dev/null
python3 - <<'PY'
import json, sys
r = json.load(open(".e2e/check.json"))
names = {i["name"]: i["status"] for i in r["items"]}
bad = [n for n in ("account", "regions", "ec2", "rds", "logs", "s3", "dynamodb") if names.get(n) != "OK"]
if r["cloud"] != "aws" or not r["ready"] or bad or "FIX" in names.values():
    print("E2E FAIL (aws -check):", r); sys.exit(1)
if "Access is ready" not in open(".e2e/check.txt").read():
    print("E2E FAIL (aws -check): no ready line"); sys.exit(1)
print(f"E2E PASS (aws -check): ready, {len(r['items'])} items, no FIX")
PY
"$BIN" -regions $R -json -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -secret-days 0 -min-usd 0 > .e2e/report.json

python3 - "$VOL" "$SNAP" "$OLD" "$STOPPED" "$EIP" "$NAT_EIP" "$VPC" "$IO1" "$S3IFACE" "$UNUSED_AMI" "$TPL_AMI" "$DHOST" "$KMSKEY" "$KMSON" "$NATGW" "$NATGW2" "$HC" "$HC2" "$IO1MA" "${EMPTYZONE##*/}" "${PRIVZONE##*/}" "${ZONE##*/}" "$MONITORED" "$PCA" <<'PY'
import json, sys
vol, snap, old, stopped, eip, nat_eip, vpc, io1, s3iface, unused_ami, tpl_ami, dhost, kmskey, kmson, natgw, natgw2, hc, hc2, io1ma, emptyzone, privzone, fullzone, monitored, pca = sys.argv[1:]
r = json.load(open(".e2e/report.json"))
f = r["findings"]
blob = json.dumps(f)
def has(check, needle):
    return any(x["check"] == check and needle in json.dumps(x) for x in f)
want = {
    "unattached-ebs": vol, "old-snapshots": snap, "old-instance-type": old,
    "stopped-instance": stopped, "idle-ip": eip, "log-retention": "/e2e/never-expires",
    "idle-load-balancer": "e2e-idle-alb", "nat-no-s3-endpoint": vpc, "gp2-to-gp3": "gp2",
    "piops-to-gp3": io1, "unused-secret": "e2e/never-read", "ecr-cleanup": "e2e-app",
    "lambda-x86": "e2e-x86", "s3-abort-mpu": "e2e-no-rules", "paid-s3-endpoint": s3iface, "old-cache-nodes": "e2e-old-cache", "dynamodb-no-autoscaling": "e2e-orders",
    "unused-ami": unused_ami, "idle-dedicated-host": dhost, "disabled-kms-key": kmskey, "rds-orphan-snapshot": "e2e-gone",
    "nat-no-routes": natgw, "idle-classic-lb": "e2e-clb", "s3-versions-no-expiry": "e2e-versioned", "r53-unused-health-check": hc,
    "io1-to-io2": io1ma, "api-cache-unused": "/stages/cold", "cloudtrail-duplicate": "e2e-trail-copy",
    "empty-hosted-zone": emptyzone, "ec2-detailed-monitoring": monitored, "idle-dms-instance": "e2e-dms-idle",
    "unused-private-ca": pca,
}
bad = [f"{c} missing {n}" for c, n in want.items() if not has(c, n)]
for never in (nat_eip, "/e2e/has-retention", "e2e-stage-variable-secret", "e2e-lambda-env-secret-value", "e2e-ecs-env-secret-value"):
    if never in blob:
        bad.append(f"false positive: {never}")
for check, never in (("unused-ami", tpl_ami), ("disabled-kms-key", kmson), ("empty-eks-cluster", "e2e-busy-eks"), ("nat-no-routes", natgw2), ("s3-versions-no-expiry", "e2e-versioned-ok"), ("r53-unused-health-check", hc2), ("empty-hosted-zone", privzone), ("empty-hosted-zone", fullzone), ("piops-to-gp3", io1ma), ("api-cache-unused", "/stages/warm"), ("cloudtrail-duplicate", '"resource": "e2e-all-regions"')):
    if has(check, never):
        bad.append(f"false positive: {check} {never}")
# EKS control-plane logs: a gone cluster's are left behind, a running one's are a plain never-expiring group.
def logs_of(group):
    return next((x for x in f if x["check"] == "log-retention" and x["resource"] == group), {})
gone_logs, live_logs = logs_of("/aws/eks/e2e-deleted-eks/cluster"), logs_of("/aws/eks/e2e-busy-eks/cluster")
if "no EKS cluster named e2e-deleted-eks" not in gone_logs.get("why", "") or "delete-log-group" not in " ".join(gone_logs.get("fix") or []):
    bad.append(f"a gone EKS cluster's log group must say left behind: {gone_logs}")
if not live_logs or "left behind" in live_logs.get("why", ""):
    bad.append(f"a running cluster's log group is a plain never-expiring one: {live_logs}")
# The run record: every call it made, all reads, none refused, and who ran it.
run = r.get("run") or {}
calls = run.get("calls", [])
ops = {c["operation"] for c in calls}
reads = ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
if not run.get("id") or len(ops) < 10 or not run.get("caller", "").startswith("arn:aws:"):
    bad.append(f"run record: id {run.get('id')!r}, {len(ops)} operations, caller {run.get('caller')!r}")
if "LookupEvents" in ops:
    bad.append("without -creators, CloudTrail's event history is never read")
if [c for c in calls if c["outcome"] == "refused"] or [o for o in ops if not o.startswith(reads) and o != "AssumeRole"]:
    bad.append(f"the run must make only read calls: {sorted(o for o in ops if not o.startswith(reads))}")
# Owners: the disk's tag comes with DescribeVolumes, the table's from tag:GetResources.
def owner(check, needle):
    x = next((x for x in f if x["check"] == check and needle in x["resource"]), {})
    return x.get("owner", ""), x.get("owner_from", "")
for (check, needle), expect in {("unattached-ebs", vol): ("payments", "tag Team"), ("dynamodb-no-autoscaling", "e2e-orders"): ("data-eng", "tag owner"),
                              ("piops-to-gp3", io1): ("", "none"), ("lambda-x86", "x86"): ("", "")}.items():
    if owner(check, needle) != expect:
        bad.append(f"owner of {check} {needle}: {owner(check, needle)}, want {expect}")
# moto doesn't implement DescribeFastSnapshotRestores (answers 500); real AWS does.
moto_gaps = {"ec2:DescribeFastSnapshotRestores", "ec2:DescribeImageReferences", "eks:ListCapabilities",  # moto has none of them
             "globalaccelerator:ListAccelerators",  # nor Global Accelerator
             "cloudwatch:DescribeAlarms", "route53:ListTrafficPolicyInstances",  # CBOR for CloudWatch; no traffic policies in moto
             "ec2:DescribeCapacityReservations",  # moto answers Capacity Reservation calls with a 500
             "ecs:DescribeCapacityProviders",  # moto 500s when no names are given (real AWS lists all)
             "kinesis:DescribeAccountSettings",  # moto lacks Kinesis account settings
             "dms:DescribeReplicationConfigs",  # nor DMS Serverless configurations (a 500)
             "fsx:DescribeVolumes",  # moto fsx has create/describe/delete file systems and backups, not volumes
             "fsx:DescribeDataRepositoryAssociations",  # moto fsx has no data repository associations
             "rolesanywhere:ListTrustAnchors"}  # moto has no IAM Roles Anywhere
# Without ListCapabilities the planted empty EKS cluster stays unknown here (unit tests cover it);
# the one with a node group must still stay quiet.
unexpected = [x for x in r["skipped"] if x["what"] not in moto_gaps]
if unexpected:
    bad.append(f"skipped: {unexpected}")
if bad:
    print("E2E FAIL:\n  " + "\n  ".join(bad)); sys.exit(1)
print(f"E2E PASS: all {len(want)} free checks found their planted waste, no false positives, total ${r['total_monthly_usd']:.2f}/mo")
PY

# rds-old-class needs a live database, but moto gives every database the same
# DbiResourceId, so a live one would make e2e-gone's snapshot look renamed
# (real IDs are unique): it gets a scan of its own and is removed again.
aws rds create-db-instance --db-instance-identifier e2e-old-class --db-instance-class db.m4.large --engine mysql --engine-version 8.0.36 --allocated-storage 20 --master-username e2e --master-user-password e2e-password-1 > /dev/null
aws rds create-db-instance --db-instance-identifier e2e-graviton --db-instance-class db.m5.large --engine mysql --engine-version 8.0.36 --allocated-storage 20 --master-username e2e --master-user-password e2e-password-1 > /dev/null
"$BIN" -regions $R -json -min-usd 0 > .e2e/report-old-class.json 2> /dev/null
aws rds delete-db-instance --db-instance-identifier e2e-old-class --skip-final-snapshot > /dev/null
aws rds delete-db-instance --db-instance-identifier e2e-graviton --skip-final-snapshot > /dev/null
python3 - <<'PY'
import json, sys
r = json.load(open(".e2e/report-old-class.json"))["findings"]
f = [x for x in r if x["check"] == "rds-old-class"]
if len(f) != 1 or f[0]["resource"] != "e2e-old-class" or not f[0].get("priced") or "db.m6g.large" not in f[0]["detail"]:
    print(f"E2E FAIL (rds-old-class): want e2e-old-class priced against db.m6g.large: {f}"); sys.exit(1)
g = [x for x in r if x["check"] == "rds-graviton"]
if len(g) != 1 or g[0]["resource"] != "e2e-graviton" or not g[0].get("priced") or "db.m6g.large" not in g[0]["detail"]:
    print(f"E2E FAIL (rds-graviton): want e2e-graviton priced against db.m6g.large: {g}"); sys.exit(1)
PY

# Acknowledgements and explain: ignoring the planted 100 GiB disk moves it
# out of the total, and explain finds a finding by its ID.
VOLID=$(python3 -c "import json,sys; r=json.load(open('.e2e/report.json')); print(next(f['id'] for f in r['findings'] if f['check']=='unattached-ebs' and sys.argv[1] in f['resource']))" "$VOL")
printf 'ignore:\n  - id: %s\n    reason: e2e restore drill\n    owner: e2e\n    until: 2099-01-01\n  - check: idle-nat\n    reason: matches nothing here\n' "$VOLID" > .e2e/ignore.yaml
"$BIN" -regions $R -json -ignore-file .e2e/ignore.yaml -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -secret-days 0 -min-usd 0 > .e2e/report-ack.json 2> /dev/null
"$BIN" explain "$VOLID" -from .e2e/report.json > .e2e/explain.txt
python3 - "$VOLID" <<'PY'
import json, sys
vid = sys.argv[1]
a, b = json.load(open(".e2e/report.json")), json.load(open(".e2e/report-ack.json"))
ex = open(".e2e/explain.txt").read()
bad = []
if not any(x["id"] == vid and x["ack_reason"] == "e2e restore drill" for x in b.get("acknowledged", [])):
    bad.append("the acknowledged disk is not listed as acknowledged")
if any(x["id"] == vid for x in b["findings"]):
    bad.append("the acknowledged disk is still a finding")
if abs((a["total_monthly_usd"] - b["total_monthly_usd"]) - 10.0) > 0.01:
    bad.append(f"total went {a['total_monthly_usd']} -> {b['total_monthly_usd']}, want 10.00 less")
if not any(u.get("check") == "idle-nat" for u in b.get("unused_rules", [])):
    bad.append("the rule matching nothing is not reported")
if vid not in ex or "Read with (read-only calls): ec2:DescribeVolumes" not in ex:
    bad.append("explain output incomplete")
if bad:
    print("E2E FAIL (acknowledge/explain):\n  " + "\n  ".join(bad)); sys.exit(1)
print(f"E2E PASS (acknowledge/explain): {vid} acknowledged, total down $10.00, unused rule reported, explain works")
PY

# Paid plans, when the seller's signing key is on this machine: a Team key for
# moto's account, a 0-day usage window (moto resources are brand new), and the
# HTML report.
SIGNKEY=${COSTHOUND_SIGNING_KEY:-$HOME/.config/costhound-seller/signing.key}
if [ -f "$SIGNKEY" ]; then
  go build -tags pro -o bin/costhound-license ./cmd/costhound-license
  KEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan team -accounts 123456789012 -id e2e-team)
  HIST=$(mktemp -d)
  # Terraform state that manages the planted orders table, with a secret costhound must never repeat.
  mkdir -p .e2e/tf
  printf '%s\n' '{"version": 4, "resources": [{"mode": "managed", "type": "aws_dynamodb_table", "name": "orders", "instances": [{"attributes": {"id": "e2e-orders", "arn": "arn:aws:dynamodb:eu-west-1:123456789012:table/e2e-orders", "e2e_secret": "e2e-tf-secret-value"}}]}]}' > .e2e/tf/prod.tfstate
  "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -html .e2e/report.html -ics .e2e/cliffs.ics -tf-state .e2e/tf -history-dir "$HIST" -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-team.json 2> .e2e/team.err
  rm -f .e2e/redact.key .e2e/redact-map.json .e2e/report-full.json
  "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -redact -redact-full .e2e/report-full.json -redact-key .e2e/redact.key -redact-map .e2e/redact-map.json -no-history \
    -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-redacted.json 2> .e2e/redact.err || true # a refusal is reported below
  # Signed: a key of our own, a signed redacted copy, verify it, then a tampered copy must fail.
  rm -f .e2e/keys/report-signing.key .e2e/keys/report-signing.pub .e2e/signed.json .e2e/signed.json.sig
  "$BIN" keygen -dir .e2e/keys > .e2e/keygen.out 2>&1 || true
  "$BIN" -regions $R -license "$KEY" -usage-days 0 -no-history -redact -redact-key .e2e/redact.key -sign .e2e/signed.json -sign-key .e2e/keys/report-signing.key \
    -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > /dev/null 2> .e2e/sign.err || true
  "$BIN" verify -key .e2e/keys/report-signing.pub .e2e/signed.json > .e2e/verify-ok.out 2>&1 && echo 0 > .e2e/verify-ok.code || echo $? > .e2e/verify-ok.code
  sed 's/"total_monthly_usd": *[0-9.]*/"total_monthly_usd": 1/' .e2e/signed.json > .e2e/tampered.json && cp .e2e/signed.json.sig .e2e/tampered.json.sig
  "$BIN" verify -key .e2e/keys/report-signing.pub .e2e/tampered.json > .e2e/verify-bad.out 2>&1 && echo 0 > .e2e/verify-bad.code || echo $? > .e2e/verify-bad.code
  python3 - "$TRANSFER" "$DMS" <<'PY'
import hashlib, json, os, sys
transfer, dms = sys.argv[1:]
r = json.load(open(".e2e/report-team.json"))
checks = {f["check"] for f in r["findings"]}
bad = []
if r["plan"] != "team":
    bad.append(f"plan is {r['plan']}")
# Moto does not emit daily S3 storage metrics. Unit tests cover the tiering decision.
if "s3-standard-no-tiering" in checks:
    bad.append("S3 tiering needs a daily StandardStorage datapoint")
if any(f["check"] == "idle-network-firewall" for f in r["findings"]):
    bad.append("idle-network-firewall judged a firewall it can't see the endpoints or metrics of")
# nat-cross-az needs every day of NAT bytes from CloudWatch, which moto can't
# serve (CBOR): it must stay quiet rather than guess. Unit tests cover the rule.
if "nat-cross-az" in checks:
    bad.append("nat-cross-az judged a NAT gateway without its CloudWatch bytes")
# nlb-cross-zone also needs every day of ProcessedBytes from CloudWatch.
if "nlb-cross-zone" in checks:
    bad.append("nlb-cross-zone judged a load balancer without its CloudWatch bytes")
# tgw-vpc-peering needs every day of attachment bytes from CloudWatch too.
if "tgw-vpc-peering" in checks:
    bad.append("tgw-vpc-peering judged a Transit Gateway without its CloudWatch bytes")
# endpoint-extra-zones: moto's endpoints sit in one subnet each and are minutes
# old, so none has a zone to give up. Unit tests cover the rule.
if "endpoint-extra-zones" in checks:
    bad.append("endpoint-extra-zones judged an endpoint in one zone or younger than the usage window")
# nat-share-nonprod needs every day of NAT bytes from CloudWatch, like nat-cross-az.
if "nat-share-nonprod" in checks:
    bad.append("nat-share-nonprod judged a NAT gateway without its CloudWatch bytes")
if not any(f["check"] == "opensearch-extended-support" and f["resource"] == "e2e-old-search" for f in r["findings"]):
    bad.append("opensearch-extended-support missed the planted Elasticsearch 7.4 domain")
# moto can't answer CloudWatch's CBOR protocol (the Go SDK's default since
# 2025), so usage-based checks are proven by scripts/real-aws-smoke.sh instead.
known = {"cloudwatch:GetMetricData", "cloudwatch:ListMetrics", "cost-optimization-hub:ListRecommendations",
         "compute-optimizer:GetEnrollmentStatus", "compute-optimizer:GetEC2InstanceRecommendations",
         "compute-optimizer:GetAutoScalingGroupRecommendations", "compute-optimizer:GetEBSVolumeRecommendations",
         "compute-optimizer:GetLambdaFunctionRecommendations",
         "pricing:GetProducts", "ec2:DescribeFastSnapshotRestores",
         "ec2:DescribeImageReferences", "eks:DescribeClusterVersions", "eks:ListCapabilities", "ec2:DescribeClientVpnEndpoints",
         "network-firewall:ListFirewalls", "cloudwatch:DescribeAlarms", "route53:ListTrafficPolicyInstances", "ec2:DescribeCapacityReservations",
         "lambda:ListProvisionedConcurrencyConfigs",  # moto: 404
         "elasticmapreduce:GetAutoTerminationPolicy",  # moto: 500 (not implemented)
         "aoss:ListCollectionGroups",  # moto: 500 (no collection groups)
         "dms:DescribeReplicationConfigs",  # no DMS Serverless configurations
         "dms:DescribeReplications",  # no DMS Serverless runtime state
         "transfer:ListUsers",  # Moto can create users but cannot list them
         "kinesis:DescribeAccountSettings",  # moto lacks Kinesis account settings
         "appstream:DescribeFleets",  # moto has no AppStream backend
         "lightsail:GetInstances", "lightsail:GetStaticIps", "lightsail:GetDisks", "lightsail:GetLoadBalancers",  # moto has no Lightsail backend
         "fsx:DescribeVolumes",  # moto fsx has create/describe/delete file systems and backups, not volumes
         "fsx:DescribeDataRepositoryAssociations",  # moto fsx has no data repository associations
         "rolesanywhere:ListTrustAnchors",  # moto has no IAM Roles Anywhere
         # no reservations in moto (Team: commitments-expiring)
         "ec2:DescribeReservedInstances", "rds:DescribeReservedDBInstances", "elasticache:DescribeReservedCacheNodes",
         "es:DescribeReservedInstances", "redshift:DescribeReservedNodes", "savingsplans:DescribeSavingsPlans",
         # commitment-underused: unjudged when the reservation lists fail; moto has no Cost Explorer utilization
         "ce:GetReservationUtilization", "ce:GetSavingsPlansUtilizationDetails",
         # the Go SDK speaks CBOR to MemoryDB too (since v1.43), which moto can't answer
         "memorydb:DescribeClusters",
         "rds:DescribeDBProxies", "dax:DescribeClusters", "wafv2:ListWebACLs",
         # moto has no Global Accelerator
         "globalaccelerator:ListAccelerators",  # the Go SDK speaks CBOR to Network Firewall too, which moto can't answer  # moto has no Cost Optimization Hub, Price List, AMI references or EKS version table and capabilities
         # Direct Connect: moto has describe_connections; keep as a gap if this build lacks it
         "directconnect:DescribeConnections",
         "bedrock:ListProvisionedModelThroughputs",  # moto Bedrock has no Provisioned Throughput
         "kendra:ListIndices",  # moto has no Kendra backend
         "cloudhsm:DescribeClusters",  # moto has no CloudHSM v2 backend (404)
         "glue:ListSessions", "glue:GetSession", "glue:GetDevEndpoints",  # moto Glue has no interactive sessions / GetDevEndpoints path used here
         "neptune-graph:ListGraphs", "cassandra:ListKeyspaces",  # moto has neither backend
         # This Moto build has no App Runner or DocumentDB Elastic backend.
         "apprunner:ListServices", "docdb-elastic:ListClusters",
         "comprehend:ListEndpoints",  # moto Comprehend has no endpoints API (404)
         "ecs:DescribeCapacityProviders"}  # moto 500s when no names are given (real AWS lists all)
other = [x for x in r["skipped"] if x["what"] not in known]
if other:
    bad.append(f"unexpected skips: {other}")
calls = r.get("run", {}).get("calls", [])
read_ok = {c["operation"] for c in calls if c["outcome"] == "ok"}
for op in ("ListServers", "DescribeServer", "ListResolverEndpoints", "DescribeReplicationInstances", "DescribeReplicationTasks", "DescribeFileSystems"):
    if op not in read_ok:
        bad.append(f"expected the SDK inventory read {op} to succeed")
# Prefer a successful DescribeConnections when moto serves it (planted connection above).
if "DescribeConnections" not in read_ok and not any(x["what"] == "directconnect:DescribeConnections" for x in r["skipped"]):
    bad.append("expected DescribeConnections to succeed or be skipped as a moto gap")
if not any(c["operation"] == "ListUsers" for c in calls):
    bad.append("expected a user inventory read for the stopped Transfer server")
notebooks = [f for f in r["findings"] if f["check"] == "idle-sagemaker-notebook"]
if (len(notebooks) != 1 or notebooks[0]["resource"] != "e2e-old-notebook"
        or notebooks[0].get("confidence") != "low"
        or abs(notebooks[0].get("monthly_usd", 0) - 36.50) > 0.001
        or "EBS storage costs $1.40/mo" not in notebooks[0].get("detail", "")):
    bad.append("expected only the old notebook at low confidence, $36.50/mo compute savings and $1.40/mo EBS in detail")
if "idle-ecs-service" in checks:
    bad.append("idle-ecs-service judged the running ECS service without readable target group traffic")
for op in ("ListServices", "DescribeServices", "DescribeTaskDefinition"):
    if op not in read_ok:
        bad.append(f"expected the ECS inventory read {op} to succeed")
if {"idle-bedrock-provisioned-throughput", "idle-kendra-index"} & checks:
    bad.append("found idle Bedrock or Kendra resources without usage data")
if {"idle-emr-serverless-app", "idle-neptune-graph", "keyspaces-provisioned-unused"} & checks:
    bad.append("new service checks judged resources without daily usage data")
for op in ("ListApplications", "GetApplication", "ListJobRuns"):
    if op not in read_ok:
        bad.append(f"expected the EMR Serverless inventory read {op} to succeed")
if any(b"e2e-emr-serverless-settings-marker" in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
    bad.append("an EMR Serverless runtime setting leaked into the output")
for op in ("ListNotebookInstances", "DescribeNotebookInstance", "DescribeCanaries"):
    if op not in read_ok:
        bad.append(f"expected the SDK inventory read {op} to succeed")
if "stale-synthetics-canary" in checks:
    bad.append("judged Synthetics without full daily CloudWatch data")
if not os.path.getsize(".e2e/report.html") > 10000:
    bad.append("HTML report missing or tiny")
tf = next((f for f in r["findings"] if f["check"] == "dynamodb-no-autoscaling" and f["resource"] == "e2e-orders"), {})
if tf.get("tf_address") != "aws_dynamodb_table.orders" or not tf.get("fix", [""])[0].startswith("# managed by Terraform"):
    bad.append(f"-tf-state: the orders table must be marked as managed: {tf.get('tf_address')!r} {tf.get('fix', [])[:1]}")
if any(b"e2e-tf-secret-value" in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
    bad.append("-tf-state: a value from the state file leaked into the output")
if any(b"e2e-stage-variable-secret" in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
    bad.append("an API Gateway stage variable leaked into the output (costhound must never keep them)")
if any(b"e2e-ecs-env-secret-value" in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
    bad.append("an ECS container's environment leaked into the output (costhound never keeps container definitions)")
if any(b"e2e-lambda-env-secret-value" in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
    bad.append("a Lambda environment variable leaked into the output (costhound never keeps them)")
for secret in (b"e2e-hive-secret-value", b"e2e-step-secret-value", b"e2e-kdc-secret-value"):
    if any(secret in open(p, "rb").read() for p in (".e2e/report-team.json", ".e2e/report.html", ".e2e/team.err")):
        bad.append(f"an EMR secret leaked into the output: {secret.decode()} (configurations, steps and Kerberos settings are never kept)")
ics = open(".e2e/cliffs.ics", "rb").read() if os.path.exists(".e2e/cliffs.ics") else b""
if not ics.startswith(b"BEGIN:VCALENDAR\r\n") or not ics.endswith(b"END:VCALENDAR\r\n") or ics.count(b"BEGIN:VEVENT") < len(r.get("upcoming") or []):
    bad.append(f"-ics: not a calendar of the {len(r.get('upcoming') or [])} upcoming cliff(s): {ics[:80]!r}")
# -redact: no planted name or ID may survive, the tokens map back,
# and the commitment matches the full report's bytes.
import re
red = open(".e2e/report-redacted.json").read()
rj = json.loads(red) if red.strip() else {}
full_bytes = open(".e2e/report-full.json", "rb").read() if os.path.exists(".e2e/report-full.json") else b""
# Every planted name or ID the full report shows: in resources, and in facts
# (which also name what a summing-up finding's text lists).
plain = {"window_days", "max_bytes", "state", "engine", "node_type", "nodes", "instance_type", "instances", "brokers",
         "has_lifecycle", "has_rules", "replication_group", "type", "from_type", "size_gib", "lb_type", "version", "class"}
idre = re.compile(r"^[a-z]+(-[a-z]+)*-[0-9a-f]{8,17}$")
# Also check the planted identities when unsupported Moto reads leave their
# Pro findings unknown. The unredacted Free report above checks the DMS name.
names = {"123456789012", transfer, dms, "e2e-dms-idle", "e2e-transfer-user"}
for f in r["findings"]:
    words = [f["resource"].split(" ")[0]] + [w for k, v in (f.get("facts") or {}).items() if k not in plain for w in v.split()]
    names |= {w for w in words if w.startswith(("e2e", "/e2e")) or idre.match(w)}
# And every planted name the full report's own wording shows, fix commands
# and facts aside (the copy drops them): a name that is only in prose is one
# the redactor can't collect, so it must be caught here, not trusted.
prose = re.compile(r"(?<![A-Za-z0-9_-])/?e2e(?:[A-Za-z0-9_-]+|(?=/[A-Za-z0-9_-]))(?:/[A-Za-z0-9_-]+)*")
for f in r["findings"] + (r.get("upcoming") or []):
    names |= set(prose.findall(json.dumps({k: v for k, v in f.items() if k not in ("fix", "facts")})))
leaked = sorted(n for n in names if n in red)
if not rj or leaked or not rj.get("redaction", {}).get("commitment") or any(f.get("fix") or f.get("facts") for f in rj["findings"]):
    bad.append(f"redacted report: leaked {leaked[:5]}, commitment {rj.get('redaction')}, {open('.e2e/redact.err').read()[-300:]}")
elif not full_bytes or hashlib.sha256(full_bytes).hexdigest() != rj["redaction"]["commitment"]:
    bad.append("the redacted copy's commitment must match the full report file")
else:
    full = json.loads(full_bytes)
    if len(rj["findings"]) != len(full["findings"]) or rj["total_monthly_usd"] != full["total_monthly_usd"]:
        bad.append("the redacted copy must keep every finding and the total")
    if "123456789012" not in json.load(open(".e2e/redact-map.json")).values():
        bad.append("the redaction map must lead back to the account")
# Signed reports: the signed copy verifies; a changed one doesn't.
ok_code, bad_code = open(".e2e/verify-ok.code").read().strip(), open(".e2e/verify-bad.code").read().strip()
if "fingerprint" not in open(".e2e/keygen.out").read():
    bad.append(f"keygen: {open('.e2e/keygen.out').read()[-300:]}")
elif ok_code != "0" or "OK:" not in open(".e2e/verify-ok.out").read() or "redacted copy" not in open(".e2e/verify-ok.out").read():
    bad.append(f"verify of the signed copy: exit {ok_code}: {open('.e2e/verify-ok.out').read()[-400:]} {open('.e2e/sign.err').read()[-300:]}")
elif bad_code != "1" or "has changed since it was signed" not in open(".e2e/verify-bad.out").read():
    bad.append(f"verify of a changed copy: exit {bad_code}: {open('.e2e/verify-bad.out').read()[-300:]}")
skipped = sorted({s["what"] + " " + s["error"] for s in r["skipped"]})
if bad:
    print("E2E FAIL (team):\n  " + "\n  ".join(bad)); sys.exit(1)
print(f"E2E PASS (team): {len(r['findings'])} findings, HTML report written, redacted copy leaks none of {len(names)} names, signed copy verifies and a changed one fails; known moto gaps skipped: {skipped or 'nothing'}")
PY

  # Savings ledger: delete the planted disk, scan again with the same
  # thresholds, and the ledger must show one verified $10/mo fix.
  aws ec2 delete-volume --volume-id "$VOL"
  "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -history-dir "$HIST" -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-team2.json 2> /dev/null
  python3 - <<'PY'
import json, sys
l = json.load(open(".e2e/report-team2.json")).get("ledger") or {}
if l.get("this_run_fixes") != 1 or abs(l.get("this_run_monthly_usd", 0) - 10.0) > 0.01 or l.get("fixes") != 1:
    print(f"E2E FAIL (ledger): {l}"); sys.exit(1)
print(f"E2E PASS (ledger): deleting the planted disk = 1 verified fix, ${l['monthly_usd_now']:.2f}/mo no longer spent")
PY

  # aurora-serverless-pause: an Aurora Serverless v2 cluster gets a scan of
  # its own (moto gives every database the same DbiResourceId, which would
  # make e2e-gone's snapshot look renamed). Its hours come from CloudWatch,
  # which moto can't serve (CBOR), so it stays unknown here; the loader must
  # still find its Serverless v2 instance (it then asks for the engine
  # version, which moto answers with a 500) and judge nothing.
  #
  # idle-opensearch-serverless rides along: a vector collection outside
  # groups. moto lists and describes collections, but has no collection
  # groups (a 500) and no CloudWatch, so the collection must stay unjudged:
  # no finding, and the group read (made after the collections) skipped.
  PROKEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan pro -accounts 123456789012 -id e2e-pro-aurora)
  # (moto needs a KmsARN in the encryption policy: it has no AWS owned key)
  aws opensearchserverless create-security-policy --name e2e-kb-enc --type encryption --policy '{"Rules":[{"ResourceType":"collection","Resource":["collection/e2e-kb"]}],"AWSOwnedKey":false,"KmsARN":"arn:aws:kms:us-east-1:123456789012:key/e2e-kb-key"}' > /dev/null
  AOSSID=$(aws opensearchserverless create-collection --name e2e-kb --type VECTORSEARCH --query createCollectionDetail.id --output text)
  aws rds create-db-cluster --db-cluster-identifier e2e-aurora --engine aurora-mysql --engine-version 8.0.mysql_aurora.3.08.0 --master-username e2e --master-user-password e2e-password-1 --serverless-v2-scaling-configuration MinCapacity=0.5,MaxCapacity=4 > /dev/null
  aws rds create-db-instance --db-instance-identifier e2e-aurora-1 --db-cluster-identifier e2e-aurora --engine aurora-mysql --db-instance-class db.serverless > /dev/null
  "$BIN" -regions $R -license "$PROKEY" -usage-days 0 -json -no-history -min-usd 0 > .e2e/report-aurora.json 2> /dev/null
  aws rds delete-db-instance --db-instance-identifier e2e-aurora-1 --skip-final-snapshot > /dev/null
  aws rds delete-db-cluster --db-cluster-identifier e2e-aurora --skip-final-snapshot > /dev/null
  aws opensearchserverless delete-collection --id "$AOSSID" > /dev/null
  python3 - <<'PY'
import json, sys
r = json.load(open(".e2e/report-aurora.json"))
what = {s["what"] for s in r["skipped"]}
bad = []
if r["plan"] != "pro":
    bad.append(f"plan is {r['plan']}")
if "rds:DescribeDBEngineVersions" not in what:
    bad.append(f"the Serverless v2 instance wasn't found (no engine-version read): {sorted(what)}")
if any(f["check"] == "aurora-serverless-pause" for f in r["findings"]):
    bad.append("aurora-serverless-pause judged a cluster whose hours it couldn't read")
if "aoss:ListCollectionGroups" not in what or what & {"aoss:ListCollections", "aoss:BatchGetCollection"}:
    bad.append(f"the OpenSearch Serverless collection wasn't listed and described before the group read: {sorted(what)}")
if any(f["check"] == "idle-opensearch-serverless" for f in r["findings"]):
    bad.append("idle-opensearch-serverless judged a collection whose requests it couldn't read")
if bad:
    print("E2E FAIL (aurora):\n  " + "\n  ".join(bad)); sys.exit(1)
print("E2E PASS (aurora): the Serverless v2 cluster's instance and the OpenSearch Serverless collection found, nothing judged without their metrics")
PY

  # Team automation: the summary goes to a local fake webhook, and the CI gate
  # must exit 3 when the waste is over the limit.
  HOOKPORT=$((PORT + 1))
  python3 - "$HOOKPORT" > .e2e/hook.json <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200); self.end_headers()
        sys.stdout.write(body.decode()); sys.stdout.flush()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).handle_request()
PY
  HOOK=$!
  sleep 0.5
  set +e
  "$BIN" -regions $R -license "$KEY" -no-history -slack-webhook "http://127.0.0.1:$HOOKPORT/hook" -fail-over 1 -min-usd 0 > /dev/null 2> .e2e/gate.err
  GATE=$?
  "$BIN" -regions $R -license "$KEY" -no-history -fail-on-unowned 1 -min-usd 0 > /dev/null 2> .e2e/gate-unowned.err
  GATE2=$?
  # -fail-scope: the state in .e2e/tf manages only the orders table (unpriced, owned), so a
  # Terraform-scoped gate passes and one scoped outside it fails; without state it's refused.
  "$BIN" -regions $R -license "$KEY" -no-history -tf-state .e2e/tf -fail-scope terraform -fail-over 1 -fail-on-unowned 1 -min-usd 0 > /dev/null 2> .e2e/gate-tf.err
  GATE3=$?
  "$BIN" -regions $R -license "$KEY" -no-history -tf-state .e2e/tf -fail-scope outside -fail-over 1 -min-usd 0 > /dev/null 2> .e2e/gate-out.err
  GATE4=$?
  "$BIN" -regions $R -license "$KEY" -no-history -fail-scope outside -fail-over 1 -min-usd 0 > /dev/null 2> .e2e/gate-notf.err
  GATE5=$?
  set -e
  wait $HOOK 2> /dev/null || true
  python3 - "$GATE" "$GATE2" "$GATE3" "$GATE4" "$GATE5" <<'PY'
import json, sys
gate, gate2, gate3, gate4, gate5 = (int(a) for a in sys.argv[1:6])
msg = json.load(open(".e2e/hook.json"))["text"]
bad = []
if gate != 3:
    bad.append(f"-fail-over exit code {gate}, want 3")
if "Estimated waste" not in msg or "123456789012" not in msg:
    bad.append(f"webhook message: {msg!r}")
if "Unowned:" not in msg or "By owner: " not in msg or "data-eng" not in msg:  # the payments disk is gone by now (ledger part)
    bad.append(f"the webhook message must lead with unowned waste and owners: {msg!r}")
if gate2 != 3 or "no owner tag is over the -fail-on-unowned limit" not in open(".e2e/gate-unowned.err").read():
    bad.append(f"-fail-on-unowned exit code {gate2}, want 3: {open('.e2e/gate-unowned.err').read()[-500:]}")
if gate3 != 0:
    bad.append(f"-fail-scope terraform: only the unpriced, owned orders table is managed, exit {gate3}, want 0: {open('.e2e/gate-tf.err').read()[-500:]}")
if gate4 != 3 or "outside the Terraform state given" not in open(".e2e/gate-out.err").read():
    bad.append(f"-fail-scope outside: exit {gate4}, want 3: {open('.e2e/gate-out.err').read()[-500:]}")
if gate5 != 2 or "needs -tf-state" not in open(".e2e/gate-notf.err").read():
    bad.append(f"-fail-scope without -tf-state: exit {gate5}, want 2: {open('.e2e/gate-notf.err').read()[-300:]}")
if bad:
    print("E2E FAIL (team automation):\n  " + "\n  ".join(bad)); sys.exit(1)
print("E2E PASS (team automation): summary with owners posted to the webhook, CI gates (-fail-over, -fail-on-unowned) exited 3, -fail-scope kept them to Terraform or outside it")
PY

  # Organization scan: a member account with its own waste, reached through
  # an assumed role, merged into one report.
  ORG=$(q organizations create-organization --feature-set ALL --query Organization.Id)
  MEMBER=$(q organizations create-account --email e2e-member@example.com --account-name e2e-member --query CreateAccountStatus.AccountId)
  read -r AK SK ST <<< "$(q sts assume-role --role-arn "arn:aws:iam::$MEMBER:role/CosthoundReadOnly" --role-session-name e2e --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]')"
  MVOL=$(AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST q ec2 create-volume --availability-zone ${R}a --size 50 --volume-type gp3 --query VolumeId)
  ORGKEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan team -org "$ORG" -id e2e-org)
  "$BIN" -org -regions $R -license "$ORGKEY" -no-history -json -html .e2e/report-org.html -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -secret-days 0 -min-usd 0 > .e2e/report-org.json 2> .e2e/org.err
  python3 - "$MEMBER" "$MVOL" <<'PY'
import json, sys
member, mvol = sys.argv[1:]
r = json.load(open(".e2e/report-org.json"))
ids = {a["id"]: a for a in r.get("accounts", [])}
bad = []
if set(ids) != {"123456789012", member}:
    bad.append(f"accounts = {list(ids)}")
if not any(f.get("account") == member and mvol in f["resource"] and f["check"] == "unattached-ebs" for f in r["findings"]):
    bad.append(f"member volume {mvol} not reported under account {member}")
if any(a.get("error") for a in ids.values()):
    bad.append(f"account errors: {[a for a in ids.values() if a.get('error')]}")
if abs(sum(a["total_monthly_usd"] for a in ids.values()) - r["total_monthly_usd"]) > 0.01:
    bad.append("account totals don't add up to the total")
if bad:
    print("E2E FAIL (organization):\n  " + "\n  ".join(bad)); sys.exit(1)
print(f"E2E PASS (organization): {len(ids)} accounts merged, member's volume found under {member}, total ${r['total_monthly_usd']:.2f}/mo")
PY

  # Fix bundles: costhound plan, then the generated scripts run against moto
  # (the open-source tree has no fix bundles, nor this part).
  if [ -f scripts/e2e-bundle.sh ]; then
    . scripts/e2e-bundle.sh
  fi
  . scripts/e2e-pro29.sh
  . scripts/e2e-pro29b.sh
  . scripts/e2e-pro29c.sh
  . scripts/e2e-pro29d.sh
  . scripts/e2e-pro29e.sh
  . scripts/e2e-pro29f.sh
  . scripts/e2e-pro29g.sh
  . scripts/e2e-pro29h.sh
  . scripts/e2e-pro29i.sh
  . scripts/e2e-pro29j.sh
fi
