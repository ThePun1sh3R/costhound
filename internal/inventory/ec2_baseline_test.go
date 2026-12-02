package inventory

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"
	elb "github.com/aws/aws-sdk-go-v2/service/elasticloadbalancingv2"
	"github.com/aws/smithy-go"
)

// countingEC2 records each baseline operation per region and can deny or
// fail with a network error.
type countingEC2 struct {
	mu      sync.Mutex
	region  string
	calls   map[string]int
	deny    bool
	netErr  bool
	snapIn  *ec2.DescribeSnapshotsInput
	imageIn *ec2.DescribeImagesInput
}

func newCountingEC2(region string, deny, netErr bool) *countingEC2 {
	return &countingEC2{region: region, calls: map[string]int{}, deny: deny, netErr: netErr}
}

func (f *countingEC2) record(op string) error {
	f.mu.Lock()
	f.calls[op]++
	f.mu.Unlock()
	if f.netErr {
		return errors.New("context deadline exceeded")
	}
	if f.deny {
		return &smithy.GenericAPIError{Code: "UnauthorizedOperation", Message: "blocked"}
	}
	return nil
}

func (f *countingEC2) DescribeVolumes(ctx context.Context, in *ec2.DescribeVolumesInput, _ ...func(*ec2.Options)) (*ec2.DescribeVolumesOutput, error) {
	if err := f.record("DescribeVolumes"); err != nil {
		return nil, err
	}
	return &ec2.DescribeVolumesOutput{}, nil
}

func (f *countingEC2) DescribeInstances(context.Context, *ec2.DescribeInstancesInput, ...func(*ec2.Options)) (*ec2.DescribeInstancesOutput, error) {
	if err := f.record("DescribeInstances"); err != nil {
		return nil, err
	}
	return &ec2.DescribeInstancesOutput{}, nil
}

func (f *countingEC2) DescribeAddresses(context.Context, *ec2.DescribeAddressesInput, ...func(*ec2.Options)) (*ec2.DescribeAddressesOutput, error) {
	if err := f.record("DescribeAddresses"); err != nil {
		return nil, err
	}
	return &ec2.DescribeAddressesOutput{}, nil
}

func (f *countingEC2) DescribeSnapshots(_ context.Context, in *ec2.DescribeSnapshotsInput, _ ...func(*ec2.Options)) (*ec2.DescribeSnapshotsOutput, error) {
	f.snapIn = in
	if err := f.record("DescribeSnapshots"); err != nil {
		return nil, err
	}
	return &ec2.DescribeSnapshotsOutput{}, nil
}

func (f *countingEC2) DescribeImages(_ context.Context, in *ec2.DescribeImagesInput, _ ...func(*ec2.Options)) (*ec2.DescribeImagesOutput, error) {
	f.imageIn = in
	if err := f.record("DescribeImages"); err != nil {
		return nil, err
	}
	return &ec2.DescribeImagesOutput{}, nil
}

func (f *countingEC2) DescribeNatGateways(context.Context, *ec2.DescribeNatGatewaysInput, ...func(*ec2.Options)) (*ec2.DescribeNatGatewaysOutput, error) {
	if err := f.record("DescribeNatGateways"); err != nil {
		return nil, err
	}
	return &ec2.DescribeNatGatewaysOutput{}, nil
}

func (f *countingEC2) DescribeVpcEndpoints(context.Context, *ec2.DescribeVpcEndpointsInput, ...func(*ec2.Options)) (*ec2.DescribeVpcEndpointsOutput, error) {
	if err := f.record("DescribeVpcEndpoints"); err != nil {
		return nil, err
	}
	return &ec2.DescribeVpcEndpointsOutput{}, nil
}

type countingLogs struct {
	calls int
}

func (c *countingLogs) DescribeLogGroups(context.Context, *cloudwatchlogs.DescribeLogGroupsInput, ...func(*cloudwatchlogs.Options)) (*cloudwatchlogs.DescribeLogGroupsOutput, error) {
	c.calls++
	return &cloudwatchlogs.DescribeLogGroupsOutput{}, nil
}

type countingELB struct {
	calls int
}

func (c *countingELB) DescribeLoadBalancers(context.Context, *elb.DescribeLoadBalancersInput, ...func(*elb.Options)) (*elb.DescribeLoadBalancersOutput, error) {
	c.calls++
	return &elb.DescribeLoadBalancersOutput{}, nil
}

func (c *countingELB) DescribeTargetGroups(context.Context, *elb.DescribeTargetGroupsInput, ...func(*elb.Options)) (*elb.DescribeTargetGroupsOutput, error) {
	c.calls++
	return &elb.DescribeTargetGroupsOutput{}, nil
}

func (c *countingELB) DescribeTargetHealth(context.Context, *elb.DescribeTargetHealthInput, ...func(*elb.Options)) (*elb.DescribeTargetHealthOutput, error) {
	c.calls++
	return &elb.DescribeTargetHealthOutput{}, nil
}

