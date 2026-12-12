package inventory

import (
	"context"
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/applicationautoscaling"
	aatypes "github.com/aws/aws-sdk-go-v2/service/applicationautoscaling/types"
	"github.com/aws/aws-sdk-go-v2/service/backup"
	backuptypes "github.com/aws/aws-sdk-go-v2/service/backup/types"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	"github.com/aws/aws-sdk-go-v2/service/ecr"
	ecrtypes "github.com/aws/aws-sdk-go-v2/service/ecr/types"
	"github.com/aws/aws-sdk-go-v2/service/efs"
	"github.com/aws/aws-sdk-go-v2/service/elasticache"
	ectypes "github.com/aws/aws-sdk-go-v2/service/elasticache/types"
	"github.com/aws/aws-sdk-go-v2/service/kinesis"
	kinesistypes "github.com/aws/aws-sdk-go-v2/service/kinesis/types"
	"github.com/aws/aws-sdk-go-v2/service/lambda"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	s3types "github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/aws-sdk-go-v2/service/secretsmanager"
	"github.com/aws/smithy-go"

	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// SecretsAPI, ECRAPI and LambdaAPI are the calls the extra free checks use.
type SecretsAPI interface {
	secretsmanager.ListSecretsAPIClient
}

type ECRAPI interface {
	ecr.DescribeRepositoriesAPIClient
	ecr.DescribeImagesAPIClient
	GetLifecyclePolicy(context.Context, *ecr.GetLifecyclePolicyInput, ...func(*ecr.Options)) (*ecr.GetLifecyclePolicyOutput, error)
}

type LambdaAPI interface {
	lambda.ListFunctionsAPIClient
}

type DynamoDBAPI interface {
	dynamodb.ListTablesAPIClient
	DescribeTable(context.Context, *dynamodb.DescribeTableInput, ...func(*dynamodb.Options)) (*dynamodb.DescribeTableOutput, error)
}

type AutoScalingAPI interface {
	applicationautoscaling.DescribeScalableTargetsAPIClient
}

// DDBScaleTarget is one Application Auto Scaling target on a DynamoDB table or index.
type DDBScaleTarget struct {
	ResourceID, Dimension string
	Min, Max              int32
}

// Table is a DynamoDB table with its provisioned capacity (indexes included).
type Table struct {
	Name, Class  string
	Provisioned  bool
	RCU, WCU     int64    // table + every global secondary index
	Indexes      []string // global secondary index names
	AutoScaled   bool
	ScaleTargets []DDBScaleTarget // each auto scaling target (table and indexes)
	Created      *time.Time
	// For dynamodb-table-class (DescribeTable updates sizes about every six hours):
	TableSizeBytes int64      // raw TableSizeBytes from DescribeTable
	Bytes          int64      // the table and its global secondary indexes
	LSIBytes       int64      // its local secondary indexes, which Bytes may already hold
	Status         string     // ACTIVE, UPDATING, ...
	Global         bool       // a global table (Replicas or a GlobalTableVersion)
	ClassChanged   *time.Time // when its table class last changed
	GSIs           []GSI      // each global secondary index (idle-dynamodb-index)
	Replicas       []string   // a global table's replica regions
}

// GSI is a global secondary index: its own size, state and provisioned capacity.
type GSI struct {
	Name, Status string
	Bytes        int64
	RCU, WCU     int64
}

type BackupAPI interface {
	backup.ListBackupVaultsAPIClient
	backup.ListRecoveryPointsByBackupVaultAPIClient
}

type EFSAPI interface {
	efs.DescribeFileSystemsAPIClient
}

type KinesisAPI interface {
	kinesis.ListStreamsAPIClient
	DescribeStreamSummary(context.Context, *kinesis.DescribeStreamSummaryInput, ...func(*kinesis.Options)) (*kinesis.DescribeStreamSummaryOutput, error)
	DescribeAccountSettings(context.Context, *kinesis.DescribeAccountSettingsInput, ...func(*kinesis.Options)) (*kinesis.DescribeAccountSettingsOutput, error)
}

// FastRestore is a snapshot with Fast Snapshot Restore on in one AZ.
type FastRestore struct {
	SnapshotID, AZ, State string
	Enabled               *time.Time
}

// RecoveryPoint is one AWS Backup recovery point.
type RecoveryPoint struct {
	Vault, ARN, ResourceArn, ResourceType string
	VaultType                             backuptypes.VaultType
	PlanID                                string // the backup plan that made it ("" when made on demand or by another service)
	Bytes                                 int64
	Created                               *time.Time
	// ColdAt is CalculatedLifecycle.MoveToColdStorageAt from the list call
	// (nil when the point has no cold transition). Cold storage bills once
	// that time is in the past, but only for EBS points whose lifecycle opts
	// in to archiving (ArchiveOptIn): AWS ignores the cold rule for others.
	ColdAt       *time.Time
	DeleteAt     *time.Time // CalculatedLifecycle.DeleteAt
	ArchiveOptIn bool
	// VaultAccount is the account that owns the vault (from BackupVaultArn).
	// A ResourceArn from another account is a cross-account copy.
	VaultAccount string
}

// FileSystem is an EFS file system.
type FileSystem struct {
	ID, Name, ThroughputMode, PerformanceMode string
	AvailabilityZoneName                      string // set ⇒ One Zone (Regional when empty)
	MountTargets                              int
	Standard, IA, Archive                     int64 // bytes per storage class
	ProvisionedMiBps                          float64
	Created                                   *time.Time
}

// Stream is a Kinesis data stream.
type Stream struct {
	Name, Mode string // Mode: PROVISIONED or ON_DEMAND
	Shards     int
	Created    *time.Time
}

// KinesisOnDemandBilling is the account's on-demand pricing mode in one region.
type KinesisOnDemandBilling int

const (
	KinesisOnDemandStandard KinesisOnDemandBilling = iota
	KinesisOnDemandAdvantage
	KinesisOnDemandBillingUnknown
)

type ElastiCacheAPI interface {
	elasticache.DescribeCacheClustersAPIClient
}

// CacheCluster is one ElastiCache cluster (a node group member when part of a
// replication group).
type CacheCluster struct {
	ID, Engine, Version, NodeType, ReplicationGroup string
	ARN, Status                                     string // from DescribeCacheClusters: "available", "modifying", ...
	Nodes                                           int
	Created                                         *time.Time
	NodeIDs                                         []string // "0001", ...; empty when the API didn't list them
}

// S3API is the bucket calls; buckets are listed once per account and read
// through a client in each bucket's own region.
type S3API interface {
	s3.ListBucketsAPIClient
	GetBucketLifecycleConfiguration(context.Context, *s3.GetBucketLifecycleConfigurationInput, ...func(*s3.Options)) (*s3.GetBucketLifecycleConfigurationOutput, error)
	GetBucketLocation(context.Context, *s3.GetBucketLocationInput, ...func(*s3.Options)) (*s3.GetBucketLocationOutput, error)
	GetBucketVersioning(context.Context, *s3.GetBucketVersioningInput, ...func(*s3.Options)) (*s3.GetBucketVersioningOutput, error)
	GetObjectLockConfiguration(context.Context, *s3.GetObjectLockConfigurationInput, ...func(*s3.Options)) (*s3.GetObjectLockConfigurationOutput, error)
}

// Repo is an ECR repository with what its untagged images weigh.
type Repo struct {
	Name, URI     string
	HasLifecycle  bool
	UntaggedBytes int64
	UntaggedCount int
}

// Bucket is an S3 bucket and its lifecycle rules.
type Bucket struct {
	Name, Region string
	Created      *time.Time
	HasLifecycle bool // any enabled rule
	AbortsMPU    bool // an enabled rule aborts incomplete multipart uploads

	RegionUnknown         bool // ListBuckets omitted the region and GetBucketLocation failed
	LifecycleRead         bool
	HasTransitionOrExpiry bool // an enabled rule transitions or expires current or noncurrent versions
	TransitionsToIT       bool // an enabled whole-bucket rule transitions current versions to INTELLIGENT_TIERING

	Versioning        string // "Enabled", "Suspended", "" (never versioned), "?" (unread)
	MFADelete         bool   // MFA Delete is on: S3 runs no lifecycle rules on the bucket
	ExpiresNoncurrent bool   // an enabled rule expires noncurrent versions (or the rules couldn't be read)
	ObjectLock        string // "Enabled", "" (none), "?" (unread); read only for versioned buckets that keep every version

	IncompleteUploadStorage, NoncurrentVersionStorage S3RetainedStorage
}

// KeepsNoncurrentVersions reports whether the bucket is versioned and lacks
// an enabled expiration rule for old versions.
func (b Bucket) KeepsNoncurrentVersions() bool {
	return (b.Versioning == "Enabled" || b.Versioning == "Suspended") && !b.ExpiresNoncurrent
}

func loadExtras(ctx context.Context, r *Region, c Clients, skip func(string, error)) {
	if c.Secrets != nil {
		p := secretsmanager.NewListSecretsPaginator(c.Secrets, &secretsmanager.ListSecretsInput{})
		if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *secretsmanager.ListSecretsOutput) {
			for _, s := range o.SecretList {
				if s.DeletedDate == nil {
					r.Secrets = append(r.Secrets, s)
				}
			}
		}); err != nil {
			skip("secretsmanager:ListSecrets", err)
		}
	}
	if c.ECR != nil {
		if err := loadRepos(ctx, r, c.ECR); err != nil {
			skip("ecr:DescribeRepositories", err)
		}
	}
	if c.DynamoDB != nil {
		if err := loadTables(ctx, r, c.DynamoDB, c.AutoScaling); err != nil {
			skip("dynamodb:ListTables", err)
		}
	}
	if c.FastRestore != nil {
		// Filtered here, not with a state filter, which not every EC2-compatible endpoint supports.
		p := ec2.NewDescribeFastSnapshotRestoresPaginator(c.FastRestore, &ec2.DescribeFastSnapshotRestoresInput{})
		if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *ec2.DescribeFastSnapshotRestoresOutput) {
			for _, f := range o.FastSnapshotRestores {
				if st := string(f.State); st != "enabling" && st != "optimizing" && st != "enabled" {
					continue // disabling/disabled are no longer billed
				}
				r.FastRestores = append(r.FastRestores, FastRestore{SnapshotID: aws.ToString(f.SnapshotId), AZ: aws.ToString(f.AvailabilityZone), State: string(f.State), Enabled: f.EnabledTime})
			}
		}); err != nil {
			skip("ec2:DescribeFastSnapshotRestores", err)
		}
	}
	if c.Backup != nil {
		if err := loadRecoveryPoints(ctx, r, c.Backup); err != nil {
			skip("backup:ListBackupVaults", err)
		}
	}
	if c.EFS != nil {
		p := efs.NewDescribeFileSystemsPaginator(c.EFS, &efs.DescribeFileSystemsInput{})
		if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *efs.DescribeFileSystemsOutput) {
			for _, f := range o.FileSystems {
				if f.LifeCycleState != "available" {
					continue
				}
				fs := FileSystem{ID: aws.ToString(f.FileSystemId), Name: aws.ToString(f.Name), MountTargets: int(f.NumberOfMountTargets),
					ThroughputMode: string(f.ThroughputMode), PerformanceMode: string(f.PerformanceMode),
					AvailabilityZoneName: aws.ToString(f.AvailabilityZoneName),
					ProvisionedMiBps:     aws.ToFloat64(f.ProvisionedThroughputInMibps), Created: f.CreationTime}
				if z := f.SizeInBytes; z != nil {
					fs.Standard, fs.IA, fs.Archive = aws.ToInt64(z.ValueInStandard), aws.ToInt64(z.ValueInIA), aws.ToInt64(z.ValueInArchive)
					if fs.Standard+fs.IA+fs.Archive == 0 {
						fs.Standard = z.Value
					}
				}
				r.FileSystems = append(r.FileSystems, fs)
			}
		}); err != nil {
			skip("elasticfilesystem:DescribeFileSystems", err)
		}
	}
	if c.Kinesis != nil {
		if err := loadStreams(ctx, r, c.Kinesis); err != nil {
			skip("kinesis:ListStreams", err)
		}
	}
	if c.ElastiCache != nil {
		p := elasticache.NewDescribeCacheClustersPaginator(c.ElastiCache, &elasticache.DescribeCacheClustersInput{ShowCacheNodeInfo: aws.Bool(true)})
		if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *elasticache.DescribeCacheClustersOutput) {
			for _, cc := range o.CacheClusters {
				if st := aws.ToString(cc.CacheClusterStatus); st == "deleting" || st == "deleted" {
					continue
				}
				r.CacheClusters = append(r.CacheClusters, CacheCluster{
					ID: aws.ToString(cc.CacheClusterId), Engine: aws.ToString(cc.Engine), Version: aws.ToString(cc.EngineVersion),
					NodeType: aws.ToString(cc.CacheNodeType), ReplicationGroup: aws.ToString(cc.ReplicationGroupId),
					Nodes: int(aws.ToInt32(cc.NumCacheNodes)), Created: cc.CacheClusterCreateTime, NodeIDs: cacheNodeIDs(cc.CacheNodes),
					ARN: aws.ToString(cc.ARN), Status: aws.ToString(cc.CacheClusterStatus),
				})
			}
		}); err != nil {
			skip("elasticache:DescribeCacheClusters", err)
		} else {
			r.exists("CacheClusterId", liveIDs(r.CacheClusters, func(cc CacheCluster) (string, bool) { return cc.ID, true }))
		}
	}
	if c.Lambda != nil {
		p := lambda.NewListFunctionsPaginator(c.Lambda, &lambda.ListFunctionsInput{})
		if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *lambda.ListFunctionsOutput) {
			for _, fn := range o.Functions {
				// ListFunctions also returns settings that can hold secrets:
				// environment variables, and a container image's command and
				// entry point. No check reads them, so they're dropped as they
				// arrive, never kept for the rest of the scan.
				fn.Environment, fn.ImageConfigResponse = nil, nil
				r.Functions = append(r.Functions, fn)
			}
		}); err != nil {
			skip("lambda:ListFunctions", err)
		} else {
			var names []string
			for _, fn := range r.Functions {
				names = append(names, aws.ToString(fn.FunctionName))
			}
			r.exists("FunctionName", names)
		}
	}
}

