package cli

import (
	"os"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/license"
)

// The AWS check list must include every check registered in this build.
func TestPlansDocListsEveryAWSCheck(t *testing.T) {
	b, err := os.ReadFile("docs/plans.md")
	if err != nil {
		t.Fatal(err)
	}
	plans := string(b)
	for _, c := range checks.All {
		if !strings.Contains(plans, "| "+c.Title+" |") {
			t.Errorf("docs/plans.md has no table row for check %q (%s)", c.Title, c.ID)
		}
	}
}

func TestDocsListScanAndBundleFlags(t *testing.T) {
	assertDocumentedFlags(t, "docs/usage.md", "profile", "regions", "check", "json", "no-fix", "min-usd", "snapshot-age", "stopped-days", "secret-days",
		"min-log-gib", "concurrency", "timeout", "license", "html", "usage-days", "min-ingest-gib", "no-history", "history-dir", "no-cost-explorer", "pro-preview",
		"org", "org-role", "org-accounts", "slack-webhook", "fail-over", "fail-on-new", "fail-on-unowned", "fail-scope",
		"redact", "redact-full", "redact-key", "redact-map", "sign", "sign-key", "ics", "tf-state", "ignore-file", "version", "creators")
	assertDocumentedFlags(t, "docs/fix-bundles.md", "out", "from", "account", "only", "checks", "min-confidence", "min-usd", "history-dir", "license", "fix", "check")
}

func assertDocumentedFlags(t *testing.T, path string, flags ...string) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	doc := string(b)
	for _, flag := range flags {
		if !strings.Contains(doc, "| `-"+flag+"` |") {
			t.Errorf("%s flag table misses -%s", path, flag)
		}
	}
}

// plansChecksRow pulls the AWS total, the open-source count and the count
// only the official release has from the plans table.
var plansChecksRow = regexp.MustCompile(`(?m)^\| \*\*AWS\*\* \| (\d+): (\d+) open source, (\d+) more in the official release \|`)

// The plan table counts the AWS checks: all of them, the open-source ones
// (free plan in the registry) and the ones only the official release has.
func TestPlansDocCheckCounts(t *testing.T) {
	b, err := os.ReadFile("docs/plans.md")
	if err != nil {
		t.Fatal(err)
	}
	code := map[string]int{}
	for _, c := range checks.All {
		code[c.Plan]++
	}
	m := plansChecksRow.FindStringSubmatch(string(b))
	if m == nil {
		t.Fatal("docs/plans.md has no AWS row with the total, open-source and official-release counts")
	}
	want := []int{len(checks.All), code[license.PlanFree], code[license.PlanPro] + code[license.PlanTeam]}
	for i, what := range []string{"total", "open source", "official release only"} {
		n, err := strconv.Atoi(m[i+1])
		if err != nil {
			t.Fatalf("%s: bad documented count %q", what, m[i+1])
		}
		if n != want[i] {
			t.Errorf("%s: docs/plans.md has %d, code has %d", what, n, want[i])
		}
	}
}

// checkListSummary matches the heading of a collapsed check list.
var checkListSummary = regexp.MustCompile(`<summary><b>Show the (\d+) ([^<]*?)checks</b></summary>`)

// Each "Show the N ... checks" heading must match the table rows under it
// (header and separator rows not counted), so a heading can't go stale.
func TestDocsShowCountsMatchRows(t *testing.T) {
	for _, path := range []string{"docs/plans.md", "docs/azure.md", "docs/gcp.md"} {
		t.Run(path, func(t *testing.T) {
			assertCheckCountsMatchRows(t, path)
		})
	}
}

func assertCheckCountsMatchRows(t *testing.T, path string) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	locs := checkListSummary.FindAllStringSubmatchIndex(s, -1)
	if len(locs) == 0 {
		t.Fatalf(`%s has no "Show the N ... checks" headings`, path)
	}
	for _, loc := range locs {
		want, _ := strconv.Atoi(s[loc[2]:loc[3]])
		label := strings.TrimSpace(s[loc[4]:loc[5]])
		rest := s[loc[1]:]
		end := strings.Index(rest, "</details>")
		if end < 0 {
			t.Fatalf("%q checks: no </details> after the heading", label)
		}
		lines := strings.Split(rest[:end], "\n")
		rows := 0
		for i, l := range lines {
			if !strings.HasPrefix(l, "|") || strings.HasPrefix(l, "|---") || strings.HasPrefix(l, "| ---") {
				continue
			}
			if i+1 < len(lines) && (strings.HasPrefix(lines[i+1], "|---") || strings.HasPrefix(lines[i+1], "| ---")) {
				continue // a header row
			}
			rows++
		}
		if rows != want {
			t.Errorf("%q checks: heading says %d, the table under it has %d rows", label, want, rows)
		}
	}
}
