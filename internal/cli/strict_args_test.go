package cli

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"

	"github.com/ThePun1sh3R/costhound/internal/checks"
)

// TestStrayWordNeverReadsAWS runs the CLI entry point in both builds. Flag
// parsing stops at the first word that isn't a flag, so `costhound scan
// -profile prod` used to drop -profile and scan the default AWS login. A stray
// word must stop the run before the AWS config is read; real commands must
// still dispatch.
func TestStrayWordNeverReadsAWS(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	t.Setenv("COSTHOUND_LICENSE", "")
	// Even if a path skipped the loader below, the SDK would find no login.
	t.Setenv("AWS_CONFIG_FILE", filepath.Join(home, "no-aws-config"))
	t.Setenv("AWS_SHARED_CREDENTIALS_FILE", filepath.Join(home, "no-aws-credentials"))
	for _, k := range []string{"AWS_PROFILE", "AWS_DEFAULT_PROFILE", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_WEB_IDENTITY_TOKEN_FILE", "AWS_ROLE_ARN", "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "AWS_CONTAINER_CREDENTIALS_FULL_URI", "AWS_CONTAINER_AUTHORIZATION_TOKEN"} {
		t.Setenv(k, "")
	}
	t.Setenv("AWS_EC2_METADATA_DISABLED", "true")

	var loads []string
	orig := loadAWSConfig
	loadAWSConfig = func(_ context.Context, opts ...func(*config.LoadOptions) error) (aws.Config, error) {
		var o config.LoadOptions
		for _, f := range opts {
			_ = f(&o)
		}
		loads = append(loads, "profile="+o.SharedConfigProfile)
		return aws.Config{}, errors.New("test: the AWS config must not be read")
	}
	t.Cleanup(func() { loadAWSConfig = orig })

	const stray = "unknown command or argument"
	// The release runs the Azure and GCP scans (here they stop on a missing
	// scope flag); a build from source points to the release.
	cloudMsg := map[string]string{"azure": "costhound azure: -tenant", "gcp": "costhound gcp: -projects"}
	if !checks.BuildHasPro {
		cloudMsg = map[string]string{"azure": "this open-source build covers AWS", "gcp": "this open-source build covers AWS"}
	}
	tests := []struct {
		args   []string
		code   int
		stderr string   // must appear on stderr
		stdout string   // must appear on stdout
		loads  []string // AWS config loads expected (nil: none)
	}{
		{args: []string{"scan"}, code: 2, stderr: stray + ` "scan", so nothing was scanned`},
		{args: []string{"scan", "-profile", "x"}, code: 2, stderr: stray + ` "scan"`},
		{args: []string{"aws", "-profile", "x"}, code: 2, stderr: stray + ` "aws"`},
		{args: []string{"-json", "extra"}, code: 2, stderr: stray + ` "extra"`},
		{args: []string{"-profile", "x", "extra"}, code: 2, stderr: stray + ` "extra"`},
		{args: []string{"-profile", "x", "checks"}, code: 2, stderr: stray + ` "checks"`},
		{args: []string{"-no-fix", "true"}, code: 2, stderr: stray + ` "true"`},
		{args: []string{"version", "extra"}, code: 2, stderr: stray + ` "extra"`},
		{args: []string{"help"}, code: 0, stderr: "Usage: costhound [flags]"},
		{args: []string{"-help"}, code: 0, stderr: "Usage: costhound [flags]"},
		{args: []string{"version"}, code: 0, stdout: "(free)"},
		{args: []string{"-version"}, code: 0, stdout: "(free)"},
		{args: []string{"buy", "team", "-profile", "x"}, code: 2, stderr: `costhound buy: unknown argument "team"`},
		{args: []string{"checks"}, code: 0, stdout: "unattached-ebs"},
		{args: []string{"explain"}, code: 2, stderr: "usage: costhound explain"},
		{args: []string{"azure"}, code: 2, stderr: cloudMsg["azure"]},
		{args: []string{"gcp"}, code: 2, stderr: cloudMsg["gcp"]},
		// Controls: flags only still reach the loader (the fake one), so the
		// rows above prove something.
		{args: []string{"-profile", "strictargs-test", "-regions", "eu-north-1"}, code: 1, stderr: "the AWS config must not be read", loads: []string{"profile=strictargs-test"}},
		{args: []string{"buy", "-profile", "strictargs-test"}, code: 0, stdout: buySite, loads: []string{"profile=strictargs-test"}},
	}
	for _, tc := range tests {
		t.Run(strings.Join(tc.args, " "), func(t *testing.T) {
			loads = nil
			code, stdout, stderr := runWithOutput(t, tc.args)
			if code != tc.code {
				t.Errorf("exit %d, want %d\nstderr: %s", code, tc.code, stderr)
			}
			if !slices.Equal(loads, tc.loads) {
				t.Errorf("AWS config loads %q, want %q", loads, tc.loads)
			}
			if !strings.Contains(stderr, tc.stderr) {
				t.Errorf("stderr lacks %q:\n%s", tc.stderr, stderr)
			}
			if !strings.Contains(stdout, tc.stdout) {
				t.Errorf("stdout lacks %q:\n%s", tc.stdout, stdout)
			}
			if !strings.Contains(tc.stderr, stray) && strings.Contains(stderr, stray) {
				t.Errorf("a real command was refused as a stray word:\n%s", stderr)
			}
		})
	}
}

// runWithOutput calls run with stdout and stderr sent to files (a pipe could
// fill up and block on a long check list).
func runWithOutput(t *testing.T, args []string) (int, string, string) {
	t.Helper()
	dir := t.TempDir()
	outF, err := os.Create(filepath.Join(dir, "stdout"))
	if err != nil {
		t.Fatal(err)
	}
	errF, err := os.Create(filepath.Join(dir, "stderr"))
	if err != nil {
		t.Fatal(err)
	}
	oldOut, oldErr := os.Stdout, os.Stderr
	os.Stdout, os.Stderr = outF, errF
	code := func() int {
		defer func() { os.Stdout, os.Stderr = oldOut, oldErr }()
		return run(args)
	}()
	outF.Close()
	errF.Close()
	stdout, _ := os.ReadFile(outF.Name())
	stderr, _ := os.ReadFile(errF.Name())
	return code, string(stdout), string(stderr)
}