// ecrPageSize is the most repositories or images ECR returns in one call; its
// default is 100, ten times the calls for a repository with many images.
const ecrPageSize = 1000

func loadRepos(ctx context.Context, r *Region, c ECRAPI) error {
	var repos []ecrtypes.Repository
	p := ecr.NewDescribeRepositoriesPaginator(c, &ecr.DescribeRepositoriesInput{MaxResults: aws.Int32(ecrPageSize)})
	if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *ecr.DescribeRepositoriesOutput) {
		repos = append(repos, o.Repositories...)
	}); err != nil {
		return err
	}
	// Each repository's two reads run itemReaders repositories at a time;
	// the results are used below in list order.
	type repoRead struct {
		lifecycleErr, imagesErr error
		untaggedBytes           int64
		untaggedCount           int
	}
	got := make([]repoRead, len(repos))
	started := readItems(ctx, len(repos), itemReaders, func(i int) bool {
		rp, g := repos[i], &got[i]
		_, g.lifecycleErr = c.GetLifecyclePolicy(ctx, &ecr.GetLifecyclePolicyInput{RepositoryName: rp.RepositoryName})
		ip := ecr.NewDescribeImagesPaginator(c, &ecr.DescribeImagesInput{
			RepositoryName: rp.RepositoryName,
			Filter:         &ecrtypes.DescribeImagesFilter{TagStatus: ecrtypes.TagStatusUntagged},
		})
		g.imagesErr = drain(ctx, ip.HasMorePages, ip.NextPage, func(o *ecr.DescribeImagesOutput) {
			for _, img := range o.ImageDetails {
				g.untaggedBytes += aws.ToInt64(img.ImageSizeInBytes)
				g.untaggedCount++
			}
		})
		return true
	})
	for i := started; i < len(repos); i++ { // not reached: the scan ran out of time
		got[i].lifecycleErr, got[i].imagesErr = ctx.Err(), ctx.Err()
	}
	for i, rp := range repos {
		g := got[i]
		repo := Repo{Name: aws.ToString(rp.RepositoryName), URI: aws.ToString(rp.RepositoryUri), UntaggedBytes: g.untaggedBytes, UntaggedCount: g.untaggedCount}
		err := g.lifecycleErr
		var notFound *ecrtypes.LifecyclePolicyNotFoundException
		switch {
		case err == nil:
			repo.HasLifecycle = true
		case errors.As(err, &notFound):
		default:
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "ecr:GetLifecyclePolicy", Error: ShortError(err)})
			repo.HasLifecycle = true // unknown: don't flag it
		}
		ip := ecr.NewDescribeImagesPaginator(c, &ecr.DescribeImagesInput{
			RepositoryName: rp.RepositoryName,
			Filter:         &ecrtypes.DescribeImagesFilter{TagStatus: ecrtypes.TagStatusUntagged},
			MaxResults:     aws.Int32(ecrPageSize),
		})
		if err := drain(ctx, ip.HasMorePages, ip.NextPage, func(o *ecr.DescribeImagesOutput) {
			for _, img := range o.ImageDetails {
				repo.UntaggedBytes += aws.ToInt64(img.ImageSizeInBytes)
				repo.UntaggedCount++
			}
		}); err != nil {
		if err := g.imagesErr; err != nil {
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "ecr:DescribeImages", Error: ShortError(err)})
		}
		r.Repos = append(r.Repos, repo)
	}
	return nil
}

