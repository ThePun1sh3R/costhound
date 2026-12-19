//go:build !pro

package cli

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A build from source has no redactor, so it writes no triage file at all
// rather than an unredacted one.
func TestTriageSourceBuildWritesNothing(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "report.json")
	os.WriteFile(path, []byte(`{"tool":"costhound","version":"v1","account":"123456789012","findings":[{"id":"ch_aaaaaaaaaa","check":"unattached-ebs","region":"eu-north-1","resource":"vol-0abc1234def567890"}]}`), 0o600)
	out := filepath.Join(dir, "triage.json")
	var stdout, stderr bytes.Buffer
	code := triage([]string{"-from", path, "-right", "ch_aaaaaaaaaa", "-out", out}, strings.NewReader(""), &stdout, &stderr)
	if code != 1 || !strings.Contains(stderr.String(), "official costhound release") {
		t.Errorf("exit %d: %s", code, stderr.String())
	}
	if _, err := os.Stat(out); err == nil {
		t.Error("a triage file was written without a redactor")
	}
}
