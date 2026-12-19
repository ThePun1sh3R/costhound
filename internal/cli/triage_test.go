package cli

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/report"
)

func triageSampleFindings() []checks.Finding {
	return []checks.Finding{
		{ID: "ch_aaaaaaaaaa", Check: "unattached-ebs", Region: "eu-north-1", Resource: "vol-0abc1234def567890 (old-data)", Detail: "100 GiB gp3, unattached", MonthlyUSD: 8, Priced: true, Confidence: "high"},
		{ID: "ch_bbbbbbbbbb", Check: "unattached-ebs", Region: "eu-north-1", Resource: "vol-0fff1234def567890", Detail: "50 GiB gp3, unattached", MonthlyUSD: 4, Priced: true, Confidence: "high"},
		{ID: "ch_cccccccccc", Check: "idle-nat", Region: "eu-west-1", Resource: "nat-0123456789abcdef0", Detail: "no traffic in 14 days", MonthlyUSD: 32.4, Priced: true, Confidence: "medium"},
	}
}

func TestParseTriageVerdicts(t *testing.T) {
	in := "# a comment\n\nch_aaaaaaaaaa wrong  it is the restore   target\nch_bbbbbbbbbb RIGHT\nch_cccccccccc ?\nch_dddddddddd not-sure maybe\n"
	got, err := parseTriageVerdicts(strings.NewReader(in), "v.txt")
	if err != nil {
		t.Fatal(err)
	}
	want := []triageVerdict{
		{"ch_aaaaaaaaaa", triageWrong, "it is the restore target"},
		{"ch_bbbbbbbbbb", triageRight, ""},
		{"ch_dddddddddd", triageNotSure, "maybe"},
	}
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("verdict %d: got %v, want %v", i, got[i], want[i])
		}
	}
	for _, bad := range []string{"ch_aaaaaaaaaa\n", "ch_aaaaaaaaaa maybe so\n"} {
		if _, err := parseTriageVerdicts(strings.NewReader(bad), "v.txt"); err == nil || !strings.Contains(err.Error(), "v.txt line 1") {
			t.Errorf("%q: want an error naming the line, got %v", bad, err)
		}
	}
}

func TestCheckTriageVerdicts(t *testing.T) {
	known := map[string]bool{"ch_a": true, "ch_b": true}
	for _, tc := range []struct {
		name string
		vs   []triageVerdict
		want string // "" = no error
	}{
		{"fine", []triageVerdict{{"ch_a", triageWrong, "why"}, {"ch_b", triageRight, ""}}, ""},
		{"unknown", []triageVerdict{{"ch_x", triageRight, ""}, {"ch_y", triageNotSure, ""}}, "not in the report: ch_x, ch_y"},
		{"twice", []triageVerdict{{"ch_a", triageRight, ""}, {"ch_a", triageWrong, "why"}}, "more than one verdict"},
		{"wrong needs a reason", []triageVerdict{{"ch_a", triageWrong, ""}}, "marked wrong with no reason"},
		{"no id", []triageVerdict{{"", triageRight, ""}}, "no finding ID"},
	} {
		err := checkTriageVerdicts(tc.vs, known)
		if tc.want == "" && err != nil || tc.want != "" && (err == nil || !strings.Contains(err.Error(), tc.want)) {
			t.Errorf("%s: got %v, want %q", tc.name, err, tc.want)
		}
	}
}

// The template is a verdict file: unanswered it gives no verdicts, and one
// answered line gives that verdict.
func TestTriageTemplateRoundTrip(t *testing.T) {
	var buf bytes.Buffer
	writeTriageTemplate(&buf, "report.json", "aws", triageSampleFindings(), map[string]bool{"ch_cccccccccc": true})
	text := buf.String()
	for _, want := range []string{"keep it local", "[unattached-ebs] eu-north-1 · $8.00/mo · vol-0abc1234def567890 (old-data)", "ch_aaaaaaaaaa ?", "(acknowledged)"} {
		if !strings.Contains(text, want) {
			t.Errorf("template lacks %q:\n%s", want, text)
		}
	}
	vs, err := parseTriageVerdicts(strings.NewReader(text), "t")
	if err != nil || len(vs) != 0 {
		t.Fatalf("an unanswered template must parse to no verdicts: %v %v", vs, err)
	}
	filled := strings.Replace(text, "ch_bbbbbbbbbb ?", "ch_bbbbbbbbbb wrong it is a restore target", 1)
	vs, err = parseTriageVerdicts(strings.NewReader(filled), "t")
	if err != nil || len(vs) != 1 || vs[0] != (triageVerdict{"ch_bbbbbbbbbb", triageWrong, "it is a restore target"}) {
		t.Fatalf("filled template: %v %v", vs, err)
	}
}

