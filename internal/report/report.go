// Package report renders a scan as terminal text or JSON.
package report

import (
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

// PriceNote is printed with every report.
const PriceNote = "Built-in prices are approximate us-east-1 list prices. The S3 lifecycle checks can use regional storage rates."

// SafetyNote is printed with every text report.
const SafetyNote = "costhound only reads your account and never changes anything. The fix commands are for you to review and run."

// maxFixLines caps the fix commands shown per finding in text output.
const maxFixLines = 3

// Report is one scan.
type Report struct {
	Tool    string `json:"tool"`
	Version string `json:"version"`
	Plan    string `json:"plan"` // "free" or "pro"
	// ChecksPlan is the plan whose checks ran, when it isn't Plan: the official
	// release runs every AWS check on every plan; Plan still gates paid features.
	ChecksPlan        string            `json:"checks_plan,omitempty"`
	Account           string            `json:"account"`
	Org               string            `json:"org,omitempty"`                // the AWS Organization, when known
	OrgHub            bool              `json:"org_hub,omitempty"`            // this run read the Organization's Cost Optimization Hub
	ActiveCommitments map[string]string `json:"active_commitments,omitempty"` // commitment-underused ledger: finding key -> state
	ScannedAt         time.Time         `json:"scanned_at"`
	Incomplete        string            `json:"incomplete,omitempty"` // a cut scan: CutTimeout, CutInterrupted or CutCredentials (set with SetIncomplete); not in a full scan's JSON
	Regions           []string          `json:"regions"`
	TotalMonthlyUSD   float64           `json:"total_monthly_usd"`
	Findings          []checks.Finding  `json:"findings"`
	Skipped           []inventory.Skip  `json:"skipped"`
	BlockedRegions    []Blocked         `json:"blocked_regions"`
	NotOffered        []NotOffered      `json:"not_offered"`        // services with no endpoint in a reached region
	Diff              *Diff             `json:"diff,omitempty"`     // paid plans: change since the last saved run
	Accounts          []AccountResult   `json:"accounts,omitempty"` // Organization scans: one line per account
	Settings          string            `json:"settings,omitempty"` // the thresholds of this run, to tell real fixes from changed settings
	// Stopped: the instances stopped (or stopping) at this run, as
	// "<account>|<region>|<id>" (account empty in a one-account report). The
	// diff uses it to tell a disk left alone while its instance is stopped
	// from a fixed one. Left out of redacted copies.
	Stopped []string `json:"stopped_instances,omitempty"`
	// Denials shown as individual skips in reachable regions.
	regionDenials []inventory.Skip
	// EKSClusters: every EKS cluster this run listed, as
	// "<account>|<region>|<name>" (account empty in a one-account report). The
	// diff uses it to keep a Karpenter finding while its cluster exists.
	// Left out of redacted copies.
	EKSClusters []string `json:"eks_clusters,omitempty"`
	// Parked: findings of earlier runs whose resource still exists but a
	// check couldn't judge this run (an Auto Scaling group scaled to zero), as
	// "<account>|<region>|<check>|<key>". Neither fixed nor new, and not in
	// the totals; only resources that once had a finding (KeepParked). Saved,
	// so a diff of two saved runs (the dashboard) agrees with the live one.
	// Left out of redacted copies.
	Parked []string `json:"parked,omitempty"`
	// OpenSearchDataNodes records the observed data-node configuration under
	// the same key as Parked. A listed but transitional domain has no size.
	OpenSearchDataNodes map[string]inventory.NodeGroup `json:"opensearch_data_nodes,omitempty"`
	// PendingOpenSearchResizes keep a previously reported resize verifiable
	// when load or deployment temporarily takes it out of the findings.
	PendingOpenSearchResizes []checks.Finding `json:"pending_opensearch_resizes,omitempty"`
	// ParkedRedshiftResizes carries the prior sizing recommendation through
	// scans where its cluster is still at a different size or is mid-resize.
	ParkedRedshiftResizes []checks.Finding `json:"parked_redshift_resizes,omitempty"`
	// RedshiftClusters is this scan's list by ARN, used to verify a resize.
	RedshiftClusters map[string]inventory.Warehouse `json:"-"`
	// EC2SQLServerInstances is the complete EC2 observation per account and
	// region ("<account>|<region>"). Only live instances with a capped,
	// Enterprise or unknown license operation are recorded by ID.
	EC2SQLServerInstances map[string]map[string]EC2SQLServerInstance `json:"ec2_sqlserver_instances,omitempty"`
	// PendingEC2SQLServerResizes carries findings while the fix is unverified.
	PendingEC2SQLServerResizes []checks.Finding `json:"pending_ec2_sqlserver_resizes,omitempty"`
	// EBSVolumePerformance holds this scan's volume settings by account, region and volume ID.
	EBSVolumePerformance map[string]map[string]EBSVolumePerformance `json:"-"`
	// PendingEBSPerformance carries findings through scans with an unverified fix.
	PendingEBSPerformance []checks.Finding `json:"pending_ebs_performance,omitempty"`
	// RDSInstanceClasses records fully listed regions and their DB classes by
	// resource key. An empty class means the database is mid-change.
	RDSInstanceClasses map[string]map[string]string `json:"rds_instance_classes,omitempty"`
	// RDSDeployments records fully listed regions and each DB instance's
	// status, Multi-AZ setting and storage type by identifier, so the ledger
	// books rds-multiaz-nonprod and rds-piops-to-gp3 only on an observed
	// change or a deleted DB, never on a retag or a stopped DB.
	RDSDeployments map[string]map[string]RDSDeployment `json:"rds_deployments,omitempty"`
	// PendingRDSResizes retain the original estimate until a later listing
	// verifies the resize or deletion.
	PendingRDSResizes []checks.Finding `json:"pending_rds_resizes,omitempty"`
	// AuroraStorageTypes holds fully listed regions and their cluster storage
	// types by identifier. An empty region map verifies that no cluster exists.
	AuroraStorageTypes map[string]map[string]string `json:"aurora_storage_types,omitempty"`
	// PendingAuroraStorageChanges keeps the estimate until a listing verifies the change or deletion.
	PendingAuroraStorageChanges []checks.Finding `json:"pending_aurora_storage_changes,omitempty"`
	// SpotGroupCounts records full and mixed ASG conversions separately,
	// plus Karpenter and EMR counts. A pending conversion can report -1.
	SpotGroupCounts        map[string]int   `json:"-"`
	PendingSpotConversions []checks.Finding `json:"pending_spot_conversions,omitempty"`
	// ECSClusterCounts is the full cluster list per account and region
	// ("<account>|<region>"). A count of -1 means the cluster was unreadable.
	ECSClusterCounts map[string]map[string]int `json:"ecs_cluster_counts,omitempty"`
	// CacheGroupEngines records a fully listed region's cache group key (the
	// replication group or cluster ID) to its engine, for elasticache-redis-to-valkey.
	CacheGroupEngines map[string]map[string]string `json:"cache_group_engines,omitempty"`
	// DynamoDBBilling records each region's table name to "on-demand" or "provisioned"
	// for dynamodb-ondemand-steady ledger verification.
	DynamoDBBilling map[string]map[string]string `json:"dynamodb_billing,omitempty"`
	// S3BucketTiering records each region's bucket name to its Intelligent-Tiering
	// state for the s3-cold-standard-bucket ledger.
	S3BucketTiering map[string]map[string]S3BucketTiering `json:"s3_bucket_tiering,omitempty"`
	// FlowLogIDs records flow log IDs seen on a complete DescribeFlowLogs per
	// region for the flow-logs-duplicate ledger.
	FlowLogIDs map[string]map[string]bool `json:"flow_log_ids,omitempty"`
	// PendingECSScaleIns retain the prior estimate while a fix is unverified.
	PendingECSScaleIns []checks.Finding `json:"pending_ecs_scale_ins,omitempty"`
	// EKSNodeGroups records complete cluster lists per account and region.
	// A nil cluster value means its node group list is unknown. A listed group
	// with no ARN means its configuration is unknown.
	EKSNodeGroups map[string]EKSNodeGroupLists `json:"eks_node_groups,omitempty"`
	// EMRClusters holds cluster IDs seen in a complete ListClusters per account
	// and region for spot-candidate-nonprod EMR ledger checks.
	EMRClusters        map[string]map[string]bool `json:"emr_clusters,omitempty"`
	PendingEKSScaleIns []checks.Finding           `json:"pending_eks_scale_ins,omitempty"`
	// EKSClusterNodes counts each listed cluster's running nodes per account
	// and region (none recorded when the instance list failed): eks-overrequested
	// books only the nodes that went.
	EKSClusterNodes map[string]map[string]int `json:"eks_cluster_nodes,omitempty"`
	// OffHoursASGs is every Auto Scaling group per account and region, as
	// off-hours saw it (a region only when its groups and their scheduled
	// actions were read); PendingOffHoursASGs keeps an off-hours group finding
	// that stopped being a candidate without a schedule (desired 0 for now, a
	// warm pool, ...), so a schedule added later still books it.
	OffHoursASGs        map[string]map[string]OffHoursASGState `json:"off_hours_asgs,omitempty"`
	PendingOffHoursASGs []checks.Finding                       `json:"pending_off_hours_asgs,omitempty"`
	// OffHoursECS maps account|region to every listed ECS service as off-hours
	// saw it (a region only when its services were fully read).
	OffHoursECS map[string]map[string]OffHoursECSState `json:"off_hours_ecs,omitempty"`
	// OffHoursEC2 maps account|region to every listed EC2 instance as off-hours
	// saw it (a region only when DescribeInstances succeeded).
	OffHoursEC2 map[string]map[string]OffHoursEC2State `json:"off_hours_ec2,omitempty"`
	// OffHoursDBs maps account|region to every listed RDS instance, Aurora
	// cluster and Redshift warehouse as off-hours saw it (key "rds/<id>",
	// "aurora/<id>", "redshift/<id>"; a region only when its listing succeeded).
	OffHoursDBs map[string]map[string]OffHoursDBState `json:"off_hours_dbs,omitempty"`
	// PendingOffHours keeps an off-hours RDS, Aurora, Redshift, EC2 or ECS finding
	// that parked (Parked holds keys only) so a later delete or schedule still books.
	PendingOffHours []checks.Finding `json:"pending_off_hours,omitempty"`
	// NATShareAssets holds the current scan's billed assets by region.
	NATShareAssets   map[string]NATShareAssets `json:"-"`
	PendingNATShares []checks.Finding          `json:"pending_nat_shares,omitempty"`
	// PendingS3ColdStandard retains the prior estimate while a bucket still
	// exists but the priced Intelligent-Tiering move is not verified.
	PendingS3ColdStandard []checks.Finding `json:"pending_s3_cold_standard,omitempty"`
	// Unjudged: this run's "|<region>|<check>|<key>" of every resource a
	// check couldn't judge, the raw list KeepParked bounds. Not saved.
	Unjudged     []string        `json:"-"`
	Ledger       *Ledger         `json:"ledger,omitempty"` // paid plans: verified savings so far
	Hidden       *Hidden         `json:"hidden,omitempty"` // what -min-usd left out, by check
	IgnoreFile   string          `json:"ignore_file,omitempty"`
	Acknowledged []Acknowledged  `json:"acknowledged,omitempty"` // in .costhound.yaml: listed, not in the total
	ExpiredAcks  []AckRule       `json:"expired_acknowledgements,omitempty"`
	UnusedRules  []AckRule       `json:"unused_rules,omitempty"`
	PriceNote    string          `json:"price_note"`
	Run          *RunInfo        `json:"run,omitempty"`       // what this run called, to check against CloudTrail
	Redaction    *RedactInfo     `json:"redaction,omitempty"` // set on a copy made for sharing (-redact)
	Upcoming     []checks.Cliff  `json:"upcoming,omitempty"`  // paid plans: the cost-cliff calendar, by date
	Options      []checks.Option `json:"options,omitempty"`   // paid plans: cheaper alternatives (estimates, not in the total)
	TFStates     []string        `json:"tf_states,omitempty"` // Terraform state files read (-tf-state)
	// ProPreview is the free-plan -pro-preview aggregate only (count and
	// dollars). Never holds finding details, names or IDs.
	ProPreview *ProPreview `json:"pro_preview,omitempty"`
	// FixScriptable and CalendarDates feed a free report's closing line: how
	// many findings Pro writes a fix script for, and how many dates its
	// cost-cliff calendar holds. Not in the JSON.
	FixScriptable int `json:"-"`
	CalendarDates int `json:"-"`
}

// Why a scan stopped before every read finished: the Incomplete field of
// the AWS, Azure and GCP reports.
const (
	CutTimeout     = "timeout"     // the -timeout deadline
	CutInterrupted = "interrupted" // Ctrl-C (SIGINT) or SIGTERM
	CutCredentials = "credentials" // AWS: the login expired during the scan
	// GCP: a project's projects.get failed, so nothing in it was read
	// (the other projects were). Set after the scan, never by a deadline.
	CutUnreadProject = "unread-project"
)

// SetIncomplete marks the report as cut short for reason (CutTimeout,
// CutInterrupted or CutCredentials), or as a full scan for "". The one place
// a scan sets the mark; the stderr line, the outputs and the CI gates all read
// Incomplete, in a live report and in one decoded from JSON.
func (r *Report) SetIncomplete(reason string) {
	r.Incomplete = reason
}

// IncompleteBanner is the first line of a cut report's text, HTML page and
// chat summary, on every cloud; "" for a full scan.
func IncompleteBanner(reason string) string {
	switch reason {
	case "":
		return ""
	case CutTimeout:
		return "Incomplete scan: stopped by -timeout; the totals cover only what was read."
	case CutInterrupted:
		return "Incomplete scan: interrupted (Ctrl-C or SIGTERM); the totals cover only what was read."
	case CutCredentials:
		return "Incomplete scan: the AWS login expired during the scan; the totals cover only what was read."
	case CutUnreadProject:
		return "Incomplete scan: a project could not be read at all; the totals cover only the projects that were read."
	}
	return "Incomplete scan: the totals cover only what was read."
}

// EC2SQLServerInstance holds its observed type, default vCPU count (zero
// when unknown), and the license operation seen in DescribeInstances.
type EC2SQLServerInstance struct {
	Type           string `json:"type"`
	VCPU           int    `json:"vcpu,omitempty"`
	UsageOperation string `json:"usage_operation,omitempty"`
}

// EBSVolumePerformance holds the volume's observed provisioned settings.
// Zero IOPS is unknown. Zero throughput applies to IOPS-only provisioning.
type EBSVolumePerformance struct {
	IOPS, Throughput int32
}

// ProPreview is what -pro-preview adds to a free report: how many more
// findings Pro would surface and about how many dollars a month, with no
// per-finding detail.
type ProPreview struct {
	Count      int     `json:"count"`
	MonthlyUSD float64 `json:"monthly_usd"`
	Partial    bool    `json:"partial"` // a Pro read was denied or skipped
}

// IssuesURL is the costhound issue tracker.
const IssuesURL = "https://github.com/ThePun1sh3R/costhound/issues"

// New builds a report, dropping priced findings under minUSD (counted in
// Hidden) and sorting the rest biggest first (unpriced last).
func New(version, account string, at time.Time, regions []string, findings []checks.Finding, skipped []inventory.Skip, minUSD float64) *Report {
	findings = adjustSpotOverlap(findings, minUSD)
	findings = adjustOffHoursOverlap(findings, minUSD)
	findings = adjustDataTransferCovered(findings, regions, minUSD)
	var kept []checks.Finding
	var total float64
	var hidden *Hidden
	for i := range findings {
		findings[i].ID = FindingID(account, findings[i])
	}
	under := underMin(findings, minUSD)
	for _, f := range findings {
		if under(f) {
			if hidden == nil {
				hidden = &Hidden{MinUSD: minUSD}
			}
			hidden.add(f)
			continue
		}
		kept = append(kept, f)
		if f.Priced {
			total += f.MonthlyUSD
		}
	}
	sort.SliceStable(kept, func(i, j int) bool {
		a, b := kept[i], kept[j]
		if a.Priced != b.Priced {
			return a.Priced
		}
		if a.MonthlyUSD != b.MonthlyUSD {
			return a.MonthlyUSD > b.MonthlyUSD
		}
		if a.Region != b.Region {
			return a.Region < b.Region
		}
		return a.Resource < b.Resource
	})
	sort.Strings(regions)
	sort.SliceStable(skipped, func(i, j int) bool {
		if skipped[i].Region != skipped[j].Region {
			return skipped[i].Region < skipped[j].Region
		}
		return skipped[i].What < skipped[j].What
	})
	if kept == nil {
		kept = []checks.Finding{}
	}
	skipped, blocked, notOffered, regionDenials := splitSkips(regions, skipped)
	if skipped == nil {
		skipped = []inventory.Skip{}
	}
	if blocked == nil {
		blocked = []Blocked{}
	}
	if notOffered == nil {
		notOffered = []NotOffered{}
	}
	if hidden != nil {
		hidden.done()
	}
	return &Report{
		Tool: "costhound", Version: version, Plan: "free", Account: account, ScannedAt: at.UTC(),
		Regions: regions, TotalMonthlyUSD: total, Findings: kept, Skipped: skipped, BlockedRegions: blocked,
		NotOffered: notOffered, regionDenials: regionDenials, PriceNote: PriceNote, Hidden: hidden,
	}
}

// JSON writes the report as indented JSON.
func (r *Report) JSON(w io.Writer) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(r)
}

