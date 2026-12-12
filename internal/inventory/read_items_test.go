package inventory

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	ddbtypes "github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/aws/aws-sdk-go-v2/service/ecr"
	ecrtypes "github.com/aws/aws-sdk-go-v2/service/ecr/types"
	elbv2 "github.com/aws/aws-sdk-go-v2/service/elasticloadbalancingv2"
	elbv2types "github.com/aws/aws-sdk-go-v2/service/elasticloadbalancingv2/types"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	s3types "github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/smithy-go"

	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// concGate counts calls in flight. Calls wait until `want` are in flight at
// once, then every call goes through. A loop that never runs that many at
// once never gets there: each call gives up after `wait` (two seconds unless
// set), and the most in flight stays below want. A nil gate does nothing.
type concGate struct {
	want      int
	wait      time.Duration
	mu        sync.Mutex
	now, most int
	calls     int
	open      chan struct{}
	opened    bool
}

func newConcGate(want int) *concGate {
	return &concGate{want: want, wait: 2 * time.Second, open: make(chan struct{})}
}

// newLimitGate waits for one call more than limit: it opens only when a loop
// runs more than limit at once, so checkBound(t, limit) catches it.
func newLimitGate(limit int) *concGate {
	g := newConcGate(limit + 1)
	g.wait = 50 * time.Millisecond
	return g
}

func (g *concGate) enter() {
	if g == nil {
		return
	}
	g.mu.Lock()
	g.now++
	g.calls++
	g.most = max(g.most, g.now)
	if g.now == g.want && !g.opened {
		g.opened = true
		close(g.open)
	}
	g.mu.Unlock()
	select {
	case <-g.open:
	case <-time.After(g.wait):
	}
}

func (g *concGate) leave() {
	if g == nil {
		return
	}
	g.mu.Lock()
	g.now--
	g.mu.Unlock()
}

// checkBound wants more than one call in flight, never more than limit.
func (g *concGate) checkBound(t *testing.T, limit int) {
	t.Helper()
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.most <= 1 || g.most > limit {
		t.Errorf("most calls in flight = %d, want 2..%d", g.most, limit)
	}
}

func (g *concGate) callCount() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.calls
}

// cancelWhenFull cancels once the gate is full (or after five seconds, so a
// loop without concurrency fails instead of hanging).
func cancelWhenFull(g *concGate, cancel context.CancelFunc) {
	go func() {
		select {
		case <-g.open:
		case <-time.After(5 * time.Second):
		}
		cancel()
	}()
}

// recoverSkip runs scan the way the CLI's region scan does: a panic becomes
// one region skip (cli.panicSkip).
func recoverSkip(region string, scan func()) (s Skip) {
	defer func() {
		if v := recover(); v != nil {
			s = Skip{Region: region, What: RegionScanError, Error: fmt.Sprintf("internal error: %v", v)}
		}
	}()
	scan()
	return Skip{}
}

func denied() error { return &smithy.GenericAPIError{Code: "AccessDenied"} }

func isCode(err error, code string) bool {
	var api smithy.APIError
	return errors.As(err, &api) && api.ErrorCode() == code
}

// --- DynamoDB DescribeTable

type concDDB struct {
	gate   *concGate
	names  []string
	deny   map[string]bool
	panics map[string]any
	block  bool // wait for the context to end
}

func (f *concDDB) ListTables(context.Context, *dynamodb.ListTablesInput, ...func(*dynamodb.Options)) (*dynamodb.ListTablesOutput, error) {
	return &dynamodb.ListTablesOutput{TableNames: f.names}, nil
}

