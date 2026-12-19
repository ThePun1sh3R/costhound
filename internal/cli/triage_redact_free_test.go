//go:build !pro

package cli

// A build from source has no redactor. `costhound triage` must then write no
// triage file at all, whatever the report, the verdicts and the flags are:
// an unredacted file must never exist.
//
// EVERY VALUE IN THIS FILE IS A FAKE FIXTURE: the account is zeros, the IDs
// are 0deadbeef…, the address is from TEST-NET-3 (RFC 5737), names start
// with "fake".

import (
	"bytes"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// Fake reports, one per cloud, as `costhound -json` writes them.
var freeTriageReports = map[string]string{
	"aws": `{"tool":"costhound","version":"v9.9.9","plan":"free","account":"000000000000","findings":[` +
		`{"id":"ch_0000000001","key":"vol-0deadbeef00000001","check":"unattached-ebs","region":"eu-north-1","resource":"vol-0deadbeef00000001 (fake-restore-data)","detail":"volume vol-0deadbeef00000001, last on i-0deadbeef00000002","why":"address 203.0.113.30","evidence":["arn:aws:ec2:eu-north-1:000000000000:volume/vol-0deadbeef00000001"]},` +
		`{"id":"ch_0000000002","key":"nat-0deadbeef00000005","check":"idle-nat","region":"eu-west-1","resource":"nat-0deadbeef00000005 (fake-egress-shared)","detail":"no traffic"}],` +
		`"acknowledged":[{"id":"ch_0000000003","check":"old-snapshot","region":"eu-north-1","resource":"snap-0deadbeef00000009 (fake-legal-hold)","detail":"old","ack_reason":"fake-ack-note"}]}`,
	"azure": `{"tool":"costhound","version":"v9.9.9","plan":"free","cloud":"azure","tenant_id":"00000000-0000-4000-8000-000000000002","subscription_ids":["00000000-0000-4000-8000-000000000001"],"findings":[` +
		`{"id":"ch_0000000001","key":"/subscriptions/00000000-0000-4000-8000-000000000001/resourceGroups/rg-fake-billing/providers/Microsoft.Compute/disks/fake-disk-ledger","check":"azure-unattached-disk","region":"westeurope","resource":"fake-disk-ledger","detail":"disk fake-disk-ledger is unattached"},` +
		`{"id":"ch_0000000002","check":"azure-unused-public-ip","region":"westeurope","resource":"fake-pip-web","detail":"public IP 203.0.113.30"}]}`,
	"gcp": `{"tool":"costhound","version":"v9.9.9","plan":"free","cloud":"gcp","project_ids":["fake-project-000001"],"findings":[` +
		`{"id":"ch_0000000001","key":"//compute.googleapis.com/projects/fake-project-000001/zones/europe-west1-b/disks/fake-ledger-disk","check":"gcp-unattached-disk","region":"europe-west1","resource":"fake-ledger-disk","detail":"disk fake-ledger-disk is not attached"},` +
		`{"id":"ch_0000000002","check":"gcp-unused-address","region":"europe-west1","resource":"fake-ip-web","detail":"static address 203.0.113.30"}]}`,
}

// The fake values of those reports: none may be printed where a file would go.
var freeTriageSecrets = []string{"000000000000", "vol-0deadbeef00000001", "i-0deadbeef00000002", "203.0.113.30", "fake-restore-data", "nat-0deadbeef00000005",
	"fake-egress-shared", "snap-0deadbeef00000009", "fake-legal-hold", "fake-ack-note", "00000000-0000-4000-8000-000000000001", "00000000-0000-4000-8000-000000000002",
	"rg-fake-billing", "fake-disk-ledger", "fake-pip-web", "fake-project-000001", "fake-ledger-disk", "fake-ip-web"}

func freeTriageFiles(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	return names
}

// Every way to hand in verdicts, for every cloud, to a file, to a file that
// already exists, to the default file name and to standard output: exit 1,
// the reason why, and no file.
func TestTriageSourceBuildNeverWrites(t *testing.T) {
	for cloud, body := range freeTriageReports {
		for _, tc := range []struct {
			name  string
			stdin string
			args  []string // without -from and -out
			file  string   // a verdict file's content ("" = none)
		}{
			{"right", "", []string{"-right", "ch_0000000001"}, ""},
			{"wrong-with-reason", "", []string{"-wrong", "ch_0000000001=fake-restore-data is in use by i-0deadbeef00000002"}, ""},
			{"notsure", "", []string{"-notsure", "ch_0000000002=maybe"}, ""},
			{"all-three", "", []string{"-right", "ch_0000000001", "-wrong", "ch_0000000002=no"}, ""},
			{"verdict-file", "", []string{"-verdicts", "VERDICTS"}, "ch_0000000001 wrong it is in use\nch_0000000002 right\n"},
			{"verdicts-on-stdin", "ch_0000000001 wrong it is in use\n", []string{"-verdicts", "-"}, ""},
			{"ask", "w\nit is in use\nr\n\n", []string{"-ask"}, ""},
			{"with-redact-key-and-map", "", []string{"-right", "ch_0000000001", "-redact-key", "KEY", "-redact-map", "MAP"}, ""},
		} {
			for _, out := range []string{"file", "existing", "default", "stdout"} {
				t.Run(cloud+"/"+tc.name+"/"+out, func(t *testing.T) {
					dir := t.TempDir()
					t.Chdir(dir) // the default -out is a file in the working folder
					from := filepath.Join(dir, "report.json")
					if err := os.WriteFile(from, []byte(body), 0o600); err != nil {
						t.Fatal(err)
					}
					args := []string{"-from", from}
					for _, a := range tc.args {
						switch a {
						case "VERDICTS":
							a = filepath.Join(dir, "verdicts.txt")
							os.WriteFile(a, []byte(tc.file), 0o600)
						case "KEY":
							a = filepath.Join(dir, "redact.key")
						case "MAP":
							a = filepath.Join(dir, "map.json")
						}
						args = append(args, a)
					}
					target := filepath.Join(dir, "triage.json")
					switch out {
					case "file":
						args = append(args, "-out", target)
					case "existing":
						os.WriteFile(target, []byte("sentinel"), 0o600)
						args = append(args, "-out", target)
					case "stdout":
						args = append(args, "-out", "-")
					}
					before := freeTriageFiles(t, dir)
					var stdout, stderr bytes.Buffer
					code := triage(args, strings.NewReader(tc.stdin), &stdout, &stderr)
					if code != 1 || !strings.Contains(stderr.String(), "official costhound release") {
						t.Errorf("exit %d: %s", code, stderr.String())
					}
					if after := freeTriageFiles(t, dir); strings.Join(after, ",") != strings.Join(before, ",") {
						t.Errorf("the folder changed: %v, was %v", after, before)
					}
					if out == "existing" {
						if b, _ := os.ReadFile(target); string(b) != "sentinel" {
							t.Errorf("the file at -out was changed: %q", b)
						}
					}
					// -ask shows the findings to the user who is asked about them (on standard
					// error with -out -); nothing else may print a value of the report.
					checked := stdout.String()
					if tc.name == "ask" && out != "stdout" {
						checked = ""
					}
					if strings.Contains(checked, `"verdicts"`) || strings.Contains(checked, `"kind"`) {
						t.Errorf("a triage file was printed:\n%s", checked)
					}
					for _, secret := range freeTriageSecrets {
						if strings.Contains(checked, secret) {
							t.Errorf("%q was printed to standard output:\n%s", secret, checked)
						}
					}
				})
			}
		}
	}
}

// FuzzTriageSourceBuildNeverWrites: any reason and any verdict file. A build
// from source exits non-zero and leaves no file, and prints no triage file.
func FuzzTriageSourceBuildNeverWrites(f *testing.F) {
	f.Add("fake-restore-data is in use by i-0deadbeef00000002", "ch_0000000002 right\n", uint8(0))
	f.Add("", "", uint8(1))
	f.Add("=", "ch_0000000001 wrong 203.0.113.30\n", uint8(2))
	f.Add("生产 ✅", "ch_ffffffffff ?\n\x00", uint8(3))
	f.Fuzz(func(t *testing.T, reason, verdicts string, pick uint8) {
		cloud := []string{"aws", "azure", "gcp"}[int(pick)%3]
		dir := t.TempDir()
		from := filepath.Join(dir, "report.json")
		if err := os.WriteFile(from, []byte(freeTriageReports[cloud]), 0o600); err != nil {
			t.Fatal(err)
		}
		out := filepath.Join(dir, "triage.json")
		args := []string{"-from", from, "-out", out, "-redact-map", filepath.Join(dir, "map.json"), "-redact-key", filepath.Join(dir, "redact.key")}
		if pick&4 == 0 {
			args = append(args, "-wrong", "ch_0000000001="+reason)
		}
		if pick&8 == 0 {
			args = append(args, "-verdicts", "-")
		}
		if pick&16 != 0 {
			args[3] = "-"
		}
		var stdout, stderr bytes.Buffer
		code := triage(args, strings.NewReader(verdicts), &stdout, &stderr)
		if code == 0 {
			t.Fatalf("a build from source exited 0:\n%s", stdout.String())
		}
		if names := freeTriageFiles(t, dir); len(names) != 1 {
			t.Fatalf("files were written: %v", names)
		}
		if stdout.Len() != 0 {
			t.Fatalf("standard output is not empty: %q", stdout.String())
		}
	})
}
