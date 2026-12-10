package cli

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestMainRecoversPanic(t *testing.T) {
	const child = "COSTHOUND_TEST_MAIN_PANIC"
	if os.Getenv(child) == "1" {
		os.Args = nil // Force a panic in Main before any scan or output.
		Main("v0.13.1")
		return
	}
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"0", "1"} {
		t.Run("debug="+mode, func(t *testing.T) {
			t.Setenv(child, "1")
			t.Setenv("COSTHOUND_DEBUG", mode)
			cmd := exec.Command(executable, "-test.run=^TestMainRecoversPanic$")
			cmd.Dir = filepath.Join("internal", "cli") // TestMain moves back to the repo root.
			out, err := cmd.Output()
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.ExitCode() != 1 || len(out) != 0 {
				t.Fatalf("exit=%v stdout=%q", err, out)
			}
			stderr := string(exit.Stderr)
			line, stack, _ := strings.Cut(stderr, "\n")
			for _, want := range []string{"costhound v0.13.1", "slice bounds out of range", "nothing was changed", "https://github.com/ThePun1sh3R/costhound/issues"} {
				if !strings.Contains(line, want) {
					t.Errorf("missing %q in %q", want, line)
				}
			}
			if mode == "0" && (stack != "" || strings.Contains(stderr, "goroutine") || strings.Count(stderr, "\n") != 1) {
				t.Errorf("expected one plain stderr line, got %q", stderr)
			}
			if mode == "1" && !strings.Contains(stack, "goroutine") {
				t.Errorf("expected debug stack, got %q", stderr)
			}
		})
	}
}