// LoadBuckets lists the account's buckets once and reads each one's lifecycle
// rules with a client for its region (forRegion). Buckets are returned with
// their region so each lands in that region's report. allow nil means every
// region; a non-nil map (even empty) limits reads to those regions only.
// Buckets are read itemReaders at a time; buckets and skips keep the list's
// order. forRegion is called by one reader at a time.
func LoadBuckets(ctx context.Context, list S3API, forRegion func(string) S3API, allow map[string]bool) ([]Bucket, []Skip) {
	var out []Bucket
	p := s3.NewListBucketsPaginator(list, &s3.ListBucketsInput{MaxBuckets: aws.Int32(1000)})
	if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *s3.ListBucketsOutput) {
		for _, b := range o.Buckets {
			out = append(out, Bucket{Name: aws.ToString(b.Name), Region: aws.ToString(b.BucketRegion), Created: b.CreationDate})
		}
	}); err != nil {
		return nil, []Skip{{Region: "global", What: "s3:ListAllMyBuckets", Error: ShortError(err)}}
	}
	var mu sync.Mutex
	regionClient := func(region string) S3API {
		mu.Lock()
		defer mu.Unlock()
		return forRegion(region)
	}
	keep := make([]bool, len(out))
	bucketSkips := make([][]Skip, len(out))
	started := readItems(ctx, len(out), itemReaders, func(i int) bool {
		keep[i], bucketSkips[i] = loadBucket(ctx, &out[i], list, regionClient, allow)
		return true
	})
	// The buckets not reached (the scan ran out of time) get the same skips
	// and unknowns as a failed read, without a call.
	notRead := unreadS3{ctx.Err()}
	for i := started; i < len(out); i++ {
		keep[i], bucketSkips[i] = loadBucket(ctx, &out[i], notRead, func(string) S3API { return notRead }, allow)
	}
	var skips []Skip
	kept := out[:0:0]
	for i := range out {
		skips = append(skips, bucketSkips[i]...)
		if keep[i] {
			kept = append(kept, out[i])
		}
	}
	return kept, skips
}

