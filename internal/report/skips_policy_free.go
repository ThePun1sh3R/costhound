//go:build !pro

package report

const policyProJSON = ""

// skipPolicyAllowProFile reports whether human hints may name the Pro policy file.
func skipPolicyAllowProFile() bool { return false }

// skipPolicyHint is the free-build fallback when no actions are known.
func skipPolicyHint() string {
	return skipPolicyHintForActions(nil)
}

// skipPolicyFile is the default IAM policy file named in free-build hints.
func skipPolicyFile() string {
	return policyFileBase
}