// Text writes the human report.
func (r *Report) Text(w io.Writer, showFix bool) {
	p := func(format string, a ...any) { fmt.Fprintf(w, format, a...) }

	if banner := IncompleteBanner(r.Incomplete); banner != "" {
		p("%s\n", banner)
	}
	p("costhound %s (%s) · AWS waste report\n", r.Version, r.Plan)
	if len(r.Accounts) > 0 {
		p("Organization %s · %d account(s) · %d region(s) · %s\n\n", r.Account, len(r.Accounts), len(r.Regions), r.ScannedAt.Format("2006-01-02 15:04 UTC"))
	} else {
		p("Account %s · %d region(s) · %s\n\n", r.Account, len(r.Regions), r.ScannedAt.Format("2006-01-02 15:04 UTC"))
	}

	if r.Redaction != nil {
		p("Redacted copy: %s\nSHA-256 of the full report (the file -redact-full saves): %s\n\n", r.Redaction.Note, r.Redaction.Commitment)
	}
	if len(r.Findings) == 0 {
		if line := r.Hidden.Line(); line != "" {
			p("%s\n%s\n\n", r.Hidden.Nothing(), line)
		} else {
			p("No waste found by these checks.\n\n")
		}
	} else {
		p("Estimated waste: %s / month  (about %s / year)\n", Money(r.TotalMonthlyUSD), Money(r.TotalMonthlyUSD*12))
		if len(r.TFStates) > 0 {
			var in, out float64
			for _, f := range r.Findings {
				if f.TFAddress != "" {
					in += f.MonthlyUSD
				} else {
					out += f.MonthlyUSD
				}
			}
			p("In Terraform: %s / month (fix it in code); in none of the %d state file(s) given: %s / month\n", Money(in), len(r.TFStates), Money(out))
		}
		if asked, named, older := Creators(r.Findings); asked > 0 {
			p("Creators (CloudTrail, -creators): asked about %d unowned finding(s): %d named, %d older than its 90 days\n", asked, named, older)
		}
		if n, usd := Unowned(r.Findings); n > 0 {
			p("Unowned: %s / month of it on %d resource(s) with no owner tag: nobody to ask (see By owner)\n", Money(usd), n)
		}
		if line := r.Hidden.Line(); line != "" {
			p("%s\n", line)
		}
		p("\n")
		r.summary(w)
	}
	r.writeUpcoming(w)
	r.writeOptions(w)
	r.writeAccounts(w)
	r.writeDiff(w)
	r.writeLedger(w)

	var priced, unpriced []checks.Finding
	for _, f := range r.Findings {
		if f.Priced {
			priced = append(priced, f)
		} else {
			unpriced = append(unpriced, f)
		}
	}

	if len(priced) > 0 {
		p("Findings, biggest first:\n\n")
		for _, f := range priced {
			p("  %10s/mo  %s%-14s %s%s\n", Money(f.MonthlyUSD), acct(f), f.Region, f.Resource, r.newMark(f))
			p("      %s: %s\n", checks.Title(f.Check), f.Detail)
			if note := ownerNote(f); note != "" {
				p("      %s · confidence %s · %s\n", f.ID, f.Confidence, note)
			} else {
				p("      %s · confidence %s\n", f.ID, f.Confidence)
			}
			if showFix {
				writeFix(w, f.Fix)
			}
			p("\n")
		}
	}

	if len(unpriced) > 0 {
		p("Not priced, worth a look:\n\n")
		for _, f := range unpriced {
			p("  %s%-14s %s%s\n", acct(f), f.Region, f.Resource, r.newMark(f))
			p("      %s: %s\n", checks.Title(f.Check), f.Detail)
			if note := ownerNote(f); note != "" {
				p("      %s\n", note)
			}
			if showFix {
				writeFix(w, f.Fix)
			}
			p("\n")
		}
	}

	r.writeAcks(w)
	blocked := r.blockedForDisplay()
	writeSkips(w, r.Regions, r.skipsToList(), blocked)
	if len(blocked) > 0 {
		writeBlocked(w, blocked)
	}

	r.writeRun(w)
	if r.Plan == "free" {
		writeFreeUpsell(w, r)
	} else if len(r.Findings) > 0 {
		p("Fix scripts to review and run, with a backup where AWS allows one, and a rollback: costhound plan -out <new folder>\n\n")
	}

	note := r.PriceNote
	if note == "" {
		note = PriceNote
	}
	p("%s\n%s\n", note, SafetyNote)
}

