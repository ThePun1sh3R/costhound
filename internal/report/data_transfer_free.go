//go:build !pro

package report

import "github.com/ThePun1sh3R/costhound/internal/checks"

// adjustDataTransferCovered: source builds have no data-transfer findings.
func adjustDataTransferCovered(findings []checks.Finding, _ []string, _ float64) []checks.Finding {
	return findings
}
