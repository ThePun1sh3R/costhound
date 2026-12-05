package inventory

import (
	"context"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/cloudwatch"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"
	"github.com/aws/aws-sdk-go-v2/service/eks"
	"github.com/aws/aws-sdk-go-v2/service/elasticache"
	"github.com/aws/aws-sdk-go-v2/service/opensearch"
	"github.com/aws/aws-sdk-go-v2/service/pricing"
	"github.com/aws/aws-sdk-go-v2/service/rds"
	"github.com/aws/aws-sdk-go-v2/service/redshift"
)

// FlowLog is one ACTIVE VPC flow log delivering to a CloudWatch Logs group.
type FlowLog struct {
	FlowLogID              string
	ResourceID             string
	TrafficType            string
	LogFormat              string
	MaxAggregationInterval int32 // 60 or 600 seconds
	// DeliverLogsPermissionArn: the IAM role it delivers with (a rollback
	// recreates the flow log with it).
	DeliverLogsPermissionArn string
	// DeliverLogsStatus from DescribeFlowLogs (SUCCESS or FAILED). Empty if
	// AWS did not report it; only FAILED is treated as not delivering.
	DeliverLogsStatus string
}

// Usage is what the paid checks add on top of the inventory: how much each
// resource was actually used over the last Days days (CloudWatch sums), and
// the EKS clusters with their support status.
type Usage struct {
	Days                   int
	Reservations           []Reservation      // Commitments active, queued, or retired in the last 30 days
	NatBytes               map[string]float64 // NAT gateway ID -> bytes sent out to destinations
	NatProcessedBytes      map[string]float64 // NAT gateway ID -> bytes processed both ways over NatOptionDays whole days (Pro: nat-instance option)
	NatPeak5mBytes         map[string]float64 // NAT gateway ID -> busiest 5 minutes, both directions added up
	NatBytesCovered        map[string]bool    // NAT gateway had both byte metrics on every day of NatOptionDays
	NatOptionDays          int                // whole UTC days behind the three maps above
	KafkaBytesIn           map[string]float64 // MSK cluster name -> bytes in over KafkaOptionDays (Pro: kafka-on-ec2 option)
	KafkaOptionCovered     map[string]bool    // every broker had BytesInPerSec on every day of KafkaOptionDays
	KafkaOptionDays        int                // whole UTC days behind the two maps above
	KafkaBytesOut          map[string]float64 // MSK cluster name -> bytes out over KafkaOptionDays (Pro: msk-serverless option)
	KafkaServerlessCovered map[string]bool    // msk-serverless metrics complete for every day/hour of KafkaOptionDays
	KafkaPeakMBpsIn        map[string]float64 // peak client ingress MB/s over the window (Pro: msk-serverless option)
	KafkaPeakMBpsOut       map[string]float64 // peak client egress MB/s over the window
	KafkaPeakPartitions    map[string]float64 // highest GlobalPartitionCount daily maximum
	KafkaStoredGB          map[string]float64 // stored data at replicated size from the last full day (GiB→GB per broker)
	LBTraffic              map[string]float64 // LB ARN -> requests (ALB) or new flows (NLB)
	LogIngest              map[string]float64 // log group name -> bytes ingested
	EndpointBytes          map[string]float64 // interface or Gateway Load Balancer endpoint ID -> bytes processed
	APICacheUse            map[string]float64 // REST API ID/stage -> cache hits + misses over the window
	APIRequests            map[string]float64 // REST API ID/stage -> requests over the window
	Clusters               []EKSCluster
	PublicENIs             []ec2types.NetworkInterface // network interfaces holding a public IPv4
	SubnetAZ               map[string]string           // subnet ID -> Availability Zone (from DescribeNetworkInterfaces)
	SubnetVPC              map[string]string           // subnet ID -> VPC ID
	SubnetENIs             map[string]int              // subnet ID -> ENIs that can send through a NAT gateway (natUserENI)
	SubnetUsedENIs         map[string]int              // subnet ID -> in-use ENIs other than VPC endpoints' and NAT gateways': something runs there
	NLBCrossZone           map[string]bool             // NLB ARN -> load_balancing.cross_zone.enabled at the load balancer (Pro: nlb-cross-zone)
	TGCrossZone            map[string]string           // target group ARN -> raw cross-zone attribute (Pro: nlb-cross-zone)
	NLBBytes               map[string]float64          // NLB ARN -> ProcessedBytes sum over NLBDays whole UTC days
	NLBBytesCovered        map[string]bool             // NLB had ProcessedBytes on every day of NLBDays
	NLBDays                int                         // whole UTC days behind the NLB byte maps
	FlowLogs               map[string][]FlowLog        // log group -> ACTIVE VPC flow logs writing to CloudWatch Logs
	FlowLogIDs             map[string]bool             // every flow log ID from DescribeFlowLogs on a complete read
	FlowLogSubFilters      map[string]int              // log group -> subscription filter count (vended groups only)
	FlowLogSubUnread       map[string]bool             // log group -> subscription filters couldn't be listed
	ENISubnet              map[string]string           // network interface ID -> subnet ID (DescribeNetworkInterfaces)
	Databases              []Database                  // RDS and Aurora instances with their engine lifecycle
	CostHub                *CostHub                    // account-wide; only on the "global" pseudo-region
	ComputeOptimizer       *ComputeOptimizer           // account-wide; only on the "global" pseudo-region (when the hub is off or unread)
	CostExplorer           *CostExplorerUtilization    // account-wide; only on the "global" pseudo-region (Pro commitment-underused)
	DataTransfer           *DataTransferSpend          // account-wide; only on the "global" pseudo-region (Pro data-transfer-spend)
	CostAnomalies          *CostAnomalyDetection       // account-wide; only on the "global" pseudo-region (Pro cost-anomalies)

	CacheExtendedPrices map[string]ExtendedPrice // ElastiCache node type -> extended-support $/node-hour (Price List)
	TableActivity       map[string]float64       // DynamoDB table -> consumed read+write units over the window (table and indexes)
	DDBIdleCovered      map[string]bool          // every TableActivity series for the table reported window-1 days (idle-dynamodb)
	EFSConnections      map[string]float64       // EFS file system -> client connections over the window
	StreamRecords       map[string]float64       // Kinesis stream -> records put + read over the window
	CustomMetrics       map[string]int           // CloudWatch namespace (not AWS/*) -> metrics active in the last 3 hours
	CustomMetricsCapped bool                     // listing stopped at the page cap: counts are a floor

	S3Standard            map[string]S3StandardUsage // bucket name -> enough evidence to judge it
	S3StandardPriceSource string

	AI   *AIUsage
	Glue *GlueUsage
	Tail Tail // OpenSearch, SageMaker, Redshift, Transit Gateway (tail.go)
}