func (f *concDDB) DescribeTable(ctx context.Context, in *dynamodb.DescribeTableInput, _ ...func(*dynamodb.Options)) (*dynamodb.DescribeTableOutput, error) {
	name := aws.ToString(in.TableName)
	if v, ok := f.panics[name]; ok {
		panic(v)
	}
	f.gate.enter()
	defer f.gate.leave()
	if f.block {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if f.deny[name] {
		return nil, denied()
	}
	return &dynamodb.DescribeTableOutput{Table: &ddbtypes.TableDescription{TableName: in.TableName, TableSizeBytes: aws.Int64(int64(len(name)))}}, nil
}

func tableNames(n int) []string {
	var out []string
	for i := range n {
		out = append(out, fmt.Sprintf("t%02d", i))
	}
	return out
}

func TestTablesAreDescribedSideBySideInListOrder(t *testing.T) {
	f := &concDDB{gate: newConcGate(itemReaders), names: tableNames(20), deny: map[string]bool{"t04": true, "t11": true}}
	r := &Region{Name: "eu-west-1"}
	if err := loadTables(t.Context(), r, f, nil); err != nil {
		t.Fatal(err)
	}
	f.gate.checkBound(t, itemReaders)
	var got, want []string
	for _, tb := range r.Tables {
		got = append(got, tb.Name)
	}
	for _, n := range f.names {
		if !f.deny[n] {
			want = append(want, n)
		}
	}
	if !slices.Equal(got, want) {
		t.Errorf("tables %v, want list order %v", got, want)
	}
	// One AccessDenied table is one skip, in list order, as before.
	wantSkips := []Skip{{Region: "eu-west-1", What: "dynamodb:DescribeTable", Error: "AccessDenied"}, {Region: "eu-west-1", What: "dynamodb:DescribeTable", Error: "AccessDenied"}}
	if !reflect.DeepEqual(r.Skipped, wantSkips) {
		t.Errorf("skips %+v", r.Skipped)
	}
}

func TestTableReadsStopAtTheDeadline(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	f := &concDDB{gate: newConcGate(itemReaders), names: tableNames(30), block: true}
	cancelWhenFull(f.gate, cancel)
	r := &Region{Name: "eu-west-1"}
	if err := loadTables(ctx, r, f, nil); err != nil {
		t.Fatal(err)
	}
	if n := f.gate.callCount(); n != itemReaders {
		t.Errorf("%d DescribeTable calls, want %d (none after the cancel)", n, itemReaders)
	}
	// Every table, read or not, is the same skip a failed read gives.
	if len(r.Tables) != 0 || len(r.Skipped) != 30 {
		t.Fatalf("tables %d, skips %d", len(r.Tables), len(r.Skipped))
	}
	for _, s := range r.Skipped {
		if s != (Skip{Region: "eu-west-1", What: "dynamodb:DescribeTable", Error: context.Canceled.Error()}) {
			t.Fatalf("skip %+v", s)
		}
	}
}

func TestTablePanicIsTheSameRegionSkip(t *testing.T) {
	f := &concDDB{names: tableNames(12), panics: map[string]any{"t03": "boom t03", "t05": "boom t05"}}
	r := &Region{Name: "eu-west-1"}
	got := recoverSkip(r.Name, func() { _ = loadTables(t.Context(), r, f, nil) })
	// One table at a time would have stopped at t03.
	if want := (Skip{Region: "eu-west-1", What: RegionScanError, Error: "internal error: boom t03"}); got != want {
		t.Errorf("skip %+v, want %+v", got, want)
	}
}

// --- S3 buckets (LoadBuckets)

// concS3 is one region's S3 client (or the list client); it records what it read.
type concS3 struct {
	gate     *concGate
	buckets  []s3types.Bucket
	located  map[string]string // GetBucketLocation answers
	deny     map[string]bool   // lifecycle AccessDenied
	panics   map[string]any
	block    bool
	mu       sync.Mutex
	read     []string
	locCalls []string
}

func (f *concS3) ListBuckets(context.Context, *s3.ListBucketsInput, ...func(*s3.Options)) (*s3.ListBucketsOutput, error) {
	return &s3.ListBucketsOutput{Buckets: f.buckets}, nil
}

func (f *concS3) GetBucketLocation(_ context.Context, in *s3.GetBucketLocationInput, _ ...func(*s3.Options)) (*s3.GetBucketLocationOutput, error) {
	f.mu.Lock()
	f.locCalls = append(f.locCalls, aws.ToString(in.Bucket))
	f.mu.Unlock()
	return &s3.GetBucketLocationOutput{LocationConstraint: s3types.BucketLocationConstraint(f.located[aws.ToString(in.Bucket)])}, nil
}

func (f *concS3) GetBucketLifecycleConfiguration(ctx context.Context, in *s3.GetBucketLifecycleConfigurationInput, _ ...func(*s3.Options)) (*s3.GetBucketLifecycleConfigurationOutput, error) {
	name := aws.ToString(in.Bucket)
	if v, ok := f.panics[name]; ok {
		panic(v)
	}
	f.mu.Lock()
	f.read = append(f.read, name)
	f.mu.Unlock()
	f.gate.enter()
	defer f.gate.leave()
	switch {
	case f.block:
		<-ctx.Done()
		return nil, ctx.Err()
	case f.deny[name]:
		return nil, denied()
	}
	return nil, &smithy.GenericAPIError{Code: "NoSuchLifecycleConfiguration"}
}

func (f *concS3) GetBucketVersioning(ctx context.Context, _ *s3.GetBucketVersioningInput, _ ...func(*s3.Options)) (*s3.GetBucketVersioningOutput, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return &s3.GetBucketVersioningOutput{}, nil
}

func (f *concS3) GetObjectLockConfiguration(context.Context, *s3.GetObjectLockConfigurationInput, ...func(*s3.Options)) (*s3.GetObjectLockConfigurationOutput, error) {
	return nil, &smithy.GenericAPIError{Code: "ObjectLockConfigurationNotFoundError"}
}

func TestBucketsAreReadSideBySideWithTheirRegionsClient(t *testing.T) {
	gate := newConcGate(itemReaders)
	regions := []string{"eu-west-1", "us-east-2", "ap-south-1"}
	list := &concS3{located: map[string]string{"b05": "eu-central-1"}}
	clients := map[string]*concS3{}
	for _, region := range append(slices.Clone(regions), "eu-central-1") {
		clients[region] = &concS3{gate: gate, deny: map[string]bool{"b07": true}}
	}
	wantRegion := map[string]string{}
	var names []string
	for i := range 24 {
		name := fmt.Sprintf("b%02d", i)
		b := s3types.Bucket{Name: aws.String(name), BucketRegion: aws.String(regions[i%3])}
		wantRegion[name] = regions[i%3]
		if name == "b05" { // ListBuckets without BucketRegion: GetBucketLocation on the list client
			b.BucketRegion, wantRegion[name] = nil, "eu-central-1"
		}
		list.buckets = append(list.buckets, b)
		names = append(names, name)
	}
	asked := map[string]int{} // a plain map, like the CLI's client cache
	forRegion := func(region string) S3API {
		asked[region]++
		return clients[region]
	}
	buckets, skips := LoadBuckets(t.Context(), list, forRegion, nil)
	gate.checkBound(t, itemReaders)
	var got []string
	for _, b := range buckets {
		got = append(got, b.Name)
		if b.Region != wantRegion[b.Name] || b.LifecycleRead == (b.Name == "b07") {
			t.Errorf("bucket %+v", b)
		}
	}
	if !slices.Equal(got, names) {
		t.Errorf("buckets %v, want list order %v", got, names)
	}
	for region, c := range clients {
		var want []string
		for _, n := range names {
			if wantRegion[n] == region {
				want = append(want, n)
			}
		}
		if slices.Sort(c.read); !slices.Equal(c.read, want) {
			t.Errorf("%s client read %v, want %v", region, c.read, want)
		}
	}
	if !slices.Equal(list.locCalls, []string{"b05"}) || len(list.read) != 0 {
		t.Errorf("list client: located %v, read %v", list.locCalls, list.read)
	}
	// An AccessDenied bucket is the same skip and unknowns as before.
	b07 := buckets[7]
	if want := []Skip{{Region: wantRegion["b07"], What: "s3:GetLifecycleConfiguration", Error: "AccessDenied"}}; !reflect.DeepEqual(skips, want) ||
		!b07.HasLifecycle || !b07.AbortsMPU || !b07.ExpiresNoncurrent {
		t.Errorf("skips %+v, b07 %+v", skips, b07)
	}
}

func TestBucketReadsStopAtTheDeadline(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c := &concS3{gate: newConcGate(itemReaders), block: true, located: map[string]string{}}
	for i := range 30 {
		b := s3types.Bucket{Name: aws.String(fmt.Sprintf("b%02d", i)), BucketRegion: aws.String("eu-west-1")}
		if i == 25 { // never reached: its region stays unknown, as after a failed GetBucketLocation
			b.BucketRegion = nil
		}
		c.buckets = append(c.buckets, b)
	}
	cancelWhenFull(c.gate, cancel)
	buckets, skips := LoadBuckets(ctx, c, func(string) S3API { return c }, nil)
	if n := c.gate.callCount(); n != itemReaders || len(c.locCalls) != 0 {
		t.Errorf("%d lifecycle and %d location calls, want %d and 0 (none after the cancel)", n, len(c.locCalls), itemReaders)
	}
	canceled := context.Canceled.Error()
	var want []Skip
	for i, b := range buckets {
		region := "eu-west-1"
		if i == 25 {
			region = "us-east-1"
			want = append(want, Skip{Region: "global", What: "s3:GetBucketLocation", Error: canceled})
			if !b.RegionUnknown || b.Region != region {
				t.Errorf("unreached bucket without a region: %+v", b)
			}
		}
		want = append(want, Skip{Region: region, What: "s3:GetLifecycleConfiguration", Error: canceled},
			Skip{Region: region, What: "s3:GetBucketVersioning", Error: canceled})
		if !b.HasLifecycle || !b.AbortsMPU || !b.ExpiresNoncurrent || b.Versioning != "?" || b.Name != fmt.Sprintf("b%02d", i) {
			t.Errorf("bucket %d: %+v", i, b)
		}
	}
	if len(buckets) != 30 || !reflect.DeepEqual(skips, want) {
		t.Errorf("%d buckets, skips %+v", len(buckets), skips)
	}
}

func TestBucketPanicReachesTheCaller(t *testing.T) {
	c := &concS3{panics: map[string]any{"b02": "boom b02"}}
	for i := range 12 {
		c.buckets = append(c.buckets, s3types.Bucket{Name: aws.String(fmt.Sprintf("b%02d", i)), BucketRegion: aws.String("eu-west-1")})
	}
	got := recoverSkip("global", func() { LoadBuckets(t.Context(), c, func(string) S3API { return c }, nil) })
	if got.Error != "internal error: boom b02" {
		t.Errorf("skip %+v", got)
	}
}

// concS3HTTP answers the S3 calls LoadBuckets makes; safe for concurrent use.
type concS3HTTP struct{ buckets int }

func (h concS3HTTP) Do(req *http.Request) (*http.Response, error) {
	q, status, body := req.URL.Query(), http.StatusOK, ""
	switch {
	case q.Has("lifecycle"):
		status, body = http.StatusNotFound, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>NoSuchLifecycleConfiguration</Code><Message>none</Message></Error>`
	case q.Has("versioning"):
		body = `<?xml version="1.0" encoding="UTF-8"?><VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"></VersioningConfiguration>`
	default:
		var b strings.Builder
		b.WriteString(`<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Buckets>`)
		for i := range h.buckets {
			fmt.Fprintf(&b, `<Bucket><Name>bucket-%02d</Name><BucketRegion>%s</BucketRegion></Bucket>`, i, []string{"eu-west-1", "us-east-2"}[i%2])
		}
		b.WriteString(`</Buckets></ListAllMyBucketsResult>`)
		body = b.String()
	}
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"application/xml"}},
		Body: io.NopCloser(strings.NewReader(body)), Request: req}, nil
}