// loadBucket finds a bucket's region when ListBuckets had none and, when that
// region is scanned (keep), reads its lifecycle rules and versioning with the
// region's client.
func loadBucket(ctx context.Context, b *Bucket, list S3API, forRegion func(string) S3API, allow map[string]bool) (keep bool, skips []Skip) {
	if b.Region == "" {
		// Not every S3 endpoint returns BucketRegion in ListBuckets.
		b.Region = "us-east-1"
		loc, err := list.GetBucketLocation(ctx, &s3.GetBucketLocationInput{Bucket: aws.String(b.Name)})
		if err != nil {
			b.RegionUnknown = true
			skips = append(skips, Skip{Region: "global", What: "s3:GetBucketLocation", Error: ShortError(err)})
		} else {
			switch c := string(loc.LocationConstraint); c {
			case "":
			case "EU":
				b.Region = "eu-west-1"
			default:
				b.Region = c
			}
		}
	}
	if allow != nil && !allow[b.Region] {
		return false, skips
	}
	regional := runlog.InRegion(ctx, b.Region)
	c := forRegion(b.Region)
	lc, err := c.GetBucketLifecycleConfiguration(regional, &s3.GetBucketLifecycleConfigurationInput{Bucket: aws.String(b.Name)})
	var api smithy.APIError
	switch {
	case err == nil:
		b.LifecycleRead = true
		for _, rule := range lc.Rules {
			if rule.Status != "Enabled" {
				continue
			}
			b.HasLifecycle = true
			if rule.AbortIncompleteMultipartUpload != nil {
				b.AbortsMPU = true
			}
			if rule.NoncurrentVersionExpiration != nil {
				b.ExpiresNoncurrent = true
			}
			if rule.Expiration != nil || rule.NoncurrentVersionExpiration != nil ||
				len(rule.Transitions) != 0 || len(rule.NoncurrentVersionTransitions) != 0 {
				b.HasTransitionOrExpiry = true
			}
			whole := lifecycleRuleWholeBucket(rule)
			for _, tr := range rule.Transitions {
				if tr.StorageClass == s3types.TransitionStorageClassIntelligentTiering && whole {
					b.TransitionsToIT = true
				}
			}
		}
	case errors.As(err, &api) && api.ErrorCode() == "NoSuchLifecycleConfiguration":
		b.LifecycleRead = true
	default:
		skips = append(skips, Skip{Region: b.Region, What: "s3:GetLifecycleConfiguration", Error: ShortError(err)})
		b.HasLifecycle, b.AbortsMPU, b.ExpiresNoncurrent = true, true, true // unknown: don't flag it
	}
	loadVersioning(regional, b, c, &skips)
	return true, skips
}