func (r *Report) summary(w io.Writer) {
	type row struct {
		n      int
		usd    float64
		priced bool
	}
	rows := map[string]*row{}
	var order []string
	for _, c := range checks.All {
		order = append(order, c.ID)
	}
	for _, f := range r.Findings {
		x, ok := rows[f.Check]
		if !ok {
			x = &row{}
			rows[f.Check] = x
		}
		x.n++
		x.usd += f.MonthlyUSD
		x.priced = x.priced || f.Priced
	}
	width := 46 // the title column grows to the longest title shown
	for id := range rows {
		width = max(width, len(checks.Title(id)))
	}
	fmt.Fprintf(w, "By check:\n")
	for _, id := range order {
		x, ok := rows[id]
		if !ok {
			continue
		}
		amount := "not priced"
		if x.priced {
			amount = Money(x.usd) + "/mo"
		}
		fmt.Fprintf(w, "  %-*s %4d  %14s\n", width, checks.Title(id), x.n, amount)
	}
	fmt.Fprintln(w)
	if owners := ByOwner(r.Findings); len(owners) > 0 {
		fmt.Fprintf(w, "By owner:\n")
		const most = 15
		for i, o := range owners {
			if i == most {
				var n int
				var usd float64
				for _, x := range owners[most:] {
					n += x.Findings
					usd += x.MonthlyUSD
				}
				fmt.Fprintf(w, "  %-46s %4d  %14s\n", fmt.Sprintf("%d more owner(s)", len(owners)-most), n, Money(usd)+"/mo")
				break
			}
			amount := "not priced"
			if o.Priced {
				amount = Money(o.MonthlyUSD) + "/mo"
			}
			fmt.Fprintf(w, "  %-46s %4d  %14s\n", o.Owner, o.Findings, amount)
		}
		fmt.Fprintln(w)
	}
}

