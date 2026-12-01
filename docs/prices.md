# How prices are estimated

On the free plan, prices are us-east-1 on-demand list prices built into the tool; most other regions cost the same or up to about 20% more. Pro and Team read each scanned region's prices from the AWS Price List where they can, and use the built-in ones for the rest. Cost Optimization Hub findings use AWS's own estimate at your real prices. Snapshot storage is incremental, so a group of snapshots is priced only when every snapshot of that volume can be deleted. Use the numbers to rank where your money goes; your bill will differ.

The Pro Spot check looks at tagged non-production Auto Scaling groups and EKS node groups. It compares each instance’s regional On-Demand rate with the highest Spot rate for its type and Availability Zone in the last seven days. That gives a savings floor for those seven days. Rates can change, and EC2 can interrupt Spot capacity with a two-minute notice.

Findings with a price are shown in US dollars. Purchase advice and some findings that need review stay unpriced. See the [check list](checks.md) and the price notes for [Azure](azure.md#7-prices) and [Google Cloud](gcp.md#7-prices).
