package inventory

import (
	"cmp"
	"math"
	"slices"
	"strconv"

	"github.com/ThePun1sh3R/costhound/internal/pricing"
)

type s3StandardTier struct {
	from, to, usd float64 // GB-Mo (AWS bills S3 in binary GB)
}

// AmazonS3 public us-east-1 offer version 20261121172919, published 2026-11-21.
// https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonS3/20261121172919/us-east-1/index.json
var s3StandardUSEast1 = []s3StandardTier{{0, 51200, pricing.S3StandardGBMonth}, {51200, 512000, 0.022}, {512000, math.Inf(1), 0.021}}

func s3StandardMonthly(bytes float64, tiers []s3StandardTier) float64 {
	gb := bytes / (1 << 30)
	var monthly float64
	for _, tier := range tiers {
		monthly += max(0, min(gb, tier.to)-tier.from) * tier.usd
	}
	return monthly
}

func appendS3StandardTiers(tiers []s3StandardTier, product priceProduct) []s3StandardTier {
	for _, offer := range product.Terms.OnDemand {
		for _, d := range offer.PriceDimensions {
			from, e1 := strconv.ParseFloat(d.BeginRange, 64)
			to, e2 := strconv.ParseFloat(d.EndRange, 64)
			usd, e3 := strconv.ParseFloat(d.PricePerUnit["USD"], 64)
			if d.Unit == "GB-Mo" && e1 == nil && e2 == nil && e3 == nil &&
				from >= 0 && to > from && usd > 0 && !math.IsInf(usd, 0) {
				tiers = append(tiers, s3StandardTier{from, to, usd})
			}
		}
	}
	return tiers
}

func completeS3StandardTiers(tiers []s3StandardTier) []s3StandardTier {
	slices.SortFunc(tiers, func(a, b s3StandardTier) int { return cmp.Compare(a.from, b.from) })
	tiers = slices.Compact(tiers)
	end := 0.0
	for _, tier := range tiers {
		if tier.from != end {
			return nil
		}
		end = tier.to
	}
	if !math.IsInf(end, 1) {
		return nil
	}
	return tiers
}