func writeFix(w io.Writer, fix []string) {
	for i, line := range fix {
		if i == maxFixLines {
			fmt.Fprintf(w, "      ... and %d more (run with -json for all of them)\n", len(fix)-maxFixLines)
			break
		}
		prefix := "      fix: "
		if i > 0 {
			prefix = "           "
		}
		fmt.Fprintf(w, "%s%s\n", prefix, line)
	}
}

// Money formats dollars with thousands separators: 1234.5 -> "$1,234.50".
func Money(v float64) string {
	neg := v < 0
	if neg {
		v = -v
	}
	s := fmt.Sprintf("%.2f", v)
	whole, frac, _ := strings.Cut(s, ".")
	var b strings.Builder
	for i, c := range whole {
		if i > 0 && (len(whole)-i)%3 == 0 {
			b.WriteByte(',')
		}
		b.WriteRune(c)
	}
	out := "$" + b.String() + "." + frac
	if neg {
		out = "-" + out
	}
	return out
}

func (r *Report) newMark(f checks.Finding) string {
	if r.IsNew(f) {
		return "  [new]"
	}
	return ""
}

// acct prefixes a finding's account in Organization reports.
func acct(f checks.Finding) string {
	if f.Account == "" {
		return ""
	}
	return f.Account + "  "
}

