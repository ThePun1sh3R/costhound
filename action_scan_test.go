package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The GitHub Action's scan step (scripts/action/scan.sh) on a stand-in
// costhound that prints a fixed JSON report: a full scan's outputs and job
// summary are what they always were; a scan cut by -timeout or a signal
// (the report's "incomplete") sets incomplete=true and says so in the
// summary heading.
func TestActionScanScriptMarksACutScan(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the stand-in binary is a shell script")
	}
	bash, script, bin := actionScanSetup(t)
	if _, err := exec.LookPath("jq"); err != nil {
		t.Skip("skipped: jq isn't installed here, and scan.sh reads the report (and its incomplete mark) with jq; TestActionScanScriptWithoutJQ covers a runner without it")
	}

	const findings = `"plan":"team","total_monthly_usd":103.65,"findings":[` +
		`{"check":"unattached-ebs","region":"eu-west-1","resource":"vol-1","monthly_usd":100,"priced":true,"confidence":"high"},` +
		`{"check":"idle-ip","region":"us-east-1","resource":"203.0.113.1","monthly_usd":3.65,"priced":true,"confidence":"high"},` +
		`{"check":"old-instance-type","region":"eu-west-1","resource":"i-1","priced":false}]`
	const table = "| Check | Findings | $/month |\n|---|---:|---:|\n" +
		"| unattached-ebs | 1 | 100.00 |\n| idle-ip | 1 | 3.65 |\n| old-instance-type | 1 | 0.00 |\n"
	const rows = "\n| $/month | Region | Resource | Check | Confidence |\n|---:|---|---|---|---|\n" +
		"| 100.00 | eu-west-1 | vol-1 | unattached-ebs | high |\n| 3.65 | us-east-1 | 203.0.113.1 | idle-ip | high |\n" +
		"| 0.00 | eu-west-1 | i-1 | old-instance-type |  |\n"
	outputs := func(rc string, total string, n string) string {
		return "exit-code=" + rc + "\nreport={report}\ntotal-monthly-usd=" + total + "\nfindings=" + n + "\n"
	}

	cases := []struct {
		name, cloud, summary, report, rc string
		wantOutputs, wantSummary         string
	}{
		{
			name: "full scan: totals as before", cloud: "aws", summary: "totals", rc: "0",
			report:      `{` + findings + `}`,
			wantOutputs: outputs("0", "103.65", "3"),
			wantSummary: "### costhound (aws): $103.65 / month of estimated waste\n\n3 findings (1 without a price), plan: team, exit code 0.\n\n" + table,
		},
		{
			name: "full scan: findings as before", cloud: "aws", summary: "findings", rc: "3",
			report:      `{` + findings + `}`,
			wantOutputs: outputs("3", "103.65", "3"),
			wantSummary: "### costhound (aws): $103.65 / month of estimated waste\n\n3 findings (1 without a price), plan: team, exit code 3.\n\n" + table + rows,
		},
		{
			name: "cut by -timeout", cloud: "aws", summary: "totals", rc: "0",
			report:      `{"incomplete":"timeout",` + findings + `}`,
			wantOutputs: outputs("0", "103.65", "3") + "incomplete=true\n",
			wantSummary: "### costhound (aws): incomplete scan (stopped by -timeout): $103.65 / month of estimated waste in what was read\n\n" +
				"3 findings (1 without a price), plan: team, exit code 0.\n\n" + table,
		},
		{
			name: "interrupted", cloud: "gcp", summary: "findings", rc: "130",
			report:      `{"incomplete":"interrupted",` + findings + `}`,
			wantOutputs: outputs("130", "103.65", "3") + "incomplete=true\n",
			wantSummary: "### costhound (gcp): incomplete scan (interrupted by SIGINT or SIGTERM): $103.65 / month of estimated waste in what was read\n\n" +
				"3 findings (1 without a price), plan: team, exit code 130.\n\n" + table + rows,
		},
		{
			name: "the AWS login expired", cloud: "aws", summary: "totals", rc: "1",
			report:      `{"incomplete":"credentials",` + findings + `}`,
			wantOutputs: outputs("1", "103.65", "3") + "incomplete=true\n",
			wantSummary: "### costhound (aws): incomplete scan (the AWS login expired): $103.65 / month of estimated waste in what was read\n\n" +
				"3 findings (1 without a price), plan: team, exit code 1.\n\n" + table,
		},
		{
			name: "a Google Cloud project not read", cloud: "gcp", summary: "totals", rc: "0",
			report:      `{"incomplete":"unread-project",` + findings + `}`,
			wantOutputs: outputs("0", "103.65", "3") + "incomplete=true\n",
			wantSummary: "### costhound (gcp): incomplete scan (a project could not be read): $103.65 / month of estimated waste in what was read\n\n" +
				"3 findings (1 without a price), plan: team, exit code 0.\n\n" + table,
		},
		{
			name: "a reason this script doesn't know", cloud: "azure", summary: "totals", rc: "0",
			report:      `{"incomplete":"<b>x</b>","plan":"team","total_monthly_usd":0,"findings":[]}`,
			wantOutputs: outputs("0", "0.00", "0") + "incomplete=true\n",
			wantSummary: "### costhound (azure): incomplete scan (stopped early): $0.00 / month of estimated waste in what was read\n\n" +
				"0 findings (0 without a price), plan: team, exit code 0.\n",
		},
		{
			name: "no report", cloud: "aws", summary: "totals", rc: "1",
			report:      `costhound: can't list regions`,
			wantOutputs: outputs("1", "0.00", "0"),
			wantSummary: "### costhound (aws): no report\n\ncosthound exited with code 1 before writing a report; the step log says why.\n",
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			runActionScan(t, bash, script, bin, os.Getenv("PATH"), c.cloud, c.summary, c.report, c.rc, c.wantOutputs, c.wantSummary)
		})
	}
}

