package inventory

// DataTransferSpend is the account's data-transfer charges from AWS Cost
// Explorer over 30 whole UTC days ending yesterday, read once per scan on the
// "global" pseudo-region.
type DataTransferSpend struct {
	WindowStart, WindowEnd string  // YYYY-MM-DD, end exclusive
	TotalUSD               float64 // every usage row of the same read: the account's on-demand usage cost in the window (commitment-covered usage is another record type)
	Rows                   []DataTransferRow
	Truncated              bool                  // the read stopped at its page limit
	NATs                   map[string]NATTraffic // region -> what the region scan measured for its NAT gateways
}

// DataTransferRow is one usage type of one service over the window.
type DataTransferRow struct {
	Kind      string // inter-az, nat-processing, internet-egress, cloudfront-egress, inter-region, tgw-processing, privatelink-processing
	Region    string // where it's billed: a region name, "global" (CloudFront) or "global/unknown"
	Dest      string // inter-region: the region it goes to
	UsageType string
	Service   string
	USD, GB   float64
	GBUnknown bool // a quantity came in a unit other than GB: GB is left out of the text
}

// NATTraffic is one region's NAT gateway bytes processed in both directions
// over Days whole UTC days, for the gateways with complete CloudWatch data.
type NATTraffic struct {
	Days  int
	Bytes map[string]float64 // NAT gateway ID -> bytes
}
