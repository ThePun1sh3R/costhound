//go:build !pro

package report

import (
	"strings"
	"testing"
)

func TestSkipPolicyHintFree(t *testing.T) {
	hint := skipPolicyHint()
	if !strings.Contains(hint, "iam-policy.json") {
		t.Fatalf("free hint must name iam-policy.json: %q", hint)
	}
	if strings.Contains(hint, "pro-services") || strings.Contains(hint, "(Pro)") {
		t.Fatalf("free hint must not mention Pro policy files: %q", hint)
	}
	if skipPolicyFile() != "iam-policy.json" {
		t.Fatalf("skipPolicyFile = %q", skipPolicyFile())
	}
}
