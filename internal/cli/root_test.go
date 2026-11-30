package cli

import (
	"os"
	"path/filepath"
	"testing"
)

// TestMain runs the tests from the module root: they read the README, the
// docs and the IAM policy files that live there.
func TestMain(m *testing.M) {
	if err := os.Chdir(filepath.Join("..", "..")); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}
