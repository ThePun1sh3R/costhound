//go:build !pro

package cli

import (
	"bytes"
	"os"
	"strings"
	"testing"
)

func TestAzureGCPFreeBuildMessage(t *testing.T) {
	for _, cmd := range []string{"azure", "gcp"} {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		old := os.Stderr
		os.Stderr = w
		code := run([]string{cmd})
		w.Close()
		os.Stderr = old
		var errBuf bytes.Buffer
		_, _ = errBuf.ReadFrom(r)
		if code != 2 {
			t.Fatalf("%s exit %d, want 2", cmd, code)
		}
		s := errBuf.String()
		if !strings.Contains(s, "free on one subscription or project (preview); this open-source build covers AWS") || !strings.Contains(s, "/releases/latest") {
			t.Fatalf("%s message missing the release link:\n%s", cmd, s)
		}
		if strings.Contains(s, "not in builds from source") {
			t.Fatalf("%s still says source-only:\n%s", cmd, s)
		}
	}
}
