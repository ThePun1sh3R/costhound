//go:build !pro

package cli

import "github.com/ThePun1sh3R/costhound/internal/report"

// awsScanPlan: a build from source runs the open-source checks.
func awsScanPlan(lic string) string { return lic }

// noteFixScripts: fix scripts are in the official release only.
func noteFixScripts(*report.Report) {}
