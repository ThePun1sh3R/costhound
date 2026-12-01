package report

import (
	"fmt"
	"io"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// RunInfo is what one run did in AWS: every call it made (costhound refuses
// writes and secret reads before they are sent), as whom, and when. Its user
// agent names the run, so the account's own CloudTrail can confirm it.
type RunInfo struct {
	ID        string        `json:"id"`
	UserAgent string        `json:"user_agent"`
	Caller    string        `json:"caller,omitempty"`
	Started   time.Time     `json:"started"`
	Finished  time.Time     `json:"finished"`
	Calls     []runlog.Call `json:"calls"`

	CallerAccount string                                         `json:"-"`
	RegionalCalls map[runlog.AccountRegion]runlog.RegionActivity `json:"-"`
}

// RedactInfo marks a copy made for sharing outside the account (-redact).
type RedactInfo struct {
	// Commitment is the SHA-256 of the full report's JSON bytes as written by -redact-full.
	Commitment string `json:"commitment"`
	Note       string `json:"note"`
}

// Totals counts the calls by outcome.
func (ri *RunInfo) Totals() (all, denied, refused int) {
	for _, c := range ri.Calls {
		all += c.Count
		switch c.Outcome {
		case "denied":
			denied += c.Count
		case "refused":
			refused += c.Count
		}
	}
	return all, denied, refused
}

// DeniedInBlocked counts regional denials for each blocked account and region.
func (ri *RunInfo) DeniedInBlocked(blocked []Blocked) int {
	if ri == nil || len(blocked) == 0 {
		return 0
	}
	n := 0
	exact := blockedSet(blocked)
	if ri.RegionalCalls != nil {
		for key := range exact {
			account, region := splitAccountRegion(key, ri.CallerAccount)
			if !isGlobalRegion(region) {
				n += ri.RegionalCalls[runlog.AccountRegion{Account: account, Region: region}].Denied
			}
		}
		return n
	}
	// Older reports only record the endpoint region, with no account scope.
	for _, c := range ri.Calls {
		if c.Outcome == "denied" && !isGlobalRegion(c.Region) && exact[c.Region] {
			n += c.Count
		}
	}
	return n
}

// CloudTrailCheck is a command that lists this run's write events in one
// region: it should print [] (CloudTrail keeps 90 days of event history).
func (ri *RunInfo) CloudTrailCheck(region string) string {
	return fmt.Sprintf("aws cloudtrail lookup-events --region %s --start-time %s --end-time %s "+
		"--lookup-attributes AttributeKey=ReadOnly,AttributeValue=false --query \"Events[?contains(CloudTrailEvent, '%s')]\"",
		region, ri.Started.Add(-time.Minute).UTC().Format(time.RFC3339), ri.Finished.Add(time.Minute).UTC().Format(time.RFC3339), ri.UserAgent)
}

// CloudTrailRegion picks a requested region the caller reached in this run.
func (r *Report) CloudTrailRegion() string {
	b := blockedSet(r.blockedForDisplay())
	if ri := r.Run; ri != nil && ri.RegionalCalls != nil {
		for _, region := range r.Regions {
			if b[region] || b[ri.CallerAccount+"/"+region] {
				continue
			}
			if ri.RegionalCalls[runlog.AccountRegion{Account: ri.CallerAccount, Region: region}].Succeeded {
				return region
			}
		}
		return ""
	}
	for _, reg := range r.Regions {
		if isGlobalRegion(reg) || b[reg] {
			continue
		}
		return reg
	}
	return ""
}

func (r *Report) writeRun(w io.Writer) {
	ri := r.Run
	if ri == nil {
		return
	}
	all, denied, refused := ri.Totals()
	fmt.Fprintf(w, "This run (%s): %d read-only AWS calls", ri.ID, all-refused)
	if denied > 0 {
		fmt.Fprintf(w, ", %d of them denied", denied)
		if n := ri.DeniedInBlocked(r.blockedForDisplay()); n > 0 {
			fmt.Fprintf(w, " (%d in blocked regions)", n)
		}
	}
	fmt.Fprintln(w, ". costhound refuses any call that could change something, or that returns secret values or data.")
	if refused > 0 {
		fmt.Fprintf(w, "  %d call(s) refused before they were sent: see \"run\" in -json.\n", refused)
	}
	if len(r.Regions) > 0 || ri.RegionalCalls != nil {
		if reg := r.CloudTrailRegion(); reg != "" {
			fmt.Fprintf(w, "  Check it in CloudTrail, region by region (expect []):\n  %s\n", ri.CloudTrailCheck(reg))
		} else {
			fmt.Fprintf(w, "  No region was reachable to check in CloudTrail.\n")
		}
	}
	fmt.Fprintln(w)
}
