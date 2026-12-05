package inventory

import (
	"context"
	"sort"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/pricing"
	pricingtypes "github.com/aws/aws-sdk-go-v2/service/pricing/types"
)

type priceProduct struct {
	Product struct {
		Attributes map[string]string `json:"attributes"`
	} `json:"product"`
	Terms struct {
		OnDemand map[string]struct {
			PriceDimensions map[string]struct {
				BeginRange   string            `json:"beginRange"`
				EndRange     string            `json:"endRange"`
				Unit         string            `json:"unit"`
				PricePerUnit map[string]string `json:"pricePerUnit"`
			} `json:"priceDimensions"`
		} `json:"OnDemand"`
	} `json:"terms"`
}

// eachPriceProduct visits raw products so callers can also inspect zero-price rows.
func eachPriceProduct(ctx context.Context, c PricingAPI, service string, filters map[string]string, fn func(string)) error {
	in := &pricing.GetProductsInput{ServiceCode: aws.String(service)}
	keys := make([]string, 0, len(filters))
	for k := range filters {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		in.Filters = append(in.Filters, pricingtypes.Filter{Type: pricingtypes.FilterTypeTermMatch, Field: aws.String(k), Value: aws.String(filters[k])})
	}
	return drainPriceProducts(ctx, c, in, fn)
}

func drainPriceProducts(ctx context.Context, c PricingAPI, in *pricing.GetProductsInput, fn func(string)) error {
	p := pricing.NewGetProductsPaginator(c, in)
	return drain(ctx, p.HasMorePages, p.NextPage, func(o *pricing.GetProductsOutput) {
		for _, raw := range o.PriceList {
			fn(raw)
		}
	})
}
