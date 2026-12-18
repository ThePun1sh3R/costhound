# How prices are estimated

The official release reads regional prices from the AWS Price List where available, on every plan; the open-source build (`go install`) uses built-in us-east-1 on-demand list prices. Cost Optimization Hub findings use AWS's own estimate at your real prices. Snapshot storage is incremental, so a group of snapshots is priced only when every snapshot of that volume can be deleted.

The S3 incomplete upload and old version checks use regional storage list prices on every plan. Each check reads at most 20 S3 list requests per bucket. The estimate covers the bytes counted at known rates. When the request limit leaves more bytes to read, the finding shows a lower bound. If the AWS Price List is unavailable, S3 Standard in us-east-1 can use the built-in rate.

The Pro Spot checks compare each instance’s regional On-Demand rate with the highest Spot rate for its type and Availability Zone in the last seven days. Rates can change, and EC2 can interrupt Spot capacity with a two-minute notice.

For load-balanced production or untagged groups, `spot-candidate-prod-lb` keeps the minimum size On-Demand. It models half the capacity above that minimum on Spot, rounding in favor of On-Demand. Three above the minimum gives one Spot instance. The estimate counts missing prices first, then the smallest savings. It assumes the group stays at its current desired capacity all month. Recurring schedules or unreadable scheduled actions leave the finding unpriced.

Findings with a price are shown in US dollars. Purchase advice and some findings that need review stay unpriced. See the [check list](checks.md) and the price notes for [Azure](azure.md#7-prices) and [Google Cloud](gcp.md#7-prices).

Azure transfer spend comes from subscription Cost Management ActualCost for the last full UTC month. NAT gateway and Azure Firewall processing estimates use 14 full UTC days of Azure Monitor totals, scaled to 30.4 days and priced per GB through the Azure Retail Prices API. Both amounts stay out of the waste total.