// unreadS3 answers every call with err and sends nothing: a bucket the reads
// never reached goes through loadBucket's own failure paths.
type unreadS3 struct{ err error }

func (u unreadS3) ListBuckets(context.Context, *s3.ListBucketsInput, ...func(*s3.Options)) (*s3.ListBucketsOutput, error) {
	return nil, u.err
}

func (u unreadS3) GetBucketLocation(context.Context, *s3.GetBucketLocationInput, ...func(*s3.Options)) (*s3.GetBucketLocationOutput, error) {
	return nil, u.err
}

func (u unreadS3) GetBucketLifecycleConfiguration(context.Context, *s3.GetBucketLifecycleConfigurationInput, ...func(*s3.Options)) (*s3.GetBucketLifecycleConfigurationOutput, error) {
	return nil, u.err
}

func (u unreadS3) GetBucketVersioning(context.Context, *s3.GetBucketVersioningInput, ...func(*s3.Options)) (*s3.GetBucketVersioningOutput, error) {
	return nil, u.err
}

func (u unreadS3) GetObjectLockConfiguration(context.Context, *s3.GetObjectLockConfigurationInput, ...func(*s3.Options)) (*s3.GetObjectLockConfigurationOutput, error) {
	return nil, u.err
}

// lifecycleRuleWholeBucket is true when a lifecycle rule applies to every
// object: no prefix (the rule's own deprecated Prefix or the filter's), tag
// or object-size scope.
func lifecycleRuleWholeBucket(rule s3types.LifecycleRule) bool {
	if aws.ToString(rule.Prefix) != "" { //nolint:staticcheck // older rules still carry it
		return false
	}
	f := rule.Filter
	if f == nil {
		return true
	}
	if aws.ToString(f.Prefix) != "" || f.Tag != nil || aws.ToInt64(f.ObjectSizeGreaterThan) > 0 || aws.ToInt64(f.ObjectSizeLessThan) > 0 {
		return false
	}
	if a := f.And; a != nil {
		return aws.ToString(a.Prefix) == "" && len(a.Tags) == 0 && aws.ToInt64(a.ObjectSizeGreaterThan) == 0 && aws.ToInt64(a.ObjectSizeLessThan) == 0
	}
	return true
}