// -ask reads plain lines, so it needs no terminal: skip, a wrong that insists
// on a reason, an unknown answer asked again, and the input ending mid-way.
func TestAskTriage(t *testing.T) {
	all := triageSampleFindings()
	answers := "w\n\nit is the restore target\nhuh\ns\nn\n" // a: wrong (empty reason re-asked); b: "huh" re-asked, then skip; c: notsure, input ends at its reason
	var out bytes.Buffer
	got := askTriage(strings.NewReader(answers), &out, all, map[string]bool{})
	want := []triageVerdict{{"ch_aaaaaaaaaa", triageWrong, "it is the restore target"}, {"ch_cccccccccc", triageNotSure, ""}}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("got %v, want %v\n%s", got, want, out.String())
	}
	if !strings.Contains(out.String(), "1/3  ch_aaaaaaaaaa") {
		t.Errorf("the prompt should number the findings:\n%s", out.String())
	}
	// Already judged findings are not asked; quit stops; a wrong cut before its reason is dropped.
	out.Reset()
	got = askTriage(strings.NewReader("r\nfine\nw\n"), &out, all, map[string]bool{"ch_aaaaaaaaaa": true})
	if len(got) != 1 || got[0] != (triageVerdict{"ch_bbbbbbbbbb", triageRight, "fine"}) {
		t.Fatalf("got %v\n%s", got, out.String())
	}
	if strings.Contains(out.String(), "ch_aaaaaaaaaa") {
		t.Errorf("a judged finding was asked again:\n%s", out.String())
	}
	if got = askTriage(strings.NewReader("q\n"), &out, all, map[string]bool{}); len(got) != 0 {
		t.Fatalf("quit: got %v", got)
	}
}

func TestBuildTriageFile(t *testing.T) {
	all := triageSampleFindings()
	in := triageInput{Tool: "costhound", Version: "v9.9.9", Plan: "free", ScannedAt: time.Date(2026, 12, 19, 23, 59, 0, 0, time.UTC)}
	redacted := map[string]checks.Finding{}
	for _, f := range all {
		g := f
		g.Resource = "REDACTED-" + f.ID
		redacted[f.ID] = g
	}
	// Verdicts in another order than the report's: the file follows the report.
	verdicts := []triageVerdict{{"ch_cccccccccc", triageRight, ""}, {"ch_aaaaaaaaaa", triageWrong, "raw"}}
	file := buildTriageFile(in, "aws", all, map[string]bool{"ch_cccccccccc": true}, verdicts, redacted, []string{"", "scrubbed"}, "NOTE")
	if file.Kind != "triage" || file.Format != 1 || file.Version != "v9.9.9" || file.Cloud != "aws" || file.ScannedOn != "2026-12-19" || file.TriagedWith != version {
		t.Errorf("header: %+v", file)
	}
	if file.Summary != (triageCount{Findings: 3, Right: 1, Wrong: 1, Untriaged: 1}) {
		t.Errorf("summary: %+v", file.Summary)
	}
	if file.ByCheck["unattached-ebs"] != (triageCount{Findings: 2, Wrong: 1, Untriaged: 1}) || file.ByCheck["idle-nat"] != (triageCount{Findings: 1, Right: 1}) {
		t.Errorf("by check: %+v", file.ByCheck)
	}
	if len(file.Verdicts) != 2 || file.Verdicts[0].ID != "ch_aaaaaaaaaa" || file.Verdicts[1].ID != "ch_cccccccccc" {
		t.Fatalf("verdicts: %+v", file.Verdicts)
	}
	a := file.Verdicts[0]
	if a.Reason != "scrubbed" || a.Resource != "REDACTED-ch_aaaaaaaaaa" || a.Check != "unattached-ebs" || a.MonthlyUSD != 8 || !a.Priced || a.Confidence != "high" {
		t.Errorf("entry takes the redacted text and reason, the scan's price and check: %+v", a)
	}
	if !file.Verdicts[1].Acknowledged || !strings.HasSuffix(file.Redaction, "NOTE") {
		t.Errorf("acknowledged / note: %+v %q", file.Verdicts[1], file.Redaction)
	}
}