const ecsScaleInCheck = "ecs-cluster-overprovisioned"
const eksNodeGroupScaleInCheck = "eks-nodegroup-underused"

type EKSNodeGroupLists map[string]map[string]EKSNodeGroupObservation

// S3BucketTiering is a bucket's state for the s3-cold-standard-bucket ledger.
// A bucket missing from its region's map was deleted.
type S3BucketTiering struct {
	TieredBytes     bool `json:"tiered_bytes,omitempty"`      // Intelligent-Tiering bytes measured
	ITLifecycleRule bool `json:"it_lifecycle_rule,omitempty"` // an enabled whole-bucket rule moves current versions to INTELLIGENT_TIERING
	NoStandardBytes bool `json:"no_standard_bytes,omitempty"` // Standard-class storage is below the large-bucket threshold
	OtherLifecycle  bool `json:"other_lifecycle,omitempty"`   // another transition or expiry is active (not whole-bucket IT)
}

// NATShareAssets lists the gateways and addresses still incurring charges.
type NATShareAssets struct {
	Gateways    map[string]bool
	Allocations map[string]bool
}

type EKSNodeGroupObservation struct {
	ARN         string `json:"arn,omitempty"`
	DesiredSize *int32 `json:"desired_size,omitempty"`
}

// FindingID is a finding's stable ID: the same resource with the same problem
// gets the same ID in every run, so it can be acknowledged in .costhound.yaml.
func FindingID(account string, f checks.Finding) string {
	key := account + "|" + f.Check + "|" + f.Region + "|" + keyOf(f)
	switch f.Check {
	case "opensearch-oversized":
		// Each successive downsize is a different repair on the same domain.
		key += "|" + f.Facts["instance_type"] + "|" + f.Facts["nodes"]
	case "redshift-oversized":
		// The same for a cluster: its node type and count when reported.
		key += "|" + f.Facts["node_type"] + "|" + f.Facts["nodes"]
	case "rds-oversized":
		key += "|" + f.Facts["class"]
	case ecsScaleInCheck:
		key += "|" + f.Facts["instances"]
	case eksNodeGroupScaleInCheck:
		key += "|" + f.Facts["desired_size"]
	case "azure-oversized-flexible-server", "azure-oversized-redis", "azure-oversized-sql-dtu":
		// A further downsize on the same server is a separate repair.
		key += "|" + strings.ToLower(f.Facts["sku"])
	case "azure-oversized-vmss", "azure-amd-sibling-vmss":
		// Same one-step shape: S3→S2 then S2→S1 must not share an ID.
		key += "|" + strings.ToLower(f.Facts["size"])
	}
	sum := sha256.Sum256([]byte(key))
	return "ch_" + hex.EncodeToString(sum[:])[:10]
}

// Acknowledged is a finding a team decided to keep, with why.
type Acknowledged struct {
	checks.Finding
	Reason string `json:"ack_reason,omitempty"`
	Owner  string `json:"ack_owner,omitempty"`
	Until  string `json:"ack_until,omitempty"`
}

// AckRule describes a .costhound.yaml rule in the report.
type AckRule struct {
	ID       string `json:"id,omitempty"`
	Check    string `json:"check,omitempty"`
	Resource string `json:"resource,omitempty"`
	Account  string `json:"account,omitempty"`
	Region   string `json:"region,omitempty"`
	Reason   string `json:"reason,omitempty"`
	Owner    string `json:"owner,omitempty"`
	Until    string `json:"until,omitempty"`
}

