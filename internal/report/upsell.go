//go:build !pro

package report

import (
	"fmt"
	"io"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/license"
)

// writeFreeUpsell is the open-source build's closing pitch: the official
// release runs every AWS check free. Official (pro-tag) builds replace this.
func writeFreeUpsell(w io.Writer, _ *Report) {
	if n := checks.Count(license.PlanPro) + checks.Count(license.PlanTeam); n > 0 {
		fmt.Fprintf(w, "The official release runs %d more AWS checks and the Azure and Google Cloud ones, also free on one account, each finding priced (usage-based idle resources, AWS Compute Optimizer and Cost Optimization Hub advice, extended support, ...): %s\n", n, releaseURL)
	}
	writeFreeUpsellTail(w)
}

func writeFreeUpsellTail(w io.Writer) {
	if checks.Count(license.PlanTeam) > 0 {
		fmt.Fprintf(w, "Team adds Organization-wide reports, Slack and CI gates.\n")
	}
	fmt.Fprint(w, "costhound Pro also writes each fix as a script to review and run, with a backup where AWS allows one, and a rollback (costhound plan).\n\n")
}

// releaseURL is where the official release binaries are.
const releaseURL = "https://github.com/ThePun1sh3R/costhound/releases/latest"