type S3StandardUsage struct {
	Bytes      float64
	Tiered     bool
	MonthlyUSD float64 // current storage estimate, zero when regional rates are unavailable

	TieredBytes bool // Intelligent-Tiering bytes were measured (an archive configuration alone moves nothing)

	Cold *S3ColdStandard // set when the bucket has a whole-bucket request metrics configuration
}

// S3ColdStandard is s3-cold-standard-bucket's evidence: a whole-bucket request
// metrics configuration whose GetRequests stayed at zero for S3ColdDays.
type S3ColdStandard struct {
	FilterID                string    // the metrics configuration's Id (the FilterId dimension)
	From                    time.Time // the window's first day
	Unknown                 bool      // a configuration or metric read failed, or the metrics don't cover the window
	Gets                    float64   // GetRequests over the window
	Objects                 float64   // NumberOfObjects, all storage types
	NoncurrentStandardBytes float64   // Standard bytes already counted by the version expiry finding
	IncompleteStandardBytes float64   // incomplete Standard upload parts that cannot transition
	EligibleBytes           float64   // remaining Standard bytes minus 128 KiB per object
	StandardUSD             float64   // the eligible bytes' monthly Standard cost, at the bucket's top tiers
	MonthlyUSD              float64
	Priced                  bool
	Unpriced                string // why there is no price
	Rates                   S3ColdRates
}

