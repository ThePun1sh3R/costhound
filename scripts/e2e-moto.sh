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
# The open-source build (go install): its free checks are what the free-check
# parts below assert. The official release ($BIN) runs every check without a
# key; the keyless-release part checks that and what stays paid.
OSSBIN=bin/costhound-oss
go build -o "$OSSBIN" . || { echo "can't build the open-source binary" >&2; exit 1; }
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
# Backdate EBS volumes and ELBv2 load balancers tagged e2e-age=old: under a
# day old, unattached-ebs and idle-load-balancer report at low confidence and
# their fixes refuse (a volume mid-restore, a load balancer mid-deploy).
"$VENV/bin/python" - "$PORT" > .e2e/moto.log 2>&1 <<'PYMOTO' &
import gzip
import json
import sys
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from io import BytesIO
from urllib.parse import parse_qs, unquote
from uuid import uuid4

from botocore.parsers import RpcV2CBORParser
from botocore.serialize import RpcV2CBORSerializer
from botocore.session import get_session
from moto.acmpca.models import CertificateAuthority, acmpca_backends
from moto.apigateway.responses import APIGatewayResponse
from moto.cloudhsmv2.models import cloudhsmv2_backends
from moto.cloudwatch.models import cloudwatch_backends
from moto.directconnect.models import Connection, DirectConnectBackend
from moto.dynamodb.models import dynamodb_backends
from moto.dms.models import FakeReplicationInstance
from moto.efs.models import efs_backends
from moto.awslambda.models import lambda_backends
from moto.ecs.models import ContainerInstance, EC2ContainerServiceBackend, Service, ecs_backends
from moto.ec2.models.nat_gateways import NatGateway
from moto.core.responses import ActionResult
from moto.ec2.models import ec2_backends
from moto.ec2.models.elastic_block_store import Volume
from moto.elbv2.models import FakeLoadBalancer, elbv2_backends
from moto.elasticache.models import CacheCluster, elasticache_backends
from moto.ec2.responses.instances import InstanceResponse
from moto.ec2.responses.reserved_instances import ReservedInstances
from moto.ec2.responses.spot_instances import SpotInstances
from moto.emrserverless.models import Application, EMRServerlessBackend
from moto.kinesis.models import Stream
from moto.moto_server.werkzeug_app import DomainDispatcherApplication
from moto.osis.models import Pipeline
from moto.rds.models import DBProxy, rds_backends
from moto.route53resolver.models import ResolverEndpoint
from moto.server import main
from moto.sagemaker.models import FakeSagemakerNotebookInstance
from moto.synthetics.models import Canary
from moto.timestreaminfluxdb.models import InstanceStatus, TimestreamInfluxDBBackend
from moto.transfer.models import transfer_backends
from moto.transfer.types import Server, ServerState
from moto.mq.models import Broker, mq_backends
from moto.kafka.models import KafkaBackend, kafka_backends
from moto.dax.models import dax_backends
from moto.redshift.models import Cluster as RedshiftCluster, Snapshot, redshift_backends
from moto.memorydb.models import MemoryDBCluster, memorydb_backends
from moto.emr.models import emr_backends
from moto.opensearch.models import opensearch_backends
from moto.wafv2.models import wafv2_backends
from moto.backup.models import backup_backends
from moto.ce.responses import CostExplorerResponse
from moto.eks.models import Cluster, eks_backends
from moto.fsx.models import FileSystem, fsx_backends
from moto.logs.models import LogGroup
from moto.logs.responses import LogsResponse
from moto.s3.models import s3_backends
from moto.workspaces.models import WorkSpacesBackend, workspaces_backends
from moto.glue.models import FakeSession, glue_backends
from moto.comprehend.models import Endpoint, comprehend_backends
from moto.shield.models import shield_backends
from moto.core.utils import utcnow as moto_utcnow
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

# Moto stamps every volume and load balancer "now". One tagged e2e-age=old
# reads as 30 days old, in every region and for as long as it keeps the tag
# (a rollback that restores the tags restores the age).
def volume_created(self):
    created = self.__dict__["e2e_created"]
    if self.ec2_backend.tags.get(self.id, {}).get("e2e-age") == "old":
        created -= timedelta(days=30)
    return created
Volume.create_time = property(volume_created, lambda self, value: self.__dict__.__setitem__("e2e_created", value))

def load_balancer_created(self):
    created = self.__dict__["e2e_created"]
    region, account = self.arn.split(":")[3:5]
    tags = elbv2_backends[account][region].tagging_service.get_tag_dict_for_resource(self.arn)
    if tags.get("e2e-age") == "old":
        created = (moto_utcnow() - timedelta(days=30)).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    return created
FakeLoadBalancer.created_time = property(
    load_balancer_created, lambda self, value: self.__dict__.__setitem__("e2e_created", value))

# Age the bundle stream so empty metrics cover its full usage window.
kinesis_summary = Stream.to_json_summary
def bundle_kinesis_summary(self):
    response = kinesis_summary(self)
    if self.stream_name == "e2e-bundle-clicks" and self.tags.get("e2e-age") == "old":
        response["StreamDescriptionSummary"]["StreamCreationTimestamp"] -= timedelta(days=40)
    return response
Stream.to_json_summary = bundle_kinesis_summary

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
    # 29l, 30d and 30e need settled services older than their usage windows.
    if str(self.name).startswith(("e2e-pro29l-", "e2e-pro30d-", "e2e-pro30e-")):
        old = datetime.now(timezone.utc) - timedelta(days=40)
        self.created_at = old
        self.running_count = self.desired_count
        self.pending_count = 0
        for d in self.deployments:
            d["createdAt"] = old
            d["updatedAt"] = old
            d["runningCount"] = self.desired_count
            d["pendingCount"] = 0
            d["desiredCount"] = self.desired_count
            d["rolloutState"] = "COMPLETED"
Service.__init__ = init_fixture_ecs_service

# Moto leaves deleted services INACTIVE and still returns them from ListServices.
# Finish the deletion of a 30d fixture so the scan sees a complete listing without it.
delete_ecs_service = EC2ContainerServiceBackend.delete_service
def delete_fixture_ecs_service(self, cluster_name, service_name, force):
    service = delete_ecs_service(self, cluster_name, service_name, force)
    if service.cluster_name == "e2e-pro30d" and service.name.startswith("e2e-pro30d-"):
        del self.services[f"{service.cluster_name}:{service.name}"]
    return service
EC2ContainerServiceBackend.delete_service = delete_fixture_ecs_service

# Moto stores scheduled actions but does not execute them. The 30d fixture
# uses a tag to remove one night of CPU and memory points after enabling scaling.
tag_ecs_resource = EC2ContainerServiceBackend.tag_resource
def tag_fixture_ecs_resource(self, arn, tags):
    tag_ecs_resource(self, arn, tags)
    dark_start = tags.get("e2e-dark-start")
    service = self.services.get("e2e-pro30d:e2e-pro30d-idle")
    if dark_start is not None and service is not None and arn == service.arn:
        start = naive_utc(datetime.fromtimestamp(int(dark_start), timezone.utc))
        end = start + timedelta(hours=12)
        dims = [{"Name": "ClusterName", "Value": service.cluster_name},
                {"Name": "ServiceName", "Value": service.name}]
        cw = cloudwatch_backends[self.account_id][self.region_name]
        cw.metric_data[:] = [
            md for md in cw.metric_data
            if not (md.name in ("CPUUtilization", "MemoryUtilization")
                    and md.filter("AWS/ECS", None, dims)
                    and start <= naive_utc(md.timestamp) < end)
        ]
EC2ContainerServiceBackend.tag_resource = tag_fixture_ecs_resource

# pro 11-29l: moto's default registered MEMORY (7482) is below an m5.xlarge.
init_ecs_ci = ContainerInstance.__init__
def init_fixture_ecs_ci(self, ec2_instance_id, account_id, region_name, cluster_name, backend):
    init_ecs_ci(self, ec2_instance_id, account_id, region_name, cluster_name, backend)
    tags = ec2_backends[account_id][region_name].tags.get(ec2_instance_id, {})
    if tags.get("e2e-fixture") == "pro29l":
        for res in self.registered_resources + self.remaining_resources:
            if res.get("name") == "MEMORY":
                res["integerValue"] = 16384
ContainerInstance.__init__ = init_fixture_ecs_ci

# pro 11-29l: moto 500s on DescribeCapacityProviders without names (real AWS lists
# every provider, FARGATE and FARGATE_SPOT included); list the region's own ones.
describe_cp = EC2ContainerServiceBackend.describe_capacity_providers
def describe_fixture_cp(self, names):
    if not names and self.region_name == fixture_region and pro29l_fixture():
        return list(self.capacity_providers.values()), []
    return describe_cp(self, names)
EC2ContainerServiceBackend.describe_capacity_providers = describe_fixture_cp

init_emr_app = Application.__init__
def init_fixture_emr_app(self, *args, **kwargs):
    init_emr_app(self, *args, **kwargs)
    if self.name in ("e2e-emr-serverless-warm", "e2e-pro30e-emr-serverless"):
        self.created_at -= timedelta(days=40)
        self.updated_at = self.created_at
    if self.name == "e2e-emr-serverless-warm":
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

# Speed shim (same results): moto's get_metric_data checks every stored data
# point of every metric for each period of each query, so with the whole
# suite's planted metrics a 5-minute query over 14 days took minutes and part
# pro 11-29r's scans hit the 10-minute scan timeout. Run each MetricStat query
# on its own, against only the points with that metric name (moto matches on
# the name either way: on namespace and name, or on dimensions and name).
import threading
from moto.cloudwatch.models import CloudWatchBackend
cw_query_name = threading.local()
cw_all_metrics = CloudWatchBackend.get_all_metrics
cw_get_metric_data = CloudWatchBackend.get_metric_data

def cw_all_metrics_for_query(self):
    data = cw_all_metrics(self)
    name = getattr(cw_query_name, "name", None)
    return data if name is None else [md for md in data if md.name == name]

def cw_get_metric_data_per_query(self, queries, start_time, end_time, scan_by="TimestampAscending"):
    if not queries or any("MetricStat" not in q for q in queries):
        return cw_get_metric_data(self, queries, start_time, end_time, scan_by)
    rows = []
    for q in queries:
        cw_query_name.name = q["MetricStat"]["Metric"]["MetricName"]
        try:
            rows.extend(cw_get_metric_data(self, [q], start_time, end_time, scan_by))
        finally:
            cw_query_name.name = None
    return rows

CloudWatchBackend.get_all_metrics = cw_all_metrics_for_query
CloudWatchBackend.get_metric_data = cw_get_metric_data_per_query
mdb_model = get_session().get_service_model("memorydb")
mdb_path = "/service/AmazonMemoryDB/operation/"
pro29o_emr_auto_term = {}  # cluster id -> AutoTerminationPolicy dict or None marker
comprehend_model = get_session().get_service_model("comprehend")
comprehend_cbor_path = "/service/Comprehend_20171127/operation/"
hsm_model = get_session().get_service_model("cloudhsmv2")
hsm_describe_path = "/service/BaldrApiService/operation/DescribeClusters"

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

def pro29y_fixture():
    # EKS cluster tagged e2e-fixture=pro29y (kept after node terminate so GetMetricData stays answered).
    return any(name.startswith("e2e-pro29y-") and c.tags.get("e2e-fixture") == "pro29y"
               for name, c in eks_backends[fixture_account][fixture_region].clusters.items())

def pro29y_running_karpenter(cluster):
    ec2 = ec2_backends[fixture_account][fixture_region]
    out = []
    for iid, tags in ec2.tags.items():
        if tags.get("e2e-fixture") != "pro29y":
            continue
        if not any(k.startswith("karpenter.sh/") for k in tags):
            continue
        owned = tags.get(f"kubernetes.io/cluster/{cluster}") == "owned"
        named = tags.get("eks:eks-cluster-name") == cluster or tags.get("eks:cluster-name") == cluster
        if not (owned or named):
            continue
        try:
            inst = ec2.get_instance(iid)
        except Exception:
            continue
        if getattr(inst, "state_code", None) == 16:
            out.append(iid)
    return out

init_eks_cluster = Cluster.__init__
def init_pro29y_eks_cluster(self, *args, **kwargs):
    init_eks_cluster(self, *args, **kwargs)
    if self.name.startswith("e2e-pro29y-") and self.tags.get("e2e-fixture") == "pro29y":
        # Age >= usage-days 14 (eks_requests.go:40).
        self.created_at = moto_utcnow() - timedelta(days=40)
    if self.name.startswith("e2e-pro30e-"):
        # AWS reports the subnets' VPC in resourcesVpcConfig.vpcId; Moto keeps
        # only what was passed. empty-eks-cluster needs it (longtail.go).
        _, _, _, region, account, _ = self.arn.split(":", 5)
        subnets = self.resources_vpc_config.get("subnetIds") or []
        if subnets and "vpcId" not in self.resources_vpc_config:
            self.resources_vpc_config["vpcId"] = ec2_backends[account][region].get_subnet(subnets[0]).vpc_id
Cluster.__init__ = init_pro29y_eks_cluster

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

pro30b_seen = False

def pro30b_fixture():
    # Sticky once any pro30b RDS name exists so Price List / RI shims keep
    # answering after a stop (fixed scan must not skip GetProducts).
    global pro30b_seen
    rds = rds_backends[fixture_account][fixture_region]
    if (any(iid.startswith("e2e-pro30b-") for iid in rds.databases)
            or any(cid.startswith("e2e-pro30b-") for cid in rds.clusters)):
        pro30b_seen = True
    return pro30b_seen

pro30c_seen = False

def pro30c_fixture():
    # Sticky once any pro30c EC2 tag / Redshift name exists so Price List and
    # DescribeReservedNodes keep answering after stop / pause / delete.
    global pro30c_seen
    rs = redshift_backends[fixture_account][fixture_region]
    if (any(n.startswith("e2e-pro30c-") for n in rs.clusters)
            or any(n.startswith("e2e-pro30c-") for n in rs.subnet_groups)
            or any(t.get("e2e-fixture") == "pro30c"
                   for t in ec2_backends[fixture_account][fixture_region].tags.values())):
        pro30c_seen = True
    return pro30c_seen

def pro29j_fixture():
    lam = lambda_backends[fixture_account][fixture_region]
    return any(name.startswith("e2e-pro29j-") for name in lam._lambdas._functions)