// loadVersioning reads a bucket's versioning and MFA Delete settings, and,
// for a versioned bucket that keeps every old version, its Object Lock
// setting (retention may be why the versions stay).
func loadVersioning(ctx context.Context, b *Bucket, c S3API, skips *[]Skip) {
	v, err := c.GetBucketVersioning(ctx, &s3.GetBucketVersioningInput{Bucket: aws.String(b.Name)})
	if err != nil {
		*skips = append(*skips, Skip{Region: b.Region, What: "s3:GetBucketVersioning", Error: ShortError(err)})
		b.Versioning = "?"
		return
	}
	b.Versioning, b.MFADelete = string(v.Status), v.MFADelete == s3types.MFADeleteStatusEnabled
	if !b.KeepsNoncurrentVersions() {
		return
	}
	ol, err := c.GetObjectLockConfiguration(ctx, &s3.GetObjectLockConfigurationInput{Bucket: aws.String(b.Name)})
	var api smithy.APIError
	switch {
	case err == nil:
		if ol.ObjectLockConfiguration != nil && ol.ObjectLockConfiguration.ObjectLockEnabled == s3types.ObjectLockEnabledEnabled {
			b.ObjectLock = "Enabled"
		}
	case errors.As(err, &api) && api.ErrorCode() == "ObjectLockConfigurationNotFoundError":
	default:
		*skips = append(*skips, Skip{Region: b.Region, What: "s3:GetBucketObjectLockConfiguration", Error: ShortError(err)})
		b.ObjectLock = "?"
	}
}