func (a AckRule) String() string {
	what := a.ID
	if what == "" {
		what = a.Check
		if a.Resource != "" {
			what += " " + a.Resource
		}
	}
	if a.Until != "" {
		what += " (until " + a.Until + ")"
	}
	return what
}

func (r *Report) writeAcks(w io.Writer) {
	if len(r.Acknowledged) > 0 {
		sum := 0.0
		for _, a := range r.Acknowledged {
			if a.Priced {
				sum += a.MonthlyUSD
			}
		}
		fmt.Fprintf(w, "Acknowledged in %s, not in the total: %d finding(s), %s/mo\n", r.IgnoreFile, len(r.Acknowledged), Money(sum))
		for i, a := range r.Acknowledged {
			if i == 5 {
				fmt.Fprintf(w, "  ... and %d more (-json lists all)\n", len(r.Acknowledged)-5)
				break
			}
			who := ""
			if a.Owner != "" {
				who = ", " + a.Owner
			}
			if a.Until != "" {
				who += ", until " + a.Until
			}
			fmt.Fprintf(w, "  %s  %s %s: %s%s\n", a.ID, a.Region, a.Resource, orNone(a.Reason), who)
		}
		fmt.Fprintln(w)
	}
	if len(r.ExpiredAcks) > 0 {
		fmt.Fprintf(w, "Acknowledgements that expired (their findings are back in the list):\n")
		for _, a := range r.ExpiredAcks {
			fmt.Fprintf(w, "  %s\n", a)
		}
		fmt.Fprintln(w)
	}
	if len(r.UnusedRules) > 0 {
		fmt.Fprintf(w, "Rules in %s that matched nothing (resource gone? remove them):\n", r.IgnoreFile)
		for _, a := range r.UnusedRules {
			fmt.Fprintf(w, "  %s\n", a)
		}
		fmt.Fprintln(w)
	}
}

func orNone(s string) string {
	if s == "" {
		return "no reason given"
	}
	return s
}

// PriceNoteFor describes where a run's prices came from (region -> source).
// Free runs (no sources) keep the built-in note.
func PriceNoteFor(sources map[string]string) string {
	if len(sources) == 0 {
		return PriceNote + " costhound Pro uses each region's own list prices from the AWS Price List."
	}
	var builtin []string
	fetched := ""
	for region, src := range sources {
		if strings.HasPrefix(src, "AWS Price List") {
			fetched = src
		} else {
			builtin = append(builtin, region)
		}
	}
	sort.Strings(builtin)
	switch {
	case len(builtin) == 0:
		return "Prices are each region's on-demand prices from the " + fetched + "; Cost Optimization Hub findings use AWS's own estimate."
	case fetched == "":
		return PriceNote + " (The AWS Price List couldn't be read, so the built-in prices were used.)"
	default:
		return "Prices are each region's on-demand prices from the " + fetched + ", except " + strings.Join(builtin, ", ") + " (built-in us-east-1 list prices)."
	}
}

const spotProdLBCheck = "spot-candidate-prod-lb"