def pro29k_fixture():
    # Any EC2 resource tagged e2e-fixture=pro29k (moto's tag store: id -> {key: value}).
    return any(t.get("e2e-fixture") == "pro29k" for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro29l_fixture():
    # Any EC2 resource tagged e2e-fixture=pro29l (moto's tag store: id -> {key: value}).
    return any(t.get("e2e-fixture") == "pro29l" for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro30d_fixture():
    return "e2e-pro30d" in ecs_backends[fixture_account][fixture_region].clusters

def pro29m_fixture():
    # MQ / MSK / DAX / Redshift snapshot named e2e-pro29m-, or EC2 tagged pro29m.
    if any(b.name.startswith("e2e-pro29m-") for b in mq_backends[fixture_account][fixture_region].brokers.values()):
        return True
    if any(c.cluster_name.startswith("e2e-pro29m-") for c in kafka_backends[fixture_account][fixture_region].clusters.values()):
        return True
    if any(n.startswith("e2e-pro29m-") for n in dax_backends[fixture_account][fixture_region].clusters):
        return True
    if any(s.startswith("e2e-pro29m-") for s in redshift_backends[fixture_account][fixture_region].snapshots):
        return True
    return any(t.get("e2e-fixture") == "pro29m" for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro29n_fixture():
    # EC2 tagged pro29n, RDS proxy / WAF / Transfer named or tagged e2e-pro29n-.
    if any(t.get("e2e-fixture") == "pro29n" for t in ec2_backends[fixture_account][fixture_region].tags.values()):
        return True
    if any(n.startswith("e2e-pro29n-") for n in rds_backends[fixture_account][fixture_region].db_proxies):
        return True
    if any(n.startswith("e2e-pro29n-") for n in rds_backends[fixture_account][fixture_region].databases):
        return True
    waf = wafv2_backends[fixture_account][fixture_region]
    if any(str(w.name).startswith("e2e-pro29n-") for w in waf.wacls.values()):
        return True
    for s in transfer_backends[fixture_account][fixture_region].servers.values():
        if any(t.get("Key") == "e2e-fixture" and t.get("Value") == "pro29n" for t in (s.tags or [])):
            return True
    return False

def pro29o_fixture():
    # MemoryDB / OpenSearch / Redshift / EMR / EC2 tagged or named e2e-pro29o-.
    if any(n.startswith("e2e-pro29o-") for n in memorydb_backends[fixture_account][fixture_region].clusters):
        return True
    if any(n.startswith("e2e-pro29o-") for n in opensearch_backends[fixture_account][fixture_region].domains):
        return True
    if any(n.startswith("e2e-pro29o-") for n in redshift_backends[fixture_account][fixture_region].clusters):
        return True
    if any(str(getattr(c, "name", "")).startswith("e2e-pro29o-")
            for c in emr_backends[fixture_account][fixture_region].clusters.values()):
        return True
    return any(t.get("e2e-fixture") == "pro29o" for t in ec2_backends[fixture_account][fixture_region].tags.values())
def pro29p_fixture():
    # EC2 / FSx tagged pro29p, Backup vault or CloudWatch alarm named e2e-pro29p-.
    if any(t.get("e2e-fixture") == "pro29p" for t in ec2_backends[fixture_account][fixture_region].tags.values()):
        return True
    if any(n.startswith("e2e-pro29p-") for n in backup_backends[fixture_account][fixture_region].vaults):
        return True
    if any(n.startswith("e2e-pro29p-") for n in cloudwatch_backends[fixture_account][fixture_region].alarms):
        return True
    for fs in fsx_backends[fixture_account][fixture_region].file_systems.values():
        tags = fs.backend.list_tags_for_resource(fs.resource_arn) or []
        if any(t.get("Key") == "e2e-fixture" and t.get("Value") == "pro29p" for t in tags):
            return True
        if any(t.get("Key") == "Name" and str(t.get("Value", "")).startswith("e2e-pro29p-") for t in tags):
            return True
    return False

def pro29r_ws_tags(ws):
    return {t.get("Key"): t.get("Value") for t in (ws.tags or [])}

def pro29r_fixture():
    # WorkSpaces / Glue sessions / Comprehend endpoints tagged or named e2e-pro29r-.
    ws_be = workspaces_backends[fixture_account][fixture_region]
    if any(pro29r_ws_tags(ws).get("e2e-fixture") == "pro29r" for ws in ws_be.workspaces.values()):
        return True
    if any(str(sid).startswith("e2e-pro29r-") for sid in glue_backends[fixture_account][fixture_region].sessions):
        return True
    if any(str(ep.name).startswith("e2e-pro29r-") for ep in comprehend_backends[fixture_account][fixture_region].endpoints.values()):
        return True
    return any(t.get("e2e-fixture") == "pro29r" for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro29r_billing_ws_ids():
    out = set()
    for ws in workspaces_backends[fixture_account][fixture_region].workspaces.values():
        tags = pro29r_ws_tags(ws)
        if tags.get("e2e-fixture") == "pro29r" and tags.get("e2e-role") == "billing":
            out.add(ws.workspace_id)
    return out

def pro29s_fixture():
    # The tagged HSM subnet remains after the HSMs and cluster are deleted.
    return any(t.get("e2e-fixture") == "pro29s"
               for t in ec2_backends[fixture_account][fixture_region].tags.values())

def pro29t_fixture():
    # EC2 tagged pro29t, EMR named e2e-pro29t-, or a Shield subscription while
    # a pro29t CloudFront / SQL fixture tag exists.
    if any(t.get("e2e-fixture") == "pro29t"
           for t in ec2_backends[fixture_account][fixture_region].tags.values()):
        return True
    return any(str(getattr(c, "name", "")).startswith("e2e-pro29t-")
               for c in emr_backends[fixture_account][fixture_region].clusters.values())

# pro 11-29s: the pinned JSON 1.1 DX SDK expects a string enum and epoch
# seconds. Moto 5.2.5 emits a bool and a date string for these fields.
dx_connection_to_dict = Connection.to_dict
def pro29s_dx_connection_to_dict(self):
    row = dx_connection_to_dict(self)
    if self.region == fixture_region and self.connection_name.startswith("e2e-pro29s-"):
        row["hasLogicalRedundancy"] = "yes" if self.has_logical_redundancy else "no"
        row["loaIssueTime"] = datetime.fromisoformat(self.loa_issue_time).replace(tzinfo=timezone.utc).timestamp()
    return row
Connection.to_dict = pro29s_dx_connection_to_dict

# The real delete sets DELETED in moto, but the row never leaves the list.
# Model the settled deletion for this fixture. A row still listed in DELETED
# is unjudged (internal/checks/dx_pro.go:30) and parks in diff_pro.go:226.
dx_delete_connection = DirectConnectBackend.delete_connection
def pro29s_dx_delete_connection(self, connection_id):
    conn = dx_delete_connection(self, connection_id)
    if self.region_name == fixture_region and conn.connection_name.startswith("e2e-pro29s-"):
        del self.connections[connection_id]
    return conn
DirectConnectBackend.delete_connection = pro29s_dx_delete_connection

# OSIS stores real create/update timestamps. Backdate the initial ones; moto
# owns all state transitions, including STOPPING -> STOPPED after the fix.
init_osi_pipeline = Pipeline.__init__
def init_pro29s_osi_pipeline(self, *args, **kwargs):
    init_osi_pipeline(self, *args, **kwargs)
    if self.region == fixture_region and self.pipeline_name.startswith("e2e-pro29s-"):
        self.created_at -= timedelta(days=30)
        self.last_updated_at = self.created_at
Pipeline.__init__ = init_pro29s_osi_pipeline

# Moto stores cache settings and applies disabling natively, but Stage.to_json
# omits lastUpdatedDate. Supply an old date on the fixture's enabled stage.
api_get_stages = APIGatewayResponse.get_stages
def pro29s_api_get_stages(self):
    reply = api_get_stages(self)
    if self.region != fixture_region:
        return reply
    api = self.backend.get_rest_api(self.path.split("/")[2])
    if not api.name.startswith("e2e-pro29s-") or api.tags.get("e2e-fixture") != "pro29s":
        return reply
    data = json.loads(reply)
    for stage in data["item"]:
        if (stage["stageName"].startswith("e2e-pro29s-") and stage["cacheClusterEnabled"]
                and stage.get("tags", {}).get("e2e-fixture") == "pro29s"):
            stage["lastUpdatedDate"] = api.create_date - 30 * 86400
    return json.dumps(data)
APIGatewayResponse.get_stages = pro29s_api_get_stages

# pro 11-29r: moto FakeSession.as_dict omits IdleTimeout / workers (MaxCapacity
# is hardcoded 123); stop_session leaves STOPPING (unjudged → ledger park).
init_glue_session = FakeSession.__init__
def init_pro29r_glue_session(self, session_id, *args, **kwargs):
    init_glue_session(self, session_id, *args, **kwargs)
    if str(session_id).startswith("e2e-pro29r-"):
        self.creation_time = moto_utcnow() - timedelta(hours=2)
        self.last_updated = self.creation_time
FakeSession.__init__ = init_pro29r_glue_session

glue_session_as_dict = FakeSession.as_dict
def pro29r_glue_session_as_dict(self):
    d = glue_session_as_dict(self)
    if str(self.session_id).startswith("e2e-pro29r-"):
        d["IdleTimeout"] = self.idle_timeout
        d["NumberOfWorkers"] = self.number_of_workers
        d["WorkerType"] = self.worker_type
        d["GlueVersion"] = self.glue_version
        # Drop the hardcoded MaxCapacity=123 so GlueDPUs uses workers × G.1X.
        d.pop("MaxCapacity", None)
        if self.max_capacity:
            d["MaxCapacity"] = self.max_capacity
    return d
FakeSession.as_dict = pro29r_glue_session_as_dict

glue_stop_session = FakeSession.stop_session
def pro29r_glue_stop_session(self):
    glue_stop_session(self)
    if str(self.session_id).startswith("e2e-pro29r-"):
        self.state = "STOPPED"
FakeSession.stop_session = pro29r_glue_stop_session

# pro 11-29r: moto Comprehend Endpoint.to_dict omits CurrentInferenceUnits and ages.
comprehend_endpoint_to_dict = Endpoint.to_dict
def pro29r_comprehend_endpoint_to_dict(self):
    d = comprehend_endpoint_to_dict(self)
    if str(self.name).startswith("e2e-pro29r-"):
        old = (datetime.now(timezone.utc) - timedelta(days=40)).timestamp()
        d["CurrentInferenceUnits"] = int(self.desired_inference_units or 1)
        d["CreationTime"] = old
        d["LastModifiedTime"] = old
    return d
Endpoint.to_dict = pro29r_comprehend_endpoint_to_dict

# pro 11-29r: ensure OperatingSystemName survives on fixture WorkSpaces.
create_workspaces_orig = WorkSpacesBackend.create_workspaces
def create_pro29r_workspaces(self, workspaces):
    failed, pending = create_workspaces_orig(self, workspaces)
    for p in pending:
        wid = p.get("WorkspaceId")
        ws = self.workspaces.get(wid)
        if ws is None or pro29r_ws_tags(ws).get("e2e-fixture") != "pro29r":
            continue
        props = dict(ws.workspace_properties or {})
        if not props.get("OperatingSystemName"):
            props["OperatingSystemName"] = "WINDOWS_10"
        ws.workspace_properties = props
    return failed, pending
WorkSpacesBackend.create_workspaces = create_pro29r_workspaces

# Moto Backup has vaults but no recovery points. Seed / delete only for e2e-pro29p- vaults.
pro29p_rps = {}

def ensure_pro29p_rps(vault_name):
    if not vault_name.startswith("e2e-pro29p-") or vault_name in pro29p_rps:
        return
    created = (datetime.now(timezone.utc) - timedelta(days=60)).timestamp()
    pro29p_rps[vault_name] = [{
        "RecoveryPointArn": f"arn:aws:backup:{fixture_region}:{fixture_account}:recovery-point:e2e-pro29p-rp-orphan",
        "BackupVaultName": vault_name,
        "ResourceArn": f"arn:aws:ec2:{fixture_region}:{fixture_account}:volume/vol-e2e29pgone0001",
        "ResourceType": "EBS",
        "Status": "COMPLETED",
        "BackupSizeInBytes": 10 * (1 << 30),
        "CreationDate": created,
        "CompletionDate": created,
        "IsEncrypted": False,
    }]
    vault = backup_backends[fixture_account][fixture_region].vaults.get(vault_name)
    if vault is not None:
        vault.num_of_recovery_points = len(pro29p_rps[vault_name])

# Moto FSx DescribeFileSystems omits Lifecycle and CreationTime; idle-fsx needs both.
fsx_to_dict = FileSystem.to_dict
def fsx_fixture_to_dict(self):
    d = fsx_to_dict(self)
    tags = {t.get("Key"): t.get("Value") for t in (d.get("Tags") or [])}
    if tags.get("e2e-fixture") == "pro29p" or str(tags.get("Name", "")).startswith("e2e-pro29p-"):
        d["Lifecycle"] = "AVAILABLE"
        d["CreationTime"] = (datetime.now(timezone.utc) - timedelta(days=60)).timestamp()
    return d
FileSystem.to_dict = fsx_fixture_to_dict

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

# Moto accepts seeded CE results but does not derive bills from resources.
# Its queue also caches the first result for a request body. Refresh only the
# account's transfer query from the tagged fixture's S3 replication state.
get_cost_and_usage = CostExplorerResponse.get_cost_and_usage
def pro29u_get_cost_and_usage(self):
    if self.region == fixture_region and self.current_account == fixture_account:
        bucket_name = "e2e-pro29u-transfer-source"
        s3 = s3_backends[fixture_account]["aws"]
        bucket = s3.buckets.get(bucket_name)
        if (bucket is not None and bucket.region_name == fixture_region
                and s3.tagger.get_tag_dict_for_resource(bucket.arn).get("e2e-fixture") == "pro29u"):
            params = json.loads(self.body)
            groups = [{"Type": "DIMENSION", "Key": name} for name in ("USAGE_TYPE", "SERVICE")]
            scope = {"And": [{"Dimensions": {"Key": name, "Values": [value]}}
                             for name, value in (("RECORD_TYPE", "Usage"), ("LINKED_ACCOUNT", fixture_account))]}
            if (params.get("GroupBy") == groups and params.get("Filter") == scope
                    and params.get("Granularity") == "MONTHLY"
                    and params.get("Metrics") == ["UnblendedCost", "UsageQuantity"]):
                def charge(usage, dollars, quantity, unit):
                    return {"Keys": [usage, "Amazon Simple Storage Service"], "Metrics": {
                        "UnblendedCost": {"Amount": dollars, "Unit": "USD"},
                        "UsageQuantity": {"Amount": quantity, "Unit": unit},
                    }}

                rows = [charge("USE1-TimedStorage-ByteHrs", "60", "1000", "GB-Mo")]
                replication = s3.get_bucket_replication(bucket_name) or {}
                if any(rule.get("Status") == "Enabled" for rule in replication.get("Rule", [])):
                    rows.append(charge("USE1-USE2-AWS-Out-Bytes", "40", "400", "GB"))
                self.ce_backend.cost_usage_results[self.body] = {"ResultsByTime": [{
                    "TimePeriod": params["TimePeriod"], "Estimated": False, "Groups": rows,
                }]}
    return get_cost_and_usage(self)
CostExplorerResponse.get_cost_and_usage = pro29u_get_cost_and_usage

# Moto drops CreateLogGroup's logGroupClass and omits it on DescribeLogGroups.
create_log_group = LogsResponse.create_log_group
def pro29u_create_log_group(self):
    result = create_log_group(self)
    name = self._get_param("logGroupName")
    tags = self._get_param("tags") or {}
    if (self.region == fixture_region and self.current_account == fixture_account
            and name.startswith("e2e-pro29u-") and tags.get("e2e-fixture") == "pro29u"):
        self.logs_backend.groups[name].pro29u_class = self._get_param("logGroupClass", "STANDARD")
    return result
LogsResponse.create_log_group = pro29u_create_log_group

describe_log_group = LogGroup.to_describe_dict
def pro29u_describe_log_group(self):
    result = describe_log_group(self)
    if hasattr(self, "pro29u_class"):
        result["logGroupClass"] = self.pro29u_class
    return result
LogGroup.to_describe_dict = pro29u_describe_log_group

# Moto 5.2.5 lacks these four backends. Keep CLI writes and scanner reads
# on the same fixture records. A service stays readable after its last delete.
pro29v_active = set()
pro29v_tags = {}
pro29v_scaling = {}
pro29v_services = {}
pro29v_environments = {}
pro29v_clusters = {}
pro29v_snapshots = {}
pro29v_fleets = {}
pro29v_appstream_model = get_session().get_service_model("appstream")
pro29v_appstream_path = "/service/PhotonAdminProxyService/operation/"

def pro29v_create(service, name, arn, tags):
    if not name.startswith("e2e-pro29v-") or tags.get("e2e-fixture") != "pro29v":
        return False
    pro29v_active.add(service)
    pro29v_tags[arn] = tags
    return True

def pro29v_arn(service, resource):
    return f"arn:aws:{service}:{fixture_region}:{fixture_account}:{resource}"

def pro29v_json_rpc(service, operation, params):
    if service == "apprunner":
        if operation == "CreateAutoScalingConfiguration":
            name = params["AutoScalingConfigurationName"]
            arn = pro29v_arn(service, f"autoscalingconfiguration/{name}/1/{uuid4().hex}")
            tags = {t["Key"]: t["Value"] for t in params.get("Tags", [])}
            if pro29v_create(service, name, arn, tags):
                config = {"AutoScalingConfigurationArn": arn, "AutoScalingConfigurationName": name,
                          "AutoScalingConfigurationRevision": 1, "Status": "ACTIVE", "Latest": True,
                          "MinSize": params.get("MinSize", 1), "MaxSize": params.get("MaxSize", 25),
                          "MaxConcurrency": params.get("MaxConcurrency", 100)}
                pro29v_scaling[arn] = config
                return {"AutoScalingConfiguration": config}
        if operation == "CreateService":
            name, ident = params["ServiceName"], uuid4().hex
            arn = pro29v_arn(service, f"service/{name}/{ident}")
            scaling_arn = params.get("AutoScalingConfigurationArn")
            tags = {t["Key"]: t["Value"] for t in params.get("Tags", [])}
            if scaling_arn in pro29v_scaling and pro29v_create(service, name, arn, tags):
                record = {"ServiceName": name, "ServiceId": ident, "ServiceArn": arn, "Status": "RUNNING",
                          "SourceConfiguration": params["SourceConfiguration"],
                          "InstanceConfiguration": params["InstanceConfiguration"],
                          "AutoScalingConfigurationSummary": pro29v_scaling[scaling_arn]}
                pro29v_services[arn] = record
                return {"Service": record, "OperationId": uuid4().hex}
        if operation == "ListServices" and service in pro29v_active:
            fields = ("ServiceName", "ServiceId", "ServiceArn", "Status")
            return {"ServiceSummaryList": [{f: r[f] for f in fields} for r in pro29v_services.values()]}
        config = pro29v_scaling.get(params.get("AutoScalingConfigurationArn"))
        if operation == "DescribeAutoScalingConfiguration" and config is not None:
            return {"AutoScalingConfiguration": config}
        record = pro29v_services.get(params.get("ServiceArn"))
        if record is not None:
            if operation == "DescribeService":
                return {"Service": record}
            if operation == "PauseService":
                record["Status"] = "PAUSED"
                return {"Service": record, "OperationId": uuid4().hex}
    else:
        name = params.get("Name")
        if operation == "CreateFleet":
            arn = pro29v_arn(service, f"fleet/{name}")
            if pro29v_create(service, name, arn, params.get("Tags", {})):
                record = {f: params[f] for f in ("Name", "ImageName", "InstanceType", "FleetType")}
                # The idle check requires the fleet to predate the metric window.
                record.update(Arn=arn, State="STOPPED", CreatedTime=datetime.now(timezone.utc) - timedelta(days=30),
                              ComputeCapacityStatus={"Desired": params["ComputeCapacity"]["DesiredInstances"],
                                                     "Running": 0, "Available": 0, "InUse": 0})
                pro29v_fleets[name] = record
                return {"Fleet": record}
        if operation == "DescribeFleets" and service in pro29v_active:
            names = params.get("Names")
            return {"Fleets": [r for n, r in pro29v_fleets.items() if not names or n in names]}
        record = pro29v_fleets.get(name)
        if record is not None and operation in ("StartFleet", "StopFleet"):
            running = operation == "StartFleet"
            record["State"] = "RUNNING" if running else "STOPPED"
            capacity = record["ComputeCapacityStatus"]
            # On-demand instances remain available while idle, with none running.
            capacity["Available"] = capacity["Desired"] if running else 0
            return {}

    arn = params.get("ResourceArn", "")
    if arn.startswith(f"arn:aws:{service}:") and arn in pro29v_tags:
        tags = pro29v_tags[arn]
        if operation == "TagResource":
            new_tags = params["Tags"]
            tags.update({t["Key"]: t["Value"] for t in new_tags} if service == "apprunner" else new_tags)
            return {}
        if operation == "ListTagsForResource":
            return {"Tags": [{"Key": k, "Value": v} for k, v in tags.items()] if service == "apprunner" else tags}

def pro29v_rest_json(service, method, path, params):
    collection, _, ident = path.lstrip("/").partition("/")
    if collection == "tags" and ident.startswith(f"arn:aws:{service}:") and ident in pro29v_tags:
        field = "Tags" if service == "airflow" else "tags"
        if method == "POST":
            pro29v_tags[ident].update(params[field])
            return {}
        if method == "GET":
            return {field: pro29v_tags[ident]}

    if service == "airflow" and collection == "environments":
        if method == "PUT":
            arn = pro29v_arn(service, f"environment/{ident}")
            if pro29v_create(service, ident, arn, params.get("Tags", {})):
                fields = ("EnvironmentClass", "Schedulers", "DagS3Path", "SourceBucketArn",
                          "ExecutionRoleArn", "NetworkConfiguration")
                record = {f: params[f] for f in fields}
                # MWAA ignores environments created inside the observation window.
                record.update(Name=ident, Arn=arn, Status="AVAILABLE",
                              CreatedAt=int((datetime.now(timezone.utc) - timedelta(days=30)).timestamp()))
                pro29v_environments[ident] = record
                return {"Arn": arn}
        # Answered for every scan (empty until the part creates one): with
        # AWS_ENDPOINT_URL_MWAA set, every part's scan now reaches this server,
        # and moto has no MWAA backend to answer it.
        if method == "GET" and not ident:
            return {"Environments": list(pro29v_environments)}
        record = pro29v_environments.get(ident)
        if record is not None:
            if method == "GET":
                return {"Environment": dict(record, Tags=pro29v_tags[record["Arn"]])}
            if method == "DELETE":
                del pro29v_tags[record["Arn"]]
                del pro29v_environments[ident]
                return {}
    if service == "docdb-elastic":
        if method == "GET" and collection == "clusters" and not ident and service in pro29v_active:
            fields = ("clusterArn", "clusterName", "status")
            return {"clusters": [{f: r[f] for f in fields} for r in pro29v_clusters.values()]}
        if collection == "cluster":
            if method == "POST" and not ident:
                name = params["clusterName"]
                arn = pro29v_arn(service, f"cluster/{uuid4()}")
                if pro29v_create(service, name, arn, params.get("tags", {})):
                    fields = ("clusterName", "shardCount", "shardCapacity", "shardInstanceCount",
                              "adminUserName", "authType", "subnetIds", "vpcSecurityGroupIds")
                    record = {f: params[f] for f in fields}
                    record.update(clusterArn=arn, status="ACTIVE", clusterEndpoint=f"{name}.example.invalid",
                                  clusterCreationTime=datetime.now(timezone.utc).isoformat())
                    pro29v_clusters[arn] = record
                    return {"cluster": record}
            record = pro29v_clusters.get(ident)
            if record is not None:
                if method == "GET":
                    return {"cluster": record}
                if method == "DELETE":
                    del pro29v_tags[ident]
                    del pro29v_clusters[ident]
                    return {"cluster": dict(record, status="DELETING")}
        if collection == "cluster-snapshot":
            if method == "POST" and not ident and params.get("clusterArn") in pro29v_clusters:
                name = params["snapshotName"]
                arn = pro29v_arn(service, f"cluster-snapshot/{uuid4()}")
                if pro29v_create(service, name, arn, params.get("tags", {})):
                    snapshot = {"snapshotArn": arn, "snapshotName": name,
                                "clusterArn": params["clusterArn"], "status": "ACTIVE",
                                "snapshotCreationTime": datetime.now(timezone.utc).isoformat()}
                    pro29v_snapshots[arn] = snapshot
                    return {"snapshot": snapshot}
            if method == "GET" and ident in pro29v_snapshots:
                return {"snapshot": pro29v_snapshots[ident]}

def pro29v_dispatch(request, authorization):
    method, path = request.method, unquote(request.path)
    target = request.headers.get("X-Amz-Target", "")
    content_type = "application/json"
    cbor = False
    # AWS_ENDPOINT_URL_MWAA sends every region's MWAA list here (the Team part
    # also scans another region), and moto has no MWAA: none outside the fixture region.
    if (method == "GET" and path.rstrip("/") == "/environments" and "/airflow/" in authorization
            and f"/{fixture_region}/airflow/" not in authorization):
        return Response(json.dumps({"Environments": []}), content_type=content_type)
    if method == "POST" and f"/{fixture_region}/apprunner/" in authorization and path == "/" and target.startswith("AppRunner."):
        service, operation = "apprunner", target.split(".", 1)[1]
        content_type = "application/x-amz-json-1.0"
    elif method == "POST" and f"/{fixture_region}/appstream/" in authorization:
        service = "appstream"
        cbor = path.startswith(pro29v_appstream_path) and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"
        if cbor:
            operation = path.removeprefix(pro29v_appstream_path)
        elif path == "/" and target.startswith("PhotonAdminProxyService."):
            operation = target.split(".", 1)[1]
            content_type = "application/x-amz-json-1.1"
        else:
            return None
    elif f"/{fixture_region}/airflow/" in authorization:
        service, operation = "airflow", None
    elif f"/{fixture_region}/docdb-elastic/" in authorization:
        service, operation = "docdb-elastic", None
    else:
        return None

    body = request.get_data()
    # Restore the stream for calls outside our fixture records.
    request.environ["wsgi.input"] = BytesIO(body)
    if not body:
        params = {}
    elif cbor:
        params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(body))
    else:
        params = json.loads(body)
    if operation is None:
        result = pro29v_rest_json(service, method, path, params)
    else:
        result = pro29v_json_rpc(service, operation, params)
    if result is None:
        return None
    if cbor:
        shape = pro29v_appstream_model.operation_model(operation).output_shape
        data = cw_serializer._serialize_body_params(result, shape) if shape is not None else b"\xa0"
        return Response(data, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})
    return Response(json.dumps(result, default=lambda value: value.timestamp()), content_type=content_type)

def pro29x_instance(name, fixture="pro29x"):
    ec2 = ec2_backends[fixture_account][fixture_region]
    return next((ec2.get_instance_by_id(ident) for ident, tags in ec2.tags.items()
                 if tags.get("e2e-fixture") == fixture and tags.get("Name") == f"e2e-{fixture}-{name}"), None)


def fixture_reservation_lists(authorization):
    # CE lists every supported RI service before deciding which utilization
    # reads to make. Both parts can run without any of the earlier fixtures.
    return "Credential=test/" in authorization and (
        pro29x_instance("compute") is not None or pro29x_instance("ri-workload", "pro29z") is not None
    )


pro29x_co_model = get_session().get_service_model("compute-optimizer")
pro29x_co_path = "/service/ComputeOptimizerService/operation/"
pro29x_co_lists = {
    "GetIdleRecommendations": "idleRecommendations",
    "GetAutoScalingGroupRecommendations": "autoScalingGroupRecommendations",
    "GetEC2InstanceRecommendations": "instanceRecommendations",
    "GetEBSVolumeRecommendations": "volumeRecommendations",
    "GetLambdaFunctionRecommendations": "lambdaFunctionRecommendations",
    "GetRDSDatabaseRecommendations": "rdsDBRecommendations",
    "GetECSServiceRecommendations": "ecsServiceRecommendations",
}
pro29x_hub_rec = "e2e-pro29x-rightsize"
pro29x_hub_current = "m7g.xlarge"
pro29x_hub_target = "c7g.large"

# Moto has no Savings Plans backend or EC2 RI purchase. Keep only the fixture's
# two purchases here. The Hub stops returning each row after its purchase.
pro29z_purchases = {}
pro29z_plan_offer = "e2e-pro29z-plan-offer"
pro29z_ri_offer = "e2e-pro29z-ri-offer"
pro29z_plan_hourly = "0.10"
pro29z_term = 365 * 86400


def pro29z_commitment_recs(plan_workload, ri_workload):
    for kind, instance, action, resource_type, summary, savings in (
        ("plan", plan_workload, "PurchaseSavingsPlans", "Ec2InstanceSavingsPlans", "EC2 Instance Savings Plan", 18.40),
        ("ri", ri_workload, "PurchaseReservedInstances", "Ec2ReservedInstances", "EC2 Reserved Instance", 21.50),
    ):
        if instance is None or not instance.is_running() or kind in pro29z_purchases:
            continue
        arn = pro29v_arn("ec2", f"instance/{instance.id}")
        rec = {
            "recommendationId": f"e2e-pro29z-{kind}-purchase", "region": fixture_region,
            "accountId": fixture_account, "resourceId": arn, "resourceArn": arn,
            "currentResourceType": "Ec2Instance", "recommendedResourceType": resource_type,
            "actionType": action, "estimatedMonthlySavings": savings, "currencyCode": "USD",
            "recommendationLookbackPeriodInDays": 14, "source": "CostExplorer",
        }
        common = {"accountScope": "LINKED", "paymentOption": "No Upfront", "term": "1"}
        if kind == "plan":
            details = {"ec2InstanceSavingsPlans": {"configuration": dict(
                common, hourlyCommitment=pro29z_plan_hourly, savingsPlansRegion=fixture_region,
                instanceFamily=instance.instance_type.split(".")[0],
            )}}
        else:
            details = {"ec2ReservedInstances": {"configuration": dict(
                common, instanceType=instance.instance_type, numberOfInstancesToPurchase="1",
                offeringClass="standard", platform="Linux/UNIX", tenancy="default", reservedInstancesRegion=fixture_region,
            )}}
        yield dict(rec, currentResourceSummary=instance.instance_type,
                   recommendedResourceSummary=f"e2e-pro29z-{kind} {summary}"), details


def pro29x_dispatch(request, authorization):
    # These APIs are account-wide. Gate them on the suite's dummy AWS
    # account and us-east-1 plus the exact name/tag of a moto EC2 marker.
    # Hub and purchase markers turn enrollment on. The fixes retain the
    # markers so fixed scans see an empty list instead of a skip.
    scope = authorization.split(",", 1)[0].split("/")
    if (request.method != "POST" or len(scope) != 5 or not scope[0].endswith(" Credential=test")
            or scope[2] != fixture_region or scope[4] != "aws4_request"):
        return None
    service = scope[3]
    if service not in ("compute-optimizer", "cost-optimization-hub", "savingsplans", "ce"):
        return None
    compute = pro29x_instance("compute")
    hub = pro29x_instance("hub")
    plan_workload = pro29x_instance("plan-workload", "pro29z")
    ri_workload = pro29x_instance("ri-workload", "pro29z")
    if compute is None and hub is None and plan_workload is None and ri_workload is None:
        return None

    if (service == "compute-optimizer" and request.path.startswith(pro29x_co_path)
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
        # The pinned Go SDK uses Smithy RPC v2 CBOR (see request_snapshot).
        op = request.path.removeprefix(pro29x_co_path)
        if op == "GetEnrollmentStatus":
            result = {"status": "Active"}
        elif op in pro29x_co_lists:
            rows = []
            if (op == "GetEC2InstanceRecommendations" and compute is not None
                    and compute.is_running() and compute.instance_type == "t4g.medium"):
                arn = pro29v_arn("ec2", f"instance/{compute.id}")
                rows.append({
                    "instanceArn": arn, "accountId": fixture_account, "finding": "Overprovisioned",
                    "currentInstanceType": compute.instance_type, "lookBackPeriodInDays": 14.0,
                    "recommendationOptions": [{
                        "rank": 1, "instanceType": "t4g.small", "performanceRisk": 0.5,
                        "savingsOpportunity": {"estimatedMonthlySavings": {"currency": "USD", "value": 12.26}},
                        "savingsOpportunityAfterDiscounts": {
                            "estimatedMonthlySavings": {"currency": "USD", "value": 10.25}},
                    }],
                })
            result = {pro29x_co_lists[op]: rows}
        else:
            return None
        shape = pro29x_co_model.operation_model(op).output_shape
        body = cw_serializer._serialize_body_params(result, shape)
        return Response(body, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})

    target = request.headers.get("X-Amz-Target", "")
    if service == "cost-optimization-hub" and request.path == "/":
        content_type = "application/x-amz-json-1.0"
        if target == "CostOptimizationHubService.ListRecommendations" and all(
            marker is None for marker in (hub, plan_workload, ri_workload)
        ):
            return Response(json.dumps({"__type": "AccessDeniedException", "message": "Account is not enrolled"}),
                            status=403, content_type=content_type)
        rec = None
        if hub is not None and hub.is_running() and hub.instance_type == pro29x_hub_current:
            arn = pro29v_arn("ec2", f"instance/{hub.id}")
            rec = {
                "recommendationId": pro29x_hub_rec, "region": fixture_region, "accountId": fixture_account,
                "resourceId": arn, "resourceArn": arn, "currentResourceType": "Ec2Instance",
                "recommendedResourceType": "Ec2Instance", "actionType": "Rightsize",
                "estimatedMonthlySavings": 55.25, "estimatedMonthlyCost": 100.0, "currencyCode": "USD",
                "implementationEffort": "Low", "source": "ComputeOptimizer", "restartNeeded": True,
                "rollbackPossible": True, "recommendationLookbackPeriodInDays": 14,
            }
        if target == "CostOptimizationHubService.ListRecommendations":
            rows = [] if rec is None else [dict(rec, currentResourceSummary=pro29x_hub_current,
                                                recommendedResourceSummary=pro29x_hub_target)]
            rows.extend(row for row, _ in pro29z_commitment_recs(plan_workload, ri_workload))
            return Response(json.dumps({"items": rows}), content_type=content_type)
        if target == "CostOptimizationHubService.GetRecommendation":
            body = request.get_data()
            request.environ["wsgi.input"] = BytesIO(body)
            ident = json.loads(body).get("recommendationId")
            if rec is not None and ident == pro29x_hub_rec:
                rec["recommendedResourceDetails"] = {
                    "ec2Instance": {"configuration": {"instance": {"type": pro29x_hub_target}}},
                }
                return Response(json.dumps(rec), content_type=content_type)
            for row, details in pro29z_commitment_recs(plan_workload, ri_workload):
                if row["recommendationId"] == ident:
                    return Response(json.dumps(dict(row, recommendedResourceDetails=details)), content_type=content_type)

    if (plan_workload is not None and plan_workload.is_running()
            and service == "savingsplans" and request.path == "/CreateSavingsPlan"):
        body = request.get_data()
        request.environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body)
        tags = params.get("tags", {})
        if (params.get("savingsPlanOfferingId") == pro29z_plan_offer
                and params.get("commitment") == pro29z_plan_hourly
                and "purchaseTime" not in params and "upfrontPaymentAmount" not in params
                and tags == {"Name": "e2e-pro29z-plan", "e2e-fixture": "pro29z"}):
            ident = "e2e-pro29z-plan"
            start = datetime.now(timezone.utc)
            pro29z_purchases.setdefault("plan", {
                "savingsPlanArn": f"arn:aws:savingsplans::{fixture_account}:savingsplan/{ident}", "savingsPlanId": ident,
                "savingsPlanType": "EC2Instance", "commitment": params["commitment"], "currency": "USD", "state": "active",
                "ec2InstanceFamily": plan_workload.instance_type.split(".")[0], "region": fixture_region,
                "paymentOption": "No Upfront", "termDurationInSeconds": pro29z_term, "tags": tags,
                "start": start.isoformat(), "end": (start + timedelta(seconds=pro29z_term)).isoformat(),
            })
            return Response(json.dumps({"savingsPlanId": ident}), content_type="application/json")

    plans = [pro29z_purchases["plan"]] if plan_workload is not None and "plan" in pro29z_purchases else []

    if hub is not None:
        # A one-year active plan joins by ARN. CE omits the plan type and
        # hourly commitment so the finding has to read DescribeSavingsPlans.
        start = hub.launch_time.replace(tzinfo=timezone.utc) - timedelta(days=60)
        end = start + timedelta(days=365)
        plan_id = "e2e-pro29x-plan"
        arn = f"arn:aws:savingsplans::{fixture_account}:savingsplan/{plan_id}"
        family = pro29x_hub_target.split(".")[0]
        hourly = "0.05"
        if service == "savingsplans" and request.path == "/DescribeSavingsPlans":
            tags = ec2_backends[fixture_account][fixture_region].tags[hub.id]
            plan = {
                "savingsPlanArn": arn, "savingsPlanId": plan_id, "state": "active",
                "savingsPlanType": "EC2Instance", "start": start.isoformat(), "end": end.isoformat(),
                "region": fixture_region, "ec2InstanceFamily": family, "currency": "USD", "commitment": hourly,
                "termDurationInSeconds": 365 * 86400, "tags": dict(tags, Name=plan_id),
            }
            plans.insert(0, plan)
        if service == "ce" and request.path == "/" and target == "AWSInsightsIndexService.GetSavingsPlansUtilizationDetails":
            period = request.get_json(force=True)["TimePeriod"]
            total = float(hourly) * 720
            covered = hub.is_running() and hub.instance_type.split(".")[0] == family
            used = total if covered else 0.0
            row = {"SavingsPlanArn": arn, "Attributes": {"EndDateTime": end.isoformat()}, "Utilization": {
                "TotalCommitment": f"{total:.2f}", "UsedCommitment": f"{used:.2f}",
                "UnusedCommitment": f"{total - used:.2f}", "UtilizationPercentage": "100" if covered else "0",
            }}
            return Response(json.dumps({"TimePeriod": period, "SavingsPlansUtilizationDetails": [row]}),
                            content_type="application/x-amz-json-1.1")
    if service == "savingsplans" and request.path == "/DescribeSavingsPlans":
        if plan_workload is not None:
            body = request.get_data()
            request.environ["wsgi.input"] = BytesIO(body)
            params = json.loads(body) if body else {}
            plans = [p for p in plans if (not params.get("savingsPlanIds") or p["savingsPlanId"] in params["savingsPlanIds"])
                     and (not params.get("states") or p["state"] in params["states"])]
        return Response(json.dumps({"savingsPlans": plans}), content_type="application/json")

    # Newly bought commitments have no utilization in CE's historical window.
    # Keep 29x's earlier plan row when its fixture also exists.
    if service == "ce" and request.path == "/":
        if plans and target == "AWSInsightsIndexService.GetSavingsPlansUtilizationDetails":
            period = request.get_json(force=True)["TimePeriod"]
            return Response(json.dumps({"TimePeriod": period, "SavingsPlansUtilizationDetails": []}),
                            content_type="application/x-amz-json-1.1")
        if ri_workload is not None and "ri" in pro29z_purchases and target == "AWSInsightsIndexService.GetReservationUtilization":
            body = request.get_data()
            request.environ["wsgi.input"] = BytesIO(body)
            if json.loads(body).get("Filter") == {"Dimensions": {"Key": "SERVICE", "Values": ["Amazon Elastic Compute Cloud - Compute"]}}:
                return Response('{"UtilizationsByTime": []}', content_type="application/x-amz-json-1.1")
    return None


# Moto 5.2.5 has no Lightsail or Global Accelerator backend, and no Client VPN
# EC2 actions. Keep CLI writes and scanner reads on the same fixture records.
# List/describe stay readable after the last delete so fixes resolve.
pro29w_active = set()
pro29w_tags = {}
pro29w_lbs = {}
pro29w_accelerators = {}
pro29w_listeners = {}
pro29w_groups = {}
pro29w_cvpns = {}
pro29w_assocs = {}

def pro29w_mark(service, name, tags):
    fixture = tags.get("e2e-fixture")
    if fixture == "pro29w" and name.startswith("e2e-pro29w-"):
        pro29w_active.add(service)
        return True
    # pro 11-30a idle-accelerator reuses this GA fake (no listeners → idle only).
    if fixture == "pro30a" and name.startswith("e2e-pro30a-") and service == "globalaccelerator":
        pro29w_active.add(service)
        return True
    return False

def pro29w_lightsail(operation, params):
    if operation == "CreateLoadBalancer":
        name = params["loadBalancerName"]
        tags = {t["key"]: t["value"] for t in params.get("tags", [])}
        arn = f"arn:aws:lightsail:{fixture_region}:{fixture_account}:LoadBalancer/{name}"
        if pro29w_mark("lightsail", name, tags):
            record = {"name": name, "arn": arn, "state": "active", "instanceHealthSummary": [],
                      "instancePort": params.get("instancePort", 80), "resourceType": "LoadBalancer",
                      "tags": [{"key": k, "value": v} for k, v in tags.items()]}
            pro29w_lbs[name] = record
            pro29w_tags[arn] = tags
            pro29w_tags[name] = tags
            return {"operations": [{"id": uuid4().hex, "resourceName": name, "resourceType": "LoadBalancer",
                                    "operationType": "CreateLoadBalancer", "status": "Succeeded", "isTerminal": True}]}
    # Answer Get* for every scan once Lightsail has been touched (empty until create).
    if "lightsail" in pro29w_active or operation in ("GetInstances", "GetStaticIps", "GetDisks", "GetLoadBalancers"):
        if operation == "GetInstances":
            pro29w_active.add("lightsail")
            return {"instances": []}
        if operation == "GetStaticIps":
            pro29w_active.add("lightsail")
            return {"staticIps": []}
        if operation == "GetDisks":
            pro29w_active.add("lightsail")
            return {"disks": []}
        if operation == "GetLoadBalancers":
            pro29w_active.add("lightsail")
            return {"loadBalancers": list(pro29w_lbs.values())}
        if operation == "GetBundles":
            return {"bundles": []}
    record = pro29w_lbs.get(params.get("loadBalancerName") or params.get("resourceName"))
    if operation == "DeleteLoadBalancer" and record is not None:
        del pro29w_lbs[record["name"]]
        pro29w_tags.pop(record["arn"], None)
        pro29w_tags.pop(record["name"], None)
        return {"operations": [{"id": uuid4().hex, "resourceName": record["name"], "resourceType": "LoadBalancer",
                                "operationType": "DeleteLoadBalancer", "status": "Succeeded", "isTerminal": True}]}
    if operation == "TagResource":
        name = params.get("resourceName") or ""
        arn = params.get("resourceArn") or ""
        tags = {t["key"]: t["value"] for t in params.get("tags", [])}
        target = name if name in pro29w_tags else (arn if arn in pro29w_tags else None)
        if target is not None:
            pro29w_tags[target].update(tags)
            if name in pro29w_lbs:
                pro29w_lbs[name]["tags"] = [{"key": k, "value": v} for k, v in pro29w_tags[name].items()]
                pro29w_tags[pro29w_lbs[name]["arn"]] = dict(pro29w_tags[name])
            return {"operations": [{"id": uuid4().hex, "resourceName": name, "operationType": "TagResource",
                                    "status": "Succeeded", "isTerminal": True}]}

def pro29w_ga(operation, params):
    # ListAccelerators is answered for every scan (empty until create): with the
    # us-west-2 endpoint, earlier parts must not skip globalaccelerator:ListAccelerators.
    if operation == "ListAccelerators":
        pro29w_active.add("globalaccelerator")
        return {"Accelerators": [{k: v for k, v in a.items() if k != "Tags"} for a in pro29w_accelerators.values()]}
    if operation == "CreateAccelerator":
        name = params["Name"]
        tags = {t["Key"]: t["Value"] for t in params.get("Tags", [])}
        ident = uuid4().hex
        arn = f"arn:aws:globalaccelerator::{fixture_account}:accelerator/{ident}"
        if pro29w_mark("globalaccelerator", name, tags):
            # Quiet needs Created older than the usage window (checks/accelerator_pro.go).
            created = datetime.now(timezone.utc) - timedelta(days=30)
            record = {"AcceleratorArn": arn, "Name": name, "Enabled": bool(params.get("Enabled", True)),
                      "Status": "DEPLOYED", "IpAddressType": params.get("IpAddressType", "IPV4"),
                      "CreatedTime": created,
                      "IpSets": [{"IpAddressFamily": "IPv4", "IpAddresses": ["198.51.100.10", "198.51.100.11"]}],
                      "Tags": tags}
            pro29w_accelerators[arn] = record
            pro29w_tags[arn] = tags
            return {"Accelerator": {k: v for k, v in record.items() if k != "Tags"}}
    record = pro29w_accelerators.get(params.get("AcceleratorArn"))
    if operation == "CreateListener" and record is not None:
        listener_arn = record["AcceleratorArn"] + "/listener/" + uuid4().hex[:8]
        listener = {"ListenerArn": listener_arn, "Protocol": params.get("Protocol", "TCP"),
                    "PortRanges": params.get("PortRanges", [{"FromPort": 80, "ToPort": 80}]),
                    "ClientAffinity": params.get("ClientAffinity", "NONE"),
                    "AcceleratorArn": record["AcceleratorArn"]}
        pro29w_listeners[listener_arn] = listener
        return {"Listener": {k: v for k, v in listener.items() if k != "AcceleratorArn"}}
    if operation == "ListListeners":
        arn = params.get("AcceleratorArn")
        return {"Listeners": [{k: v for k, v in l.items() if k != "AcceleratorArn"}
                              for l in pro29w_listeners.values() if l["AcceleratorArn"] == arn]}
    listener = pro29w_listeners.get(params.get("ListenerArn"))
    if operation == "CreateEndpointGroup" and listener is not None:
        group_arn = listener["ListenerArn"] + "/endpoint-group/" + uuid4().hex[:8]
        endpoints = [{"EndpointId": e.get("EndpointId"), "Weight": e.get("Weight", 100),
                      "HealthState": "HEALTHY"} for e in params.get("EndpointConfigurations", [])]
        group = {"EndpointGroupArn": group_arn, "EndpointGroupRegion": params.get("EndpointGroupRegion", fixture_region),
                 "EndpointDescriptions": endpoints, "ListenerArn": listener["ListenerArn"],
                 "TrafficDialPercentage": params.get("TrafficDialPercentage", 100.0)}
        pro29w_groups[group_arn] = group
        return {"EndpointGroup": {k: v for k, v in group.items() if k != "ListenerArn"}}
    if operation == "ListEndpointGroups":
        listener_arn = params.get("ListenerArn")
        return {"EndpointGroups": [{k: v for k, v in g.items() if k != "ListenerArn"}
                                   for g in pro29w_groups.values() if g["ListenerArn"] == listener_arn]}
    if operation == "UpdateAccelerator" and record is not None:
        if "Enabled" in params:
            record["Enabled"] = bool(params["Enabled"])
        return {"Accelerator": {k: v for k, v in record.items() if k != "Tags"}}
    if operation == "DeleteEndpointGroup" and params.get("EndpointGroupArn") in pro29w_groups:
        del pro29w_groups[params["EndpointGroupArn"]]
        return {}
    if operation == "DeleteListener" and params.get("ListenerArn") in pro29w_listeners:
        listener_arn = params["ListenerArn"]
        for g_arn, g in list(pro29w_groups.items()):
            if g["ListenerArn"] == listener_arn:
                del pro29w_groups[g_arn]
        del pro29w_listeners[listener_arn]
        return {}
    if operation == "DeleteAccelerator" and record is not None:
        arn = record["AcceleratorArn"]
        for l_arn, l in list(pro29w_listeners.items()):
            if l["AcceleratorArn"] == arn:
                for g_arn, g in list(pro29w_groups.items()):
                    if g["ListenerArn"] == l_arn:
                        del pro29w_groups[g_arn]
                del pro29w_listeners[l_arn]
        del pro29w_accelerators[arn]
        pro29w_tags.pop(arn, None)
        return {}
    if operation == "TagResource":
        arn = params.get("ResourceArn", "")
        if arn in pro29w_tags:
            for t in params.get("Tags", []):
                pro29w_tags[arn][t["Key"]] = t["Value"]
            if arn in pro29w_accelerators:
                pro29w_accelerators[arn]["Tags"] = dict(pro29w_tags[arn])
            return {}
    if operation == "ListTagsForResource":
        arn = params.get("ResourceArn", "")
        if arn in pro29w_tags:
            return {"Tags": [{"Key": k, "Value": v} for k, v in pro29w_tags[arn].items()]}

def pro29w_cvpn_xml(action, params):
    ns = "http://ec2.amazonaws.com/doc/2016-11-15/"

    def tag_xml(tags):
        items = "".join(f"<item><key>{k}</key><value>{v}</value></item>" for k, v in tags.items())
        return f"<tagSet>{items}</tagSet>"

    def wrap(inner):
        return (f'<?xml version="1.0" encoding="UTF-8"?>'
                f'<{action}Response xmlns="{ns}"><requestId>{uuid4()}</requestId>'
                f"{inner}</{action}Response>")

    if action == "CreateClientVpnEndpoint":
        # TagSpecification.N.Tag.M.Key / Value (EC2 query protocol).
        tags = {}
        i = 1
        while True:
            key = params.get(f"TagSpecification.1.Tag.{i}.Key", [None])[0]
            val = params.get(f"TagSpecification.1.Tag.{i}.Value", [None])[0]
            if key is None:
                key = params.get(f"TagSpecifications.1.Tag.{i}.Key", [None])[0]
                val = params.get(f"TagSpecifications.1.Tag.{i}.Value", [None])[0]
            if key is None:
                break
            tags[key] = val or ""
            i += 1
        # Fallback when tag serialization differs: the part's ClientCidrBlock.
        if tags.get("e2e-fixture") != "pro29w" and params.get("ClientCidrBlock", [""])[0] == "10.91.0.0/22":
            tags = {"e2e-fixture": "pro29w", "Name": "e2e-pro29w-cvpn"}
        name = tags.get("Name", "e2e-pro29w-cvpn")
        if not pro29w_mark("clientvpn", name, tags):
            return None
        cvpn_id = "cvpn-endpoint-" + uuid4().hex[:17]
        # Idle needs Created older than the usage window (checks/tail.go).
        created = (datetime.now(timezone.utc) - timedelta(days=30)).strftime("%Y-%m-%dT%H:%M:%S")
        pro29w_cvpns[cvpn_id] = {
            "id": cvpn_id, "status": "available", "created": created, "tags": tags,
            "vpc": params.get("VpcId", [""])[0], "sg": params.get("SecurityGroupId.1", [""])[0],
        }
        return wrap(
            f"<clientVpnEndpointId>{cvpn_id}</clientVpnEndpointId>"
            f"<status><code>pending-associate</code></status>"
            f"<dnsName>{cvpn_id}.prod.clientvpn.{fixture_region}.amazonaws.com</dnsName>")
    if action == "DescribeClientVpnEndpoints":
        # Always answer (empty until create) so earlier scans gain no skip.
        pro29w_active.add("clientvpn")
        wanted = []
        i = 1
        while True:
            eid = params.get(f"ClientVpnEndpointId.{i}", [None])[0]
            if eid is None:
                break
            wanted.append(eid)
            i += 1
        items = []
        for eid, ep in pro29w_cvpns.items():
            if wanted and eid not in wanted:
                continue
            items.append(
                f"<item><clientVpnEndpointId>{eid}</clientVpnEndpointId>"
                f"<description>{ep['tags'].get('Name', '')}</description>"
                f"<status><code>{ep['status']}</code></status>"
                f"<creationTime>{ep['created']}</creationTime>"
                f"{tag_xml(ep['tags'])}</item>")
        # botocore: ClientVpnEndpoints -> EndpointSet locationName=clientVpnEndpoint, member=item
        return wrap(f"<clientVpnEndpoint>{''.join(items)}</clientVpnEndpoint>")
    if action == "AssociateClientVpnTargetNetwork":
        cvpn_id = params.get("ClientVpnEndpointId", [""])[0]
        subnet = params.get("SubnetId", [""])[0]
        if cvpn_id not in pro29w_cvpns:
            return None
        assoc_id = "cvpn-assoc-" + uuid4().hex[:17]
        pro29w_assocs[assoc_id] = {"id": assoc_id, "endpoint": cvpn_id, "subnet": subnet, "status": "associated"}
        pro29w_cvpns[cvpn_id]["status"] = "available"
        return wrap(
            f"<associationId>{assoc_id}</associationId>"
            f"<status><code>associated</code></status>")
    if action == "DescribeClientVpnTargetNetworks":
        cvpn_id = params.get("ClientVpnEndpointId", [""])[0]
        if cvpn_id not in pro29w_cvpns and "clientvpn" not in pro29w_active:
            return None
        items = []
        for a in pro29w_assocs.values():
            if a["endpoint"] != cvpn_id:
                continue
            items.append(
                f"<item><associationId>{a['id']}</associationId>"
                f"<clientVpnEndpointId>{a['endpoint']}</clientVpnEndpointId>"
                f"<subnetId>{a['subnet']}</subnetId>"
                f"<status><code>{a['status']}</code></status></item>")
        return wrap(f"<clientVpnTargetNetworks>{''.join(items)}</clientVpnTargetNetworks>")
    if action == "DescribeClientVpnRoutes":
        cvpn_id = params.get("ClientVpnEndpointId", [""])[0]
        if cvpn_id not in pro29w_cvpns:
            return None
        # Fix line saves routes before disassociate; empty is fine for this fixture.
        return wrap("<routes></routes>")
    if action == "DisassociateClientVpnTargetNetwork":
        cvpn_id = params.get("ClientVpnEndpointId", [""])[0]
        assoc_id = params.get("AssociationId", [""])[0]
        a = pro29w_assocs.get(assoc_id)
        if a is None or a["endpoint"] != cvpn_id:
            return None
        del pro29w_assocs[assoc_id]
        return wrap(
            f"<associationId>{assoc_id}</associationId>"
            f"<status><code>disassociated</code></status>")
    if action == "CreateTags":
        # Only rewrite tags for our Client VPN endpoints (moto lacks the resource).
        resources, i = [], 1
        while True:
            rid = params.get(f"ResourceId.{i}", [None])[0]
            if rid is None:
                break
            resources.append(rid)
            i += 1
        if not resources or not all(r in pro29w_cvpns for r in resources):
            return None
        tags, i = {}, 1
        while True:
            key = params.get(f"Tag.{i}.Key", [None])[0]
            if key is None:
                break
            tags[key] = params.get(f"Tag.{i}.Value", [""])[0]
            i += 1
        for rid in resources:
            pro29w_cvpns[rid]["tags"].update(tags)
        return wrap("")

def pro29w_dispatch(request, authorization):
    # Client VPN is EC2 query/XML. Answer only Client VPN (+ CreateTags for our ids).
    if (request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/ec2/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        request.environ["wsgi.input"] = BytesIO(body)
        params = parse_qs(body.decode())
        action = params.get("Action", [""])[0]
        if action in ("CreateClientVpnEndpoint", "DescribeClientVpnEndpoints",
                      "AssociateClientVpnTargetNetwork", "DescribeClientVpnTargetNetworks",
                      "DescribeClientVpnRoutes", "DisassociateClientVpnTargetNetwork",
                      "CreateTags"):
            xml = pro29w_cvpn_xml(action, params)
            if xml is not None:
                return Response(xml, content_type="text/xml; charset=utf-8")
        return None

    target = request.headers.get("X-Amz-Target", "")
    if request.method == "POST" and request.path == "/" and target.startswith("Lightsail_20161128."):
        if f"/{fixture_region}/lightsail/" not in authorization:
            return None
        operation = target.split(".", 1)[1]
        body = request.get_data()
        request.environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body) if body else {}
        result = pro29w_lightsail(operation, params)
        if result is None:
            return None
        return Response(json.dumps(result, default=lambda value: value.timestamp()),
                        content_type="application/x-amz-json-1.1")

    # Global Accelerator API lives in us-west-2 (inventory/accelerators.go).
    if request.method == "POST" and request.path == "/" and target.startswith("GlobalAccelerator_V20180706."):
        if "/us-west-2/globalaccelerator/" not in authorization:
            return None
        operation = target.split(".", 1)[1]
        body = request.get_data()
        request.environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body) if body else {}
        result = pro29w_ga(operation, params)
        if result is None:
            return None
        return Response(json.dumps(result, default=lambda value: value.timestamp()),
                        content_type="application/x-amz-json-1.1")
    return None

