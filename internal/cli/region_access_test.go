package cli

import (
	"context"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	"github.com/aws/smithy-go"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/report"
)

type probeFakeEC2 struct {
	deny  bool
	hang  time.Duration
	calls atomic.Int32
	mu    sync.Mutex
	ops   map[string]int
}

func (f *probeFakeEC2) hit(ctx context.Context, op string) error {
	f.calls.Add(1)
	f.mu.Lock()
	if f.ops == nil {
		f.ops = map[string]int{}
	}
	f.ops[op]++
	f.mu.Unlock()
	if f.hang > 0 {
		timer := time.NewTimer(f.hang)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timer.C:
		}
	}
	if f.deny {
		return &smithy.GenericAPIError{Code: "UnauthorizedOperation", Message: "blocked"}
	}
	return nil
}

func (f *probeFakeEC2) DescribeVolumes(ctx context.Context, _ *ec2.DescribeVolumesInput, _ ...func(*ec2.Options)) (*ec2.DescribeVolumesOutput, error) {
	if err := f.hit(ctx, "DescribeVolumes"); err != nil {
		return nil, err
	}
	return &ec2.DescribeVolumesOutput{}, nil
}
func (f *probeFakeEC2) DescribeInstances(ctx context.Context, _ *ec2.DescribeInstancesInput, _ ...func(*ec2.Options)) (*ec2.DescribeInstancesOutput, error) {
	if err := f.hit(ctx, "DescribeInstances"); err != nil {
		return nil, err
	}
	return &ec2.DescribeInstancesOutput{}, nil
}
func (f *probeFakeEC2) DescribeAddresses(ctx context.Context, _ *ec2.DescribeAddressesInput, _ ...func(*ec2.Options)) (*ec2.DescribeAddressesOutput, error) {
	if err := f.hit(ctx, "DescribeAddresses"); err != nil {
		return nil, err
	}
	return &ec2.DescribeAddressesOutput{}, nil
}
func (f *probeFakeEC2) DescribeSnapshots(ctx context.Context, _ *ec2.DescribeSnapshotsInput, _ ...func(*ec2.Options)) (*ec2.DescribeSnapshotsOutput, error) {
	if err := f.hit(ctx, "DescribeSnapshots"); err != nil {
		return nil, err
	}
	return &ec2.DescribeSnapshotsOutput{}, nil
}
func (f *probeFakeEC2) DescribeImages(ctx context.Context, _ *ec2.DescribeImagesInput, _ ...func(*ec2.Options)) (*ec2.DescribeImagesOutput, error) {
	if err := f.hit(ctx, "DescribeImages"); err != nil {
		return nil, err
	}
	return &ec2.DescribeImagesOutput{}, nil
}
func (f *probeFakeEC2) DescribeNatGateways(ctx context.Context, _ *ec2.DescribeNatGatewaysInput, _ ...func(*ec2.Options)) (*ec2.DescribeNatGatewaysOutput, error) {
	if err := f.hit(ctx, "DescribeNatGateways"); err != nil {
		return nil, err
	}
	return &ec2.DescribeNatGatewaysOutput{}, nil
}
func (f *probeFakeEC2) DescribeVpcEndpoints(ctx context.Context, _ *ec2.DescribeVpcEndpointsInput, _ ...func(*ec2.Options)) (*ec2.DescribeVpcEndpointsOutput, error) {
	if err := f.hit(ctx, "DescribeVpcEndpoints"); err != nil {
		return nil, err
	}
	return &ec2.DescribeVpcEndpointsOutput{}, nil
}

func TestProbeAccountRegionsUsesFullyBlockedRegions(t *testing.T) {
	home := "eu-north-1"
	blocked := []string{"eu-west-1", "us-east-1"}
	regions := append([]string{home}, blocked...)
	fakes := map[string]*probeFakeEC2{home: {}, "eu-west-1": {deny: true}, "us-east-1": {deny: true}}
	old := newRegionProbeEC2
	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, region string) inventory.EC2API { return fakes[region] }
	t.Cleanup(func() { newRegionProbeEC2 = old })

	baselines, open, gotBlocked, skips := probeAccountRegions(context.Background(), aws.Config{}, regions, 2)
	if !slices.Equal(gotBlocked, sortedStrings(blocked)) {
		t.Fatalf("blocked = %v, want %v", gotBlocked, blocked)
	}
	if !slices.Equal(open, []string{home}) {
		t.Fatalf("open = %v, want [%s]", open, home)
	}
	if len(skips) != len(blocked)*len(inventory.BaselineEC2Calls) {
		t.Fatalf("blocked skips = %d, want %d", len(skips), len(blocked)*len(inventory.BaselineEC2Calls))
	}
	// Production classifier: same FullyBlockedRegions the CLI uses.
	var all []inventory.Skip
	for _, r := range regions {
		all = append(all, baselines[r].Skipped...)
	}
	if got := report.FullyBlockedRegions(regions, all); !slices.Equal(got, gotBlocked) {
		t.Fatalf("CLI blocked %v != FullyBlockedRegions %v", gotBlocked, got)
	}
}

func TestProbePanicLeavesOtherRegionOpen(t *testing.T) {
	const failedRegion = "eu-west-1"
	const openRegion = "eu-north-1"
	healthy := &probeFakeEC2{}
	old := newRegionProbeEC2
	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, region string) inventory.EC2API {
		if region == failedRegion {
			panic("probe fixture panic")
		}
		return healthy
	}
	t.Cleanup(func() { newRegionProbeEC2 = old })

	_, open, blocked, skips := probeAccountRegions(context.Background(), aws.Config{}, []string{failedRegion, openRegion}, 1)
	want := inventory.Skip{Region: failedRegion, What: "internal error", Error: "internal error: probe fixture panic"}
	if !slices.Equal(skips, []inventory.Skip{want}) || !slices.Equal(open, []string{openRegion}) ||
		len(blocked) != 0 || healthy.calls.Load() == 0 {
		t.Fatalf("want open=%s and skip=%+v, got open=%v blocked=%v skips=%+v", openRegion, want, open, blocked, skips)
	}
}