// adjustOffHoursOverlap: an EC2 instance a schedule stops may also get a
// cheaper type or Spot from another finding (ec2-graviton, old-instance-type,
// ec2-sqlserver-overprovisioned, Compute Optimizer, or either Spot candidate check).
// Both at once save the type change on every hour and the schedule only the
// cheaper hour on the stopped ones, so the off-hours saving drops by the
// largest such saving x saved hours / 168 (the stopped share of the month).
// An RDS instance or Aurora cluster member a schedule stops may also get a
// cheaper class, and an ECS service may get a cheaper Fargate task.
func adjustOffHoursOverlap(findings []checks.Finding, minUSD float64) []checks.Finding {
	if !checks.BuildHasPro {
		return findings
	}
	type instance struct{ account, region, id string }
	other := map[instance]float64{}
	dbOther := map[instance]float64{}
	ecsOther := map[instance]float64{}
	hidden := underMin(findings, minUSD)
	for _, f := range findings {
		if !f.Priced || hidden(f) {
			continue
		}
		switch {
		case f.Check == "fargate-oversized", f.Check == "fargate-x86":
			if arn := f.Facts["arn"]; arn != "" {
				k := instance{f.Account, f.Region, arn}
				ecsOther[k] = max(ecsOther[k], f.MonthlyUSD)
			}
		case f.Check == spotProdLBCheck:
			// This map covers every possible replacement. Count only the
			// group estimate below, never the sum of all potential members.
			continue
		case f.Check == "ec2-graviton", checks.IsSpotCandidate(f.Check), f.Check == "old-instance-type", f.Check == "ec2-sqlserver-overprovisioned",
			f.Check == "compute-optimizer" && f.Facts["resource_type"] == "Ec2Instance":
			for id, monthly := range f.EC2MemberSavings {
				k := instance{f.Account, f.Region, id}
				other[k] = max(other[k], monthly)
			}
			if id, _, _ := strings.Cut(f.Resource, " "); len(f.EC2MemberSavings) == 0 && strings.HasPrefix(id, "i-") {
				k := instance{f.Account, f.Region, id}
				other[k] = max(other[k], f.MonthlyUSD)
			}
		case f.Check == "rds-oversized", f.Check == "rds-graviton", f.Check == "rds-old-class":
			id := f.Facts["db_instance"]
			if id == "" {
				id, _, _ = strings.Cut(f.Resource, " ")
			}
			if id != "" {
				k := instance{f.Account, f.Region, id}
				dbOther[k] = max(dbOther[k], f.MonthlyUSD)
			}
		}
	}
	type groupKey struct{ account, region, group string }
	groupOther := map[groupKey]float64{}
	for _, f := range findings {
		if !f.Priced || hidden(f) || !checks.IsSpotCandidate(f.Check) || f.Facts["kind"] != "asg" {
			continue
		}
		if g := f.Facts["group"]; g != "" {
			k := groupKey{f.Account, f.Region, g}
			groupOther[k] = max(groupOther[k], f.MonthlyUSD)
		}
	}
	if len(other) == 0 && len(groupOther) == 0 && len(dbOther) == 0 && len(ecsOther) == 0 {
		return findings
	}
	for i := range findings {
		f := &findings[i]
		if f.Check != "off-hours" || !f.Priced {
			continue
		}
		saved, err := strconv.Atoi(f.Facts["saved_hours"])
		if err != nil {
			continue
		}
		switch f.Facts["kind"] {
		case "ecs":
			o := ecsOther[instance{f.Account, f.Region, f.Facts["arn"]}]
			if o <= 0 {
				continue
			}
			overlap := min(f.MonthlyUSD, o*float64(saved)/168)
			f.MonthlyUSD -= overlap
			f.Evidence = append(f.Evidence, fmt.Sprintf("Another finding lowers this service's Fargate task cost: this report counts %s/mo for the schedule after %s/mo already saved in the stopped hours.", Money(f.MonthlyUSD), Money(overlap)))
		case "ec2":
			o := other[instance{f.Account, f.Region, f.Facts["instance"]}]
			if o <= 0 {
				continue
			}
			overlap := min(f.MonthlyUSD, o*float64(saved)/168)
			f.MonthlyUSD -= overlap
			f.Evidence = append(f.Evidence, fmt.Sprintf("Another finding changes this instance's type or moves it to Spot: this report counts %s/mo for the schedule, after the %s/mo that change already saves in the stopped hours.", Money(f.MonthlyUSD), Money(overlap)))
		case "asg":
			// The group's spot saving, or what the type changes save on its
			// members, whichever is larger.
			var members float64
			for _, id := range f.Members {
				members += other[instance{f.Account, f.Region, id}]
			}
			o := max(groupOther[groupKey{f.Account, f.Region, f.Facts["group"]}], members)
			if o <= 0 {
				continue
			}
			overlap := min(f.MonthlyUSD, o*float64(saved)/168)
			f.MonthlyUSD -= overlap
			f.Evidence = append(f.Evidence, fmt.Sprintf("Another finding changes this group's instances or moves them to Spot: this report counts %s/mo for the schedule, after the %s/mo that change already saves in the stopped hours.", Money(f.MonthlyUSD), Money(overlap)))
		case "rds":
			o := dbOther[instance{f.Account, f.Region, f.Facts["db_instance"]}]
			if o <= 0 {
				o = dbOther[instance{f.Account, f.Region, f.Resource}]
			}
			if o <= 0 {
				continue
			}
			overlap := min(f.MonthlyUSD, o*float64(saved)/168)
			f.MonthlyUSD -= overlap
			f.Evidence = append(f.Evidence, fmt.Sprintf("Another finding changes this database's class: this report counts %s/mo for the schedule, after the %s/mo that change already saves in the stopped hours.", Money(f.MonthlyUSD), Money(overlap)))
		case "aurora":
			var members float64
			for _, id := range f.Members {
				members += dbOther[instance{f.Account, f.Region, id}]
			}
			if members <= 0 {
				continue
			}
			overlap := min(f.MonthlyUSD, members*float64(saved)/168)
			f.MonthlyUSD -= overlap
			f.Evidence = append(f.Evidence, fmt.Sprintf("Another finding changes a member's class: this report counts %s/mo for the schedule, after the %s/mo that change already saves in the stopped hours.", Money(f.MonthlyUSD), Money(overlap)))
		}
	}
	return findings
}

