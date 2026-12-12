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
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash isn't installed")
	}
	if _, err := exec.LookPath("jq"); err != nil {
		t.Skip("jq isn't installed")
	}
	script, err := filepath.Abs(filepath.Join("scripts", "action", "scan.sh"))
	if err != nil {
		t.Fatal(err)
	}
	bin := filepath.Join(t.TempDir(), "costhound")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\ncat \"$FAKE_REPORT\"\nexit \"$FAKE_RC\"\n"), 0o755); err != nil {
		t.Fatal(err)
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
			dir := t.TempDir()
			fixture := filepath.Join(dir, "fixture.json")
			if err := os.WriteFile(fixture, []byte(c.report), 0o644); err != nil {
				t.Fatal(err)
			}
			report := filepath.Join(dir, "out", "costhound-report.json")
			output, summary := filepath.Join(dir, "github-output"), filepath.Join(dir, "step-summary")
			cmd := exec.Command(bash, script)
			cmd.Env = []string{
				"PATH=" + os.Getenv("PATH"),
				"COSTHOUND_BIN=" + bin, "FAKE_REPORT=" + fixture, "FAKE_RC=" + c.rc,
				"INPUT_CLOUD=" + c.cloud, "INPUT_SUMMARY=" + c.summary, "INPUT_REPORT=" + report,
				"GITHUB_OUTPUT=" + output, "GITHUB_STEP_SUMMARY=" + summary,
			}
			out, err := cmd.CombinedOutput()
			var exit *exec.ExitError
			if code := "0"; err != nil {
				if !errors.As(err, &exit) {
					t.Fatalf("scan.sh didn't run: %v", err)
				}
				code = strings.TrimSpace(strings.TrimPrefix(exit.String(), "exit status "))
				if code != c.rc {
					t.Fatalf("scan.sh exited %s, want costhound's %s\n%s", code, c.rc, out)
				}
			} else if c.rc != "0" {
				t.Fatalf("scan.sh exited 0, want costhound's %s\n%s", c.rc, out)
			}
			gotOutputs, _ := os.ReadFile(output)
			if want := strings.ReplaceAll(c.wantOutputs, "{report}", report); string(gotOutputs) != want {
				t.Errorf("step outputs =\n%s\nwant\n%s", gotOutputs, want)
			}
			gotSummary, _ := os.ReadFile(summary)
			if string(gotSummary) != c.wantSummary {
				t.Errorf("job summary =\n%s\nwant\n%s", gotSummary, c.wantSummary)
			}
		})
	}
}