// On a runner without jq (docs/github-action.md says so) the outputs stay
// 0, 0 and no incomplete line, even for a cut scan, and the summary asks
// for jq. The PATH holds only the tools scan.sh and the stand-in use.
func TestActionScanScriptWithoutJQ(t *testing.T) {
	bash, script, bin := actionScanSetup(t)
	tools := t.TempDir()
	for _, name := range []string{"cat", "dirname", "mkdir"} {
		p, err := exec.LookPath(name)
		if err != nil {
			t.Skipf("skipped: %s isn't installed here", name)
		}
		if err := os.Symlink(p, filepath.Join(tools, name)); err != nil {
			t.Fatal(err)
		}
	}
	runActionScan(t, bash, script, bin, tools, "aws", "totals",
		`{"incomplete":"timeout","plan":"team","total_monthly_usd":3.65,"findings":[{"check":"idle-ip","monthly_usd":3.65,"priced":true}]}`, "0",
		"exit-code=0\nreport={report}\ntotal-monthly-usd=0.00\nfindings=0\n",
		"### costhound (aws): no report\n\nExit code 0. Install jq on this runner for a summary.\n")
}

// actionScanSetup finds bash and the script and writes the stand-in
// costhound, which prints $FAKE_REPORT and exits $FAKE_RC.
func actionScanSetup(t *testing.T) (bash, script, bin string) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("skipped: the stand-in costhound is a shell script")
	}
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("skipped: bash isn't installed here, and scan.sh is a bash script")
	}
	if script, err = filepath.Abs(filepath.Join("scripts", "action", "scan.sh")); err != nil {
		t.Fatal(err)
	}
	bin = filepath.Join(t.TempDir(), "costhound")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\ncat \"$FAKE_REPORT\"\nexit \"$FAKE_RC\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return bash, script, bin
}

// runActionScan runs scan.sh once on a stand-in report and compares the
// step outputs ({report} is the report path) and the job summary.
func runActionScan(t *testing.T, bash, script, bin, path, cloud, summaryMode, fake, rc, wantOutputs, wantSummary string) {
	t.Helper()
	dir := t.TempDir()
	fixture := filepath.Join(dir, "fixture.json")
	if err := os.WriteFile(fixture, []byte(fake), 0o644); err != nil {
		t.Fatal(err)
	}
	report := filepath.Join(dir, "out", "costhound-report.json")
	output, summary := filepath.Join(dir, "github-output"), filepath.Join(dir, "step-summary")
	cmd := exec.Command(bash, script)
	cmd.Env = []string{
		"PATH=" + path,
		"COSTHOUND_BIN=" + bin, "FAKE_REPORT=" + fixture, "FAKE_RC=" + rc,
		"INPUT_CLOUD=" + cloud, "INPUT_SUMMARY=" + summaryMode, "INPUT_REPORT=" + report,
		"GITHUB_OUTPUT=" + output, "GITHUB_STEP_SUMMARY=" + summary,
	}
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if err != nil {
		if !errors.As(err, &exit) {
			t.Fatalf("scan.sh didn't run: %v", err)
		}
		if code := strings.TrimSpace(strings.TrimPrefix(exit.String(), "exit status ")); code != rc {
			t.Fatalf("scan.sh exited %s, want costhound's %s\n%s", code, rc, out)
		}
	} else if rc != "0" {
		t.Fatalf("scan.sh exited 0, want costhound's %s\n%s", rc, out)
	}
	gotOutputs, _ := os.ReadFile(output)
	if want := strings.ReplaceAll(wantOutputs, "{report}", report); string(gotOutputs) != want {
		t.Errorf("step outputs =\n%s\nwant\n%s", gotOutputs, want)
	}
	gotSummary, _ := os.ReadFile(summary)
	if string(gotSummary) != wantSummary {
		t.Errorf("job summary =\n%s\nwant\n%s", gotSummary, wantSummary)
	}
}
