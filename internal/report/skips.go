package report

import (
	"context"
	"fmt"
	"io"
	"slices"
	"sort"
	"strings"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// Blocked records calls denied in one region that worked in another.
type Blocked struct {
	Region string   `json:"region"`
	Calls  []string `json:"calls"`

	// partial marks per-call denials that do not establish a region restriction
	// for display. Older reports only recorded the region and its calls.
	partial bool
}

// NotOffered is a region where some services have no regional endpoint (DNS
// NXDOMAIN on the service host) while other AWS calls in that region still
// worked. Those are not permission or network failures: AWS simply doesn't
// offer the service there.
type NotOffered struct {
	Region   string   `json:"region"`
	Services []string `json:"services"`
	// Ops are the failed calls behind Services. They stay out of the JSON but
	// keep the savings ledger treating these checks as unread here, so a DNS
	// hiccup on one endpoint can never book a fake fix.
	Ops []string `json:"-"`
}

// SkipRow is one grouped line in the human "Couldn't check" section (text and
// HTML). JSON keeps the raw per-call skips; this is presentation only.
type SkipRow struct {
	What       string `json:"what"`
	Reason     string `json:"reason"`
	Where      string `json:"where"`
	Resource   string `json:"resource,omitempty"`
	PolicyFile string `json:"policy_file,omitempty"`
}

// AccessDeniedBlock is one or more access-denied APIs in the same region(s), shown
// as one compact summary instead of a row per API.
type AccessDeniedBlock struct {
	Where      string   `json:"where"`
	Services   []string `json:"services"` // API prefixes before ':', sorted, deduped
	Count      int      `json:"count"`
	Actions    []string `json:"actions,omitempty"` // full API names (policy hints + HTML summary)
	PolicyHint string   `json:"policy_hint,omitempty"`
}

// maxSkipRows caps the terminal list. Access denials can exceed it.
const maxSkipRows = 12

// skipTerminalWidth wraps the compact service list to this many columns.
const skipTerminalWidth = 80

const accessDeniedCompactReason = "access denied (your role or the account's plan doesn't allow them)"

// deniedCodes are the error codes AWS uses for "not allowed", per API family.
// Used by splitSkips for region-restriction detection (JSON shape). Presentation
// maps a slightly wider set via accessDeniedDisplay.
var deniedCodes = map[string]bool{
	"AccessDenied":          true, // ELB, most query APIs
	"AccessDeniedException": true, // JSON APIs (logs, ...)
	"UnauthorizedOperation": true, // EC2
}

// accessDeniedDisplay are denial codes shown as a plain phrase in the human
// report. Broader than deniedCodes on purpose (NotAuthorizedException) without
// changing which skips move into blocked_regions in JSON.
var accessDeniedDisplay = map[string]bool{
	"AccessDenied":           true,
	"AccessDeniedException":  true,
	"NotAuthorizedException": true,
	"UnauthorizedOperation":  true,
}

const accessDeniedReason = "access denied (role or account plan)"

// isAccessDeniedReason reports a presentable reason that is (or ends in) the
// plain access-denied phrase, including "reservation list unreadable: …".
func isAccessDeniedReason(reason string) bool {
	return reason == accessDeniedReason || strings.Contains(reason, accessDeniedReason)
}

// servicePrefix is the API id before ':' ("ce:GetReservationUtilization" → "ce").
func servicePrefix(what string) string {
	svc, _, ok := strings.Cut(what, ":")
	if !ok || svc == "" {
		return what
	}
	return svc
}

// IsDeniedCode reports whether code is an AWS permission denial, as used in
// skip handling (same set as splitSkips).
func IsDeniedCode(code string) bool {
	return deniedCodes[code]
}

// alwaysCalled are free-plan EC2 reads Load always makes in every region. If
// any of them is missing from that region's skips, the call succeeded and the
// region was reached — even when the account is empty and there are no findings.
var alwaysCalled = inventory.BaselineEC2Calls

func isBaselineEC2Call(call string) bool {
	for _, c := range alwaysCalled {
		if c == call {
			return true
		}
	}
	return false
}

// FullyBlockedRegions are regions whose baseline EC2 probes were all denied
// while EC2 worked in at least one other region of the same account. The scan
// uses this before fanning out so blocked regions get no further calls.
func FullyBlockedRegions(regions []string, skipped []inventory.Skip) []string {
	_, blocked, _, _ := splitSkips(regions, skipped)
	out := make([]string, 0, len(blocked))
	for _, b := range blocked {
		if !b.partial {
			out = append(out, b.Region)
		}
	}
	return out
}

// splitSkips keeps the per-call classification used by JSON and the ledger:
// a denial is a region restriction if the same call worked in another region.
// The human report keeps those denials visible unless every baseline EC2
// probe was denied in the region and EC2 worked elsewhere in this account.
func splitSkips(regions []string, skipped []inventory.Skip) (real []inventory.Skip, blocked []Blocked, notOffered []NotOffered, regionDenials []inventory.Skip) {
	failedIn := map[string]map[string]bool{} // call -> regions where it failed
	aborted := map[string]bool{}
	for _, s := range skipped {
		if s.What == inventory.RegionScanError {
			aborted[s.Region] = true
		}
		if failedIn[s.What] == nil {
			failedIn[s.What] = map[string]bool{}
		}
		failedIn[s.What][s.Region] = true
	}

	byRegion := map[string][]inventory.Skip{}
	var order []string
	for _, s := range skipped {
		if _, ok := byRegion[s.Region]; !ok {
			order = append(order, s.Region)
		}
		byRegion[s.Region] = append(byRegion[s.Region], s)
	}

	// Load always attempts the baseline EC2 reads. A missing skip means
	// success. A recorded failure can be a denial or another error.
	reached := map[string]bool{}
	allBaselineDenied := map[string]bool{}
	for region, list := range byRegion {
		if isGlobalRegion(region) {
			continue
		}
		failed := map[string]bool{}
		for _, s := range list {
			denied, recorded := failed[s.What]
			failed[s.What] = deniedCodes[s.Error] && (!recorded || denied)
		}
		allDenied := true
		for _, c := range alwaysCalled {
			denied, recorded := failed[c]
			reached[region] = reached[region] || !recorded
			allDenied = allDenied && denied
		}
		allBaselineDenied[region] = allDenied
	}
	var ec2Worked bool
	for _, region := range regions {
		if !aborted[region] && !isGlobalRegion(region) && (len(byRegion[region]) == 0 || reached[region]) {
			ec2Worked = true
			break
		}
	}
	// When EC2 worked somewhere, fully EC2-blocked regions were skipped up front
	// and other APIs were not attempted there: do not treat that omission as
	// success. When EC2 worked nowhere, every region was still scanned, so the
	// usual per-call comparison applies.
	worksSomewhere := func(call string) bool {
		for _, r := range regions {
			if aborted[r] || isGlobalRegion(r) {
				continue
			}
			if ec2Worked && allBaselineDenied[r] && !isBaselineEC2Call(call) {
				continue
			}
			if !failedIn[call][r] {
				return true
			}
		}
		return false
	}

	blockedBy := map[string][]string{}
	offeredBy := map[string]map[string]bool{}
	opsBy := map[string][]string{}
	var offeredOrder []string
	for _, region := range order {
		for _, s := range byRegion[region] {
			if !isGlobalRegion(region) && s.Error == inventory.NoSuchHost && reached[region] {
				if offeredBy[s.Region] == nil {
					offeredBy[s.Region] = map[string]bool{}
					offeredOrder = append(offeredOrder, s.Region)
				}
				offeredBy[s.Region][inventory.ServiceLabel(s.What)] = true
				opsBy[s.Region] = append(opsBy[s.Region], s.What)
				continue
			}
			if !isGlobalRegion(region) && deniedCodes[s.Error] && worksSomewhere(s.What) {
				blockedBy[region] = append(blockedBy[region], s.What)
				regionDenials = append(regionDenials, s)
				continue
			}
			real = append(real, s)
		}
	}
	for r, calls := range blockedBy {
		sort.Strings(calls)
		blocked = append(blocked, Blocked{Region: r, Calls: calls, partial: !allBaselineDenied[r] || !ec2Worked})
	}
	sort.Slice(blocked, func(i, j int) bool { return blocked[i].Region < blocked[j].Region })
	for _, r := range offeredOrder {
		names := make([]string, 0, len(offeredBy[r]))
		for n := range offeredBy[r] {
			names = append(names, n)
		}
		sort.Strings(names)
		notOffered = append(notOffered, NotOffered{Region: r, Services: names, Ops: opsBy[r]})
	}
	sort.Slice(notOffered, func(i, j int) bool { return notOffered[i].Region < notOffered[j].Region })
	return real, blocked, notOffered, regionDenials
}

func (r *Report) blockedForDisplay() []Blocked {
	var blocked []Blocked
	for _, b := range r.BlockedRegions {
		if !b.partial {
			blocked = append(blocked, b)
		}
	}
	return blocked
}

func (r *Report) skipsForDisplay() []inventory.Skip {
	if len(r.regionDenials) == 0 {
		return r.Skipped
	}
	return append(slices.Clone(r.Skipped), r.regionDenials...)
}

// skipsToList are the skips the "Couldn't check" section of the text and
// HTML report lists. After the AWS login expired mid-scan, the reads that
// the stop cancelled are the cut the banner already names, not one row
// each. JSON keeps every skip.
func (r *Report) skipsToList() []inventory.Skip {
	skips := r.skipsForDisplay()
	if r.Incomplete != CutCredentials {
		return skips
	}
	return slices.DeleteFunc(slices.Clone(skips), r.stopCancelled)
}

// stopCancelled reports whether s is a read that the stop cancelled after
// the AWS login expired: part of the cut the banner names, not a skip of
// its own.
func (r *Report) stopCancelled(s inventory.Skip) bool {
	return r.Incomplete == CutCredentials && strings.Contains(s.Error, context.Canceled.Error())
}

// blockedSet maps exact blocked region ids ("eu-west-1" or "account/eu-west-1").
// It does not expand account-prefixed entries to a bare region name: another
// account's denial in the same AWS region must stay visible.
func blockedSet(blocked []Blocked) map[string]bool {
	m := map[string]bool{}
	for _, b := range blocked {
		m[b.Region] = true
	}
	return m
}

func splitAccountRegion(region, defaultAccount string) (account, name string) {
	if account, name, ok := strings.Cut(region, "/"); ok {
		return account, name
	}
	return defaultAccount, region
}

// bareRegion strips a leading "account/" from a skip region.
func bareRegion(region string) string {
	if i := strings.LastIndex(region, "/"); i >= 0 {
		return region[i+1:]
	}
	return region
}

// isGlobalRegion reports a Cost Explorer-style "global" skip region.
func isGlobalRegion(region string) bool {
	b := bareRegion(region)
	return b == "global"
}

// knownRegions lists region names longest-first so "us-east-1" is not eaten by
// a shorter sibling when stripping names from error text.
func knownRegions(regions []string, blocked []Blocked) []string {
	seen := map[string]bool{}
	var out []string
	add := func(r string) {
		r = bareRegion(r)
		if r == "" || r == "global" || seen[r] {
			return
		}
		seen[r] = true
		out = append(out, r)
	}
	for _, r := range regions {
		add(r)
	}
	for _, b := range blocked {
		add(b.Region)
	}
	sort.Slice(out, func(i, j int) bool { return len(out[i]) > len(out[j]) })
	return out
}

// scannedRegions are regions that were not blocked by a region restriction.
// blocked must be an exact-match set from blockedSet.
func scannedRegions(regions []string, blocked map[string]bool) []string {
	var out []string
	for _, r := range regions {
		if isGlobalRegion(r) || blocked[r] {
			continue
		}
		out = append(out, r)
	}
	return out
}

// mentionedRegions returns known region names that appear in err.
func mentionedRegions(err string, known []string) []string {
	var out []string
	for _, r := range known {
		if strings.Contains(err, r) {
			out = append(out, r)
		}
	}
	return out
}

// groupKeyError replaces region names with a placeholder so messages that
// differ only by region collapse into one group.
func groupKeyError(err string, known []string) string {
	out := err
	for _, r := range known {
		out = strings.ReplaceAll(out, r, "{region}")
	}
	out = strings.ReplaceAll(out, " in {region}", "")
	out = strings.ReplaceAll(out, " {region}", "")
	out = strings.ReplaceAll(out, "{region}", "")
	out = strings.Join(strings.Fields(out), " ")
	return out
}

// apiErrorCode is the code in the AWS SDK's "api error <code>: <message>".
func apiErrorCode(text string) (string, bool) {
	_, rest, ok := strings.Cut(text, "api error ")
	if !ok {
		return "", false
	}
	code, _, ok := strings.Cut(rest, ":")
	return strings.TrimSpace(code), ok && code != ""
}

// throttledReason is the phrase for an SDK text whose AWS code is a
// throttle ("..., api error Throttling: Rate exceeded"): its "https
// response error" would otherwise read as a network error.
const throttledReason = "throttled"

// expiredReason is the one row that every read refused because the AWS
// login expired becomes. It also fits a lone refusal at a login's renewal,
// which doesn't stop the scan.
const expiredReason = "credentials refused as expired"

// displayReason turns a raw skip error into the short phrase shown in the
// human report. JSON keeps the original text.
func displayReason(err string) string {
	if accessDeniedDisplay[err] {
		return accessDeniedReason
	}
	if code, ok := apiErrorCode(err); ok && runlog.IsThrottledCode(code) {
		return throttledReason
	}
	lower := strings.ToLower(err)
	switch {
	case err == inventory.NoSuchHost || lower == inventory.NoSuchHost:
		return "network error (no such host)"
	case strings.Contains(lower, "tls handshake timeout"):
		return "network error (TLS handshake timeout)"
	case strings.Contains(lower, "i/o timeout"):
		return "network error (I/O timeout)"
	case strings.Contains(lower, "connection refused"):
		return "network error (connection refused)"
	case strings.Contains(lower, "connection reset"):
		return "network error (connection reset)"
	case strings.HasPrefix(lower, "operation error ") || strings.Contains(lower, "https response error") ||
		strings.Contains(lower, "request send failed"):
		return "network error"
	case err == context.DeadlineExceeded.Error() || err == context.Canceled.Error():
		// A read the deadline stopped before it started (inventory reads
		// items side by side) reads like one it cut off mid-call, whose SDK
		// text is the case above.
		return "network error"
	}
	// "reservation list unreadable: AccessDenied" (after region strip) and
	// similar "…: <code>" forms.
	if i := strings.LastIndex(err, ": "); i >= 0 {
		code := strings.TrimSpace(err[i+2:])
		if accessDeniedDisplay[code] {
			prefix := strings.TrimSpace(err[:i])
			prefix = strings.TrimSuffix(prefix, ":")
			prefix = strings.TrimSpace(prefix)
			if prefix == "" {
				return accessDeniedReason
			}
			return prefix + ": " + accessDeniedReason
		}
	}
	return err
}

// whereLabel collapses a set of regions for one grouped skip row.
func whereLabel(rs []string, scanned []string) string {
	uniq := map[string]bool{}
	var list []string
	for _, r := range rs {
		r = bareRegion(r)
		if r == "" || r == "global" || uniq[r] {
			continue
		}
		uniq[r] = true
		list = append(list, r)
	}
	sort.Strings(list)
	if len(list) == 0 {
		return "global"
	}
	if len(scanned) > 1 && len(list) == len(scanned) {
		all := true
		for _, s := range scanned {
			if !uniq[bareRegion(s)] {
				all = false
				break
			}
		}
		if all {
			return "all scanned regions"
		}
	}
	return strings.Join(list, ", ")
}

// PresentableSkips groups skips for the AWS report's human "Couldn't check" section:
// shortens reasons, collapses region-only message differences, and folds
// per-resource notes of the same check into one row. Every skip whose
// account+region is in the blocked set is hidden (blocked regions absorb all
// reasons). DNS "no such host" that stayed in skipped (unread region / global)
// shows as a network error. The reads refused because the AWS login expired
// are one row, with their count. Does not change the JSON skip list beyond
// what splitSkips already wrote.
func PresentableSkips(regions []string, skipped []inventory.Skip, blocked []Blocked) []SkipRow {
	blockedExact := blockedSet(blocked)
	known := knownRegions(regions, blocked)
	scanned := scannedRegions(regions, blockedExact)

	type key struct {
		what, err string
		resource  bool // true: per-resource notes grouped by what+err only
	}
	where := map[key][]string{}
	resources := map[key][]string{}
	var order []key
	var expired int
	var expiredWhere []string
	for _, s := range skipped {
		if !isGlobalRegion(s.Region) && blockedExact[s.Region] {
			continue
		}
		place := bareRegion(s.Region)
		places := []string{place}
		if runlog.ExpiredCredentialsText(s.Error) {
			expired++
			expiredWhere = append(expiredWhere, place)
			continue
		}
		if isGlobalRegion(s.Region) {
			if named := mentionedRegions(s.Error, known); len(named) > 0 {
				places = named
			}
			// Reservation-list errors come from regional APIs. JSON files
			// them under Cost Explorer's global reporting, so recover the
			// same account's region here. Other global errors stay visible.
			if s.What == "ce:GetReservationUtilization" && strings.HasPrefix(s.Error, "reservation list unreadable in ") {
				account, _ := splitAccountRegion(s.Region, "")
				prefix := ""
				if account != "" {
					prefix = account + "/"
				}
				places = slices.DeleteFunc(places, func(region string) bool { return blockedExact[prefix+region] })
				if len(places) == 0 {
					continue
				}
			}
		}
		gk := groupKeyError(s.Error, known)
		if reason := displayReason(gk); reason == "network error" || reason == throttledReason {
			gk = reason // texts that read the same are one row
		}
		k := key{what: s.What, err: gk, resource: s.Resource != ""}
		if _, ok := where[k]; !ok {
			order = append(order, k)
		}
		if s.Resource != "" {
			resource := s.Resource
			if s.What == "cloudwatch:ContainerInsights" || s.What == "cloudwatch:ECSUtilization" {
				resource = s.Region + "/" + s.Resource
			}
			resources[k] = append(resources[k], resource)
		}
		where[k] = append(where[k], places...)
	}
	sort.SliceStable(order, func(i, j int) bool {
		// Permission / API failures before per-resource notes so the terminal
		// cap cannot hide a missing permission behind cluster notes.
		if order[i].resource != order[j].resource {
			return !order[i].resource
		}
		if order[i].what != order[j].what {
			return order[i].what < order[j].what
		}
		return order[i].err < order[j].err
	})
	out := make([]SkipRow, 0, len(order)+1)
	if expired > 0 {
		what := "1 AWS read"
		if expired > 1 {
			what = fmt.Sprintf("%d AWS reads", expired)
		}
		out = append(out, SkipRow{What: what, Reason: expiredReason, Where: whereLabel(expiredWhere, scanned)})
	}
	for _, k := range order {
		row := SkipRow{
			What:   k.what,
			Reason: displayReason(k.err),
			Where:  whereLabel(where[k], scanned),
		}
		if k.resource {
			row.What, row.Resource = resourceSkipLabel(k.what, resources[k])
		}
		if !k.resource && isAccessDeniedReason(row.Reason) {
			row.PolicyFile = policyFileForAction(k.what)
		}
		out = append(out, row)
	}
	return out
}

// resourceSkipLabel collapses many per-resource notes into one What line.
func resourceSkipLabel(what string, resources []string) (label, resource string) {
	uniq := map[string]bool{}
	for _, r := range resources {
		if r != "" {
			uniq[r] = true
		}
	}
	n := len(uniq)
	if n == 0 {
		return what, ""
	}
	switch what {
	case "cloudwatch:ContainerInsights":
		if n == 1 {
			return "1 EKS cluster", ""
		}
		return fmt.Sprintf("%d EKS clusters", n), ""
	case "cloudwatch:ECSUtilization": // fargate-oversized: no usable CPU or memory peak
		if n == 1 {
			for r := range uniq {
				return "Fargate service", r[strings.LastIndex(r, "ecs-service/")+len("ecs-service/"):]
			}
		}
		return fmt.Sprintf("%d Fargate services", n), ""
	default:
		if n == 1 {
			for r := range uniq {
				return what, r
			}
		}
		return what, fmt.Sprintf("%d resources", n)
	}
}

// CompactAccessDenied pulls access-denied rows that share a region into one
// block each (including a single API). Non-denial rows stay in other for the
// per-API table / terminal lines. Per-resource notes never enter a block.
func CompactAccessDenied(rows []SkipRow) (denied []AccessDeniedBlock, other []SkipRow) {
	type group struct {
		svcs     map[string]bool
		actions  []string
		actionOK map[string]bool
	}
	byWhere := map[string]*group{}
	var order []string
	for _, row := range rows {
		if isResourceNoteRow(row) {
			other = append(other, row)
			continue
		}
		if !isAccessDeniedReason(row.Reason) {
			other = append(other, row)
			continue
		}
		where := row.Where
		g := byWhere[where]
		if g == nil {
			g = &group{svcs: map[string]bool{}, actionOK: map[string]bool{}}
			byWhere[where] = g
			order = append(order, where)
		}
		g.svcs[servicePrefix(row.What)] = true
		if !g.actionOK[row.What] {
			g.actionOK[row.What] = true
			g.actions = append(g.actions, row.What)
		}
	}
	sort.Strings(order)
	for _, where := range order {
		g := byWhere[where]
		svcs := make([]string, 0, len(g.svcs))
		for s := range g.svcs {
			svcs = append(svcs, s)
		}
		sort.Strings(svcs)
		sort.Strings(g.actions)
		denied = append(denied, AccessDeniedBlock{
			Where:      where,
			Services:   svcs,
			Count:      len(svcs),
			Actions:    g.actions,
			PolicyHint: skipPolicyHintForActions(g.actions),
		})
	}
	sort.SliceStable(other, func(i, j int) bool {
		iDenied, jDenied := isAccessDeniedReason(other[i].Reason), isAccessDeniedReason(other[j].Reason)
		if iDenied != jDenied {
			return iDenied
		}
		iRes, jRes := isResourceNoteRow(other[i]), isResourceNoteRow(other[j])
		if iRes != jRes {
			return !iRes
		}
		if other[i].What != other[j].What {
			return other[i].What < other[j].What
		}
		return other[i].Reason < other[j].Reason
	})
	return denied, other
}

func isResourceNoteRow(row SkipRow) bool {
	if row.Resource != "" {
		return true
	}
	return row.What == "1 EKS cluster" || strings.HasSuffix(row.What, " EKS clusters") || strings.HasSuffix(row.What, " Fargate services")
}

// wrapCSV writes items as a comma-separated list indented, wrapped to width.
func wrapCSV(w io.Writer, indent string, items []string, width int) {
	if width < len(indent)+8 {
		width = len(indent) + 40
	}
	line := indent
	for i, item := range items {
		piece := item
		if i < len(items)-1 {
			piece += ","
		}
		need := len(piece)
		if line != indent {
			need++ // leading space
		}
		if line != indent && len(line)+need > width {
			fmt.Fprintln(w, line)
			line = indent + piece
			continue
		}
		if line != indent {
			line += " "
		}
		line += piece
	}
	if line != indent {
		fmt.Fprintln(w, line)
	}
}

// writeAccessDeniedBlock prints one compact access-denied summary.
func writeAccessDeniedBlock(w io.Writer, b AccessDeniedBlock) {
	n := b.Count
	label := "services"
	if n == 1 {
		label = "service"
	}
	if isGlobalRegion(b.Where) {
		label = "account-wide " + label
	} else {
		label += " in " + b.Where
	}
	fmt.Fprintf(w, "Couldn't check %d %s: %s, so their checks were skipped:\n", n, label, accessDeniedCompactReason)
	wrapCSV(w, "  ", b.Services, skipTerminalWidth)
	hint := b.PolicyHint
	if hint == "" {
		hint = skipPolicyHintForActions(b.Actions)
	}
	fmt.Fprintf(w, "%s\n", hint)
}

// writeSkips prints all denials before spending the remaining row budget on
// other errors.
func writeSkips(w io.Writer, regions []string, skipped []inventory.Skip, blocked []Blocked) {
	rows := PresentableSkips(regions, skipped, blocked)
	if len(rows) == 0 {
		return
	}
	denied, other := CompactAccessDenied(rows)
	for _, block := range denied {
		writeAccessDeniedBlock(w, block)
		fmt.Fprintln(w)
	}

	shown := 0
	for i, row := range other {
		if len(denied)+i >= maxSkipRows && !isAccessDeniedReason(row.Reason) {
			break
		}
		if i == 0 {
			fmt.Fprintf(w, "Couldn't check (missing permission or API error):\n")
		}
		what := row.What
		if row.Resource != "" {
			what += " (" + row.Resource + ")"
		}
		where := row.Where
		if isGlobalRegion(where) {
			where = "account-wide"
		}
		fmt.Fprintf(w, "  %-44s %-40s %s\n", what, row.Reason, where)
		if row.PolicyFile != "" {
			fmt.Fprintf(w, "    Permission: %s\n", row.PolicyFile)
		}
		shown++
	}
	if extra := len(other) - shown; extra > 0 {
		fmt.Fprintf(w, "  ... and %d more: see the HTML report or -json\n", extra)
	}
	fmt.Fprintf(w, "\n")
}

// writeBlocked prints region restrictions as one short paragraph.
func writeBlocked(w io.Writer, blocked []Blocked) {
	names := make([]string, len(blocked))
	for i, b := range blocked {
		names[i] = b.Region
	}
	fmt.Fprintf(w, "Not scanned, %d region(s) blocked for this account by a region restriction\n", len(blocked))
	fmt.Fprintf(w, "(normal for accounts limited to some regions; calls that work elsewhere were denied there):\n")
	line := " "
	for i, n := range names {
		item := " " + n
		if i < len(names)-1 {
			item += ","
		}
		if len(line)+len(item) > 78 {
			fmt.Fprintln(w, line)
			line = " "
		}
		line += item
	}
	fmt.Fprintf(w, "%s\n\n", line)
}

// WriteNotOffered prints one short line per region whose missing endpoints are
// services AWS doesn't offer there (not permission or network failures).
func WriteNotOffered(w io.Writer, notOffered []NotOffered) {
	for _, n := range notOffered {
		fmt.Fprintf(w, "%s: %s aren't offered here\n", n.Region, strings.Join(n.Services, ", "))
	}
}
