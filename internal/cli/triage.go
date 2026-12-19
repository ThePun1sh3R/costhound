package cli

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/report"
)

// `costhound triage -from report.json` records what the user thinks of a
// scan's findings (right, wrong, not sure, with a reason) and writes ONE
// redacted file to attach to a "wrong finding" issue. It reads a local file
// and writes a local file: it loads no cloud login and sends nothing.

const (
	triageRight   = "right"
	triageWrong   = "wrong"
	triageNotSure = "notsure"

	triageDefaultOut = "costhound-triage.json"
	triageIssueURL   = report.IssuesURL + "/new?template=wrong-finding.yml"
)

// triageVerdict is one judgement, before redaction.
type triageVerdict struct {
	ID, Verdict, Reason string
}

// triageFile is the file `costhound triage` writes.
type triageFile struct {
	Tool    string `json:"tool"`
	Kind    string `json:"kind"`   // "triage"
	Format  int    `json:"format"` // 1
	Version string `json:"version"`
	Plan    string `json:"plan,omitempty"`
	// TriagedWith is the costhound that wrote this file, when it isn't the one that scanned.
	TriagedWith string `json:"triaged_with,omitempty"`
	Cloud       string `json:"cloud"`
	ScannedOn   string `json:"scanned_on,omitempty"` // the day only
	// Findings counts every finding of the report, judged or not: what the verdicts are a sample of.
	Findings  int                    `json:"findings"`
	Summary   triageCount            `json:"summary"`
	ByCheck   map[string]triageCount `json:"by_check"`
	Verdicts  []triageEntry          `json:"verdicts"`
	Redaction string                 `json:"redaction"`
}

// triageCount is how many findings got each verdict.
type triageCount struct {
	Findings  int `json:"findings"`
	Right     int `json:"right"`
	Wrong     int `json:"wrong"`
	NotSure   int `json:"notsure"`
	Untriaged int `json:"untriaged"`
}

// triageEntry is one judged finding: its ID as the scan printed it, the
// verdict, and the redacted copy of what costhound said.
type triageEntry struct {
	ID           string   `json:"id"`
	Check        string   `json:"check"`
	Region       string   `json:"region,omitempty"`
	Verdict      string   `json:"verdict"`
	Reason       string   `json:"reason,omitempty"`
	MonthlyUSD   float64  `json:"monthly_usd"`
	Priced       bool     `json:"priced"`
	Confidence   string   `json:"confidence,omitempty"`
	Acknowledged bool     `json:"acknowledged,omitempty"`
	Resource     string   `json:"resource,omitempty"`
	Detail       string   `json:"detail,omitempty"`
	Why          string   `json:"why,omitempty"`
	Evidence     []string `json:"evidence,omitempty"`
}

// triageInput is the part of any costhound JSON report triage reads itself.
type triageInput struct {
	Tool         string                `json:"tool"`
	Version      string                `json:"version"`
	Plan         string                `json:"plan"`
	ScannedAt    time.Time             `json:"scanned_at"`
	Findings     []checks.Finding      `json:"findings"`
	Acknowledged []report.Acknowledged `json:"acknowledged"`
}

