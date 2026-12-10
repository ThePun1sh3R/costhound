package cli

import (
	"context"
	"fmt"
	"os"
	"sync"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/ec2"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/report"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// regionProbeTimeout caps one region's baseline EC2 probe when the parent
// context has no deadline. Tests may shorten it.
var regionProbeTimeout = 45 * time.Second

// newRegionProbeEC2 builds the EC2 client used for the upfront probe. Tests
// replace it with fakes.
var newRegionProbeEC2 = func(ctx context.Context, cfg aws.Config, region string) inventory.EC2API {
	c := cfg.Copy()
	c.Region = region
	return ec2.NewFromConfig(c)
}

// uniqueRegions keeps the first occurrence of each region name.
func uniqueRegions(regions []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, region := range regions {
		if seen[region] {
			continue
		}
		seen[region] = true
		out = append(out, region)
	}
	return out
}

// regionsForPaidReads are the regions Cost Explorer reservation lists may
// touch after the inventory fan-out: blocked regions get no further calls.
func regionsForPaidReads(_, open []string) []string { return open }

// inventoryRegions are the regions the per-region inventory fan-out may enter.
// Blocked regions stay out so a mistaken "scan everything" wiring fails tests.
func inventoryRegions(open, _ []string) []string { return open }

// probeDeadline returns the per-region probe timeout. With a parent deadline it
// uses at most half the remaining time, split across worker waves, so a stalled
// probe cannot spend the budget the inventory pass needs.
func probeDeadline(ctx context.Context, regions, workers int) time.Duration {
	per := regionProbeTimeout
	if workers < 1 {
		workers = 1
	}
	if regions < 1 {
		return per
	}
	deadline, ok := ctx.Deadline()
	if !ok {
		return per
	}
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return time.Millisecond
	}
	waves := (regions + workers - 1) / workers
	share := remaining / 2 / time.Duration(waves)
	if share < time.Millisecond {
		share = time.Millisecond
	}
	if share < per {
		return share
	}
	return per
}

// probeAccountRegions runs the baseline EC2 reads in every region before the
// per-region fan-out. Regions that are fully blocked by a region restriction
// are returned separately so the scan makes no further calls there; their
// probe skips still feed blocked_regions in the report.
func probeAccountRegions(ctx context.Context, cfg aws.Config, regions []string, workers int) (baselines map[string]*inventory.Region, open, blocked []string, skips []inventory.Skip) {
	regions = uniqueRegions(regions)
	baselines = make(map[string]*inventory.Region, len(regions))
	if len(regions) == 0 {
		return baselines, nil, nil, nil
	}
	if workers < 1 {
		workers = 1
	}
	if workers > len(regions) {
		workers = len(regions)
	}
	fmt.Fprintf(os.Stderr, "costhound: checking region access (%d region(s))...\n", len(regions))
	perProbe := probeDeadline(ctx, len(regions), workers)

	var mu sync.Mutex
	jobs := make(chan string)
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for region := range jobs {
				r := probeRegion(ctx, cfg, region, perProbe)
				mu.Lock()
				baselines[region] = r
				mu.Unlock()
			}
		}()
	}
	for _, region := range regions {
		jobs <- region
	}
	close(jobs)
	wg.Wait()

	var probedRegions []string
	var probeSkips []inventory.Skip
	for _, region := range regions {
		regionSkips := baselines[region].Skipped
		if len(regionSkips) == 1 && regionSkips[0].What == inventory.RegionScanError {
			skips = append(skips, regionSkips[0])
			continue
		}
		probedRegions = append(probedRegions, region)
		probeSkips = append(probeSkips, regionSkips...)
	}
	blocked = report.FullyBlockedRegions(probedRegions, probeSkips)
	blockedSet := map[string]bool{}
	for _, region := range blocked {
		blockedSet[region] = true
	}
	for _, region := range probedRegions {
		if blockedSet[region] {
			continue
		}
		open = append(open, region)
	}
	if len(blocked) > 0 {
		fmt.Fprintf(os.Stderr, "costhound: skipping %d blocked region(s) up front\n", len(blocked))
	}
	// Open regions keep their probe skips on the baseline Region.
	for _, region := range blocked {
		skips = append(skips, baselines[region].Skipped...)
	}
	return baselines, open, blocked, skips
}

func probeRegion(ctx context.Context, cfg aws.Config, region string, timeout time.Duration) (baseline *inventory.Region) {
	defer func() {
		if value := recover(); value != nil {
			baseline = &inventory.Region{Name: region, Skipped: []inventory.Skip{panicSkip(region, inventory.RegionScanError, value)}}
		}
	}()
	pctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	return inventory.ProbeEC2(runlog.InRegion(pctx, region), region, newRegionProbeEC2(pctx, cfg, region))
}