// What must hold before any redaction is tried, in both builds: bad input
// stops the command and no file appears.
func TestTriageRefusals(t *testing.T) {
	dir := t.TempDir()
	rep := &report.Report{Tool: "costhound", Version: "v9.9.9", Plan: "free", Account: "123456789012", ScannedAt: time.Now().UTC(),
		Regions: []string{"eu-north-1"}, Findings: triageSampleFindings()}
	path := filepath.Join(dir, "report.json")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := rep.JSON(f); err != nil {
		t.Fatal(err)
	}
	f.Close()
	notReport := filepath.Join(dir, "other.json")
	os.WriteFile(notReport, []byte(`{"tool":"something else","findings":[]}`), 0o600)
	out := filepath.Join(dir, "triage.json")
	for _, tc := range []struct {
		name string
		args []string
		code int
		want string
	}{
		{"no report", []string{"-wrong", "ch_aaaaaaaaaa=x"}, 2, "Usage: costhound triage"},
		{"not a report", []string{"-from", notReport, "-right", "ch_aaaaaaaaaa"}, 1, "is not a costhound JSON report"},
		{"missing file", []string{"-from", filepath.Join(dir, "nope.json"), "-right", "ch_aaaaaaaaaa"}, 1, "nope.json"},
		{"no verdicts", []string{"-from", path}, 2, "no verdicts"},
		{"unknown id", []string{"-from", path, "-right", "ch_zzzzzzzzzz"}, 2, "not in the report: ch_zzzzzzzzzz"},
		{"wrong without reason", []string{"-from", path, "-wrong", "ch_aaaaaaaaaa"}, 2, "marked wrong with no reason"},
		{"two verdicts", []string{"-from", path, "-right", "ch_aaaaaaaaaa", "-notsure", "ch_aaaaaaaaaa"}, 2, "more than one verdict"},
		{"stray argument", []string{"-from", path, "ch_aaaaaaaaaa"}, 2, "unexpected argument"},
		{"ask and stdin verdicts", []string{"-from", path, "-ask", "-verdicts", "-"}, 2, "both read standard input"},
	} {
		var stdout, stderr bytes.Buffer
		args := append(tc.args, "-out", out, "-redact-key", filepath.Join(dir, "redact.key"))
		if code := triage(args, strings.NewReader(""), &stdout, &stderr); code != tc.code {
			t.Errorf("%s: exit %d, want %d (%s)", tc.name, code, tc.code, stderr.String())
		}
		if !strings.Contains(stderr.String(), tc.want) {
			t.Errorf("%s: stderr lacks %q: %s", tc.name, tc.want, stderr.String())
		}
		if _, err := os.Stat(out); err == nil {
			t.Fatalf("%s: a triage file was written", tc.name)
		}
	}
	// -template needs no verdicts and no redactor.
	var stdout, stderr bytes.Buffer
	if code := triage([]string{"-from", path, "-template"}, strings.NewReader(""), &stdout, &stderr); code != 0 || !strings.Contains(stdout.String(), "ch_bbbbbbbbbb ?") {
		t.Errorf("-template: exit %d\n%s%s", code, stdout.String(), stderr.String())
	}
	// The subcommand is wired into the CLI.
	if code := runDefault([]string{"triage", "-from", path, "-right", "ch_zzzzzzzzzz", "-out", out}); code != 2 {
		t.Errorf("costhound triage through the CLI: exit %d, want 2", code)
	}
}
