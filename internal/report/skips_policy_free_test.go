//go:build !pro

package report

import (
	"strings"
	"testing"
)

func TestSkipPolicyHintFree(t *testing.T) {
	hint := skipPolicyHintForActions([]string{"logs:DescribeLogGroups"})
	if !strings.Contains(hint, "iam-policy.json") {
		t.Fatalf("free hint must name iam-policy.json: %q", hint)
	}
	if strings.Contains(hint, "pro-services") || strings.Contains(hint, "(Pro)") {
		t.Fatalf("free hint must not mention Pro policy files: %q", hint)
	}
	proOnly := skipPolicyHintForActions([]string{"airflow:ListEnvironments"})
	if strings.Contains(proOnly, "pro-services") {
		t.Fatalf("free build must not name Pro file for pro-only APIs: %q", proOnly)
	}
	if !strings.Contains(proOnly, "the matching permission") {
		t.Fatalf("pro-only API on free build: %q", proOnly)
	}
}
