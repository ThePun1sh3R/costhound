package cli

import (
	"os"
	"path/filepath"
	"testing"
)

// TestMain runs the tests from the module root for access to the docs and IAM policies.
func TestMain(m *testing.M) {
	if err := os.Chdir(filepath.Join("..", "..")); err != nil {
		panic(err)
	}
	os.Exit(m.Run())
}