# pro 11-30a: moto 5.2.5 has no Fast Snapshot Restore or Capacity Reservation
# APIs (Describe* answers 500). Serve them for the fixture region only.
pro30a_active = set()
pro30a_fsr = {}  # (snapshot_id, az) -> record
pro30a_crs = {}  # cr_id -> record

def pro30a_fixture():
    return bool(pro30a_active) or bool(pro30a_fsr) or bool(pro30a_crs)

def pro30a_parse_tags(params):
    tags = {}
    i = 1
    while True:
        key = params.get(f"TagSpecification.1.Tag.{i}.Key", [None])[0]
        val = params.get(f"TagSpecification.1.Tag.{i}.Value", [None])[0]
        if key is None:
            key = params.get(f"TagSpecifications.1.Tag.{i}.Key", [None])[0]
            val = params.get(f"TagSpecifications.1.Tag.{i}.Value", [None])[0]
        if key is None:
            break
        tags[key] = val or ""
        i += 1
    return tags

def pro30a_tag_xml(tags):
    items = "".join(f"<item><key>{k}</key><value>{v}</value></item>" for k, v in tags.items())
    return f"<tagSet>{items}</tagSet>"

def pro30a_wrap(action, inner):
    ns = "http://ec2.amazonaws.com/doc/2016-11-15/"
    return (f'<?xml version="1.0" encoding="UTF-8"?>'
            f'<{action}Response xmlns="{ns}"><requestId>{uuid4()}</requestId>'
            f"{inner}</{action}Response>")