// adjustSpotOverlap prices type changes and Spot on the capacity a priced
// scale-in keeps. Spot counts only savings beyond the type change.
func adjustSpotOverlap(findings []checks.Finding, minUSD float64) []checks.Finding {
	if !checks.BuildHasPro {
		return findings
	}
	type member struct{ account, region, id string }
	removed := map[member]float64{}
	hidden := underMin(findings, minUSD)
	for _, f := range findings {
		if !f.Priced || hidden(f) {
			continue
		}
		if f.Check == "idle-ec2" {
			if id := f.Facts["instance"]; id != "" {
				removed[member{f.Account, f.Region, id}] = 1
			}
		}
		if share := f.EC2ScaleInShare; share > 0 {
			for _, id := range f.Members {
				m := member{f.Account, f.Region, id}
				removed[m] = max(removed[m], share)
			}
		}
	}
	// Type-change savings Spot must not double-count (Graviton or a newer
	// x86 generation on the same members).
	typeChange := map[member]float64{}
	for i := range findings {
		f := &findings[i]
		if f.Check != "ec2-graviton" || !f.Priced || hidden(*f) {
			continue
		}
		savings := f.EC2MemberSavings
		if id := f.Facts["instance"]; len(savings) == 0 && id != "" && removed[member{f.Account, f.Region, id}] > 0 {
			savings = map[string]float64{id: f.MonthlyUSD}
		}
		if len(removed) > 0 {
			var adjusted map[string]float64
			var scaledIn float64
			for _, id := range slices.Sorted(maps.Keys(savings)) {
				monthly := savings[id]
				m := member{f.Account, f.Region, id}
				if overlap := monthly * removed[m]; overlap > 0 {
					if adjusted == nil {
						adjusted = maps.Clone(savings)
					}
					adjusted[id] = monthly - overlap
					scaledIn += overlap
				}
			}
			if adjusted != nil {
				f.EC2MemberSavings = adjusted
				f.MonthlyUSD = max(0, f.MonthlyUSD-scaledIn)
				f.Evidence = append(f.Evidence, fmt.Sprintf("Cluster scale-in already counts the capacity that would be removed. The Graviton estimate excludes %s/mo for that capacity.", Money(scaledIn)))
			}
		}
		if !hidden(*f) {
			for id, monthly := range f.EC2MemberSavings {
				typeChange[member{f.Account, f.Region, id}] = max(typeChange[member{f.Account, f.Region, id}], monthly)
			}
		}
	}
	for i := range findings {
		f := &findings[i]
		if f.Check != "old-instance-type" || !f.Priced || hidden(*f) {
			continue
		}
		if id := f.Facts["instance"]; id != "" {
			m := member{f.Account, f.Region, id}
			if overlap := f.MonthlyUSD * removed[m]; overlap > 0 {
				f.MonthlyUSD = max(0, f.MonthlyUSD-overlap)
				f.Evidence = append(f.Evidence, fmt.Sprintf("Cluster scale-in already counts the capacity that would be removed. The generation upgrade estimate excludes %s/mo for that capacity.", Money(overlap)))
			}
			if !hidden(*f) {
				typeChange[m] = max(typeChange[m], f.MonthlyUSD)
			}
		}
	}
	if len(typeChange) == 0 && len(removed) == 0 {
		return findings
	}
	for i := range findings {
		f := &findings[i]
		if !checks.IsSpotCandidate(f.Check) || !f.Priced {
			continue
		}
		var scaledIn, typeOverlap float64
		ids := f.Members
		if len(ids) == 0 {
			if id := f.Facts["instance"]; id != "" {
				ids = []string{id}
			} else if id, _, _ := strings.Cut(f.Resource, " "); strings.HasPrefix(id, "i-") {
				ids = []string{id}
			}
		}
		// Auto Scaling can replace any member. Rank the combined overlap
		// so an idle instance and a type change compete for the same slots.
		type overlap struct{ removed, changed float64 }
		var candidates []overlap
		eligible := len(ids)
		if f.Check == spotProdLBCheck {
			eligible, _ = strconv.Atoi(f.Facts["eligible_count"])
			if eligible <= 0 {
				eligible = len(f.EC2MemberSavings)
			}
		}
		for _, id := range ids {
			m := member{f.Account, f.Region, id}
			spot, known := f.EC2MemberSavings[id]
			if spot == 0 && len(f.Members) == 0 {
				spot = f.MonthlyUSD
			} else if !known && f.Check == spotProdLBCheck && eligible > 0 {
				// A sparse estimate only recorded the originally selected IDs.
				spot = f.MonthlyUSD / float64(eligible)
			}
			removedUSD := spot * removed[m]
			changedUSD := min(spot-removedUSD, typeChange[m])
			if f.Check == spotProdLBCheck {
				if removedUSD+changedUSD > 0 {
					candidates = append(candidates, overlap{removedUSD, changedUSD})
				}
				continue
			}
			scaledIn += removedUSD
			typeOverlap += changedUSD
		}
		if len(candidates) > 0 {
			slices.SortFunc(candidates, func(a, b overlap) int {
				return cmp.Compare(b.removed+b.changed, a.removed+a.changed)
			})
			for _, c := range candidates[:min(eligible, len(candidates))] {
				scaledIn += c.removed
				typeOverlap += c.changed
			}
			scaledIn = min(scaledIn, f.MonthlyUSD)
			typeOverlap = min(typeOverlap, f.MonthlyUSD-scaledIn)
		}
		f.MonthlyUSD = max(0, f.MonthlyUSD-scaledIn-typeOverlap)
		if scaledIn > 0 {
			f.Evidence = append(f.Evidence, fmt.Sprintf("An idle instance or cluster scale-in already counts the capacity that would be removed. The Spot estimate excludes %s/mo for that capacity.", Money(scaledIn)))
		}
		if typeOverlap > 0 {
			f.Evidence = append(f.Evidence, fmt.Sprintf("This report counts only %s/mo of Spot savings beyond the %s/mo already counted by a type-change finding on the same instances.", Money(f.MonthlyUSD), Money(typeOverlap)))
		}
	}
	return findings
}

// OffHoursASGState is one Auto Scaling group as a scan listed it.
type OffHoursASGState struct {
	Scheduled bool `json:"scheduled,omitempty"`       // a recurring scheduled action
	Stops     bool `json:"stops_off_hours,omitempty"` // now stops in its idle hours by another scheduler (checks.OffHoursASGStops)
	NonProd   bool `json:"non_prod,omitempty"`        // a non-production tag
}

// OffHoursECSState is one ECS service as a scan listed it.
type OffHoursECSState struct {
	Stop    bool `json:"stop,omitempty"`     // a recurring scale-to-zero action
	NonProd bool `json:"non_prod,omitempty"` // a non-production tag
}

// OffHoursEC2State is one EC2 instance as a scan listed it.
type OffHoursEC2State struct {
	Stopped bool `json:"stopped,omitempty"`  // state stopped (the schedule's effect)
	NonProd bool `json:"non_prod,omitempty"` // a non-production tag
}

// OffHoursDBState is one RDS instance, Aurora cluster or Redshift warehouse
// as a scan listed it for off-hours (non-production tag only: a stop or
// schedule is judged from metrics / newlyScheduled, as before).
type OffHoursDBState struct {
	NonProd bool `json:"non_prod,omitempty"` // a non-production tag
}

// RDSDeployment is one DB instance as a scan listed it.
type RDSDeployment struct {
	Available bool   `json:"available,omitempty"` // status "available"
	MultiAZ   bool   `json:"multi_az,omitempty"`
	Storage   string `json:"storage,omitempty"` // lower case: gp2, gp3, io1, io2, standard
}
