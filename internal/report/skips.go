package report

import (
	"fmt"
	"io"
	"sort"
	"strings"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

// Blocked is a region where calls that worked in other regions were denied.
// That is a region restriction (an organization SCP, or an IAM condition on
// aws:RequestedRegion), not a missing permission. New AWS accounts made with
// the 2026 sign-up are limited to one region this way, so a full scan would
// otherwise print a "couldn't check" line for every call in every other region.
type Blocked struct {
	Region string   `json:"region"`
	Calls  []string `json:"calls"`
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
	What     string `json:"what"`
	Reason   string `json:"reason"`
	Where    string `json:"where"`
	Resource string `json:"resource,omitempty"`
}

// AccessDeniedBlock is several access-denied APIs in the same region(s), shown
// as one compact summary instead of a row per API.
type AccessDeniedBlock struct {
	Where      string   `json:"where"`
	Services   []string `json:"services"` // API prefixes before ':', sorted, deduped
	Count      int      `json:"count"`
	Actions    []string `json:"-"` // full API names for policy hints
	PolicyHint string   `json:"policy_hint,omitempty"`
}

// maxSkipRows is how many terminal units (each compact access-denied block or
// other API+reason row) show before pointing at the HTML report or -json.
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
var alwaysCalled = []string{
	"ec2:DescribeVolumes",
	"ec2:DescribeInstances",
	"ec2:DescribeAddresses",
	"ec2:DescribeSnapshots",
	"ec2:DescribeImages",
	"ec2:DescribeNatGateways",
	"ec2:DescribeVpcEndpoints",
}

// splitSkips separates region restrictions and "not offered here" from real
// skips. A region is blocked for an account only when no call succeeded there
// (not reached) and at least one denial there is for a call that worked in
// another scanned region — a region restriction. Every skip in that
// account+region is absorbed into blocked_regions (AccessDenied, no such host,
// TLS errors, …). A denial in a region where any call succeeded stays a real
// skip. A DNS "no such host" counts as not-offered only when the region was
// reached; when nothing succeeded (VPN/DNS down) they stay skips.
func splitSkips(regions []string, skipped []inventory.Skip) (real []inventory.Skip, blocked []Blocked, notOffered []NotOffered) {
	failedIn := map[string]map[string]bool{} // call -> regions where it failed
	for _, s := range skipped {
		if failedIn[s.What] == nil {
			failedIn[s.What] = map[string]bool{}
		}
		failedIn[s.What][s.Region] = true
	}
	worksSomewhere := func(call string) bool {
		for _, r := range regions {
			if !failedIn[call][r] {
				return true
			}
		}
		return false
	}

	byRegion := map[string][]inventory.Skip{}
	var order []string
	for _, s := range skipped {
		if _, ok := byRegion[s.Region]; !ok {
			order = append(order, s.Region)
		}
		byRegion[s.Region] = append(byRegion[s.Region], s)
	}

	// A region was reached when an always-called EC2 read is not among its
	// skips: Load always attempts those, so absence means success.
	reached := map[string]bool{}
	for region, list := range byRegion {
		if region == "global" || strings.HasSuffix(region, "/global") {
			continue
		}
		failed := map[string]bool{}
		for _, s := range list {
			failed[s.What] = true
		}
		for _, c := range alwaysCalled {
			if !failed[c] {
				reached[region] = true
				break
			}
		}
	}

	// Whole-region block: nothing succeeded here, and a denial proves a
	// region restriction (the same call worked in another scanned region).
	regionBlocked := map[string]bool{}
	for region, list := range byRegion {
		if region == "global" || strings.HasSuffix(region, "/global") || reached[region] {
			continue
		}
		for _, s := range list {
			if deniedCodes[s.Error] && worksSomewhere(s.What) {
				regionBlocked[region] = true
				break
			}
		}
	}

	blockedBy := map[string][]string{}
	offeredBy := map[string]map[string]bool{}
	opsBy := map[string][]string{}
	var offeredOrder []string
	for _, region := range order {
		if regionBlocked[region] {
			seen := map[string]bool{}
			for _, s := range byRegion[region] {
				if seen[s.What] {
					continue
				}
				seen[s.What] = true
				blockedBy[region] = append(blockedBy[region], s.What)
			}
			continue
		}
		for _, s := range byRegion[region] {
			if s.Region != "global" && !strings.HasSuffix(s.Region, "/global") &&
				s.Error == inventory.NoSuchHost && reached[s.Region] {
				if offeredBy[s.Region] == nil {
					offeredBy[s.Region] = map[string]bool{}
					offeredOrder = append(offeredOrder, s.Region)
				}
				offeredBy[s.Region][inventory.ServiceLabel(s.What)] = true
				opsBy[s.Region] = append(opsBy[s.Region], s.What)
				continue
			}
			real = append(real, s)
		}
	}
	for r, calls := range blockedBy {
		sort.Strings(calls)
		blocked = append(blocked, Blocked{Region: r, Calls: calls})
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
	return real, blocked, notOffered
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

// blockedBareSet maps bare AWS region names mentioned by any blocked entry,
// for stripping region names out of global error messages only.
func blockedBareSet(blocked []Blocked) map[string]bool {
	m := map[string]bool{}
	for _, b := range blocked {
		m[bareRegion(b.Region)] = true
	}
	return m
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

// onlyBlockedRegionsInMessage is true when err names at least one region and
// every named region is blocked (the ce:GetReservationUtilization shape).
func onlyBlockedRegionsInMessage(err string, blocked map[string]bool, known []string) bool {
	named := mentionedRegions(err, known)
	if len(named) == 0 {
		return false
	}
	for _, r := range named {
		if !blocked[r] {
			return false
		}
	}
	return true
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

// displayReason turns a raw skip error into the short phrase shown in the
// human report. JSON keeps the original text.
func displayReason(err string) string {
	if accessDeniedDisplay[err] {
		return accessDeniedReason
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

// PresentableSkips groups skips for the human "Couldn't check" section:
// shortens reasons, collapses region-only message differences, and folds
// per-resource notes of the same check into one row. Every skip whose
// account+region is in the blocked set is hidden (blocked regions absorb all
// reasons). DNS "no such host" that stayed in skipped (unread region / global)
// shows as a network error. Does not change the JSON skip list beyond what
// splitSkips already wrote.
func PresentableSkips(regions []string, skipped []inventory.Skip, blocked []Blocked) []SkipRow {
	blockedExact := blockedSet(blocked)
	blockedBare := blockedBareSet(blocked)
	known := knownRegions(regions, blocked)
	scanned := scannedRegions(regions, blockedExact)

	type key struct {
		what, err string
		resource  bool // true: per-resource notes grouped by what+err only
	}
	where := map[key][]string{}
	resources := map[key][]string{}
	var order []key
	for _, s := range skipped {
		if !isGlobalRegion(s.Region) && blockedExact[s.Region] {
			continue
		}
		if isGlobalRegion(s.Region) && onlyBlockedRegionsInMessage(s.Error, blockedBare, known) {
			continue
		}
		gk := groupKeyError(s.Error, known)
		k := key{what: s.What, err: gk, resource: s.Resource != ""}
		if _, ok := where[k]; !ok {
			order = append(order, k)
		}
		if s.Resource != "" {
			resources[k] = append(resources[k], s.Resource)
		}
		place := bareRegion(s.Region)
		if isGlobalRegion(s.Region) {
			if named := mentionedRegions(s.Error, known); len(named) > 0 {
				for _, n := range named {
					if blockedBare[n] {
						continue
					}
					where[k] = append(where[k], n)
				}
				continue
			}
			place = "global"
		}
		where[k] = append(where[k], place)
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
	out := make([]SkipRow, 0, len(order))
	for _, k := range order {
		row := SkipRow{
			What:   k.what,
			Reason: displayReason(k.err),
			Where:  whereLabel(where[k], scanned),
		}
		if k.resource {
			row.What, row.Resource = resourceSkipLabel(k.what, resources[k])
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
	default:
		if n == 1 {
			for r := range uniq {
				return what, r
			}
		}
		return what, fmt.Sprintf("%d resources", n)
	}
}

// PresentableNotOffered returns the JSON not_offered list for human lines.
// Only splitSkips decides "not offered" (other services resolved in that
// account/region). Leftover "no such host" skips stay in Couldn't check.
func PresentableNotOffered(notOffered []NotOffered, skipped []inventory.Skip, blocked []Blocked) []NotOffered {
	_ = skipped
	blockedExact := blockedSet(blocked)
	var out []NotOffered
	for _, n := range notOffered {
		if blockedExact[n.Region] {
			continue
		}
		out = append(out, n)
	}
	return out
}

// normalizeDeniedWhere folds denials into the only scanned region when the
// account is limited to one (global CE skips and denials that also list
// blocked regions still join the home-region compact block).
func normalizeDeniedWhere(where string, scanned []string) string {
	if len(scanned) == 1 {
		return scanned[0]
	}
	if where == "global" {
		return where
	}
	return where
}

// CompactAccessDenied pulls access-denied rows that share a region into one
// block each (at least two API rows). Leftover rows stay in other for the
// per-API table / terminal lines. Per-resource notes never enter a block.
func CompactAccessDenied(rows []SkipRow, scanned []string) (denied []AccessDeniedBlock, other []SkipRow) {
	type group struct {
		rows     []SkipRow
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
		where := normalizeDeniedWhere(row.Where, scanned)
		g := byWhere[where]
		if g == nil {
			g = &group{svcs: map[string]bool{}, actionOK: map[string]bool{}}
			byWhere[where] = g
			order = append(order, where)
		}
		g.rows = append(g.rows, row)
		g.svcs[servicePrefix(row.What)] = true
		if !g.actionOK[row.What] {
			g.actionOK[row.What] = true
			g.actions = append(g.actions, row.What)
		}
	}
	sort.Strings(order)
	for _, where := range order {
		g := byWhere[where]
		if len(g.rows) < 2 {
			other = append(other, g.rows...)
			continue
		}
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
	return row.What == "1 EKS cluster" || strings.HasSuffix(row.What, " EKS clusters")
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
	fmt.Fprintf(w, "Couldn't check %d %s in %s: %s, so their checks were skipped:\n",
		n, label, b.Where, accessDeniedCompactReason)
	wrapCSV(w, "  ", b.Services, skipTerminalWidth)
	hint := b.PolicyHint
	if hint == "" {
		hint = skipPolicyHintForActions(b.Actions)
	}
	fmt.Fprintf(w, "%s\n", hint)
}

// writeSkips prints presentable skips: compact access-denied blocks, then other
// API+reason rows, capped at maxSkipRows units total.
func writeSkips(w io.Writer, regions []string, skipped []inventory.Skip, blocked []Blocked) {
	rows := PresentableSkips(regions, skipped, blocked)
	if len(rows) == 0 {
		return
	}
	scanned := scannedRegions(regions, blockedSet(blocked))
	denied, other := CompactAccessDenied(rows, scanned)
	if len(denied) == 0 && len(other) == 0 {
		return
	}

	type unit struct {
		block *AccessDeniedBlock
		row   *SkipRow
	}
	var units []unit
	for i := range denied {
		units = append(units, unit{block: &denied[i]})
	}
	for i := range other {
		units = append(units, unit{row: &other[i]})
	}
	show := units
	extra := 0
	if len(show) > maxSkipRows {
		extra = len(show) - maxSkipRows
		show = show[:maxSkipRows]
	}

	otherHeader := false
	for _, u := range show {
		if u.block != nil {
			writeAccessDeniedBlock(w, *u.block)
			fmt.Fprintln(w)
			continue
		}
		if !otherHeader {
			fmt.Fprintf(w, "Couldn't check (missing permission or API error):\n")
			otherHeader = true
		}
		what := u.row.What
		if u.row.Resource != "" {
			what += " (" + u.row.Resource + ")"
		}
		fmt.Fprintf(w, "  %-44s %-40s %s\n", what, u.row.Reason, u.row.Where)
	}
	if extra > 0 {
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