func triage(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("costhound triage", flag.ContinueOnError)
	fs.SetOutput(stderr)
	usage := func() {
		fmt.Fprint(stderr, "Usage: costhound triage -from report.json [-verdicts FILE] [-wrong ID=REASON] [-right ID] [-notsure ID] [-out FILE]\n"+
			"       costhound triage -from report.json -template > verdicts.txt   a verdict file to fill in\n"+
			"       costhound triage -from report.json -ask                       asks about each finding\n"+
			"Says which findings of a scan (costhound -json > report.json) were right or wrong, and writes one redacted\n"+
			"file to attach to a wrong-finding issue. Everything stays on this machine: costhound sends nothing.\n\nFlags:\n")
		fs.PrintDefaults()
	}
	fs.Usage = usage
	from := fs.String("from", "", "the JSON report to judge (costhound -json > report.json; costhound azure and costhound gcp reports too)")
	verdictsPath := fs.String("verdicts", "", "a file of verdicts, one per line: <finding id> <right|wrong|notsure> <reason>; \"-\" reads standard input")
	var right, wrong, notSure stringList
	fs.Var(&right, "right", "a finding that is real waste, as ID or ID=REASON (repeat for more)")
	fs.Var(&wrong, "wrong", "a finding that is not waste or is priced wrong, as ID=REASON (repeat for more)")
	fs.Var(&notSure, "notsure", "a finding you can't judge, as ID or ID=REASON (repeat for more)")
	out := fs.String("out", triageDefaultOut, "where to write the redacted triage file; \"-\" prints it")
	template := fs.Bool("template", false, "print a verdict file listing every finding, to fill in and pass to -verdicts (it names your resources: keep it local)")
	ask := fs.Bool("ask", false, "ask about each finding not judged yet, on the terminal")
	redactKey := fs.String("redact-key", "", "the key the redaction uses (default: costhound/redact.key in your config folder, made on first use; the same key -redact uses)")
	redactMap := fs.String("redact-map", "", "also write token -> original to this file (keep it private)")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	fail := func(code int, format string, a ...any) int {
		fmt.Fprintf(stderr, "costhound triage: "+format+"\n", a...)
		return code
	}
	if fs.NArg() > 0 {
		return fail(2, "unexpected argument %q (verdicts go in -verdicts, -right, -wrong or -notsure)", fs.Arg(0))
	}
	if *from == "" {
		usage()
		return 2
	}
	if *ask && *verdictsPath == "-" {
		return fail(2, "-ask and -verdicts - both read standard input; pass the verdicts as a file")
	}
	body, err := os.ReadFile(*from)
	if err != nil {
		return fail(1, "%v", err)
	}
	var in triageInput
	if err := json.Unmarshal(body, &in); err != nil || in.Tool != "costhound" {
		return fail(1, "%s is not a costhound JSON report (make one with costhound -json > report.json)", *from)
	}
	kind := detectReportKind(body)
	if kind == "" {
		kind = "aws"
	}
	// Every finding of the report, in its order, acknowledged ones last.
	var all []checks.Finding
	acked := map[string]bool{}
	known := map[string]bool{}
	all = append(all, in.Findings...)
	for _, a := range in.Acknowledged {
		all = append(all, a.Finding)
		acked[a.ID] = true
	}
	for _, f := range all {
		known[f.ID] = true
	}

	if *template {
		writeTriageTemplate(stdout, *from, kind, all, acked)
		return 0
	}

	var verdicts []triageVerdict
	if *verdictsPath != "" {
		var r io.Reader = stdin
		name := "standard input"
		if *verdictsPath != "-" {
			f, err := os.Open(*verdictsPath)
			if err != nil {
				return fail(1, "%v", err)
			}
			defer f.Close()
			r, name = f, *verdictsPath
		}
		vs, err := parseTriageVerdicts(r, name)
		if err != nil {
			return fail(2, "%v", err)
		}
		verdicts = vs
	}
	for _, group := range []struct {
		verdict string
		items   []string
	}{{triageRight, right}, {triageWrong, wrong}, {triageNotSure, notSure}} {
		for _, item := range group.items {
			id, reason, _ := strings.Cut(item, "=")
			verdicts = append(verdicts, triageVerdict{ID: strings.TrimSpace(id), Verdict: group.verdict, Reason: strings.TrimSpace(reason)})
		}
	}
	if err := checkTriageVerdicts(verdicts, known); err != nil {
		return fail(2, "%v; nothing was written", err)
	}
	if *ask {
		judged := map[string]bool{}
		for _, v := range verdicts {
			judged[v.ID] = true
		}
		prompts := stdout
		if *out == "-" {
			prompts = stderr // standard output is the file
		}
		verdicts = append(verdicts, askTriage(stdin, prompts, all, judged)...)
	}
	if len(verdicts) == 0 {
		return fail(2, "no verdicts: pass -verdicts FILE, -wrong ID=REASON, -right ID, -notsure ID or -ask (costhound triage -from %s -template prints a file to fill in)", *from)
	}

	reasons := make([]string, len(verdicts))
	for i, v := range verdicts {
		reasons[i] = v.Reason
	}
	redacted, reasons, note, err := triageRedact(kind, body, reasons, *redactKey, *redactMap)
	if err != nil {
		return fail(1, "%v", err)
	}
	file := buildTriageFile(in, kind, all, acked, verdicts, redacted, reasons, note)
	b, err := json.MarshalIndent(file, "", "  ")
	if err != nil {
		return fail(1, "%v", err)
	}
	b = append(b, '\n')
	if *out == "-" {
		stdout.Write(b)
		return 0
	}
	if err := os.WriteFile(*out, b, 0o600); err != nil {
		return fail(1, "%v", err)
	}
	s := file.Summary
	fmt.Fprintf(stdout, "Wrote %s: %d of %d finding(s) judged (%d right, %d wrong, %d not sure).\n", *out, s.Findings-s.Untriaged, s.Findings, s.Right, s.Wrong, s.NotSure)
	fmt.Fprintf(stdout, "Nothing was sent. Names and IDs in it are keyed tokens (finding IDs are kept); a name only your reason mentions is not known to the redactor, so read the file once before you share it.\n")
	if s.Wrong > 0 {
		fmt.Fprintf(stdout, "To report the wrong finding(s), open %s and attach the file. The form's fields:\n", triageIssueURL)
		for _, e := range file.Verdicts {
			if e.Verdict == triageWrong {
				fmt.Fprintf(stdout, "  Finding ID %s · Check %s · Cloud %s · costhound version %s\n", e.ID, e.Check, triageCloudLabel(kind), triageVersionLabel(in))
			}
		}
	}
	return 0
}