func baselineOpsCalled(f *countingEC2) []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []string
	for op, n := range f.calls {
		if n > 0 {
			out = append(out, op)
		}
	}
	slices.Sort(out)
	return out
}

func wantBaselineOps() []string {
	var out []string
	for _, call := range BaselineEC2Calls {
		_, op, _ := strings.Cut(call, ":")
		out = append(out, op)
	}
	slices.Sort(out)
	return out
}

// baselineFullyBlocked mirrors report.FullyBlockedRegions for inventory tests
// (report already imports this package).
func baselineFullyBlocked(regions []string, skips []Skip) map[string]bool {
	deniedCodes := map[string]bool{
		"AccessDenied": true, "AccessDeniedException": true, "UnauthorizedOperation": true,
	}
	byRegion := map[string][]Skip{}
	for _, s := range skips {
		byRegion[s.Region] = append(byRegion[s.Region], s)
	}
	reached := map[string]bool{}
	allDenied := map[string]bool{}
	for region, list := range byRegion {
		failed := map[string]bool{}
		for _, s := range list {
			denied, recorded := failed[s.What]
			failed[s.What] = deniedCodes[s.Error] && (!recorded || denied)
		}
		deniedAll := true
		for _, c := range BaselineEC2Calls {
			denied, recorded := failed[c]
			reached[region] = reached[region] || !recorded
			deniedAll = deniedAll && denied
		}
		allDenied[region] = deniedAll
	}
	var ec2Worked bool
	for _, region := range regions {
		if len(byRegion[region]) == 0 || reached[region] {
			ec2Worked = true
			break
		}
	}
	out := map[string]bool{}
	if !ec2Worked {
		return out
	}
	for _, region := range regions {
		if allDenied[region] {
			out[region] = true
		}
	}
	return out
}

// probeThenMaybeLoad mirrors the scan's upfront probe using the same blocked
// rule the CLI applies via report.FullyBlockedRegions.
func probeThenMaybeLoad(t *testing.T, regions []string, deny map[string]bool, netErr map[string]bool) (ec2s map[string]*countingEC2, logs map[string]*countingLogs, elbs map[string]*countingELB, skips []Skip) {
	t.Helper()
	ec2s, logs, elbs = map[string]*countingEC2{}, map[string]*countingLogs{}, map[string]*countingELB{}
	baselines := map[string]*Region{}
	for _, region := range regions {
		f := newCountingEC2(region, deny[region], netErr[region])
		ec2s[region] = f
		baselines[region] = ProbeEC2(context.Background(), region, f)
		skips = append(skips, baselines[region].Skipped...)
	}
	blockedSet := baselineFullyBlocked(regions, skips)
	for _, region := range regions {
		if blockedSet[region] {
			continue
		}
		logs[region] = &countingLogs{}
		elbs[region] = &countingELB{}
		LoadAfterProbe(context.Background(), "111111111111", baselines[region], Clients{
			EC2:  ec2s[region],
			Logs: logs[region],
			ELB:  elbs[region],
		})
	}
	return ec2s, logs, elbs, skips
}

func TestBlockedRegionsGetOnlyBaselineCalls(t *testing.T) {
	home := "eu-north-1"
	blocked := []string{
		"ap-northeast-1", "ap-northeast-2", "ap-northeast-3", "ap-south-1",
		"ap-southeast-1", "ap-southeast-2", "ca-central-1", "eu-central-1",
		"eu-west-1", "eu-west-2", "eu-west-3", "sa-east-1",
		"us-east-1", "us-east-2", "us-west-1", "us-west-2",
	}
	regions := append([]string{home}, blocked...)
	deny := map[string]bool{}
	for _, region := range blocked {
		deny[region] = true
	}

	ec2s, logs, elbs, _ := probeThenMaybeLoad(t, regions, deny, nil)
	want := wantBaselineOps()
	for _, region := range blocked {
		if got := baselineOpsCalled(ec2s[region]); !slices.Equal(got, want) {
			t.Errorf("%s baseline ops = %v, want %v", region, got, want)
		}
		if logs[region] != nil || elbs[region] != nil {
			t.Errorf("%s: non-probe clients were used", region)
		}
		ec2s[region].mu.Lock()
		for op, n := range ec2s[region].calls {
			if n != 1 {
				t.Errorf("%s %s called %d times, want 1", region, op, n)
			}
		}
		ec2s[region].mu.Unlock()
	}
	if logs[home] == nil || logs[home].calls == 0 || elbs[home] == nil || elbs[home].calls == 0 {
		t.Fatalf("open region %s must continue past the probe", home)
	}
	// Reuse: baseline ops on the open region must not run a second time.
	ec2s[home].mu.Lock()
	for op, n := range ec2s[home].calls {
		if n != 1 {
			t.Errorf("open region %s %s called %d times after LoadAfterProbe, want 1", home, op, n)
		}
	}
	ec2s[home].mu.Unlock()
}

