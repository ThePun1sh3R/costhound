//go:build !pro

package cli

import (
	"errors"

	"github.com/ThePun1sh3R/costhound/internal/checks"
)

// triageRedact: the redactor is part of the official release, and a triage
// file is never written unredacted.
func triageRedact(string, []byte, []string, string, string) (map[string]checks.Finding, []string, string, error) {
	return nil, nil, "", errors.New("the redacted triage file (costhound triage) is in the official costhound release (free there, no license needed), not in builds from source")
}