func loadTables(ctx context.Context, r *Region, c DynamoDBAPI, as AutoScalingAPI) error {
	var names []string
	p := dynamodb.NewListTablesPaginator(c, &dynamodb.ListTablesInput{})
	if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *dynamodb.ListTablesOutput) {
		names = append(names, o.TableNames...)
	}); err != nil {
		return err
	}
	r.exists("TableName", names) // before DescribeTable, which may fail for some
	if len(names) == 0 {
		return nil
	}
	scaled, byTarget := map[string]bool{}, map[string][]DDBScaleTarget{}
	if as != nil {
		sp := applicationautoscaling.NewDescribeScalableTargetsPaginator(as, &applicationautoscaling.DescribeScalableTargetsInput{ServiceNamespace: aatypes.ServiceNamespaceDynamodb})
		if err := drain(ctx, sp.HasMorePages, sp.NextPage, func(o *applicationautoscaling.DescribeScalableTargetsOutput) {
			for _, t := range o.ScalableTargets {
				// "table/orders" or "table/orders/index/by-user"
				id := aws.ToString(t.ResourceId)
				parts := strings.Split(id, "/")
				if len(parts) >= 2 && parts[0] == "table" {
					name := parts[1]
					scaled[name] = true
					byTarget[name] = append(byTarget[name], DDBScaleTarget{
						ResourceID: id, Dimension: string(t.ScalableDimension),
						Min: aws.ToInt32(t.MinCapacity), Max: aws.ToInt32(t.MaxCapacity),
					})
				}
			}
		}); err != nil {
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "application-autoscaling:DescribeScalableTargets", Error: ShortError(err)})
			for _, n := range names {
				scaled[n] = true // unknown: don't flag
			}
		}
	}
	// DescribeTable runs itemReaders tables at a time; the answers are used
	// below in list order.
	described := make([]*dynamodb.DescribeTableOutput, len(names))
	errs := make([]error, len(names))
	started := readItems(ctx, len(names), itemReaders, func(i int) bool {
		described[i], errs[i] = c.DescribeTable(ctx, &dynamodb.DescribeTableInput{TableName: aws.String(names[i])})
		return true
	})
	for i := started; i < len(names); i++ { // not reached: the scan ran out of time
		errs[i] = ctx.Err()
	}
	for i, n := range names {
		d, err := described[i], errs[i]
		if err != nil || d.Table == nil {
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "dynamodb:DescribeTable", Error: ShortError(err)})
			continue
		}
		t := d.Table
		size := aws.ToInt64(t.TableSizeBytes)
		tb := Table{Name: n, AutoScaled: scaled[n], ScaleTargets: byTarget[n], Created: t.CreationDateTime, Provisioned: true, Status: string(t.TableStatus),
			TableSizeBytes: size, Bytes: size, Global: len(t.Replicas) > 0 || aws.ToString(t.GlobalTableVersion) != ""}
		if t.BillingModeSummary != nil && t.BillingModeSummary.BillingMode == "PAY_PER_REQUEST" {
			tb.Provisioned = false
		}
		if t.TableClassSummary != nil {
			tb.Class, tb.ClassChanged = string(t.TableClassSummary.TableClass), t.TableClassSummary.LastUpdateDateTime
		}
		if pt := t.ProvisionedThroughput; pt != nil {
			tb.RCU, tb.WCU = aws.ToInt64(pt.ReadCapacityUnits), aws.ToInt64(pt.WriteCapacityUnits)
		}
		for _, l := range t.LocalSecondaryIndexes {
			tb.LSIBytes += aws.ToInt64(l.IndexSizeBytes)
		}
		for _, g := range t.GlobalSecondaryIndexes {
			tb.Indexes = append(tb.Indexes, aws.ToString(g.IndexName))
			tb.Bytes += aws.ToInt64(g.IndexSizeBytes)
			gsi := GSI{Name: aws.ToString(g.IndexName), Status: string(g.IndexStatus), Bytes: aws.ToInt64(g.IndexSizeBytes)}
			if pt := g.ProvisionedThroughput; pt != nil {
				tb.RCU += aws.ToInt64(pt.ReadCapacityUnits)
				tb.WCU += aws.ToInt64(pt.WriteCapacityUnits)
				gsi.RCU, gsi.WCU = aws.ToInt64(pt.ReadCapacityUnits), aws.ToInt64(pt.WriteCapacityUnits)
			}
			tb.GSIs = append(tb.GSIs, gsi)
		}
		for _, rep := range t.Replicas {
			tb.Replicas = append(tb.Replicas, aws.ToString(rep.RegionName))
		}
		r.Tables = append(r.Tables, tb)
	}
	return nil
}