func TestEC2DeniedEverywhereSkipsNothingUpFront(t *testing.T) {
	regions := []string{"eu-west-1", "eu-north-1"}
	deny := map[string]bool{"eu-west-1": true, "eu-north-1": true}
	ec2s, logs, elbs, _ := probeThenMaybeLoad(t, regions, deny, nil)
	for _, region := range regions {
		if logs[region] == nil || logs[region].calls == 0 {
			t.Errorf("%s should still be scanned when EC2 is denied everywhere", region)
		}
		if elbs[region] == nil || elbs[region].calls == 0 {
			t.Errorf("%s ELB read missing", region)
		}
		_ = ec2s
	}
}

func TestOrgBlockedRegionIsPerAccount(t *testing.T) {
	const region, home = "eu-west-1", "eu-north-1"
	// Account A: region blocked (home open). Account B: same region open.
	aDeny := map[string]bool{region: true}
	aEC2, aLogs, _, _ := probeThenMaybeLoad(t, []string{region, home}, aDeny, nil)
	if aLogs[region] != nil {
		t.Fatal("account A must not scan the blocked region beyond the probe")
	}
	if aLogs[home] == nil || aLogs[home].calls == 0 {
		t.Fatal("account A home region must still be scanned")
	}
	if got := baselineOpsCalled(aEC2[region]); !slices.Equal(got, wantBaselineOps()) {
		t.Fatalf("account A blocked probe ops = %v", got)
	}

	bEC2, bLogs, _, _ := probeThenMaybeLoad(t, []string{region, home}, nil, nil)
	if bLogs[region] == nil || bLogs[region].calls == 0 {
		t.Fatal("account B must still be scanned in eu-west-1")
	}
	if got := baselineOpsCalled(bEC2[region]); !slices.Equal(got, wantBaselineOps()) {
		t.Fatalf("account B probe ops = %v", got)
	}
}

func TestNetworkProbeErrorDoesNotBlockRegion(t *testing.T) {
	regions := []string{"eu-west-1", "eu-north-1"}
	netErr := map[string]bool{"eu-west-1": true}
	ec2s, logs, elbs, skips := probeThenMaybeLoad(t, regions, nil, netErr)
	if logs["eu-west-1"] == nil || logs["eu-west-1"].calls == 0 {
		t.Fatal("network error on probes must not skip the region")
	}
	if elbs["eu-west-1"] == nil || elbs["eu-west-1"].calls == 0 {
		t.Fatal("ELB must still run after a network probe error")
	}
	for _, s := range skips {
		if s.Region == "eu-west-1" && s.Error == "UnauthorizedOperation" {
			t.Fatalf("network failure recorded as denial: %+v", s)
		}
	}
	_ = ec2s
}

func TestProbeEC2MatchesFakeLoadBaseline(t *testing.T) {
	e := &fakeEC2{}
	r := ProbeEC2(context.Background(), "eu-west-1", e)
	if len(r.Volumes) != 2 || len(r.Instances) != 3 || len(r.Addresses) != 1 {
		t.Fatalf("probe inventory = volumes=%d instances=%d addresses=%d", len(r.Volumes), len(r.Instances), len(r.Addresses))
	}
	if len(r.Skipped) != 1 || r.Skipped[0].What != "ec2:DescribeVpcEndpoints" {
		t.Fatalf("probe skips = %+v", r.Skipped)
	}
	if e.snapIn == nil || e.snapIn.OwnerIds[0] != "self" {
		t.Errorf("DescribeSnapshots filter: %+v", e.snapIn)
	}
	if e.imageIn == nil || !aws.ToBool(e.imageIn.IncludeDeprecated) {
		t.Errorf("DescribeImages filter: %+v", e.imageIn)
	}
}

func TestLoadAfterProbeReusesBaseline(t *testing.T) {
	f := newCountingEC2("eu-west-1", false, false)
	base := ProbeEC2(context.Background(), "eu-west-1", f)
	base.Volumes = []ec2types.Volume{{VolumeId: aws.String("vol-keep")}}
	logs := &countingLogs{}
	r := LoadAfterProbe(context.Background(), "111111111111", base, Clients{EC2: f, Logs: logs, ELB: &countingELB{}})
	if len(r.Volumes) != 1 || aws.ToString(r.Volumes[0].VolumeId) != "vol-keep" {
		t.Fatalf("baseline volumes were not reused: %+v", r.Volumes)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	for op, n := range f.calls {
		if n != 1 {
			t.Errorf("%s called %d times, want 1 (reuse)", op, n)
		}
	}
	if logs.calls == 0 {
		t.Fatal("LoadAfterProbe must continue with non-EC2 reads")
	}
}