func triageCloudLabel(kind string) string {
	switch kind {
	case "azure":
		return "Azure (preview)"
	case "gcp":
		return "Google Cloud (preview)"
	}
	return "AWS"
}

func triageVersionLabel(in triageInput) string {
	if in.Plan == "" {
		return in.Version
	}
	return in.Version + " (" + in.Plan + ")"
}

// normalTriageVerdict maps what a user may type to one of the three verdicts.
func normalTriageVerdict(s string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "right", "r", "correct", "ok":
		return triageRight, true
	case "wrong", "w", "false":
		return triageWrong, true
	case "notsure", "not-sure", "not_sure", "unsure", "n":
		return triageNotSure, true
	}
	return "", false
}

// parseTriageVerdicts reads a verdict file: "<id> <verdict> <reason…>" per
// line. Blank lines, # comments and lines still at "?" (the template's
// unanswered ones) are skipped.
func parseTriageVerdicts(r io.Reader, name string) ([]triageVerdict, error) {
	var out []triageVerdict
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			return nil, fmt.Errorf("%s line %d: want <finding id> <right|wrong|notsure> <reason>", name, n)
		}
		if fields[1] == "?" {
			continue
		}
		verdict, ok := normalTriageVerdict(fields[1])
		if !ok {
			return nil, fmt.Errorf("%s line %d: verdict %q is not right, wrong or notsure", name, n, fields[1])
		}
		out = append(out, triageVerdict{ID: fields[0], Verdict: verdict, Reason: strings.Join(fields[2:], " ")})
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	return out, nil
}

// checkTriageVerdicts refuses a verdict for a finding the report doesn't
// hold, two verdicts for one finding, and a "wrong" with no reason (the
// reason is the part that fixes a check).
func checkTriageVerdicts(vs []triageVerdict, known map[string]bool) error {
	seen := map[string]bool{}
	var unknown []string
	for _, v := range vs {
		switch {
		case v.ID == "":
			return errors.New("a verdict has no finding ID")
		case seen[v.ID]:
			return fmt.Errorf("%s has more than one verdict", v.ID)
		case v.Verdict == triageWrong && v.Reason == "":
			return fmt.Errorf("%s is marked wrong with no reason: say what the resource is really for, or what the right price is (-wrong %s=\"...\")", v.ID, v.ID)
		}
		seen[v.ID] = true
		if !known[v.ID] {
			unknown = append(unknown, v.ID)
		}
	}
	if len(unknown) > 0 {
		return fmt.Errorf("not in the report: %s (IDs are the \"id\" of each finding in the JSON)", strings.Join(unknown, ", "))
	}
	return nil
}

func triageLine(f checks.Finding, acked bool) string {
	price := "not priced"
	if f.Priced {
		price = fmt.Sprintf("$%.2f/mo", f.MonthlyUSD)
	}
	line := fmt.Sprintf("[%s] %s · %s · %s", f.Check, f.Region, price, f.Resource)
	if acked {
		line += " (acknowledged)"
	}
	return line
}

// writeTriageTemplate prints a verdict file with every finding at "?".
func writeTriageTemplate(w io.Writer, from, kind string, all []checks.Finding, acked map[string]bool) {
	fmt.Fprintf(w, "# costhound triage: verdicts for %s (%s, %d finding(s)).\n", from, triageCloudLabel(kind), len(all))
	fmt.Fprintf(w, "# This file names your resources: keep it local. Only the file costhound triage writes is redacted.\n")
	fmt.Fprintf(w, "# Replace a \"?\" with right, wrong or notsure and add a reason (needed for wrong). Lines left at \"?\" are skipped.\n")
	fmt.Fprintf(w, "# Then: costhound triage -from %s -verdicts <this file>\n", from)
	for _, f := range all {
		fmt.Fprintf(w, "\n# %s\n#   %s\n%s ?\n", triageLine(f, acked[f.ID]), strings.ReplaceAll(f.Detail, "\n", " "), f.ID)
	}
}