// The run log counts every call once while buckets are read side by side.
func TestBucketReadsAreLoggedOnceEach(t *testing.T) {
	audit := runlog.New()
	cfg := aws.Config{Region: "eu-west-1", HTTPClient: concS3HTTP{buckets: 40}, Retryer: func() aws.Retryer { return aws.NopRetryer{} },
		Credentials: credentials.NewStaticCredentialsProvider("test-id", "test-value", "")}
	audit.Attach(&cfg)
	clients := map[string]S3API{} // like the CLI's: a plain map
	forRegion := func(region string) S3API {
		if c, ok := clients[region]; ok {
			return c
		}
		c := cfg.Copy()
		c.Region = region
		clients[region] = s3.NewFromConfig(c)
		return clients[region]
	}
	ctx := runlog.WithAccount(t.Context(), "111111111111")
	buckets, skips := LoadBuckets(ctx, forRegion("eu-west-1"), forRegion, nil)
	if len(buckets) != 40 || len(skips) != 0 {
		t.Fatalf("%d buckets, skips %+v", len(buckets), skips)
	}
	want := []runlog.Call{
		{Service: "S3", Operation: "GetBucketLifecycleConfiguration", Region: "eu-west-1", Outcome: "error", Count: 20},
		{Service: "S3", Operation: "GetBucketLifecycleConfiguration", Region: "us-east-2", Outcome: "error", Count: 20},
		{Service: "S3", Operation: "GetBucketVersioning", Region: "eu-west-1", Outcome: "ok", Count: 20},
		{Service: "S3", Operation: "GetBucketVersioning", Region: "us-east-2", Outcome: "ok", Count: 20},
		{Service: "S3", Operation: "ListBuckets", Region: "eu-west-1", Outcome: "ok", Count: 1},
	}
	if got := audit.Calls(); !reflect.DeepEqual(got, want) {
		t.Errorf("calls %+v", got)
	}
	for _, region := range []string{"eu-west-1", "us-east-2"} {
		if a := audit.RegionalCalls()[runlog.AccountRegion{Account: "111111111111", Region: region}]; !a.Succeeded {
			t.Errorf("%s activity %+v", region, a)
		}
	}
}

