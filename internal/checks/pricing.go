package checks

// How a check's findings are priced in reports (for costhound checks).
const (
	PriceLiveList = "live list price"
	PriceUnpriced = "unpriced"
	PriceCostOnly = "cost-only"
)

// pricingMode overrides the default (live list price).
var pricingMode = map[string]string{
	spotCandidateNonprod:      "live Spot price history",
	"lambda-errors":           PriceUnpriced,
	"lambda-x86":              "live list price in Pro",
	"old-cache-nodes":         "live list price in Pro",
	emrNoAutoTerm:             "available On-Demand rates",
	"lambda-timeouts":         PriceCostOnly,
	"vpn-tunnels-down":        PriceUnpriced, // kind needs a secret-capable call
	"s3-standard-no-tiering":  PriceCostOnly,
	"s3-cold-standard-bucket": PriceLiveList,
	"cloudtrail-duplicate":    PriceUnpriced, // the event count is not readable from the trail
	"nat-no-s3-endpoint":      PriceUnpriced, // NAT data volume is not measured
	"lambda-x86":              PriceUnpriced, // per-function savings need a rebuild
	"old-cache-nodes":         PriceUnpriced, // node change needs a maintenance window
	"s3-abort-mpu":            PriceUnpriced, // stuck MPU bytes are not measured
	"dynamodb-no-autoscaling": PriceCostOnly, // shows provisioned cost, not a saving
	"backup-orphans":          "regional snapshot or built-in backup rate",
	"custom-metrics":          PriceCostOnly, // tiered monitoring cost, not a saving
	"data-transfer-spend":     PriceCostOnly, // billed transfer cost from Cost Explorer, not a saving
	"commitment-underused":    "Cost Explorer (your bill)",
}

// PricingOf is how findings of this check are priced.
func PricingOf(id string) string {
	if p, ok := pricingMode[id]; ok {
		return p
	}
	return PriceLiveList
}
