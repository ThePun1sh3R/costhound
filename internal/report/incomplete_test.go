package report

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func TestIncompleteBanner(t *testing.T) {
	for reason, want := range map[string]string{
		"":               "",
		CutTimeout:       "Incomplete scan: stopped by -timeout; the totals cover only what was read.",
		CutInterrupted:   "Incomplete scan: interrupted (Ctrl-C or SIGTERM); the totals cover only what was read.",
		CutCredentials:   "Incomplete scan: the AWS login expired during the scan; the totals cover only what was read.",
		CutUnreadProject: "Incomplete scan: a project could not be read at all; the totals cover only the projects that were read.",
		"other":          "Incomplete scan: the totals cover only what was read.",
	} {
		if got := IncompleteBanner(reason); got != want {
			t.Errorf("IncompleteBanner(%q) = %q, want %q", reason, got, want)
		}
	}
}

// Incomplete is the one mark: what the CI gates read and what the outputs
// show. SetIncomplete sets it and clears it.
func TestSetIncompleteKeepsOneMark(t *testing.T) {
	r := sample()
	for _, reason := range []string{CutTimeout, "", CutInterrupted, "", CutCredentials, ""} {
		r.SetIncomplete(reason)
		if r.Incomplete != reason {
			t.Fatalf("SetIncomplete(%q): Incomplete %q", reason, r.Incomplete)
		}
	}
}

// jsonWithout is the indented JSON report with its "incomplete" line taken
// out: a cut report must be the full one plus that line, nothing else.
func jsonWithout(t *testing.T, write func(*bytes.Buffer) error, reason string) (full, stripped string) {
	t.Helper()
	var b bytes.Buffer
	if err := write(&b); err != nil {
		t.Fatal(err)
	}
	full = b.String()
	line := `  "incomplete": "` + reason + `",` + "\n"
	if reason != "" && strings.Count(full, line) != 1 {
		t.Fatalf("JSON lacks %q once:\n%s", line, full)
	}
	return full, strings.Replace(full, line, "", 1)
}

// jsonIncomplete is the report's "incomplete" value, and whether the key is there.
func jsonIncomplete(t *testing.T, doc string) (string, bool) {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(doc), &m); err != nil {
		t.Fatal(err)
	}
	v, ok := m["incomplete"]
	s, _ := v.(string)
	return s, ok
}

// A cut AWS report says so first in its text and in its JSON; a full one
// is what it was before: no key, no line, and the cut report is the full
// report plus exactly those two.
func TestAWSReportMarksACutScan(t *testing.T) {
	full := sample()
	fullJSON, _ := jsonWithout(t, func(b *bytes.Buffer) error { return full.JSON(b) }, "")
	if _, ok := jsonIncomplete(t, fullJSON); ok || full.Incomplete != "" {
		t.Fatalf("a full scan's JSON has an incomplete key:\n%s", fullJSON)
	}
	var fullText bytes.Buffer
	full.Text(&fullText, true)
	if strings.Contains(fullText.String(), "Incomplete scan") {
		t.Fatalf("a full scan's text has the banner:\n%s", fullText.String())
	}

	for _, reason := range []string{CutTimeout, CutInterrupted, CutCredentials} {
		t.Run(reason, func(t *testing.T) {
			cut := sample()
			cut.SetIncomplete(reason)
			cutJSON, stripped := jsonWithout(t, func(b *bytes.Buffer) error { return cut.JSON(b) }, reason)
			if got, ok := jsonIncomplete(t, cutJSON); !ok || got != reason {
				t.Fatalf("incomplete = %q (present %v), want %q", got, ok, reason)
			}
			if stripped != fullJSON {
				t.Errorf("the cut JSON differs from the full one by more than its incomplete line")
			}
			var text bytes.Buffer
			cut.Text(&text, true)
			if want := IncompleteBanner(reason) + "\n" + fullText.String(); text.String() != want {
				t.Errorf("text does not start with the banner and then the full report:\n%s", text.String())
			}
		})
	}
}