def pro30a_fsr_item(rec):
    return (
        f"<item><snapshotId>{rec['snapshot']}</snapshotId>"
        f"<availabilityZone>{rec['az']}</availabilityZone>"
        f"<state>{rec['state']}</state>"
        f"<ownerId>{fixture_account}</ownerId>"
        f"<enabledTime>{rec['enabled']}</enabledTime></item>")

def pro30a_cr_body(rec):
    return (
        f"<capacityReservationId>{rec['id']}</capacityReservationId>"
        f"<instanceType>{rec['type']}</instanceType>"
        f"<instancePlatform>{rec['platform']}</instancePlatform>"
        f"<availabilityZone>{rec['az']}</availabilityZone>"
        f"<tenancy>{rec['tenancy']}</tenancy>"
        f"<totalInstanceCount>{rec['total']}</totalInstanceCount>"
        f"<availableInstanceCount>{rec['available']}</availableInstanceCount>"
        f"<instanceMatchCriteria>{rec['match']}</instanceMatchCriteria>"
        f"<state>{rec['state']}</state>"
        f"<reservationType>{rec['kind']}</reservationType>"
        f"<startDate>{rec['start']}</startDate>"
        f"<endDateType>unlimited</endDateType>"
        f"<ownerId>{fixture_account}</ownerId>"
        f"<unusedReservationBillingOwnerId>{fixture_account}</unusedReservationBillingOwnerId>"
        f"{pro30a_tag_xml(rec['tags'])}")

def pro30a_cr_item(rec):
    return f"<item>{pro30a_cr_body(rec)}</item>"

def pro30a_ec2_xml(action, params):
    # Always answer Describe* (empty until create) so earlier scans gain no skip.
    if action == "DescribeFastSnapshotRestores":
        pro30a_active.add("fsr")
        items = "".join(pro30a_fsr_item(r) for r in pro30a_fsr.values()
                        if r["state"] in ("enabling", "optimizing", "enabled"))
        return pro30a_wrap(action, f"<fastSnapshotRestoreSet>{items}</fastSnapshotRestoreSet>")
    if action == "DescribeCapacityReservations":
        pro30a_active.add("capacity")
        wanted = []
        i = 1
        while True:
            cid = params.get(f"CapacityReservationId.{i}", [None])[0]
            if cid is None:
                break
            wanted.append(cid)
            i += 1
        items = []
        for cid, rec in pro30a_crs.items():
            if wanted and cid not in wanted:
                continue
            items.append(pro30a_cr_item(rec))
        return pro30a_wrap(action, f"<capacityReservationSet>{''.join(items)}</capacityReservationSet>")

    if action == "EnableFastSnapshotRestores":
        snaps, azs, i = [], [], 1
        while True:
            sid = params.get(f"SourceSnapshotId.{i}", [None])[0]
            if sid is None:
                break
            snaps.append(sid)
            i += 1
        i = 1
        while True:
            az = params.get(f"AvailabilityZone.{i}", [None])[0]
            if az is None:
                break
            azs.append(az)
            i += 1
        ec2 = ec2_backends[fixture_account][fixture_region]
        ok = []
        for sid in snaps:
            tags = ec2.tags.get(sid, {})
            # TagSpecification on create-snapshot, or Name/description from the part.
            snap = None
            try:
                snap = ec2.get_snapshot(sid) if hasattr(ec2, "get_snapshot") else ec2.snapshots.get(sid)
            except Exception:
                snap = getattr(ec2, "snapshots", {}).get(sid)
            desc = str(getattr(snap, "description", "") or "") if snap is not None else ""
            if (tags.get("e2e-fixture") != "pro30a"
                    and not str(tags.get("Name", "")).startswith("e2e-pro30a-")
                    and "e2e-pro30a" not in desc):
                continue
            for az in azs:
                enabled = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
                rec = {"snapshot": sid, "az": az, "state": "enabled", "enabled": enabled}
                pro30a_fsr[(sid, az)] = rec
                ok.append(rec)
        if not ok:
            return None
        pro30a_active.add("fsr")
        return pro30a_wrap(action, f"<successful>{''.join(pro30a_fsr_item(r) for r in ok)}</successful><unsuccessful/>")

    if action == "DisableFastSnapshotRestores":
        snaps, azs, i = [], [], 1
        while True:
            sid = params.get(f"SourceSnapshotId.{i}", [None])[0]
            if sid is None:
                break
            snaps.append(sid)
            i += 1
        i = 1
        while True:
            az = params.get(f"AvailabilityZone.{i}", [None])[0]
            if az is None:
                break
            azs.append(az)
            i += 1
        ok = []
        for sid in snaps:
            for az in azs:
                rec = pro30a_fsr.pop((sid, az), None)
                if rec is None:
                    continue
                rec = dict(rec)
                rec["state"] = "disabled"
                ok.append(rec)
        if not ok and not any(s.startswith("snap-") and
                              ec2_backends[fixture_account][fixture_region].tags.get(s, {}).get("e2e-fixture") == "pro30a"
                              for s in snaps):
            return None
        return pro30a_wrap(action, f"<successful>{''.join(pro30a_fsr_item(r) for r in ok)}</successful><unsuccessful/>")

    if action == "CreateCapacityReservation":
        tags = pro30a_parse_tags(params)
        name = tags.get("Name", "")
        if tags.get("e2e-fixture") != "pro30a" or not name.startswith("e2e-pro30a-"):
            return None
        cr_id = "cr-" + uuid4().hex[:17]
        # Age >= usage-days 14 for proof (capacity_pro.go crUsage).
        start = (datetime.now(timezone.utc) - timedelta(days=40)).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        total = int(params.get("InstanceCount", ["1"])[0])
        rec = {
            "id": cr_id,
            "type": params.get("InstanceType", ["m5.large"])[0],
            "platform": params.get("InstancePlatform", ["Linux/UNIX"])[0],
            "az": params.get("AvailabilityZone", [f"{fixture_region}a"])[0],
            "tenancy": params.get("Tenancy", ["default"])[0],
            "total": total, "available": total,
            "match": params.get("InstanceMatchCriteria", ["targeted"])[0],
            "state": "active", "kind": "default", "start": start, "tags": tags,
        }
        pro30a_crs[cr_id] = rec
        pro30a_active.add("capacity")
        return pro30a_wrap(action, f"<capacityReservation>{pro30a_cr_body(rec)}</capacityReservation>")

    if action == "CancelCapacityReservation":
        cr_id = params.get("CapacityReservationId", [""])[0]
        rec = pro30a_crs.get(cr_id)
        if rec is None or rec["tags"].get("e2e-fixture") != "pro30a":
            return None
        rec["state"] = "cancelled"
        rec["available"] = 0
        return pro30a_wrap(action, "<return>true</return>")

    if action == "ModifyCapacityReservation":
        cr_id = params.get("CapacityReservationId", [""])[0]
        rec = pro30a_crs.get(cr_id)
        if rec is None or rec["tags"].get("e2e-fixture") != "pro30a":
            return None
        if "InstanceCount" in params:
            n = int(params["InstanceCount"][0])
            used = rec["total"] - rec["available"]
            rec["total"] = n
            rec["available"] = max(0, n - used)
        return pro30a_wrap(action, "<return>true</return>")

    if action == "CreateTags":
        resources, i = [], 1
        while True:
            rid = params.get(f"ResourceId.{i}", [None])[0]
            if rid is None:
                break
            resources.append(rid)
            i += 1
        if not resources or not all(r in pro30a_crs for r in resources):
            return None
        tags, i = {}, 1
        while True:
            key = params.get(f"Tag.{i}.Key", [None])[0]
            if key is None:
                break
            tags[key] = params.get(f"Tag.{i}.Value", [""])[0]
            i += 1
        for rid in resources:
            pro30a_crs[rid]["tags"].update(tags)
        return pro30a_wrap(action, "")
    return None

