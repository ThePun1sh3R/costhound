//go:build !pro

package report

import (
	"fmt"
	"strings"
	"testing"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/license"
)

func assertFreeUpsell(t *testing.T, out string) {
	t.Helper()
	n := checks.Count(license.PlanPro) + checks.Count(license.PlanTeam)
	want := fmt.Sprintf("The official release runs %d more AWS checks and the Azure and Google Cloud ones, also free on one account, each finding priced (", n)
	if !strings.Contains(out, want) {
		t.Errorf("public free upsell misses registry count (%d):\n%s", n, out)
	}
	if !strings.Contains(out, "extended support, ...): https://github.com/ThePun1sh3R/costhound/releases/latest") {
		t.Errorf("public free upsell misses the release link:\n%s", out)
	}
	if strings.Contains(out, "-pro-preview") {
		t.Errorf("public free build must not invite -pro-preview:\n%s", out)
	}
}

// The open-source upsell's count is the registry's Pro plus Team total, so a
// new check can't leave the pitch behind.
func TestFreeUpsellCountMatchesRegistry(t *testing.T) {
	var b strings.Builder
	sample().Text(&b, false)
	assertFreeUpsell(t, b.String())
	if checks.Count(license.PlanTeam) == 0 {
		t.Fatal("registry has no Team checks; Team upsell line is gated on that count")
	}
}
