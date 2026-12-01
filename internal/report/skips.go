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
	Where    string   `json:"where"`
	Services []string `json:"services"` // API prefixes before ':', sorted, deduped
	Count    int      `json:"count"`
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
// skips. A denied call counts as region-blocked only when the same call worked
// in at least one other scanned region; a call denied everywhere is a missing
// permission and stays a skip. A DNS "no such host" counts as not-offered only
// when at least one other AWS call in that region succeeded (an always-called
// EC2 read is absent from that region's skips); when nothing succeeded
// (VPN/DNS down), they stay skips so the savings ledger never treats an
// unread region as clean.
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

	blockedBy := map[string][]string{}
	offeredBy := map[string]map[string]bool{}
	opsBy := map[string][]string{}
	var offeredOrder []string
	for _, region := range order {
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
			if s.Region != "global" && !strings.HasSuffix(s.Region, "/global") &&
				deniedCodes[s.Error] && worksSomewhere(s.What) {
				blockedBy[s.Region] = append(blockedBy[s.Region], s.What)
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

// blockedSet maps blocked region ids (and their bare name when stored as
// account/region) for presentation filters.
func blockedSet(blocked []Blocked) map[string]bool {
	m := map[string]bool{}
	for _, b := range blocked {
		m[b.Region] = true
		if i := strings.LastIndex(b.Region, "/"); i >= 0 {
			m[b.Region[i+1:]] = true
		}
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
func scannedRegions(regions []string, blocked map[string]bool) []string {
	var out []string
	for _, r := range regions {
		if isGlobalRegion(r) || blocked[r] || blocked[bareRegion(r)] {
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

// PresentableSkips groups skips for the human "Couldn't check" section: drops
// blocked-region noise and "no such host", shortens reasons, collapses
// region-only message differences. Does not change the JSON skip list.
func PresentableSkips(regions []string, skipped []inventory.Skip, blocked []Blocked) []SkipRow {
	blockedM := blockedSet(blocked)
	known := knownRegions(regions, blocked)
	scanned := scannedRegions(regions, blockedM)

	type key struct{ what, err, resource string }
	where := map[key][]string{}
	var order []key
	for _, s := range skipped {
		if s.Error == inventory.NoSuchHost {
			continue
		}
		reg := bareRegion(s.Region)
		if !isGlobalRegion(s.Region) && (blockedM[s.Region] || blockedM[reg]) {
			continue
		}
		if isGlobalRegion(s.Region) && onlyBlockedRegionsInMessage(s.Error, blockedM, known) {
			continue
		}
		gk := groupKeyError(s.Error, known)
		k := key{s.What, gk, s.Resource}
		if _, ok := where[k]; !ok {
			order = append(order, k)
		}
		place := reg
		if isGlobalRegion(s.Region) {
			if named := mentionedRegions(s.Error, known); len(named) > 0 {
				for _, n := range named {
					where[k] = append(where[k], n)
				}
				continue
			}
			place = "global"
		}
		where[k] = append(where[k], place)
	}
	sort.SliceStable(order, func(i, j int) bool {
		if order[i].what != order[j].what {
			return order[i].what < order[j].what
		}
		if order[i].resource != order[j].resource {
			return order[i].resource < order[j].resource
		}
		return order[i].err < order[j].err
	})
	out := make([]SkipRow, 0, len(order))
	for _, k := range order {
		out = append(out, SkipRow{
			What:     k.what,
			Reason:   displayReason(k.err),
			Where:    whereLabel(where[k], scanned),
			Resource: k.resource,
		})
	}
	return out
}

// PresentableNotOffered merges JSON not_offered with any remaining "no such
// host" skips whose region is not blocked, for the human "aren't offered here"
// lines. Blocked-region DNS stays only in the blocked block.
func PresentableNotOffered(notOffered []NotOffered, skipped []inventory.Skip, blocked []Blocked) []NotOffered {
	blockedM := blockedSet(blocked)
	byRegion := map[string]map[string]bool{}
	opsBy := map[string][]string{}
	var order []string
	addService := func(region, label string) {
		region = bareRegion(region)
		if region == "" || region == "global" || blockedM[region] {
			return
		}
		if byRegion[region] == nil {
			byRegion[region] = map[string]bool{}
			order = append(order, region)
		}
		byRegion[region][label] = true
	}
	addOp := func(region, what string) {
		region = bareRegion(region)
		if region == "" || region == "global" || blockedM[region] {
			return
		}
		addService(region, inventory.ServiceLabel(what))
		opsBy[region] = append(opsBy[region], what)
	}
	for _, n := range notOffered {
		if blockedM[bareRegion(n.Region)] {
			continue
		}
		for _, svc := range n.Services {
			addService(n.Region, svc)
		}
		for _, op := range n.Ops {
			opsBy[bareRegion(n.Region)] = append(opsBy[bareRegion(n.Region)], op)
		}
	}
	for _, s := range skipped {
		if s.Error != inventory.NoSuchHost {
			continue
		}
		addOp(s.Region, s.What)
	}
	sort.Strings(order)
	out := make([]NotOffered, 0, len(order))
	for _, r := range order {
		names := make([]string, 0, len(byRegion[r]))
		for n := range byRegion[r] {
			names = append(names, n)
		}
		sort.Strings(names)
		out = append(out, NotOffered{Region: r, Services: names, Ops: opsBy[r]})
	}
	return out
}

// normalizeDeniedWhere folds a lone "global" denial into the only scanned
// region so compute-optimizer-style global skips join the home-region block.
func normalizeDeniedWhere(where string, scanned []string) string {
	if where == "global" && len(scanned) == 1 {
		return scanned[0]
	}
	return where
}

// CompactAccessDenied pulls access-denied rows that share a region into one
// block each (at least two API rows). Leftover rows stay in other for the
// per-API table / terminal lines.
func CompactAccessDenied(rows []SkipRow, scanned []string) (denied []AccessDeniedBlock, other []SkipRow) {
	type group struct {
		rows []SkipRow
		svcs map[string]bool
	}
	byWhere := map[string]*group{}
	var order []string
	for _, row := range rows {
		if !isAccessDeniedReason(row.Reason) {
			other = append(other, row)
			continue
		}
		where := normalizeDeniedWhere(row.Where, scanned)
		g := byWhere[where]
		if g == nil {
			g = &group{svcs: map[string]bool{}}
			byWhere[where] = g
			order = append(order, where)
		}
		g.rows = append(g.rows, row)
		g.svcs[servicePrefix(row.What)] = true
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
		denied = append(denied, AccessDeniedBlock{Where: where, Services: svcs, Count: len(svcs)})
	}
	sort.SliceStable(other, func(i, j int) bool {
		if other[i].What != other[j].What {
			return other[i].What < other[j].What
		}
		return other[i].Reason < other[j].Reason
	})
	return denied, other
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
	fmt.Fprintf(w, "%s\n", skipPolicyHint())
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