func loadRecoveryPoints(ctx context.Context, r *Region, c BackupAPI) error {
	var vaults []backuptypes.BackupVaultListMember
	p := backup.NewListBackupVaultsPaginator(c, &backup.ListBackupVaultsInput{})
	if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *backup.ListBackupVaultsOutput) {
		for _, v := range o.BackupVaultList {
			// A restore-access vault is a view of another account's
			// air-gapped vault: it holds no recovery points of its own.
			if v.NumberOfRecoveryPoints > 0 && v.VaultType != backuptypes.VaultTypeRestoreAccessBackupVault {
				vaults = append(vaults, v)
			}
		}
	}); err != nil {
		return err
	}
	for _, v := range vaults {
		rp := backup.NewListRecoveryPointsByBackupVaultPaginator(c, &backup.ListRecoveryPointsByBackupVaultInput{BackupVaultName: v.BackupVaultName})
		if err := drain(ctx, rp.HasMorePages, rp.NextPage, func(o *backup.ListRecoveryPointsByBackupVaultOutput) {
			for _, x := range o.RecoveryPoints {
				if x.Status != backuptypes.RecoveryPointStatusCompleted && x.Status != backuptypes.RecoveryPointStatusExpired {
					continue
				}
				var coldAt, deleteAt *time.Time
				if x.CalculatedLifecycle != nil {
					coldAt = x.CalculatedLifecycle.MoveToColdStorageAt
					deleteAt = x.CalculatedLifecycle.DeleteAt
				}
				vaultType := x.VaultType
				if vaultType == "" {
					vaultType = v.VaultType
				}
				if vaultType == backuptypes.VaultTypeRestoreAccessBackupVault {
					continue
				}
				vaultArn := aws.ToString(x.BackupVaultArn)
				if vaultArn == "" {
					vaultArn = aws.ToString(v.BackupVaultArn)
				}
				r.RecoveryPoints = append(r.RecoveryPoints, RecoveryPoint{Vault: aws.ToString(v.BackupVaultName), VaultType: vaultType,
					ARN: aws.ToString(x.RecoveryPointArn), ResourceArn: aws.ToString(x.ResourceArn), ResourceType: aws.ToString(x.ResourceType),
					Bytes: aws.ToInt64(x.BackupSizeInBytes), Created: x.CreationDate, PlanID: planIDOf(x.CreatedBy), ColdAt: coldAt,
					DeleteAt:     deleteAt,
					ArchiveOptIn: x.Lifecycle != nil && aws.ToBool(x.Lifecycle.OptInToArchiveForSupportedResources),
					VaultAccount: ARNAccount(vaultArn)})
			}
		}); err != nil {
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "backup:ListRecoveryPointsByBackupVault", Error: ShortError(err)})
		}
	}
	return nil
}

// ARNAccount is the account field of an ARN ("" when s is not one).
func ARNAccount(s string) string {
	f := strings.SplitN(s, ":", 6)
	if len(f) < 6 || f[0] != "arn" {
		return ""
	}
	return f[4]
}

func loadStreams(ctx context.Context, r *Region, c KinesisAPI) error {
	var names []string
	p := kinesis.NewListStreamsPaginator(c, &kinesis.ListStreamsInput{})
	if err := drain(ctx, p.HasMorePages, p.NextPage, func(o *kinesis.ListStreamsOutput) {
		names = append(names, o.StreamNames...)
	}); err != nil {
		return err
	}
	r.exists("StreamName", names) // before DescribeStreamSummary, which may fail for some
	hasOnDemand := false
	for _, n := range names {
		d, err := c.DescribeStreamSummary(ctx, &kinesis.DescribeStreamSummaryInput{StreamName: aws.String(n)})
		if err != nil || d.StreamDescriptionSummary == nil {
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "kinesis:DescribeStreamSummary", Error: ShortError(err)})
			continue
		}
		s := d.StreamDescriptionSummary
		st := Stream{Name: n, Mode: "PROVISIONED", Shards: int(aws.ToInt32(s.OpenShardCount)), Created: s.StreamCreationTimestamp}
		if s.StreamModeDetails != nil {
			st.Mode = string(s.StreamModeDetails.StreamMode)
		}
		hasOnDemand = hasOnDemand || st.Mode == string(kinesistypes.StreamModeOnDemand)
		r.Streams = append(r.Streams, st)
	}
	if !hasOnDemand {
		return nil
	}
	settings, err := c.DescribeAccountSettings(ctx, &kinesis.DescribeAccountSettingsInput{})
	if err != nil {
		r.KinesisOnDemandBilling = KinesisOnDemandBillingUnknown
		r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "kinesis:DescribeAccountSettings", Error: ShortError(err)})
		return nil
	}
	if commitment := settings.MinimumThroughputBillingCommitment; commitment != nil {
		switch commitment.Status {
		case kinesistypes.MinimumThroughputBillingCommitmentOutputStatusEnabled,
			kinesistypes.MinimumThroughputBillingCommitmentOutputStatusEnabledUntilEarliestAllowedEnd:
			r.KinesisOnDemandBilling = KinesisOnDemandAdvantage
		case kinesistypes.MinimumThroughputBillingCommitmentOutputStatusDisabled:
			r.KinesisOnDemandBilling = KinesisOnDemandStandard
		default:
			r.KinesisOnDemandBilling = KinesisOnDemandBillingUnknown
		}
	}
	return nil
}

func cacheNodeIDs(nodes []ectypes.CacheNode) []string {
	var out []string
	for _, n := range nodes {
		if id := aws.ToString(n.CacheNodeId); id != "" {
			out = append(out, id)
		}
	}
	return out
}

// planIDOf is the ID of the backup plan behind a recovery point ("" when none).
func planIDOf(c *backuptypes.RecoveryPointCreator) string {
	if c == nil {
		return ""
	}
	return aws.ToString(c.BackupPlanId)
}