// askTriage asks about each finding not judged yet. It reads answers line by
// line, so it works on a terminal and from a pipe alike; the end of the
// input stops it and keeps what was answered.
func askTriage(in io.Reader, out io.Writer, all []checks.Finding, judged map[string]bool) []triageVerdict {
	var vs []triageVerdict
	sc := bufio.NewScanner(in)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	read := func() (string, bool) {
		if !sc.Scan() {
			return "", false
		}
		return strings.TrimSpace(sc.Text()), true
	}
	left := 0
	for _, f := range all {
		if !judged[f.ID] {
			left++
		}
	}
	n := 0
	for _, f := range all {
		if judged[f.ID] {
			continue
		}
		n++
		fmt.Fprintf(out, "\n%d/%d  %s  %s\n  %s\n", n, left, f.ID, triageLine(f, false), f.Detail)
		var verdict string
		for verdict == "" {
			fmt.Fprint(out, "  right, wrong, notsure, skip or quit [r/w/n/s/q]? ")
			answer, ok := read()
			if !ok {
				return vs
			}
			switch strings.ToLower(answer) {
			case "s", "skip", "":
				verdict = "skip"
			case "q", "quit":
				return vs
			default:
				if v, ok := normalTriageVerdict(answer); ok {
					verdict = v
				}
			}
		}
		if verdict == "skip" {
			continue
		}
		prompt := "  reason (optional): "
		if verdict == triageWrong {
			prompt = "  why is it wrong (what it is really for, or the right price)? "
		}
		reason := ""
		for {
			fmt.Fprint(out, prompt)
			answer, ok := read()
			if !ok {
				if verdict != triageWrong {
					vs = append(vs, triageVerdict{ID: f.ID, Verdict: verdict})
				}
				return vs
			}
			if reason = answer; reason != "" || verdict != triageWrong {
				break
			}
		}
		vs = append(vs, triageVerdict{ID: f.ID, Verdict: verdict, Reason: reason})
	}
	fmt.Fprintln(out)
	return vs
}

// buildTriageFile joins the verdicts with the redacted findings. Verdicts
// come out in the report's order, so the same answers give the same file.
func buildTriageFile(in triageInput, kind string, all []checks.Finding, acked map[string]bool, verdicts []triageVerdict, redacted map[string]checks.Finding, reasons []string, note string) triageFile {
	file := triageFile{
		Tool: "costhound", Kind: "triage", Format: 1,
		Version: in.Version, Plan: in.Plan, Cloud: kind,
		Findings: len(all), ByCheck: map[string]triageCount{}, Verdicts: []triageEntry{},
		Redaction: "finding IDs, check names, regions, prices and confidence are as the scan printed them; " + note,
	}
	if version != in.Version {
		file.TriagedWith = version
	}
	if !in.ScannedAt.IsZero() {
		file.ScannedOn = in.ScannedAt.UTC().Format("2006-01-02")
	}
	type judged struct {
		verdict, reason string
	}
	byID := map[string]judged{}
	for i, v := range verdicts {
		byID[v.ID] = judged{v.Verdict, reasons[i]}
	}
	count := func(c triageCount, verdict string) triageCount {
		c.Findings++
		switch verdict {
		case triageRight:
			c.Right++
		case triageWrong:
			c.Wrong++
		case triageNotSure:
			c.NotSure++
		default:
			c.Untriaged++
		}
		return c
	}
	for _, f := range all {
		j, ok := byID[f.ID]
		file.Summary = count(file.Summary, j.verdict)
		file.ByCheck[f.Check] = count(file.ByCheck[f.Check], j.verdict)
		if !ok {
			continue
		}
		delete(byID, f.ID) // a report that holds an ID twice gets one entry
		r := redacted[f.ID]
		file.Verdicts = append(file.Verdicts, triageEntry{
			ID: f.ID, Check: f.Check, Region: r.Region, Verdict: j.verdict, Reason: j.reason,
			MonthlyUSD: f.MonthlyUSD, Priced: f.Priced, Confidence: f.Confidence, Acknowledged: acked[f.ID],
			Resource: r.Resource, Detail: r.Detail, Why: r.Why, Evidence: r.Evidence,
		})
	}
	return file
}