def pro30a_dispatch(request, authorization):
    if (request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/ec2/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        request.environ["wsgi.input"] = BytesIO(body)
        params = parse_qs(body.decode())
        action = params.get("Action", [""])[0]
        if action in ("DescribeFastSnapshotRestores", "EnableFastSnapshotRestores",
                      "DisableFastSnapshotRestores", "CreateCapacityReservation",
                      "DescribeCapacityReservations", "CancelCapacityReservation",
                      "ModifyCapacityReservation", "CreateTags"):
            xml = pro30a_ec2_xml(action, params)
            if xml is not None:
                return Response(xml, content_type="text/xml; charset=utf-8")
    return None

def fixture_dispatch(self, environ, start_response):
    request = Request(environ)
    authorization = request.headers.get("Authorization", "")
    result = pro29v_dispatch(request, authorization)
    if result is not None:
        return result(environ, start_response)
    result = pro29w_dispatch(request, authorization)
    if result is not None:
        return result(environ, start_response)
    result = pro30a_dispatch(request, authorization)
    if result is not None:
        return result(environ, start_response)
    result = pro29x_dispatch(request, authorization)
    if result is not None:
        return result(environ, start_response)
    # CloudHSM V2 moto serves JSON 1.1, while Go DescribeClusters uses CBOR.
    # Read the same paginated cluster store the AWS CLI writes.
    if (request.method == "POST" and f"/{fixture_region}/cloudhsm/" in authorization):
        backend = cloudhsmv2_backends[fixture_account][fixture_region]
        if (request.path == hsm_describe_path
                and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
            body = request.get_data()
            params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(body)) if body else {}
            clusters, next_token = backend.describe_clusters(
                filters=params.get("Filters"), next_token=params.get("NextToken"),
                max_results=params.get("MaxResults"))
            result = {"Clusters": clusters, "NextToken": next_token}
            body = cw_serializer._serialize_body_params(result, hsm_model.operation_model("DescribeClusters").output_shape)
            return Response(body, content_type="application/cbor",
                            headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)

        # Moto does not implement CreateHsm/DeleteHsm. Use the cluster's own
        # Hsms list so DescribeClusters and the fixes see the same state.
        target = request.headers.get("X-Amz-Target", "")
        if request.path == "/" and target in ("BaldrApiService.CreateHsm", "BaldrApiService.DeleteHsm"):
            body = request.get_data()
            environ["wsgi.input"] = BytesIO(body)
            params = json.loads(body)
            cluster = backend.clusters.get(params.get("ClusterId"))
            tags = {t["Key"]: t["Value"] for t in cluster.tag_list} if cluster else {}
            if tags.get("e2e-fixture") == "pro29s" and tags.get("Name", "").startswith("e2e-pro29s-"):
                content_type = "application/x-amz-json-1.1"
                if target == "BaldrApiService.CreateHsm":
                    hsm = {
                        "HsmId": "hsm-" + uuid4().hex[:11],
                        "ClusterId": cluster.cluster_id,
                        "AvailabilityZone": params["AvailabilityZone"],
                        "SubnetId": cluster.subnet_mapping[fixture_region],
                        "HsmType": cluster.hsm_type,
                        "State": "ACTIVE",
                    }
                    cluster.hsms.append(hsm)
                    return Response(json.dumps({"Hsm": hsm}), content_type=content_type)(environ, start_response)
                hsm_id = params.get("HsmId")
                for i, hsm in enumerate(cluster.hsms):
                    if hsm["HsmId"] == hsm_id:
                        del cluster.hsms[i]
                        return Response(json.dumps({"HsmId": hsm_id}), content_type=content_type)(environ, start_response)
                return Response(json.dumps({"__type": "ResourceNotFoundException", "message": "Unknown HSM"}),
                                status=400, content_type=content_type)(environ, start_response)
    # AWS Backup: moto has vaults but no recovery-point APIs. Answer only for
    # e2e-pro29p- vaults (backup-orphans); every other vault keeps moto's reply.
    if f"/{fixture_region}/backup/" in authorization:
        path = request.path
        if request.method == "GET" and path.rstrip("/").endswith("/backup-vaults"):
            status_chunks, body_holder = [], []

            def capture_sr(status, headers, exc_info=None):
                status_chunks.append(status)

            app_iter = dispatch(self, environ, capture_sr)
            if hasattr(app_iter, "__iter__"):
                body_holder.append(b"".join(app_iter))
            if status_chunks and body_holder:
                doc = json.loads(body_holder[0].decode() or "{}")
                for v in doc.get("BackupVaultList") or []:
                    name = v.get("BackupVaultName") or ""
                    if name.startswith("e2e-pro29p-"):
                        ensure_pro29p_rps(name)
                        v["NumberOfRecoveryPoints"] = len(pro29p_rps.get(name, []))
                return Response(json.dumps(doc).encode(), status=status_chunks[0],
                                content_type="application/x-amz-json-1.1")(environ, start_response)
        if "/backup-vaults/" in path and "/recovery-points" in path:
            parts = path.split("/backup-vaults/", 1)[1]
            vault_name = unquote(parts.split("/", 1)[0])
            if vault_name.startswith("e2e-pro29p-"):
                ensure_pro29p_rps(vault_name)
                if request.method == "GET" and parts.rstrip("/").endswith("recovery-points"):
                    return Response(json.dumps({
                        "RecoveryPoints": list(pro29p_rps.get(vault_name, [])),
                    }).encode(), content_type="application/x-amz-json-1.1")(environ, start_response)
                if request.method == "DELETE" and "/recovery-points/" in parts:
                    rp_arn = unquote(parts.split("/recovery-points/", 1)[1].split("?", 1)[0])
                    kept = [p for p in pro29p_rps.get(vault_name, []) if p.get("RecoveryPointArn") != rp_arn]
                    pro29p_rps[vault_name] = kept
                    vault = backup_backends[fixture_account][fixture_region].vaults.get(vault_name)
                    if vault is not None:
                        vault.num_of_recovery_points = len(kept)
                    return Response(b"{}", content_type="application/x-amz-json-1.1")(environ, start_response)
        if request.method == "GET" and "/recovery-points-by-resource" in path:
            # list-recovery-points-by-resource (backup-orphans Fix); empty is fine.
            return Response(json.dumps({"RecoveryPoints": []}).encode(),
                            content_type="application/x-amz-json-1.1")(environ, start_response)
    # MSK ListNodes: moto 5.2.5 has no /v1/clusters/{arn}/nodes route.
    # Serve broker IDs only for e2e-pro29m- clusters in the fixture region.
    if (request.method == "GET"
            and "/v1/clusters/" in request.path and request.path.rstrip("/").endswith("/nodes")
            and f"/{fixture_region}/kafka/" in authorization):
        arn_part = request.path.split("/v1/clusters/", 1)[1]
        arn = unquote(arn_part[: -len("/nodes")])
        cluster = kafka_backends[fixture_account][fixture_region].clusters.get(arn)
        if cluster is not None and str(cluster.cluster_name).startswith("e2e-pro29m-"):
            n = int(cluster.number_of_broker_nodes or 1)
            nodes = [{"brokerNodeInfo": {"brokerId": float(i)}, "nodeType": "BROKER"}
                     for i in range(1, n + 1)]
            return Response(json.dumps({"nodeInfoList": nodes}), content_type="application/json")(
                environ, start_response)
    # MemoryDB Go SDK v1.43 speaks CBOR; moto only answers JSON 1.1 (AWS CLI).
    # Bridge DescribeClusters for the scan when a pro29o fixture exists.
    if (("AmazonMemoryDB" in request.path or request.path.startswith(mdb_path))
            and (f"/{fixture_region}/memorydb/" in authorization
                 or f"/{fixture_region}/memory-db/" in authorization)
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"
            and pro29o_fixture()):
        operation = request.path.rsplit("/operation/", 1)[-1]
        if operation == "DescribeClusters":
            backend = memorydb_backends[fixture_account][fixture_region]
            data = request.get_data()
            if request.content_encoding == "gzip":
                data = gzip.decompress(data)
            params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(data)) or {}
            name = params.get("ClusterName")
            show = params.get("ShowShardDetails")
            clusters = backend.describe_clusters(cluster_name=name)
            out = []
            for cl in clusters:
                doc = cl.to_desc_dict() if show else cl.to_dict()
                if str(cl.cluster_name).startswith("e2e-pro29o-"):
                    # Moto omits Engine; empty ⇒ Redis NodeUsage path in loadTailPrices.
                    doc.setdefault("Engine", "redis")
                    for shard in doc.get("Shards") or []:
                        for node in shard.get("Nodes") or []:
                            ct = node.get("CreateTime")
                            if isinstance(ct, datetime) and ct.tzinfo is None:
                                node["CreateTime"] = ct.replace(tzinfo=timezone.utc)
                out.append(doc)
            result = {"Clusters": out}
            body = cw_serializer._serialize_body_params(
                result, mdb_model.operation_model(operation).output_shape)
            return Response(body, content_type="application/cbor",
                            headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)
    operation = request.path.removeprefix(cw_path)
    # Quiet-accelerator reads CloudWatch in us-west-2 (LoadAcceleratorUsage).
    cw_region = None
    if f"/{fixture_region}/monitoring/" in authorization:
        cw_region = fixture_region
    elif "/us-west-2/monitoring/" in authorization:
        cw_region = "us-west-2"
    if (request.path.startswith(cw_path) and operation in ("PutMetricData", "GetMetricData", "ListMetrics", "DescribeAlarms")
            and cw_region is not None
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
        backend = cloudwatch_backends[fixture_account][cw_region]
        data = request.get_data()
        if request.content_encoding == "gzip":
            data = gzip.decompress(data)
        params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(data)) if data else {}
        if operation == "PutMetricData":
            for m in params["MetricData"]:
                if "Timestamp" in m:
                    m["Timestamp"] = naive_utc(m["Timestamp"])
            backend.put_metric_data(params["Namespace"], params["MetricData"])
            body = b"\xa0"  # empty CBOR map
            return Response(body, content_type="application/cbor", headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)
        if operation == "DescribeAlarms":
            # Go SDK speaks CBOR; moto only answers Query. Serve alarms when
            # pro29p fixtures exist (orphan-alarm). Backdate e2e-pro29p- ages.
            if not pro29p_fixture():
                return dispatch(self, environ, start_response)
            old = naive_utc(datetime.now(timezone.utc) - timedelta(days=45))
            metric_alarms = []
            for a in backend.describe_alarms():
                if a.rule is not None:
                    continue
                updated = naive_utc(a.state_updated_timestamp)
                if str(a.name).startswith("e2e-pro29p-"):
                    updated = old
                metric_alarms.append({
                    "AlarmName": a.name,
                    "AlarmArn": a.alarm_arn,
                    "MetricName": a.metric_name,
                    "Namespace": a.namespace,
                    "Statistic": a.statistic,
                    "Period": int(a.period or 0),
                    "EvaluationPeriods": int(a.evaluation_periods or 1),
                    "Threshold": float(a.threshold or 0),
                    "ComparisonOperator": a.comparison_operator,
                    "StateValue": a.state_value,
                    "StateUpdatedTimestamp": updated,
                    "StateTransitionedTimestamp": updated,
                    "Dimensions": [{"Name": d.name, "Value": d.value} for d in a.dimensions],
                    "ActionsEnabled": bool(a.actions_enabled),
                    "AlarmActions": list(a.alarm_actions or []),
                    "OKActions": list(a.ok_actions or []),
                    "InsufficientDataActions": list(a.insufficient_data_actions or []),
                })
            result = {"MetricAlarms": metric_alarms, "CompositeAlarms": []}
            body = cw_serializer._serialize_body_params(result, cw_model.operation_model(operation).output_shape)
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
            # pro 11-29r: ALWAYS_ON underused needs UserConnected=0 on ≥90% of
            # five-minute slots over 14 days (~4k points). Moto GetMetricData
            # rereads every stored point per period; synthesize zeros for the
            # billing fixture WorkspaceId only and leave other queries to moto.
            bill_ids = pro29r_billing_ws_ids() if pro29r_fixture() else set()
            # pro 11-29y: eks-overrequested reads Container Insights Average
            # Period 300 over 14d (≥90% of ~4032 slots). Synthesize for
            # e2e-pro29y- clusters only; overrequested while ≥2 Karpenter
            # nodes run, reserved < 60% after one is terminated.
            synth_rows, moto_queries = [], []
            start_g = naive_utc(params["StartTime"])
            end_g = naive_utc(params["EndTime"])
            # Billing series WindowEnd = now.Truncate(24h) = today's midnight UTC.
            midnight = end_g.replace(hour=0, minute=0, second=0, microsecond=0)
            for q in params["MetricDataQueries"]:
                ms = q.get("MetricStat") or {}
                metric = ms.get("Metric") or {}
                dims = {d.get("Name"): d.get("Value") for d in (metric.get("Dimensions") or [])}
                wid = dims.get("WorkspaceId", "")
                cluster = dims.get("ClusterName", "")
                if (bill_ids and metric.get("Namespace") == "AWS/WorkSpaces"
                        and metric.get("MetricName") == "UserConnected"
                        and int(ms.get("Period") or 0) == 300
                        and wid in bill_ids):
                    stamps, values = [], []
                    minute = start_g.minute - (start_g.minute % 5)
                    t = start_g.replace(minute=minute, second=0, microsecond=0)
                    while t < midnight:
                        if t >= start_g:
                            stamps.append(t)
                            values.append(0.0)
                        t = t + timedelta(minutes=5)
                    synth_rows.append({
                        "id": q.get("Id"), "label": "UserConnected",
                        "values": values, "timestamps": stamps, "status_code": "Complete",
                    })
                elif (pro29y_fixture() and metric.get("Namespace") == "ContainerInsights"
                        and str(cluster).startswith("e2e-pro29y-")
                        and int(ms.get("Period") or 0) == 300
                        and str(ms.get("Stat", "")) == "Average"):
                    running = pro29y_running_karpenter(cluster)
                    over = len(running) >= 2
                    name = metric.get("MetricName") or ""
                    # Overrequested: reserved 80/60, use 20/25 (TestEKSOverRequested).
                    # Fixed (1 node): reserved 40 (< EKSFullRequests 60).
                    vals = {
                        "node_cpu_reserved_capacity": 80.0 if over else 40.0,
                        "node_cpu_utilization": 20.0 if over else 30.0,
                        "node_cpu_limit": 4000.0,
                        "node_memory_reserved_capacity": 60.0 if over else 40.0,
                        "node_memory_utilization": 25.0 if over else 30.0,
                        "node_memory_limit": 16e9,
                        "cluster_node_count": float(len(running)),
                        "pod_cpu_request": 0.0,
                        "pod_cpu_usage_total": 0.0,
                    }
                    value = vals.get(name)
                    if value is None:
                        moto_queries.append(q)
                    else:
                        stamps, values = [], []
                        minute = start_g.minute - (start_g.minute % 5)
                        t = start_g.replace(minute=minute, second=0, microsecond=0)
                        if t < start_g:
                            t = t + timedelta(minutes=5)
                        while t < end_g:
                            stamps.append(t)
                            values.append(value)
                            t = t + timedelta(minutes=5)
                        synth_rows.append({
                            "id": q.get("Id"), "label": name,
                            "values": values, "timestamps": stamps, "status_code": "Complete",
                        })
                else:
                    moto_queries.append(q)
            rows = []
            if moto_queries:
                rows = backend.get_metric_data(moto_queries, start_g, end_g,
                                               params.get("ScanBy", "TimestampDescending"))
            result = {"MetricDataResults": [
                {"Id": row["id"], "Label": row["label"], "Values": row["values"],
                 "Timestamps": row["timestamps"], "StatusCode": row["status_code"]}
                for row in list(rows) + synth_rows
            ]}
        else:
            token, metrics = backend.list_metrics(params.get("NextToken"), params.get("Namespace"),
                                                   params.get("MetricName"), params.get("Dimensions", []))
            # vpn-tunnels-down invents VPNs from ListMetrics alone. Moto keeps TunnelState
            # after delete-vpn-connection; hide series for deleted pro29k VPNs so the fix resolves.
            if pro29k_fixture():
                ec2 = ec2_backends[fixture_account][fixture_region]
                kept = []
                for m in metrics:
                    if m.namespace == "AWS/VPN" and m.name == "TunnelState":
                        vpn_id = next((d.value for d in m.dimensions if d.name == "VpnId"), "")
                        vpn = ec2.vpn_connections.get(vpn_id)
                        tags = ec2.tags.get(vpn_id, {})
                        if (vpn is not None and vpn.state == "deleted"
                                and (tags.get("e2e-fixture") == "pro29k"
                                     or str(tags.get("Name", "")).startswith("e2e-pro29k-"))):
                            continue
                    kept.append(m)
                metrics = kept
            # custom-metrics (pro 11-29q): CloudWatch has no DeleteMetric. While
            # control table e2e-pro29q-cm exists, ListMetrics returns the planted
            # e2e-pro29q-app series; after delete-table the finding resolves.
            if "e2e-pro29q-cm" not in dynamodb_backends[fixture_account][fixture_region].tables:
                metrics = [m for m in metrics if m.namespace != "e2e-pro29q-app"]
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

    # Go SDK Comprehend v1.50 speaks Smithy RPC v2 CBOR (ListEndpoints →
    # POST /service/Comprehend_20171127/operation/ListEndpoints). Moto has no
    # such route (404). loadComprehend (comprehend_pro.go) only calls
    # ListEndpoints; answer only e2e-pro29r- endpoints in the fixture region,
    # while any pro29r fixture exists (an empty list once the endpoint is
    # deleted, so the fixed scan reads it and books the fix instead of parking
    # it). With no pro29r fixture, leave moto's 404 for other parts.
    if (request.path.startswith(comprehend_cbor_path)
            and f"/{fixture_region}/comprehend/" in authorization
            and request.headers.get("Smithy-Protocol") == "rpc-v2-cbor"):
        operation = request.path.removeprefix(comprehend_cbor_path)
        if operation == "ListEndpoints":
            fixture_eps = [
                ep for ep in comprehend_backends[fixture_account][fixture_region].endpoints.values()
                if str(ep.name).startswith("e2e-pro29r-")
            ]
            if not fixture_eps and not pro29r_fixture():
                return dispatch(self, environ, start_response)
            data = request.get_data()
            if request.content_encoding == "gzip":
                data = gzip.decompress(data)
            params = cw_parser.parse_data_item(cw_parser.get_peekable_stream_from_bytes(data)) if data else {}
            filt = params.get("Filter") or {}
            old = naive_utc(datetime.now(timezone.utc) - timedelta(days=40))
            listed = []
            for ep in fixture_eps:
                if filt.get("ModelArn") and ep.model_arn != filt["ModelArn"]:
                    continue
                if filt.get("Status") and ep.status != filt["Status"]:
                    continue
                units = int(ep.desired_inference_units or 1)
                listed.append({
                    "EndpointArn": ep.arn,
                    "Status": ep.status,
                    "ModelArn": ep.model_arn,
                    "DesiredInferenceUnits": units,
                    "CurrentInferenceUnits": units,
                    "CreationTime": old,
                    "LastModifiedTime": old,
                })
            # Paginator: no NextToken (single page). MaxResults unused for one fixture.
            result = {"EndpointPropertiesList": listed}
            body = cw_serializer._serialize_body_params(
                result, comprehend_model.operation_model(operation).output_shape)
            return Response(body, content_type="application/cbor",
                            headers={"Smithy-Protocol": "rpc-v2-cbor"})(environ, start_response)

    # Moto has no EKS ListCapabilities (404), and a cluster whose capabilities
    # can't be read isn't judged. The fixture clusters have none.
    parts = request.path.split("/")
    if (request.method == "GET" and len(parts) == 4 and parts[1] == "clusters" and parts[3] == "capabilities"
            and f"/{fixture_region}/eks/" in authorization):
        return Response('{"capabilities": []}', content_type="application/json")(environ, start_response)

    # Moto lacks DescribeClusterVersions and UpdateClusterVersion. EKS lists
    # versions region-wide, so serve the synthetic lifecycle only with our
    # tagged cluster present. Updates change moto's own DescribeCluster data.
    if f"/{fixture_region}/eks/" in authorization:
        cluster = eks_backends[fixture_account][fixture_region].clusters.get("e2e-pro29u-eks")
        if cluster is not None and cluster.tags.get("e2e-fixture") == "pro29u":
            if (request.method == "GET" and request.path == "/cluster-versions"
                    and request.args.get("includeAll") == "true"):
                versions = [
                    {"clusterVersion": "1.33", "status": "extended-support", "versionStatus": "EXTENDED_SUPPORT",
                     "endOfStandardSupportDate": (datetime.now(timezone.utc) - timedelta(days=120)).timestamp()},
                    {"clusterVersion": "1.34", "status": "standard-support", "versionStatus": "STANDARD_SUPPORT",
                     "endOfStandardSupportDate": (datetime.now(timezone.utc) + timedelta(days=240)).timestamp()},
                ]
                return Response(json.dumps({"clusterVersions": versions}), content_type="application/json")(environ, start_response)
            if request.method == "POST" and request.path == f"/clusters/{cluster.name}/updates":
                body = request.get_data()
                if cluster.version == "1.33" and json.loads(body).get("version") == "1.34":
                    cluster.version = "1.34"
                    update = {"id": "e2e-pro29u-upgrade", "type": "VersionUpdate", "status": "Successful",
                              "params": [{"type": "Version", "value": cluster.version}]}
                    return Response(json.dumps({"update": update}), content_type="application/json")(environ, start_response)
                environ["wsgi.input"] = BytesIO(body)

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
        pro29n = pro29n_fixture()
        pro30b = pro30b_fixture()
        empty_reservations = fixture_reservation_lists(authorization)
        if resize is not None or aurora is not None or pro29i or pro29n or pro30b or empty_reservations:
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
            if action == "DescribeDBInstances" and pro29n:
                for iid, db in rds.databases.items():
                    if iid.startswith("e2e-pro29n-"):
                        # Same shared DbiResourceId trap as pro29i / e2e-gone.
                        db.dbi_resource_id = "db-" + iid.upper()
            if action == "DescribeDBInstances" and pro30b:
                for iid, db in rds.databases.items():
                    if iid.startswith("e2e-pro30b-"):
                        # Same shared DbiResourceId trap as pro29i / 29d.
                        db.dbi_resource_id = "db-" + iid.upper()
            if action == "DescribeDBClusters" and aurora is not None:
                # The cluster must predate the full UTC day of planted data.
                aurora.cluster_create_time = aurora.created - timedelta(days=7)
            idle_cl = rds.clusters.get("e2e-pro29i-cluster")
            if action == "DescribeDBClusters" and idle_cl is not None:
                idle_cl.cluster_create_time = idle_cl.created - timedelta(days=7)
            if action == "DescribeReservedDBInstances" and (resize is not None or pro29i or pro30b or empty_reservations):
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
        if pro29v_active and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters):
            # Live us-east-1 offers, checked 2026-11-30 (units as the Price List spells them).
            # App Runner and DocDB match internal/pricing/idle_services_pro.go.
            # MWAA and AppStream rates were recorded in CostHound's build log.
            offers = {
                "AWSAppRunner": [
                    ({"usagetype": "USE1-AppRunner-Provisioned-GB-hours"}, "hours", "0.007"),
                ],
                "AmazonMWAA": [
                    ({"usagetype": "USE1-Airflow-SmallEnvironment"}, "Hrs", "0.49"),
                ],
                "AmazonDocDB": [
                    ({"usagetype": "USE1-ElasticCPUUsage"}, "vCPU-hour", "0.132"),
                    ({"usagetype": "USE1-ElasticStorageUsage"}, "GB-Mo", "0.300"),
                ],
                "AmazonAppStream": [
                    ({"usagetype": "USE1-StoppedInstance-fl", "instanceFunction": "StoppedFleetInstance"},
                     "hour", "0.025"),
                ],
            }.get(params["ServiceCode"])
            if offers is not None:
                prices = []
                for attrs, unit, usd in offers:
                    attrs["regionCode"] = fixture_region
                    if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                        prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                            "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                        }}}))
                return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # Keep answering Client VPN prices after delete (fixed scan must not skip).
        # Gate on operation=ClientVPNEndpoints so other AmazonVPC rows still fall through.
        # ClientVPN-EndpointHours matches pricing.ClientVPNAssociationHour;
        # Live Price List us-east-1, checked 2026-11-30: ClientVPN-EndpointHours $0.10.
        if ("clientvpn" in pro29w_active and params["ServiceCode"] == "AmazonVPC"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)
                and any(f["Field"] == "operation" and f["Value"] == "ClientVPNEndpoints" for f in filters)):
            attrs = {"regionCode": fixture_region, "operation": "ClientVPNEndpoints",
                     "usagetype": "USE1-ClientVPN-EndpointHours"}
            prices = []
            if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                    "fixture": {"priceDimensions": {"fixture": {"unit": "Hrs", "pricePerUnit": {"USD": "0.10"}}}}
                }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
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
            if pro29l_fixture():
                # Live Price List us-east-1 BoxUsage:m5.xlarge, checked 2026-11-30 (same as pricing/ec2_table.go).
                offers.append(({"regionCode": fixture_region, "instanceType": "m5.xlarge", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:m5.xlarge"}, "Hrs", "0.192"))
            if pro29p_fixture():
                # m5.large / m6g.large for ec2-graviton: live Price List us-east-1 BoxUsage,
                # checked 2026-11-30 (same as pricing/ec2_table.go).
                offers.append(({"regionCode": fixture_region, "instanceType": "m5.large", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:m5.large"}, "Hrs", "0.096"))
                offers.append(({"regionCode": fixture_region, "instanceType": "m6g.large", "operation": "RunInstances",
                                "tenancy": "Shared", "capacitystatus": "Used", "operatingSystem": "Linux",
                                "preInstalledSw": "NA", "usagetype": "BoxUsage:m6g.large"}, "Hrs", "0.077"))
            if pro29t_fixture():
                # ec2-sqlserver-overprovisioned: SQL Standard license-included
                # (RunInstances:0006). Live us-east-1 Price List, checked 2026-11-30:
                # m5.24xlarge $20.544 and m5.12xlarge $10.272 an hour (Shared, Used).
                # vcpu must be unique per type (inventory/ec2_sqlserver_pro.go).
                offers.append(({"regionCode": fixture_region, "instanceType": "m5.24xlarge",
                                "operation": "RunInstances:0006", "tenancy": "Shared",
                                "capacitystatus": "Used", "usagetype": "BoxUsage:m5.24xlarge",
                                "vcpu": "96"}, "Hrs", "20.544"))
                offers.append(({"regionCode": fixture_region, "instanceType": "m5.12xlarge",
                                "operation": "RunInstances:0006", "tenancy": "Shared",
                                "capacitystatus": "Used", "usagetype": "BoxUsage:m5.12xlarge",
                                "vcpu": "48"}, "Hrs", "10.272"))
            if pro30a_fixture():
                # unused-capacity-reservation: capacitystatus UnusedCapacityReservation,
                # usagetype UnusedBox:m5.large (inventory/tail.go loadCapacityPrices).
                # TO VERIFY vs live us-east-1 Price List; 0.096 matches pricing/ec2_table.go
                # BoxUsage:m5.large and the prior unused-capacity ledger fixture ($70.08).
                offers.append(({"regionCode": fixture_region, "instanceType": "m5.large",
                                "operation": "RunInstances", "tenancy": "Shared",
                                "capacitystatus": "UnusedCapacityReservation",
                                "usagetype": "UnusedBox:m5.large"}, "Hrs", "0.096"))
            prices = []
            for attrs, unit, rate in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": rate}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AmazonECS Fargate Linux On-Demand for pro 11-29l and 11-30d (same rates as ecs_idle_pro.go
        # FargateRates fallback; offer 20261111234623, verified 2026-11-23).
        if (params["ServiceCode"] == "AmazonECS" and (pro29l_fixture() or pro30d_fixture())
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-Fargate-vCPU-Hours:perCPU"}, "Hrs", "0.04048"),
                ({"regionCode": fixture_region, "usagetype": "USE1-Fargate-GB-Hours"}, "Hrs", "0.004445"),
                ({"regionCode": fixture_region, "usagetype": "USE1-Fargate-ARM-vCPU-Hours:perCPU"}, "Hrs", "0.03238"),
                ({"regionCode": fixture_region, "usagetype": "USE1-Fargate-ARM-GB-Hours"}, "Hrs", "0.00356"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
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
        # published 2026-11-27. Enable them once the pro29d / pro30b fixtures exist.
        if ((pro29d or pro29i or pro29n_fixture() or pro30b_fixture()) and params["ServiceCode"] == "AmazonRDS"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = []
            for engine, deployment, cls, usage, vcpu, memory, usd in (
                ("PostgreSQL", "Single-AZ", "db.r6g.large", "InstanceUsage:db.r6g.large", "2", "16 GiB", "0.225"),
                ("PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsage:db.r6g.xl", "4", "32 GiB", "0.450"),
                ("PostgreSQL", "Single-AZ", "db.t4g.medium", "InstanceUsage:db.t4g.medium", "2", "4 GiB", "0.065"),
                ("PostgreSQL", "Multi-AZ", "db.t4g.medium", "Multi-AZUsage:db.t4g.medium", "2", "4 GiB", "0.129"),
                ("Aurora PostgreSQL", "Single-AZ", "db.r6g.large", "InstanceUsage:db.r6g.large", "2", "16 GiB", "0.260"),
                ("Aurora PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsage:db.r6g.xl", "4", "32 GiB", "0.519"),
                ("Aurora PostgreSQL", "Single-AZ", "db.r6g.xlarge", "InstanceUsageIOOptimized:db.r6g.xl", "4", "32 GiB", "0.675"),
            ):
                # Aurora db.r6g.large 0.260: TO VERIFY vs live us-east-1 Price List
                # (BUILD-LOG / chats record Aurora PostgreSQL Standard $0.26).
                attrs = {"regionCode": fixture_region, "productFamily": "Database Instance",
                         "databaseEngine": engine, "licenseModel": "No license required", "deploymentOption": deployment,
                         "instanceType": cls, "usagetype": usage, "vcpu": vcpu, "memory": memory, "currentGeneration": "Yes"}
                offers.append((attrs, "Hrs", usd))
            if pro29n_fixture():
                # AmazonRDS RDS:ProxyUsage + MySQL db.t4g.medium vCPU for pro 11-29n.
                # ProxyUsage $0.015/vCPU-hour (live us-east-1 list, checked 2026-11-30).
                # MySQL row mirrors the PostgreSQL db.t4g.medium vcpu=2 figure already above.
                offers.append(({"regionCode": fixture_region, "productFamily": "RDSProxy",
                                "usagetype": "USE1-RDS:ProxyUsage"}, "Hrs", "0.015"))
                offers.append(({"regionCode": fixture_region, "productFamily": "Database Instance",
                                "databaseEngine": "MySQL", "licenseModel": "No license required",
                                "deploymentOption": "Single-AZ", "instanceType": "db.t4g.medium",
                                "usagetype": "InstanceUsage:db.t4g.medium", "vcpu": "2",
                                "memory": "4 GiB", "currentGeneration": "Yes"}, "Hrs", "0.065"))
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
        # AmazonRoute53 Resolver ENI hours for pro 11-29k idle-resolver-endpoint.
        # Live Price List us-east-1 ResolverNetworkInterface, checked 2026-11-30: $0.125 per interface-hour.
        if (pro29k_fixture() and params["ServiceCode"] == "AmazonRoute53"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-ResolverNetworkInterface"}, "Hours", "0.125"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AmazonMQ / AmazonMSK / AmazonDAX / AmazonRedshift snapshot rows for pro 11-29m.
        # Prices checked against the live us-east-1 Price List on 2026-11-30.
        if (pro29m_fixture() and params["ServiceCode"] == "AmazonMQ"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # RabbitMQ Single-AZ m7g.large: $0.2734 an hour (live list 2026-11-30).
            offers = [
                ({"regionCode": fixture_region, "operation": "CreateBroker:0001",
                  "brokerEngine": "RabbitMQ", "deploymentOption": "Single-AZ",
                  "instanceType": "m7g.large", "usagetype": "USE1-RabbitMQ-Single-InstanceUsage:mq.m7g.large"}, "Hrs", "0.2734"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (pro29m_fixture() and params["ServiceCode"] == "AmazonMSK"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # Kafka.m5.large $0.21 a broker-hour + Storage.GP2 $0.10 a GB-month (live list 2026-11-30).
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-Kafka.m5.large"}, "Hrs", "0.21"),
                ({"regionCode": fixture_region, "usagetype": "USE1-Kafka.Storage.GP2"}, "GB-Mo", "0.10"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (pro29m_fixture() and params["ServiceCode"] == "AmazonDAX"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # NodeUsage:dax.r5.large: $0.255 a node-hour (live list 2026-11-30).
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-NodeUsage:dax.r5.large"}, "Hrs", "0.255"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if ((pro29m_fixture() or pro29o_fixture() or pro30c_fixture()) and params["ServiceCode"] == "AmazonRedshift"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # Redshift:PaidSnapshots tiers 0.023 / 0.022 / 0.021 a GB-month (live list 2026-11-30).
            offers = []
            if any(f["Field"] == "productFamily" and f["Value"] == "Storage Snapshot" for f in filters):
                attrs = {"regionCode": fixture_region, "productFamily": "Storage Snapshot",
                         "usagetype": "USE1-Redshift:PaidSnapshots"}
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    offers.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {
                            "first": {"beginRange": "0", "endRange": "51200", "unit": "GB-Mo",
                                      "pricePerUnit": {"USD": "0.023"}},
                            "second": {"beginRange": "51200", "endRange": "512000", "unit": "GB-Mo",
                                       "pricePerUnit": {"USD": "0.022"}},
                            "third": {"beginRange": "512000", "endRange": "Inf", "unit": "GB-Mo",
                                      "pricePerUnit": {"USD": "0.021"}},
                        }}
                    }}}))
            # pro 11-29o / 11-30c Node:ra3.xlplus: $1.086 a node-hour (live us-east-1 list,
            # checked 2026-11-30; TO VERIFY again for pro30c). Sticky after fixture exists.
            if pro29o_fixture() or pro30c_fixture():
                attrs = {"regionCode": fixture_region, "instanceType": "ra3.xlplus",
                         "operation": "RunComputeNode:0001", "usagetype": "Node:ra3.xlplus"}
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    offers.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": "Hrs", "pricePerUnit": {"USD": "1.086"}}}}
                    }}}))
            return Response(json.dumps({"PriceList": offers}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AWSTransfer ProtocolHours SFTP:S3 for pro 11-29n idle-transfer-server.
        # Live us-east-1 ProtocolHours SFTP:S3, checked 2026-11-30: $0.30/hour
        # (same figure as migration_usage_pro_test.go).
        if (pro29n_fixture() and params["ServiceCode"] == "AWSTransfer"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "operation": "SFTP:S3",
                  "usagetype": "USE1-ProtocolHours"}, "Hourly", "0.30"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # awswaf WebACLV2 / RuleV2 for pro 11-29n waf-unused-web-acl.
        # Live us-east-1 WebACLV2 $5/mo and RuleV2 $1/mo, checked 2026-11-30
        # (same figures as round_p_pro_test.go).
        if (pro29n_fixture() and params["ServiceCode"] == "awswaf"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-WebACLV2"}, "Month", "5"),
                ({"regionCode": fixture_region, "usagetype": "USE1-RuleV2"}, "Month", "1"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # pro 11-29o: MemoryDB / OpenSearch sizing / Redshift sizing prices.
        if (pro29o_fixture() and params["ServiceCode"] == "AmazonMemoryDB"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # AmazonMemoryDB NodeUsage:db.t4g.small (Redis OSS): $0.048 a node-hour (live us-east-1 list, checked 2026-11-30).
            offers = [
                ({"regionCode": fixture_region, "instanceType": "db.t4g.small",
                  "usagetype": "USE1-NodeUsage:db.t4g.small"}, "Hrs", "0.048"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (params["ServiceCode"] in ("CloudHSM", "AmazonES")
                and pro29s_fixture()
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)
                and (params["ServiceCode"] == "CloudHSM"
                     or any(f["Field"] == "operation" and f["Value"] == "IngestionOCU" for f in filters))):
            # Live us-east-1 list, checked 2026-11-30: CloudHSM $1.60 an HSM-hour, OpenSearch Ingestion $0.24 an OCU-hour.
            offers = {
                "CloudHSM": ({"regionCode": fixture_region, "usagetype": "USE1-CloudHSMv2Usage"}, "Hrs", "1.60"),
                "AmazonES": ({"regionCode": fixture_region, "operation": "IngestionOCU",
                              "usagetype": "USE1-IngestionOCU"}, "OCU-hours", "0.24"),
            }
            attrs, unit, usd = offers[params["ServiceCode"]]
            prices = []
            if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                    "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (pro29o_fixture() and params["ServiceCode"] == "AmazonES"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            # Live us-east-1 list, checked 2026-11-30: m6g.xlarge.search $0.256, m6g.large.search $0.128 an hour.
            offers = [
                ({"regionCode": fixture_region, "instanceType": "m6g.xlarge.search",
                  "usagetype": "ESInstance:m6g.xlarge"}, "Hrs", "0.256"),
                ({"regionCode": fixture_region, "instanceType": "m6g.large.search",
                  "usagetype": "ESInstance:m6g.large"}, "Hrs", "0.128"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AmazonFSx OpenZFS Single-AZ for pro 11-29p idle-fsx.
        # Live Price List us-east-1, checked 2026-11-30: USE1-Storage.SAZ:SSD $0.09/GB-Mo,
        # USE1-ThroughputCapacity.SAZ $0.26/MiBps-Mo (filters from loadFSxPrices).
        if (pro29p_fixture() and params["ServiceCode"] == "AmazonFSx"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "fileSystemType": "OpenZFS", "deploymentOption": "Single-AZ",
                  "storageType": "SSD", "productFamily": "Storage"}, "GB-Mo", "0.09"),
                ({"regionCode": fixture_region, "fileSystemType": "OpenZFS", "deploymentOption": "Single-AZ",
                  "productFamily": "Provisioned Throughput"}, "MiBps-Mo", "0.26"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        # AmazonWorkSpaces / AWSGlue / comprehend for pro 11-29r.
        # WorkSpaces usagetypes + prices checked live 2026-11-30 (us-east-1).
        # Glue USE1-GlueInteractiveSession-DPU-Hour $0.44 checked live 2026-11-30.
        # comprehend USE1-Endpoint-Time $0.0005 checked live 2026-11-30.
        if (pro29r_fixture() and params["ServiceCode"] == "AmazonWorkSpaces"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "productFamily": "Enterprise Applications",
                  "resourceType": "Hardware", "group": "User", "bundleGroup": "Value",
                  "operatingSystem": "Windows", "license": "Included", "runningMode": "AlwaysOn",
                  "rootvolume": "80 GB", "uservolume": "10 GB",
                  "usagetype": "USE1-AW-HW-5"}, "Month", "25"),
                ({"regionCode": fixture_region, "productFamily": "Enterprise Applications",
                  "resourceType": "Hardware", "group": "User", "bundleGroup": "Standard",
                  "operatingSystem": "Windows", "license": "Included", "runningMode": "AlwaysOn",
                  "rootvolume": "80 GB", "uservolume": "50 GB",
                  "usagetype": "USE1-AW-HW-1"}, "Month", "35"),
                ({"regionCode": fixture_region, "productFamily": "Enterprise Applications",
                  "resourceType": "Hardware", "group": "User", "bundleGroup": "Standard",
                  "operatingSystem": "Windows", "license": "Included", "runningMode": "AutoStop",
                  "rootvolume": "80 GB", "uservolume": "50 GB",
                  "usagetype": "USE1-AW-HW-1-AutoStop-User"}, "Month", "9.75"),
                ({"regionCode": fixture_region, "productFamily": "Enterprise Applications",
                  "resourceType": "Hardware", "group": "Usage", "bundleGroup": "Standard",
                  "operatingSystem": "Windows", "license": "Included", "runningMode": "AutoStop",
                  "rootvolume": "80 GB", "uservolume": "50 GB",
                  "usagetype": "USE1-AW-HW-1-AutoStop-Usage"}, "Hour", "0.30"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (pro29r_fixture() and params["ServiceCode"] == "AWSGlue"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-GlueInteractiveSession-DPU-Hour"},
                 "DPU-Hour", "0.44"),
            ]
            prices = []
            for attrs, unit, usd in offers:
                if all(f["Type"] == "TERM_MATCH" and attrs.get(f["Field"]) == f["Value"] for f in filters):
                    prices.append(json.dumps({"product": {"attributes": attrs}, "terms": {"OnDemand": {
                        "fixture": {"priceDimensions": {"fixture": {"unit": unit, "pricePerUnit": {"USD": usd}}}}
                    }}}))
            return Response(json.dumps({"PriceList": prices}), content_type="application/x-amz-json-1.1")(environ, start_response)
        if (pro29r_fixture() and params["ServiceCode"] == "comprehend"
                and any(f["Field"] == "regionCode" and f["Value"] == fixture_region for f in filters)):
            offers = [
                ({"regionCode": fixture_region, "usagetype": "USE1-Endpoint-Time"}, "Unit", "0.0005"),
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
    # Moto 5.2.5 WorkSpaces lacks DescribeWorkspacesConnectionStatus,
    # DescribeWorkspaceBundles and ModifyWorkspaceProperties. Answer only for
    # pro 11-29r fixture WorkSpaces / bundle wsb-e2e29r001.
    if (f"/{fixture_region}/workspaces/" in authorization and amz.endswith((
            "DescribeWorkspacesConnectionStatus",
            "DescribeWorkspaceBundles",
            "DescribeWorkspaceImages",
            "ModifyWorkspaceProperties",
    ))):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        params = json.loads(body or b"{}")
        ws_be = workspaces_backends[fixture_account][fixture_region]
        action = amz.rsplit(".", 1)[-1]
        if action == "DescribeWorkspacesConnectionStatus":
            statuses = []
            now_ts = datetime.now(timezone.utc).timestamp()
            for wid in params.get("WorkspaceIds") or []:
                ws = ws_be.workspaces.get(wid)
                if ws is None or pro29r_ws_tags(ws).get("e2e-fixture") != "pro29r":
                    continue
                role = pro29r_ws_tags(ws).get("e2e-role", "")
                # unused: LastSignIn 40d ago; billing: 5d ago so unused yields.
                age_days = 40 if role == "unused" else 5
                last = (datetime.now(timezone.utc) - timedelta(days=age_days)).timestamp()
                statuses.append({
                    "WorkspaceId": wid,
                    "ConnectionState": "DISCONNECTED",
                    "ConnectionStateCheckTimestamp": now_ts,
                    "LastKnownUserConnectionTimestamp": last,
                })
            if statuses:
                return Response(json.dumps({"WorkspacesConnectionStatus": statuses}),
                                content_type="application/x-amz-json-1.1")(environ, start_response)
        elif action == "DescribeWorkspaceBundles":
            want = [b for b in (params.get("BundleIds") or []) if b == "wsb-e2e29r001"]
            if want:
                return Response(json.dumps({"Bundles": [{
                    "BundleId": "wsb-e2e29r001",
                    "ImageId": "wsi-e2e29r001",
                    "Name": "e2e-pro29r-bundle",
                    "Owner": "Amazon",
                    "State": "AVAILABLE",
                }]}), content_type="application/x-amz-json-1.1")(environ, start_response)
        elif action == "DescribeWorkspaceImages":
            want = [i for i in (params.get("ImageIds") or []) if i == "wsi-e2e29r001"]
            if want:
                return Response(json.dumps({"Images": [{
                    "ImageId": "wsi-e2e29r001",
                    "Name": "e2e-pro29r-image",
                    "State": "AVAILABLE",
                    "RequiredTenancy": "DEFAULT",
                }]}), content_type="application/x-amz-json-1.1")(environ, start_response)
        elif action == "ModifyWorkspaceProperties":
            wid = params.get("WorkspaceId", "")
            ws = ws_be.workspaces.get(wid)
            if ws is not None and pro29r_ws_tags(ws).get("e2e-fixture") == "pro29r":
                props = dict(ws.workspace_properties or {})
                incoming = params.get("WorkspaceProperties") or {}
                for k, v in incoming.items():
                    if v is not None and v != "":
                        props[k] = v
                ws.workspace_properties = props
                return Response("{}", content_type="application/x-amz-json-1.1")(
                    environ, start_response)
    # Moto 5.2.5 has no ListResourcesForWebACL; unused REGIONAL web ACLs need an
    # empty association list or loadWebACLs marks them Unjudged (pro 11-29n).
    if (amz == "AWSWAF_20190729.ListResourcesForWebACL"
            and f"/{fixture_region}/wafv2/" in authorization):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        if "/webacl/e2e-pro29n-" in json.loads(body or b"{}").get("WebACLArn", ""):
            return Response(json.dumps({"ResourceArns": []}), content_type="application/x-amz-json-1.1")(
                environ, start_response)
    # Moto 5.2.5's Transfer Family can create users but has no ListUsers (500); the
    # loader counts a SERVICE_MANAGED server's users before it judges it idle. Answer
    # for pro 11-29n's servers only (the base part keeps ListUsers as a moto gap).
    if amz == "TransferService.ListUsers" and f"/{fixture_region}/transfer/" in authorization:
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        sid = json.loads(body or b"{}").get("ServerId", "")
        srv = transfer_backends[fixture_account][fixture_region].servers.get(sid)
        if srv is not None and {"Key": "e2e-fixture", "Value": "pro29n"} in srv.tags:
            users = [{"Arn": u.arn, "UserName": u.user_name, "Role": u.role,
                      "HomeDirectory": u.home_directory, "HomeDirectoryType": u.home_directory_type,
                      "SshPublicKeyCount": len(u.ssh_public_keys)} for u in srv._users]
            return Response(json.dumps({"ServerId": sid, "Users": users}),
                            content_type="application/x-amz-json-1.1")(environ, start_response)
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
        sizes = {
            "e2e-pro29e-archive": 500 * (1 << 30),
            "e2e-pro29e-stale": 10 * (1 << 30),
            "e2e-pro29q-stale": 10 * (1 << 30),
        }
        # pro 11-29l: moto omits IndexSizeBytes and brand-new tables fail the 90-day age gate.
        # pro 11-29q: only floor/stale need age (control table e2e-pro29q-cm stays young).
        pro29l_ddb = name.startswith("e2e-pro29l-")
        pro29q_ddb = name in ("e2e-pro29q-floor", "e2e-pro29q-stale")
        if name.startswith("e2e-pro29e-") or pro29l_ddb or pro29q_ddb:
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
                if pro29l_ddb:
                    # Table body 5 GiB + GSI 30 GiB (free-tier math in the part's assertion).
                    table["TableSizeBytes"] = 5 * (1 << 30)
                    for gsi in table.get("GlobalSecondaryIndexes") or []:
                        if str(gsi.get("IndexName", "")).startswith("e2e-pro29l-"):
                            gsi["IndexSizeBytes"] = 30 * (1 << 30)
                            gsi["IndexStatus"] = gsi.get("IndexStatus") or "ACTIVE"
                doc["Table"] = table
                return Response(
                    json.dumps(doc).encode(),
                    status=status_chunks[0],
                    content_type="application/x-amz-json-1.0",
                )(environ, start_response)

    # Brand-new moto instances and volumes fail age gates for pro 11-29f / 11-29q;
    # patch Describe* only for resources tagged e2e-fixture=pro29f or pro29q.
    # pro 11-29n: moto sets association.ipOwnerId to the account for every public
    # IP (auto-assigned and EIP); real AWS uses "amazon" for auto-assigned, which
    # public-ipv4-in-use requires. Rewrite only pro29n-attached ENIs with a public
    # IP and no allocationId.
    # pro 11-29p: Linux On-Demand billing fields for ec2-graviton (same as 29f).
    if (seeded and request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/ec2/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        params = parse_qs(body.decode())
        action = params.get("Action", [""])[0]
        # Moto has no DescribeInstanceTypeOfferings; ec2-graviton needs Offered.
        if action == "DescribeInstanceTypeOfferings" and pro29p_fixture():
            # Offer m6g.large (m5.large twin) in us-east-1a for the graviton fixture.
            xml = (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<DescribeInstanceTypeOfferingsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/">'
                "<instanceTypeOfferingSet>"
                "<item><instanceType>m6g.large</instanceType>"
                f"<location>{fixture_region}a</location>"
                "<locationType>availability-zone</locationType></item>"
                "</instanceTypeOfferingSet>"
                "</DescribeInstanceTypeOfferingsResponse>")
            return Response(xml, content_type="text/xml; charset=utf-8")(environ, start_response)
        if (action == "PurchaseReservedInstancesOffering" and "Credential=test/" in authorization
                and params.get("ReservedInstancesOfferingId") == [pro29z_ri_offer]
                and params.get("InstanceCount") == ["1"] and not {"DryRun", "dryRun", "PurchaseTime"}.intersection(params)):
            workload = pro29x_instance("ri-workload", "pro29z")
            if workload is not None and workload.is_running():
                start = datetime.now(timezone.utc)
                ident = "e2e-pro29z-ri"
                # PurchaseReservedInstancesOffering has no tags input.
                pro29z_purchases.setdefault("ri", {
                    "ReservedInstancesId": ident, "InstanceType": workload.instance_type, "InstanceCount": 1,
                    "Scope": "Region", "ProductDescription": "Linux/UNIX", "InstanceTenancy": "default",
                    "OfferingClass": "standard", "OfferingType": "No Upfront", "State": "active",
                    "Duration": pro29z_term, "Start": start.isoformat(), "End": (start + timedelta(seconds=pro29z_term)).isoformat(),
                    "Tags": [{"Key": "Name", "Value": ident}, {"Key": "e2e-fixture", "Value": "pro29z"}],
                })
                xml = (
                    '<PurchaseReservedInstancesOfferingResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/">'
                    f"<reservedInstancesId>{ident}</reservedInstancesId>"
                    "</PurchaseReservedInstancesOfferingResponse>")
                return Response(xml, content_type="text/xml; charset=utf-8")(environ, start_response)
        if action in ("DescribeInstances", "DescribeVolumes") or (
                action == "DescribeNetworkInterfaces" and pro29n_fixture()):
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

                def fixture_tag(item, value):
                    tag_set = item.find(q("tagSet"))
                    return tag_set is not None and any(
                        t.findtext(q("key")) == "e2e-fixture" and t.findtext(q("value")) == value
                        for t in tag_set.findall(q("item")))

                def set_child(item, name, text):
                    el = item.find(q(name))
                    if el is None:
                        el = ET.SubElement(item, q(name))
                    el.text = text

                ec2 = ec2_backends[fixture_account][fixture_region]
                for item in root.iter(q("item")):
                    if action == "DescribeNetworkInterfaces" and item.find(q("networkInterfaceId")) is not None:
                        assoc = item.find(q("association"))
                        if assoc is None or not (assoc.findtext(q("publicIp")) or ""):
                            continue
                        if assoc.findtext(q("allocationId")):
                            continue  # Elastic IP: leave account-owned
                        att = item.find(q("attachment"))
                        iid = att.findtext(q("instanceId")) if att is not None else ""
                        if not iid or ec2.tags.get(iid, {}).get("e2e-fixture") != "pro29n":
                            continue
                        set_child(assoc, "ipOwnerId", "amazon")
                        continue
                    if action == "DescribeInstances" and item.find(q("instanceId")) is not None:
                        # pro29q: backdate age gates too (EBS perf needs >=14d).
                        # pro29y: UsageOperation required for EC2Hour pricing of EKS nodes.
                        if (fixture_tag(item, "pro29f") or fixture_tag(item, "pro29p")
                                or fixture_tag(item, "pro29q") or fixture_tag(item, "pro29y")
                                or fixture_tag(item, "pro30c")):
                            # pro30c needs billing fields only (off-hours has no age gate at
                            # -usage-days 0); older parts still backdate launchTime.
                            if not fixture_tag(item, "pro30c"):
                                set_child(item, "launchTime", stamp)
                            # Moto sends no billing code; a Linux On-Demand instance has these.
                            set_child(item, "usageOperation", "RunInstances")
                            set_child(item, "platformDetails", "Linux/UNIX")
                            if fixture_tag(item, "pro29p"):
                                set_child(item, "architecture", "x86_64")
                        # pro29t: SQL Standard license-included billing code (only e2e-role=sql).
                        if fixture_tag(item, "pro29t"):
                            tag_set = item.find(q("tagSet"))
                            is_sql = tag_set is not None and any(
                                t.findtext(q("key")) == "e2e-role" and t.findtext(q("value")) == "sql"
                                for t in tag_set.findall(q("item")))
                            if is_sql:
                                set_child(item, "usageOperation", "RunInstances:0006")
                                set_child(item, "platformDetails", "Windows with SQL Server Standard")
                        continue
                    if action == "DescribeVolumes" and item.find(q("volumeId")) is not None:
                        if fixture_tag(item, "pro29f") or fixture_tag(item, "pro29q"):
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
        if action == "DescribeReservedCacheNodes" and (pro29h_fixture() or fixture_reservation_lists(authorization)):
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

    # pro 11-29o / 11-29t: EMR Get/PutAutoTerminationPolicy (moto 5.2.5: 500).
    # When either fixture exists, answer for every cluster in the fixture region
    # so a skip on the base e2e-emr cluster does not make emr-no-auto-termination
    # unread for the whole region (Meta Sources include GetAutoTerminationPolicy).
    # pro29t also puts a policy so emr-prev-gen is the only EMR finding on its cluster.
    if ((pro29o_fixture() or pro29t_fixture()) and f"/{fixture_region}/elasticmapreduce/" in authorization
            and request.method == "POST"):
        amz = request.headers.get("X-Amz-Target", "")
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        if amz.endswith("GetAutoTerminationPolicy") or amz.endswith("PutAutoTerminationPolicy"):
            params = json.loads(body or b"{}")
            cid = params.get("ClusterId", "")
            emr = emr_backends[fixture_account][fixture_region]
            # Every cluster in the fixture region (the base e2e-emr one too): this
            # stores each cluster's policy as AWS does, and a 500 on any cluster
            # would make the check unread for the region, so the fix would never
            # resolve in the full suite (narrowing it to e2e-pro29o- broke that).
            if cid in emr.clusters:
                if amz.endswith("PutAutoTerminationPolicy"):
                    pol = params.get("AutoTerminationPolicy") or {}
                    pro29o_emr_auto_term[cid] = pol
                    return Response("{}", content_type="application/x-amz-json-1.1")(
                        environ, start_response)
                # Get: empty object when no policy (AWS omits AutoTerminationPolicy).
                if cid in pro29o_emr_auto_term and pro29o_emr_auto_term[cid]:
                    return Response(json.dumps({"AutoTerminationPolicy": pro29o_emr_auto_term[cid]}),
                                    content_type="application/x-amz-json-1.1")(environ, start_response)
                return Response("{}", content_type="application/x-amz-json-1.1")(
                    environ, start_response)

    # pro 11-29t: Shield UpdateSubscription (moto 5.2.5 has none) and
    # DescribeSubscription EndTime/StartTime as epoch seconds (moto emits
    # "dd/mm/YYYY, HH:MM:SS" strings the JSON 1.1 SDK cannot ReadTime).
    # Gate on a pro29t fixture so other accounts/regions stay on moto's path.
    if (pro29t_fixture() and request.method == "POST" and "/shield/" in authorization):
        amz = request.headers.get("X-Amz-Target", "")
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        backend = shield_backends[fixture_account]["aws"]
        if amz.endswith("UpdateSubscription"):
            params = json.loads(body or b"{}")
            if backend.subscription is None:
                return Response(json.dumps({"__type": "ResourceNotFoundException",
                                            "message": "The subscription does not exist."}),
                                status=400, content_type="application/x-amz-json-1.1")(
                    environ, start_response)
            renew = params.get("AutoRenew")
            if renew:
                backend.subscription.auto_renew = renew
            return Response("{}", content_type="application/x-amz-json-1.1")(
                environ, start_response)
        if amz.endswith("DescribeSubscription") and backend.subscription is not None:
            sub = backend.subscription
            # Keep moto's fields; rewrite only the timestamps the Go SDK needs.
            doc = sub.to_dict()
            def epoch(v):
                if isinstance(v, datetime):
                    if v.tzinfo is None:
                        v = v.replace(tzinfo=timezone.utc)
                    return v.timestamp()
                return v
            doc["StartTime"] = epoch(sub.start_time)
            doc["EndTime"] = epoch(sub.end_time)
            return Response(json.dumps({"Subscription": doc}),
                            content_type="application/x-amz-json-1.1")(
                environ, start_response)

    # OpenSearch DescribeReservedInstances (moto has none). Empty list so
    # sizing stays priced and 29x/29z can read their own commitments in isolation.
    if (request.method == "GET"
            and request.path.rstrip("/").endswith("/2021-01-01/opensearch/reservedInstances")
            and f"/{fixture_region}/es/" in authorization
            and (pro29o_fixture() or fixture_reservation_lists(authorization))):
        return Response(json.dumps({"ReservedInstances": []}), content_type="application/json")(
            environ, start_response)

    # pro 11-29o / 11-30c: Redshift DescribeNodeConfigurationOptions (moto has none) and
    # DescribeReservedNodes (empty success so sizing / off-hours are priced).
    # Moto Cluster has no VpcId; redshiftPausable needs one (tail.go). Inject from
    # the subnet group for pro30c fixtures only, then fall through to moto.
    if (request.path == "/" and request.method == "POST"
            and f"/{fixture_region}/redshift/" in authorization
            and request.mimetype == "application/x-www-form-urlencoded"):
        body = request.get_data()
        environ["wsgi.input"] = BytesIO(body)
        rs_backend = redshift_backends[fixture_account][fixture_region]
        for cid, cl in rs_backend.clusters.items():
            if cid.startswith("e2e-pro30c-") and cl.cluster_subnet_group_name:
                sg = rs_backend.subnet_groups.get(cl.cluster_subnet_group_name)
                if sg is not None:
                    cl.vpc_id = sg.vpc_id
        if (pro29o_fixture() or fixture_reservation_lists(authorization) or pro30c_fixture()):
            qs = parse_qs(body.decode())
            action = qs.get("Action", [""])[0]
            if action == "DescribeReservedNodes":
                xml = (
                    '<?xml version="1.0" encoding="UTF-8"?>'
                    '<DescribeReservedNodesResponse xmlns="http://redshift.amazonaws.com/doc/2012-12-01/">'
                    "<DescribeReservedNodesResult><ReservedNodes/></DescribeReservedNodesResult>"
                    "<ResponseMetadata><RequestId>e2e-pro29o-rs-ri</RequestId></ResponseMetadata>"
                    "</DescribeReservedNodesResponse>")
                return Response(xml, content_type="application/xml")(environ, start_response)
            if action == "DescribeNodeConfigurationOptions" and pro29o_fixture():
                cid = qs.get("ClusterIdentifier", [""])[0]
                if cid.startswith("e2e-pro29o-"):
                    # 4×ra3.xlplus → 3×ra3.xlplus with disk headroom (sizing loader).
                    xml = (
                        '<?xml version="1.0" encoding="UTF-8"?>'
                        '<DescribeNodeConfigurationOptionsResponse xmlns="http://redshift.amazonaws.com/doc/2012-12-01/">'
                        "<DescribeNodeConfigurationOptionsResult><NodeConfigurationOptionList>"
                        "<NodeConfigurationOption><NodeType>ra3.xlplus</NodeType>"
                        "<NumberOfNodes>3</NumberOfNodes>"
                        "<EstimatedDiskUtilizationPercent>30.0</EstimatedDiskUtilizationPercent>"
                        "</NodeConfigurationOption>"
                        "</NodeConfigurationOptionList></DescribeNodeConfigurationOptionsResult>"
                        "<ResponseMetadata><RequestId>e2e-pro29o-rs-opts</RequestId></ResponseMetadata>"
                        "</DescribeNodeConfigurationOptionsResponse>")
                    return Response(xml, content_type="application/xml")(environ, start_response)

    return dispatch(self, environ, start_response)

DomainDispatcherApplication.__call__ = fixture_dispatch

# Moto has no DescribeReservedInstances. Expose only 29z's RI after its
# purchase, and keep the older parts' empty list in the fixture region.
describe_reserved = ReservedInstances.describe_reserved_instances
def fixture_reserved(self):
    if self.region == fixture_region:
        rows = []
        if self.current_account == fixture_account and "ri" in pro29z_purchases:
            ri = pro29z_purchases["ri"]
            ids = self._get_param("ReservedInstancesIds", [])
            states = self._filters_from_querystring().get("state", [])
            if (not ids or ri["ReservedInstancesId"] in ids) and (not states or ri["State"] in states):
                rows.append(ri)
        return ActionResult({"ReservedInstances": rows})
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

# Brand-new moto Resolver endpoints fail the 30-day idle window for pro 11-29k.
init_resolver = ResolverEndpoint.__init__
def init_pro29k_resolver(self, *args, **kwargs):
    init_resolver(self, *args, **kwargs)
    if getattr(self, "name", "").startswith("e2e-pro29k-"):
        self.creation_time = (datetime.now(timezone.utc) - timedelta(days=40)).isoformat()
ResolverEndpoint.__init__ = init_pro29k_resolver

# pro 11-29m: MQ brokers need Created before the 14-day idle window.
init_mq_broker = Broker.__init__
def init_pro29m_mq(self, *args, **kwargs):
    init_mq_broker(self, *args, **kwargs)
    if str(getattr(self, "name", "")).startswith("e2e-pro29m-"):
        self.created = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(days=40)
        # ListBrokers shape names BrokerState; keep a snake alias next to state.
        self.broker_state = self.state
        self.broker_id = self.id
        self.broker_name = self.name
        self.broker_arn = self.arn
Broker.__init__ = init_pro29m_mq

# pro 11-29m: moto MSK stays CREATING and ListClusters omits BrokerNodeGroupInfo.
create_msk = KafkaBackend.create_cluster
def create_pro29m_msk(self, *args, **kwargs):
    arn, name, state = create_msk(self, *args, **kwargs)
    if name.startswith("e2e-pro29m-"):
        c = self.clusters[arn]
        c.state = "ACTIVE"
        c.creation_time = (datetime.now(timezone.utc) - timedelta(days=40)).isoformat()
        bg = dict(c.broker_node_group_info or {})
        # Normalize to the camelCase ListClusters ClusterInfo shape the Go SDK reads.
        if "InstanceType" in bg and "instanceType" not in bg:
            bg["instanceType"] = bg["InstanceType"]
        if "ClientSubnets" in bg and "clientSubnets" not in bg:
            bg["clientSubnets"] = bg["ClientSubnets"]
        storage = bg.get("storageInfo") or bg.get("StorageInfo")
        if storage and "StorageInfo" in bg and "storageInfo" not in bg:
            ebs = storage.get("ebsStorageInfo") or storage.get("EbsStorageInfo") or {}
            if "VolumeSize" in ebs and "volumeSize" not in ebs:
                ebs = {**ebs, "volumeSize": ebs["VolumeSize"]}
            bg["storageInfo"] = {"ebsStorageInfo": ebs}
        if not (bg.get("storageInfo") or bg.get("StorageInfo")):
            bg["storageInfo"] = {"ebsStorageInfo": {"volumeSize": 100}}
        c.broker_node_group_info = bg
        return arn, name, "ACTIVE"
    return arn, name, state
KafkaBackend.create_cluster = create_pro29m_msk

list_msk = KafkaBackend.list_clusters
def list_pro29m_msk(self, cluster_name_filter=None):
    out = []
    for cluster in self.clusters.values():
        if cluster_name_filter and not cluster.cluster_name.startswith(cluster_name_filter):
            continue
        if cluster.cluster_name.startswith("e2e-pro29m-"):
            out.append(self.describe_cluster(cluster.arn))
        else:
            out.append({
                "clusterArn": cluster.arn,
                "clusterName": cluster.cluster_name,
                "state": cluster.state,
                "creationTime": cluster.creation_time,
                "clusterType": cluster.cluster_type,
            })
    return out
KafkaBackend.list_clusters = list_pro29m_msk

# pro 11-29m: moto Snapshot lacks OwnerAccount / incremental size / old create time.
init_rs_snap = Snapshot.__init__
def init_pro29m_rs_snap(self, *args, **kwargs):
    init_rs_snap(self, *args, **kwargs)
    if str(getattr(self, "snapshot_identifier", "")).startswith("e2e-pro29m-"):
        self.create_time = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(days=40)
        self.snapshot_create_time = self.create_time
        self.actual_incremental_backup_size_in_mega_bytes = 10240.0
        self.owner_account = fixture_account
        self.snapshot_arn = (
            f"arn:aws:redshift:{self.region}:{self.account_id}:snapshot:"
            f"{self.cluster_identifier}/{self.snapshot_identifier}"
        )
Snapshot.__init__ = init_pro29m_rs_snap

# pro 11-29n: brand-new RDS proxies fail the Created-before-window gate.
init_db_proxy = DBProxy.__init__
def init_pro29n_proxy(self, *args, **kwargs):
    init_db_proxy(self, *args, **kwargs)
    if str(getattr(self, "db_proxy_name", "")).startswith("e2e-pro29n-"):
        self.created_date = datetime.now(timezone.utc) - timedelta(days=40)
DBProxy.__init__ = init_pro29n_proxy

# pro 11-29o: redshift-oversized skips clusters Created after the metrics window
# start (yesterday 00:00 UTC with -usage-days 0). Backdate e2e-pro29o- only.
init_rs_cluster = RedshiftCluster.__init__
def init_pro29o_rs(self, *args, **kwargs):
    init_rs_cluster(self, *args, **kwargs)
    if str(getattr(self, "cluster_identifier", "")).startswith("e2e-pro29o-"):
        self.create_time = datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(days=40)
RedshiftCluster.__init__ = init_pro29o_rs

# pro 11-29o: moto's MemoryDBCluster does `num_replicas_per_shard or 1`, so an
# explicit 0 (single-node shard) becomes 1. Restore 0 for e2e-pro29o- only.
init_mdb_cluster = MemoryDBCluster.__init__
def init_pro29o_mdb(self, *args, **kwargs):
    want_zero = kwargs.get("num_replicas_per_shard") == 0
    if want_zero:
        kwargs = {**kwargs, "num_replicas_per_shard": 1}
    init_mdb_cluster(self, *args, **kwargs)
    name = str(getattr(self, "cluster_name", "") or "")
    if name.startswith("e2e-pro29o-") and want_zero:
        self.num_replicas_per_shard = 0
        self.shards = self.get_shard_details()
        self.availability_mode = "SingleAZ"
MemoryDBCluster.__init__ = init_pro29o_mdb

main(["-H", "127.0.0.1", "-p", sys.argv[1]])
PYMOTO
MOTO=$!
trap 'kill $MOTO 2>/dev/null; wait $MOTO 2>/dev/null || true' EXIT
for _ in $(seq 1 40); do curl -s -o /dev/null "http://127.0.0.1:$PORT/moto-api/" && break; sleep 0.25; done

unset AWS_PROFILE
# MWAA calls carry the "api." host prefix (AWS CLI and Go SDK alike), and
# api.127.0.0.1 does not resolve; api.localhost does (pro 11-29v).
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=$R AWS_REGION=$R \
  AWS_ENDPOINT_URL=http://127.0.0.1:$PORT AWS_ENDPOINT_URL_MWAA=http://localhost:$PORT AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=""
q() { aws "$@" --output text; }

# E2E_ONLY="pro31a ..." runs only those sourced parts (scripts/e2e-<name>.sh)
# on a fresh moto, skipping the base seed and every other part: minutes
# instead of the full run. Only for parts that plant everything they assert
# on; it is a development shortcut, never a replacement for the full run.
if [ -n "${E2E_ONLY:-}" ]; then
  SIGNKEY=${COSTHOUND_SIGNING_KEY:-$HOME/.config/costhound-seller/signing.key}
  [ -f "$SIGNKEY" ] || { echo "E2E_ONLY needs the seller's signing key (the parts are paid scans)" >&2; exit 1; }
  go build -tags pro -o bin/costhound-license ./cmd/costhound-license
  KEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan team -accounts 123456789012 -id e2e-team)
  for part in $E2E_ONLY; do
    [ -f "scripts/e2e-$part.sh" ] || { echo "E2E_ONLY: no scripts/e2e-$part.sh" >&2; exit 1; }
    . "scripts/e2e-$part.sh"
  done
  exit 0
fi

echo "seeding moto with known waste..."
VOL=$(q ec2 create-volume --availability-zone ${R}a --size 100 --volume-type gp2 --tag-specifications 'ResourceType=volume,Tags=[{Key=Team,Value=payments},{Key=e2e-age,Value=old}]' --query VolumeId) # e2e-age=old: past the one-day guard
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
LB=$(q elbv2 create-load-balancer --name e2e-idle-alb --subnets "$SUB1" "$SUB2" --tags Key=e2e-age,Value=old --query 'LoadBalancers[0].LoadBalancerArn')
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
"$OSSBIN" -regions $R -json -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -secret-days 0 -min-usd 0 > .e2e/report.json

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
"$OSSBIN" -regions $R -json -min-usd 0 > .e2e/report-old-class.json 2> /dev/null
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
"$OSSBIN" -regions $R -json -ignore-file .e2e/ignore.yaml -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -secret-days 0 -min-usd 0 > .e2e/report-ack.json 2> /dev/null
"$OSSBIN" explain "$VOLID" -from .e2e/report.json > .e2e/explain.txt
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

# The official release without a key: every AWS check runs on this account,
# and the paid features stay refused (HTML, calendar, history and the ledger).
# No key anywhere: no COSTHOUND_LICENSE, and an empty config folder and home
# (a developer machine may hold <config dir>/costhound/license).
KEYLESS_HOME=$(mktemp -d)
keyless() { env -u COSTHOUND_LICENSE HOME="$KEYLESS_HOME" XDG_CONFIG_HOME="$KEYLESS_HOME/config" XDG_CACHE_HOME="$KEYLESS_HOME/cache" "$@"; }
keyless "$BIN" -regions $R -json -min-usd 0 -html .e2e/keyless.html -history-dir .e2e/keyless-hist > .e2e/report-keyless.json 2> .e2e/keyless.err
keyless "$BIN" -regions $R -min-usd 0 -no-history > .e2e/report-keyless.txt 2> /dev/null
keyless "$BIN" -regions $R -min-usd 0 -no-history -ics .e2e/keyless.ics > /dev/null 2> .e2e/keyless-ics.err && echo 0 > .e2e/keyless-ics.code || echo $? > .e2e/keyless-ics.code
"$BIN" checks -cloud aws -json > .e2e/checks-aws.json
python3 - <<'PY'
import json, os, sys
r = json.load(open(".e2e/report-keyless.json"))
plans = {c["id"]: c["plan"] for c in json.load(open(".e2e/checks-aws.json"))}
paid = sorted({x["check"] for x in r["findings"] if plans.get(x["check"], "free") != "free"})
err, txt = open(".e2e/keyless.err").read(), open(".e2e/report-keyless.txt").read()
bad = []
if r.get("plan") != "free" or r.get("checks_plan") != "team":
    bad.append(f"plan {r.get('plan')!r}, checks_plan {r.get('checks_plan')!r}: want free, team")
if "not accepted" in err or "running on the free plan" in err.lower():
    bad.append("a license key was found; the keyless part must run with none: " + err.strip()[:200])
if not paid:
    bad.append("no finding from a Pro or Team check without a key")
if r.get("upcoming") or r.get("ledger"):
    bad.append("the cost-cliff calendar and the ledger are Pro, yet the keyless JSON has them")
for f, what in ((".e2e/keyless.html", "HTML report"), (".e2e/keyless-hist", "history"), (".e2e/keyless.ics", "calendar")):
    if os.path.exists(f):
        bad.append(f"a keyless run wrote the {what} ({f})")
if "HTML report is part of costhound Pro" not in err:
    bad.append(f"no Pro note for -html: {err[-300:]!r}")
if open(".e2e/keyless-ics.code").read().strip() != "1" or "part of costhound Pro" not in open(".e2e/keyless-ics.err").read():
    bad.append("-ics without a key must exit 1 with the Pro note")
if "Pro adds fix scripts with a backup and a rollback" not in txt or "-pro-preview" in txt:
    bad.append("the keyless text report must close with the one-line Pro pitch")
if bad:
    print("E2E FAIL (keyless release):\n  " + "\n  ".join(bad)); sys.exit(1)
print(f"E2E PASS (keyless release): {len(r['findings'])} findings, {len(paid)} Pro/Team checks ran without a key; HTML, calendar and history refused")
PY
rm -rf "$KEYLESS_HOME"

# Paid plans, when the seller's signing key is on this machine: a Team key for
# moto's account, a 0-day usage window (moto resources are brand new), and the
# HTML report.
SIGNKEY=${COSTHOUND_SIGNING_KEY:-$HOME/.config/costhound-seller/signing.key}
if [ -f "$SIGNKEY" ]; then
  go build -tags pro -o bin/costhound-license ./cmd/costhound-license
  KEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan team -accounts 123456789012 -id e2e-team)
  HIST=$(mktemp -d)
  # Team uses the built-in prices when moto cannot serve the eu-west-1 Price List.
  # Keep the host's cached regional prices out of those scans.
  # Terraform state that manages the planted orders table, with a secret costhound must never repeat.
  mkdir -p .e2e/tf
  printf '%s\n' '{"version": 4, "resources": [{"mode": "managed", "type": "aws_dynamodb_table", "name": "orders", "instances": [{"attributes": {"id": "e2e-orders", "arn": "arn:aws:dynamodb:eu-west-1:123456789012:table/e2e-orders", "e2e_secret": "e2e-tf-secret-value"}}]}]}' > .e2e/tf/prod.tfstate
  XDG_CACHE_HOME="$HIST/cache" "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -html .e2e/report.html -ics .e2e/cliffs.ics -tf-state .e2e/tf -history-dir "$HIST" -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-team.json 2> .e2e/team.err
  rm -f .e2e/redact.key .e2e/redact-map.json .e2e/report-full.json
  XDG_CACHE_HOME="$HIST/cache" "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -redact -redact-full .e2e/report-full.json -redact-key .e2e/redact.key -redact-map .e2e/redact-map.json -no-history \
    -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-redacted.json 2> .e2e/redact.err || true # a refusal is reported below
  # Signed: a key of our own, a signed redacted copy, verify it, then a tampered copy must fail.
  rm -f .e2e/keys/report-signing.key .e2e/keys/report-signing.pub .e2e/signed.json .e2e/signed.json.sig
  "$BIN" keygen -dir .e2e/keys > .e2e/keygen.out 2>&1 || true
  XDG_CACHE_HOME="$HIST/cache" "$BIN" -regions $R -license "$KEY" -usage-days 0 -no-history -redact -redact-key .e2e/redact.key -sign .e2e/signed.json -sign-key .e2e/keys/report-signing.key \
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
         "ce:GetAnomalyMonitors", "ce:GetAnomalies",  # moto has no Cost Anomaly Detection (500); cost-anomalies stays unjudged
         # the Go SDK speaks CBOR to MemoryDB too (since v1.43), which moto can't answer
         "memorydb:DescribeClusters",
         "rds:DescribeDBProxies", "dax:DescribeClusters", "wafv2:ListWebACLs",
         # moto has no Global Accelerator
         "globalaccelerator:ListAccelerators",  # the Go SDK speaks CBOR to Network Firewall too, which moto can't answer  # moto has no Cost Optimization Hub, Price List, AMI references or EKS version table and capabilities
         # Direct Connect: moto has describe_connections; keep as a gap if this build lacks it
         "directconnect:DescribeConnections",
         "bedrock:ListProvisionedModelThroughputs",  # moto Bedrock has no Provisioned Throughput
         "kendra:ListIndices",  # moto has no Kendra backend
         "cloudhsm:DescribeClusters",  # the CloudHSM CBOR bridge only serves the fixture region
         "glue:ListSessions", "glue:GetSession", "glue:GetDevEndpoints",  # moto Glue has no interactive sessions / GetDevEndpoints path used here
         "neptune-graph:ListGraphs", "cassandra:ListKeyspaces",  # moto has neither backend
         # This Moto build has no App Runner or DocumentDB Elastic backend.
         "apprunner:ListServices", "docdb-elastic:ListClusters",
         "comprehend:ListEndpoints",  # moto Comprehend has no endpoints API (404)
         "ecs:DescribeCapacityProviders"}  # moto 500s when no names are given (real AWS lists all)
other = [x for x in r["skipped"] if x["what"] not in known]
if other:
    bad.append(f"unexpected skips: {other}")
# The CI gate cases below judge their failed reads against this same list.
json.dump(sorted(known), open(".e2e/moto-gaps.json", "w"))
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
  XDG_CACHE_HOME="$HIST/cache" "$BIN" -regions $R -license "$KEY" -usage-days 0 -json -history-dir "$HIST" -snapshot-age 0 -stopped-days 0 -min-log-gib 0 -min-usd 0 > .e2e/report-team2.json 2> /dev/null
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
  #
  # A gate that would pass exits 1 when a read was lost (docs/ci.md). moto
  # answers the operations it doesn't have with a 500 or a body the SDK can't
  # read, which is a lost read, so no gate can exit 0 here. A case that wants
  # a pass goes through gate_passes below: it adds -json to the run and takes
  # exit 1 only when every lost read is a moto gap the team part listed.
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
  "$BIN" -regions $R -license "$KEY" -no-history -tf-state .e2e/tf -fail-scope terraform -fail-over 1 -fail-on-unowned 1 -min-usd 0 -json > .e2e/gate-tf.json 2> .e2e/gate-tf.err
  GATE3=$?
  "$BIN" -regions $R -license "$KEY" -no-history -tf-state .e2e/tf -fail-scope outside -fail-over 1 -min-usd 0 > /dev/null 2> .e2e/gate-out.err
  GATE4=$?
  "$BIN" -regions $R -license "$KEY" -no-history -fail-scope outside -fail-over 1 -min-usd 0 > /dev/null 2> .e2e/gate-notf.err
  GATE5=$?
  set -e
  wait $HOOK 2> /dev/null || true
  python3 - "$GATE" "$GATE2" "$GATE3" "$GATE4" "$GATE5" <<'PY'
import json, re, sys
gate, gate2, gate3, gate4, gate5 = (int(a) for a in sys.argv[1:6])
msg = json.load(open(".e2e/hook.json"))["text"]
bad = []
moto_gaps = set(json.load(open(".e2e/moto-gaps.json")))
gate_note = ""

def gate_passes(code, err_path, json_path):
    """For a gate case that wants a pass. Returns "" when the gates passed on
    everything that was read, else what is wrong.

    Exit 0 counts only when no read was lost. Exit 1 counts only with the
    "CI gate skipped: N read(s) failed" line, which costhound prints after
    every gate passed on what was read (a gate over its limit exits 3 first),
    and only when every skipped read of that same run is a known moto gap.
    When moto lost a read, exit 0 is a failure: the gate must refuse to pass.
    """
    global gate_note
    err = open(err_path).read()
    try:
        rep = json.load(open(json_path))
    except ValueError as e:
        return f"exit {code}, no JSON report to judge the failed reads with ({e}): {err[-500:]}"
    skips = rep.get("skipped") or []
    unknown = sorted({s["what"] for s in skips if s["what"] not in moto_gaps})
    if unknown:
        return f"exit {code}, reads failed that are not known moto gaps: {unknown}: {err[-500:]}"
    if rep.get("incomplete") or any(a.get("error") for a in rep.get("accounts") or []):
        return f"exit {code}, the scan is incomplete or an account failed: {err[-500:]}"
    # The reads the gate counts (report.GateFailedReads): region- or
    # account-wide, not an owner/creator lookup, and an SDK failure with no
    # AWS error code that isn't a 401/403 refusal (moto's 500s, 404s and
    # bodies the SDK can't decode, after its retries).
    enrichment = {"cloudtrail:LookupEvents", "tag:GetResources", "tag:GetResources (us-west-2)",
                  "emr-serverless:ListTagsForResource", "neptune-graph:ListTagsForResource"}
    lost = [s for s in skips if not s.get("resource") and s["what"] not in enrichment
            and ("https response error" in s["error"] or "operation error " in s["error"])
            and "api error " not in s["error"] and not re.search(r"StatusCode: 40[13]\b", s["error"])]
    m = re.search(r"CI gate skipped: (\d+) read\(s\) failed \(throttled/network/credentials\): (.*?); see ", err)
    if code == 0:
        if lost or m:
            return f"exit 0 with {len(lost)} read(s) moto lost: the gate must exit 1 and say so: {err[-500:]}"
        return ""
    if code != 1 or not m:
        return f"exit {code}, want 0 (or 1 with 'CI gate skipped: N read(s) failed' for moto gaps only): {err[-500:]}"
    n = int(m.group(1))
    names = re.sub(r" and \d+ more$", "", m.group(2)).split(", ")
    named = [re.sub(r" in account \d+$| in \S+$| \(account-wide\)$", "", x) for x in names]
    if [x for x in named if x not in moto_gaps]:
        return f"exit 1, the gate names failed reads that are not known moto gaps: {names}"
    if n != len(lost) or n < 1:
        return f"exit 1, the gate counts {n} failed read(s), but the report has {len(lost)} the gate should count: {err[-500:]}"
    gate_note = f"; the passing gate exited 1 with 'CI gate skipped' for {n} failed read(s), all known moto gaps"
    return ""

if gate != 3:
    bad.append(f"-fail-over exit code {gate}, want 3")
if "Estimated waste" not in msg or "123456789012" not in msg:
    bad.append(f"webhook message: {msg!r}")
if "Unowned:" not in msg or "By owner: " not in msg or "data-eng" not in msg:  # the payments disk is gone by now (ledger part)
    bad.append(f"the webhook message must lead with unowned waste and owners: {msg!r}")
if gate2 != 3 or "no owner tag is over the -fail-on-unowned limit" not in open(".e2e/gate-unowned.err").read():
    bad.append(f"-fail-on-unowned exit code {gate2}, want 3: {open('.e2e/gate-unowned.err').read()[-500:]}")
# Wants a pass: the gates pass on what was read, and moto's gaps turn that into exit 1.
why = gate_passes(gate3, ".e2e/gate-tf.err", ".e2e/gate-tf.json")
if why:
    bad.append(f"-fail-scope terraform: only the unpriced, owned orders table is managed, so the gates must pass: {why}")
if gate4 != 3 or "outside the Terraform state given" not in open(".e2e/gate-out.err").read():
    bad.append(f"-fail-scope outside: exit {gate4}, want 3: {open('.e2e/gate-out.err').read()[-500:]}")
if gate5 != 2 or "needs -tf-state" not in open(".e2e/gate-notf.err").read():
    bad.append(f"-fail-scope without -tf-state: exit {gate5}, want 2: {open('.e2e/gate-notf.err').read()[-300:]}")
if bad:
    print("E2E FAIL (team automation):\n  " + "\n  ".join(bad)); sys.exit(1)
print("E2E PASS (team automation): summary with owners posted to the webhook, CI gates (-fail-over, -fail-on-unowned) exited 3, -fail-scope kept them to Terraform or outside it" + gate_note)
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
  . scripts/e2e-pro29k.sh
  . scripts/e2e-pro29l.sh
  . scripts/e2e-pro29m.sh
  . scripts/e2e-pro29n.sh
  . scripts/e2e-pro29o.sh
  . scripts/e2e-pro29p.sh
  . scripts/e2e-pro29q.sh
  . scripts/e2e-pro29r.sh
  . scripts/e2e-pro29s.sh
  . scripts/e2e-pro29t.sh
  . scripts/e2e-pro29u.sh
  . scripts/e2e-pro29v.sh
  . scripts/e2e-pro29w.sh
  . scripts/e2e-pro29x.sh
  . scripts/e2e-pro29y.sh
  . scripts/e2e-pro29z.sh
  . scripts/e2e-pro30a.sh
  . scripts/e2e-pro30b.sh
  . scripts/e2e-pro30c.sh
  . scripts/e2e-pro30d.sh
  . scripts/e2e-pro30e.sh
  . scripts/e2e-pro31a.sh
fi