// --- S3 retained storage (ListMultipartUploads, ListParts)

type concStorage struct {
	gate  *concGate
	deny  map[string]bool
	block bool // wait for the context to end
}

func (f *concStorage) ListMultipartUploads(ctx context.Context, in *s3.ListMultipartUploadsInput, _ ...func(*s3.Options)) (*s3.ListMultipartUploadsOutput, error) {
	f.gate.enter()
	defer f.gate.leave()
	if f.block {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if f.deny[aws.ToString(in.Bucket)] {
		return nil, denied()
	}
	return &s3.ListMultipartUploadsOutput{Uploads: []s3types.MultipartUpload{{Key: aws.String("k"), UploadId: aws.String("u"),
		StorageClass: s3types.StorageClassStandard, Initiated: aws.Time(s3StorageScanAt.AddDate(0, 0, -8))}}}, nil
}

func (f *concStorage) ListParts(context.Context, *s3.ListPartsInput, ...func(*s3.Options)) (*s3.ListPartsOutput, error) {
	return &s3.ListPartsOutput{StorageClass: "STANDARD", Parts: []s3types.Part{{Size: aws.Int64(1 << 30)}}}, nil
}

func (f *concStorage) ListObjectVersions(ctx context.Context, _ *s3.ListObjectVersionsInput, _ ...func(*s3.Options)) (*s3.ListObjectVersionsOutput, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return &s3.ListObjectVersionsOutput{}, nil
}

func TestRetainedStorageIsListedSideBySideInBucketOrder(t *testing.T) {
	f := &concStorage{gate: newConcGate(itemReaders), deny: map[string]bool{"s04": true, "s09": true}}
	r := &Region{Name: "us-east-1"}
	for i := range 14 {
		r.Buckets = append(r.Buckets, Bucket{Name: fmt.Sprintf("s%02d", i), RegionUnknown: i == 6})
	}
	LoadS3RetainedStorage(t.Context(), r, f, nil, s3StorageScanAt)
	f.gate.checkBound(t, itemReaders)
	if f.gate.callCount() != 13 {
		t.Errorf("%d upload listings, want 13 (none for the bucket with no known region)", f.gate.callCount())
	}
	for _, b := range r.Buckets {
		got := b.IncompleteUploadStorage
		switch b.Name {
		case "s04", "s09", "s06":
			if got != (S3RetainedStorage{Incomplete: true}) {
				t.Errorf("%s: %+v", b.Name, got)
			}
		default:
			if got.Bytes != 1<<30 || got.PricedBytes != 1<<30 || got.Incomplete {
				t.Errorf("%s: %+v", b.Name, got)
			}
		}
	}
	want := []Skip{{Region: "us-east-1", What: "s3:ListBucketMultipartUploads", Error: "AccessDenied"}, {Region: "us-east-1", What: "s3:ListBucketMultipartUploads", Error: "AccessDenied"}}
	if !reflect.DeepEqual(r.Skipped, want) {
		t.Errorf("skips %+v", r.Skipped)
	}
}

func TestRetainedStorageListingsStopAtTheDeadline(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	f := &concStorage{gate: newConcGate(itemReaders), block: true}
	r := &Region{Name: "us-east-1"}
	for i := range 20 {
		b := Bucket{Name: fmt.Sprintf("s%02d", i)}
		if i == 3 || i == 15 { // one read, one never reached
			b.Versioning = "Enabled"
		}
		r.Buckets = append(r.Buckets, b)
	}
	cancelWhenFull(f.gate, cancel)
	LoadS3RetainedStorage(ctx, r, f, nil, s3StorageScanAt)
	if n := f.gate.callCount(); n != itemReaders {
		t.Errorf("%d upload listings, want %d (none after the cancel)", n, itemReaders)
	}
	// Read or not, every bucket is the same skip and unknown a failed listing gives.
	uploads := Skip{Region: "us-east-1", What: "s3:ListBucketMultipartUploads", Error: "could not read S3 storage listing"}
	versions := Skip{Region: "us-east-1", What: "s3:ListBucketVersions", Error: "could not read S3 storage listing"}
	var want []Skip
	for i, b := range r.Buckets {
		want = append(want, uploads)
		if i == 3 || i == 15 {
			want = append(want, versions)
			if b.NoncurrentVersionStorage != (S3RetainedStorage{Incomplete: true}) {
				t.Errorf("%s versions: %+v", b.Name, b.NoncurrentVersionStorage)
			}
		}
		if b.IncompleteUploadStorage != (S3RetainedStorage{Incomplete: true}) {
			t.Errorf("%s uploads: %+v", b.Name, b.IncompleteUploadStorage)
		}
	}
	if !reflect.DeepEqual(r.Skipped, want) {
		t.Errorf("skips %+v", r.Skipped)
	}
}

// --- ECR GetLifecyclePolicy and DescribeImages

type concECR struct {
	gate   *concGate
	names  []string
	panics map[string]any
}

func (f *concECR) DescribeRepositories(context.Context, *ecr.DescribeRepositoriesInput, ...func(*ecr.Options)) (*ecr.DescribeRepositoriesOutput, error) {
	var out []ecrtypes.Repository
	for _, n := range f.names {
		out = append(out, ecrtypes.Repository{RepositoryName: aws.String(n), RepositoryUri: aws.String("uri/" + n)})
	}
	return &ecr.DescribeRepositoriesOutput{Repositories: out}, nil
}

func (f *concECR) DescribeImages(_ context.Context, in *ecr.DescribeImagesInput, _ ...func(*ecr.Options)) (*ecr.DescribeImagesOutput, error) {
	if aws.ToString(in.RepositoryName) == "r07" {
		return nil, denied()
	}
	return &ecr.DescribeImagesOutput{ImageDetails: []ecrtypes.ImageDetail{{ImageSizeInBytes: aws.Int64(10)}, {ImageSizeInBytes: aws.Int64(5)}}}, nil
}

func (f *concECR) GetLifecyclePolicy(_ context.Context, in *ecr.GetLifecyclePolicyInput, _ ...func(*ecr.Options)) (*ecr.GetLifecyclePolicyOutput, error) {
	if v, ok := f.panics[aws.ToString(in.RepositoryName)]; ok {
		panic(v)
	}
	f.gate.enter()
	defer f.gate.leave()
	switch aws.ToString(in.RepositoryName) {
	case "r03":
		return nil, &ecrtypes.LifecyclePolicyNotFoundException{}
	case "r05":
		return nil, denied()
	}
	return &ecr.GetLifecyclePolicyOutput{}, nil
}

func TestReposAreReadSideBySideInListOrder(t *testing.T) {
	var names []string
	for i := range 12 {
		names = append(names, fmt.Sprintf("r%02d", i))
	}
	f := &concECR{gate: newConcGate(itemReaders), names: names}
	r := &Region{Name: "eu-west-1"}
	if err := loadRepos(t.Context(), r, f); err != nil {
		t.Fatal(err)
	}
	f.gate.checkBound(t, itemReaders)
	var got []string
	for _, rp := range r.Repos {
		got = append(got, rp.Name)
		images := rp.UntaggedCount == 2 && rp.UntaggedBytes == 15
		if rp.HasLifecycle == (rp.Name == "r03") || images == (rp.Name == "r07") || rp.URI != "uri/"+rp.Name {
			t.Errorf("repo %+v", rp)
		}
	}
	if !slices.Equal(got, names) {
		t.Errorf("repos %v, want list order", got)
	}
	want := []Skip{{Region: "eu-west-1", What: "ecr:GetLifecyclePolicy", Error: "AccessDenied"}, {Region: "eu-west-1", What: "ecr:DescribeImages", Error: "AccessDenied"}}
	if !reflect.DeepEqual(r.Skipped, want) {
		t.Errorf("skips %+v", r.Skipped)
	}
}

func TestRepoPanicIsTheSameRegionSkip(t *testing.T) {
	f := &concECR{names: []string{"r00", "r01", "r02", "r03", "r04", "r05", "r06"}, panics: map[string]any{"r02": "boom r02", "r05": "boom r05"}}
	r := &Region{Name: "eu-west-1"}
	got := recoverSkip(r.Name, func() { _ = loadRepos(t.Context(), r, f) })
	if want := (Skip{Region: "eu-west-1", What: RegionScanError, Error: "internal error: boom r02"}); got != want {
		t.Errorf("skip %+v, want %+v", got, want)
	}
}

// --- ELB DescribeTargetHealth

// elbMost is the most ELB reads one region's loops may run at once: one
// failure there drops the region's load balancers, so they stay gentle.
const elbMost = 4

type concELB struct {
	gate   *concGate
	groups int
	fail   map[string]error
	slow   map[string]bool
	block  bool // wait for the context to end
}

func (f *concELB) DescribeLoadBalancers(context.Context, *elbv2.DescribeLoadBalancersInput, ...func(*elbv2.Options)) (*elbv2.DescribeLoadBalancersOutput, error) {
	return &elbv2.DescribeLoadBalancersOutput{LoadBalancers: []elbv2types.LoadBalancer{{LoadBalancerArn: aws.String("arn:lb/a"), Type: elbv2types.LoadBalancerTypeEnumApplication}}}, nil
}

func (f *concELB) DescribeTargetGroups(context.Context, *elbv2.DescribeTargetGroupsInput, ...func(*elbv2.Options)) (*elbv2.DescribeTargetGroupsOutput, error) {
	var out []elbv2types.TargetGroup
	for i := range f.groups {
		out = append(out, elbv2types.TargetGroup{TargetGroupArn: aws.String(fmt.Sprintf("tg-%02d", i)), LoadBalancerArns: []string{"arn:lb/a"}})
	}
	return &elbv2.DescribeTargetGroupsOutput{TargetGroups: append(out, elbv2types.TargetGroup{TargetGroupArn: aws.String("tg-unattached")})}, nil
}

func (f *concELB) DescribeTargetHealth(ctx context.Context, in *elbv2.DescribeTargetHealthInput, _ ...func(*elbv2.Options)) (*elbv2.DescribeTargetHealthOutput, error) {
	arn := aws.ToString(in.TargetGroupArn)
	if arn == "tg-unattached" {
		return nil, errors.New("a group with no load balancer is not read")
	}
	f.gate.enter()
	defer f.gate.leave()
	if f.block {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if f.slow[arn] {
		time.Sleep(50 * time.Millisecond)
	}
	if err := f.fail[arn]; err != nil {
		return nil, err
	}
	return &elbv2.DescribeTargetHealthOutput{TargetHealthDescriptions: []elbv2types.TargetHealthDescription{
		{Target: &elbv2types.TargetDescription{Id: aws.String("i-" + arn)}}}}, nil
}

func TestTargetHealthIsReadSideBySideInListOrder(t *testing.T) {
	f := &concELB{gate: newLimitGate(elbMost), groups: 20}
	lbs, what, err := loadBalancers(t.Context(), f)
	if err != nil {
		t.Fatal(what, err)
	}
	f.gate.checkBound(t, elbMost)
	var groups, instances []string
	for i := range 20 {
		groups = append(groups, fmt.Sprintf("tg-%02d", i))
		instances = append(instances, fmt.Sprintf("i-tg-%02d", i))
	}
	if lb := lbs[0]; !slices.Equal(lb.TargetGroupARNs, groups) || !slices.Equal(lb.TargetInstances, instances) || lb.TargetGroups != 20 || lb.Targets != 20 {
		t.Errorf("load balancer %+v", lb)
	}
}

func TestTargetHealthStopsAtTheDeadline(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	f := &concELB{gate: newConcGate(lbReaders), groups: 20, block: true}
	cancelWhenFull(f.gate, cancel)
	lbs, what, err := loadBalancers(ctx, f)
	if n := f.gate.callCount(); n != lbReaders {
		t.Errorf("%d DescribeTargetHealth calls, want %d (none after the cancel)", n, lbReaders)
	}
	// As before: the region's load balancers are one DescribeTargetHealth skip.
	if lbs != nil || what != "elasticloadbalancing:DescribeTargetHealth" || !errors.Is(err, context.Canceled) {
		t.Errorf("got %v, %q, %v", lbs, what, err)
	}
}

func TestTargetHealthFirstFailureInListOrderWins(t *testing.T) {
	f := &concELB{groups: 12, fail: map[string]error{"tg-05": denied(), "tg-06": &smithy.GenericAPIError{Code: "Throttling"}}, slow: map[string]bool{"tg-05": true}}
	lbs, what, err := loadBalancers(t.Context(), f)
	if lbs != nil || what != "elasticloadbalancing:DescribeTargetHealth" || !isCode(err, "AccessDenied") {
		t.Errorf("got %v, %q, %v; want the slower but earlier AccessDenied", lbs, what, err)
	}
}

// --- ELB DescribeListeners and DescribeRules

type concListeners struct {
	gate      *concGate
	failList  map[string]bool // load balancer ARN
	failRules map[string]bool // listener ARN
	slow      map[string]bool // listener ARN
	mu        sync.Mutex
	listed    []string
}

func (f *concListeners) DescribeListeners(_ context.Context, in *elbv2.DescribeListenersInput, _ ...func(*elbv2.Options)) (*elbv2.DescribeListenersOutput, error) {
	arn := aws.ToString(in.LoadBalancerArn)
	f.mu.Lock()
	f.listed = append(f.listed, arn)
	f.mu.Unlock()
	f.gate.enter()
	defer f.gate.leave()
	if f.failList[arn] {
		return nil, denied()
	}
	return &elbv2.DescribeListenersOutput{Listeners: []elbv2types.Listener{
		{ListenerArn: aws.String(arn + "/redirect"), DefaultActions: []elbv2types.Action{{Type: elbv2types.ActionTypeEnumRedirect}}},
		{ListenerArn: aws.String(arn + "/forward"), DefaultActions: []elbv2types.Action{{Type: elbv2types.ActionTypeEnumForward}}},
	}}, nil
}

func (f *concListeners) DescribeRules(_ context.Context, in *elbv2.DescribeRulesInput, _ ...func(*elbv2.Options)) (*elbv2.DescribeRulesOutput, error) {
	arn := aws.ToString(in.ListenerArn)
	if f.slow[arn] {
		time.Sleep(50 * time.Millisecond)
	}
	if f.failRules[arn] {
		return nil, denied()
	}
	return &elbv2.DescribeRulesOutput{Rules: []elbv2types.Rule{{Actions: []elbv2types.Action{{Type: elbv2types.ActionTypeEnumFixedResponse}}}}}, nil
}

func idleALBs() []LoadBalancer {
	var lbs []LoadBalancer
	for i := range 12 {
		lbs = append(lbs, LoadBalancer{ARN: fmt.Sprintf("lb%02d", i), Type: "application"})
		if i == 2 {
			lbs = append(lbs, LoadBalancer{ARN: "busy", Type: "application", Targets: 3}, LoadBalancer{ARN: "nlb", Type: "network"})
		}
	}
	return lbs
}

func TestListenersAreReadSideBySideInListOrder(t *testing.T) {
	f := &concListeners{gate: newLimitGate(elbMost)}
	lbs := idleALBs()
	loadLBListeners(t.Context(), lbs, f, func(what string, _ error) { t.Errorf("no skip expected: %s", what) })
	f.gate.checkBound(t, elbMost)
	for _, lb := range lbs {
		idle := lb.Type == "application" && lb.Targets == 0
		if want := map[bool]int{true: 2, false: 0}[idle]; lb.Responds != want || lb.ListenersUnknown {
			t.Errorf("load balancer %+v", lb)
		}
	}
	if len(f.listed) != 12 || slices.Contains(f.listed, "busy") || slices.Contains(f.listed, "nlb") {
		t.Errorf("listed %v", f.listed)
	}
}

func TestListenersFirstFailureInListOrderWins(t *testing.T) {
	// lb04's rules fail slowly, lb09's listeners fail at once: one at a time,
	// lb04 comes first, so its DescribeRules is the one skip.
	f := &concListeners{failList: map[string]bool{"lb09": true}, failRules: map[string]bool{"lb04/forward": true}, slow: map[string]bool{"lb04/forward": true}}
	lbs := idleALBs()
	var skips []string
	loadLBListeners(t.Context(), lbs, f, func(what string, err error) { skips = append(skips, what) })
	if !slices.Equal(skips, []string{"elasticloadbalancing:DescribeRules"}) {
		t.Errorf("skips %v", skips)
	}
	for _, lb := range lbs {
		var n int
		if _, err := fmt.Sscanf(lb.ARN, "lb%d", &n); err != nil {
			continue // busy, nlb
		}
		switch {
		case n < 4:
			if lb.Responds != 2 || lb.ListenersUnknown {
				t.Errorf("before the failure: %+v", lb)
			}
		case n == 4: // the redirect listener counted before the rules read failed, as before
			if lb.Responds != 1 || !lb.ListenersUnknown {
				t.Errorf("the failed one: %+v", lb)
			}
		default:
			if lb.Responds != 0 || !lb.ListenersUnknown {
				t.Errorf("after the failure: %+v", lb)
			}
		}
	}
}

// --- the helper itself

func TestReadItemsNothingToRead(t *testing.T) {
	if n := readItems(t.Context(), 0, itemReaders, func(int) bool { t.Error("no read expected"); return true }); n != 0 {
		t.Errorf("started %d", n)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if n := readItems(ctx, 5, itemReaders, func(int) bool { t.Error("no read after the cancel"); return true }); n != 0 {
		t.Errorf("started %d after the cancel", n)
	}
}

// The heartbeat's counter: items queued as the loop starts, a read counted
// once it returns, and a loop with no counter in its context counts nowhere.
func TestReadItemsCountsIntoTheContextsCounter(t *testing.T) {
	var c ItemCount
	ctx, cancel := context.WithCancel(CountItems(t.Context(), &c))
	defer cancel()
	release := make(chan struct{})
	var inFlight sync.WaitGroup
	inFlight.Add(2)
	finished := make(chan int)
	go func() {
		finished <- readItems(ctx, 5, 2, func(i int) bool {
			if i < 2 {
				inFlight.Done()
				<-release
			}
			return true
		})
	}()
	inFlight.Wait()
	if done, items := c.Counts(); done != 0 || items != 5 {
		t.Fatalf("while the first two run: %d/%d, want 0/5", done, items)
	}
	close(release)
	if n := <-finished; n != 5 {
		t.Fatalf("started %d", n)
	}
	if done, items := c.Counts(); done != 5 || items != 5 {
		t.Fatalf("after the loop: %d/%d, want 5/5", done, items)
	}

	// A second loop under the same counter adds to it; one without a
	// counter leaves it alone; a cancelled loop counts only the reads it ran.
	readItems(CountItems(t.Context(), &c), 3, 2, func(int) bool { return true })
	readItems(t.Context(), 4, 2, func(int) bool { return true })
	cancel()
	readItems(ctx, 2, 2, func(int) bool { t.Error("no read after the cancel"); return true })
	if done, items := c.Counts(); done != 8 || items != 10 {
		t.Fatalf("after three more loops: %d/%d, want 8/10", done, items)
	}
}