func TestProbeAccountRegionsDedupesDuplicateRegions(t *testing.T) {
	f := &probeFakeEC2{}
	old := newRegionProbeEC2
	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, _ string) inventory.EC2API { return f }
	t.Cleanup(func() { newRegionProbeEC2 = old })

	baselines, open, blocked, _ := probeAccountRegions(context.Background(), aws.Config{}, []string{"eu-west-1", "eu-west-1"}, 2)
	if len(blocked) != 0 || !slices.Equal(open, []string{"eu-west-1"}) {
		t.Fatalf("open=%v blocked=%v", open, blocked)
	}
	if len(baselines) != 1 || baselines["eu-west-1"] == nil {
		t.Fatalf("baselines = %v", baselines)
	}
	wantCalls := len(inventory.BaselineEC2Calls)
	if int(f.calls.Load()) != wantCalls {
		t.Fatalf("duplicate region probed %d times, want %d baseline ops once", f.calls.Load(), wantCalls)
	}
}

func TestProbeAccountRegionsCapsSlowRegion(t *testing.T) {
	home, slow := &probeFakeEC2{}, &probeFakeEC2{hang: time.Hour}
	old := newRegionProbeEC2
	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, region string) inventory.EC2API {
		if region == "eu-west-1" {
			return slow
		}
		return home
	}
	t.Cleanup(func() { newRegionProbeEC2 = old })
	oldTimeout := regionProbeTimeout
	regionProbeTimeout = time.Hour
	t.Cleanup(func() { regionProbeTimeout = oldTimeout })

	// concurrency 1 + short parent deadline: the stalled second probe must not
	// spend the whole deadline before the healthy region is probed, and must
	// leave budget for the inventory pass.
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	start := time.Now()
	_, open, blocked, _ := probeAccountRegions(ctx, aws.Config{}, []string{"eu-north-1", "eu-west-1"}, 1)
	elapsed := time.Since(start)
	if elapsed > 150*time.Millisecond {
		t.Fatalf("probe phase used %s, want under half of the 200ms deadline", elapsed)
	}
	if dl, ok := ctx.Deadline(); ok && time.Until(dl) < 50*time.Millisecond {
		t.Fatalf("probe phase left only %s for the scan", time.Until(dl))
	}
	if slices.Contains(blocked, "eu-west-1") {
		t.Fatalf("timeout must not count as a region block: blocked=%v", blocked)
	}
	if !slices.Contains(open, "eu-north-1") || !slices.Contains(open, "eu-west-1") {
		t.Fatalf("both regions must stay open after a probe timeout: open=%v", open)
	}
	if home.calls.Load() == 0 {
		t.Fatal("healthy region was not probed")
	}
}

func TestRegionsForPaidReadsSkipBlocked(t *testing.T) {
	all := []string{"eu-west-1", "eu-north-1"}
	open := []string{"eu-north-1"}
	if got := regionsForPaidReads(all, open); !slices.Equal(got, open) {
		t.Fatalf("paid reads regions = %v, want open only %v (no other calls in blocked regions)", got, open)
	}
}

func TestInventoryRegionsExcludeBlocked(t *testing.T) {
	open, blocked := []string{"eu-north-1"}, []string{"eu-west-1"}
	got := inventoryRegions(open, blocked)
	if !slices.Equal(got, open) {
		t.Fatalf("inventory regions = %v, want open %v (full scan must not get blocked regions)", got, open)
	}
	if slices.Contains(got, "eu-west-1") {
		t.Fatalf("blocked region leaked into inventory fan-out: %v", got)
	}
}

func TestUniqueRegions(t *testing.T) {
	if got := uniqueRegions([]string{"eu-west-1", "eu-north-1", "eu-west-1"}); !slices.Equal(got, []string{"eu-west-1", "eu-north-1"}) {
		t.Fatalf("uniqueRegions = %v", got)
	}
}

func sortedStrings(in []string) []string {
	out := slices.Clone(in)
	slices.Sort(out)
	return out
}

func TestProbeOrgBlockedIsPerAccount(t *testing.T) {
	old := newRegionProbeEC2
	t.Cleanup(func() { newRegionProbeEC2 = old })

	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, region string) inventory.EC2API {
		return &probeFakeEC2{deny: region == "eu-west-1"}
	}
	_, openA, blockedA, _ := probeAccountRegions(context.Background(), aws.Config{}, []string{"eu-west-1", "eu-north-1"}, 2)
	if !slices.Equal(blockedA, []string{"eu-west-1"}) || !slices.Equal(openA, []string{"eu-north-1"}) {
		t.Fatalf("account A: open=%v blocked=%v", openA, blockedA)
	}

	newRegionProbeEC2 = func(_ context.Context, _ aws.Config, _ string) inventory.EC2API {
		return &probeFakeEC2{}
	}
	_, openB, blockedB, _ := probeAccountRegions(context.Background(), aws.Config{}, []string{"eu-west-1", "eu-north-1"}, 2)
	if len(blockedB) != 0 || !slices.Contains(openB, "eu-west-1") {
		t.Fatalf("account B must still scan eu-west-1: open=%v blocked=%v", openB, blockedB)
	}
}