// S3ColdRates are per unit as the AWS Price List lists them.
type S3ColdRates struct {
	IA         float64 // Intelligent-Tiering Infrequent Access, per GB-month
	Monitor    float64 // monitoring and automation, per object a month
	Transition float64 // lifecycle transition into Intelligent-Tiering, per object
	Source     string
}

// Database is an RDS or Aurora instance and where its engine version stands.
type Database struct {
	ID, Engine, Version, Class, Cluster string
	Major                               string     // matched major version, "" if unknown
	Enrollment                          string     // EngineLifecycleSupport: ...-extended-support or ...-disabled
	StandardEnd                         *time.Time // end of standard support for the major version
	ExtendedEnd                         *time.Time // end of extended support
}

// RDSAPI is the RDS calls the paid checks use.
type RDSAPI interface {
	rds.DescribeDBInstancesAPIClient
	rds.DescribeDBMajorEngineVersionsAPIClient
	rds.DescribeDBEngineVersionsAPIClient
	rds.DescribeBlueGreenDeploymentsAPIClient
	rds.DescribeGlobalClustersAPIClient
}

// Reservation is a commitment the account bought: a Reserved Instance, a
// reserved node or a Savings Plan. End is when its discount stops.
type Reservation struct {
	Kind       string // "EC2", "RDS", "ElastiCache", "OpenSearch", "Redshift", "Savings Plan"
	ID, ARN    string // ARN: "" where the service has none (OpenSearch, Redshift, EC2 in the SDK)
	What       string // instance or node type; a Savings Plan's type
	Product    string // RDS: ProductDescription (engine family); empty elsewhere
	Count      int    // instances or nodes (Savings Plans: 0)
	Commitment string // Savings Plans: $ per hour
	State      string // "active", "retired", or "queued" (a purchase waiting to start: a renewal)
	Start, End time.Time
	// Key is what a renewal must match: EC2 type, scope and platform; a
	// Savings Plan's type, instance family and region. Hourly is a Savings
	// Plan's commitment as a number (0 if unreadable).
	Key    string
	Hourly float64
}

// ReservedInstancesAPI is EC2's Reserved Instance list (one call, no pages).
type ReservedInstancesAPI interface {
	DescribeReservedInstances(context.Context, *ec2.DescribeReservedInstancesInput, ...func(*ec2.Options)) (*ec2.DescribeReservedInstancesOutput, error)
}

// ReservationClients read the commitments the account bought, per region.
type ReservationClients struct {
	EC2         ReservedInstancesAPI
	RDS         rds.DescribeReservedDBInstancesAPIClient
	ElastiCache elasticache.DescribeReservedCacheNodesAPIClient
	OpenSearch  opensearch.DescribeReservedInstancesAPIClient
	Redshift    redshift.DescribeReservedNodesAPIClient
}

// PricingAPI is the AWS Price List call.
type PricingAPI interface {
	pricing.GetProductsAPIClient
}

// ExtendedPrice is the extended-support surcharge per node-hour, by year.
type ExtendedPrice struct{ Year12, Year3 float64 }

// EKSCluster is a cluster and where its Kubernetes version stands.
type EKSCluster struct {
	Name          string
	Version       string
	Created       *time.Time
	VersionStatus string     // standard-support, extended-support, unsupported, or "" if unknown
	EndOfStandard *time.Time // when the version leaves standard support
	EndOfExtended *time.Time // when it leaves extended support (AWS upgrades the cluster then)
	// SupportType is the cluster's upgrade policy: EXTENDED (the default) pays
	// for extended support; STANDARD is upgraded by AWS when standard support
	// ends and never pays it.
	SupportType string
}

// CloudWatchAPI is the CloudWatch call the paid checks use.
type CloudWatchAPI interface {
	cloudwatch.GetMetricDataAPIClient
	cloudwatch.ListMetricsAPIClient
}

// EKSAPI is the EKS calls the paid checks use.
type EKSAPI interface {
	eks.ListClustersAPIClient
	eks.DescribeClusterVersionsAPIClient
	DescribeCluster(context.Context, *eks.DescribeClusterInput, ...func(*eks.Options)) (*eks.DescribeClusterOutput, error)
}
