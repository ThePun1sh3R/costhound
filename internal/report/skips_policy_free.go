//go:build !pro

package report

const policyProJSON = ""

// skipPolicyAllowProFile reports whether human hints may name the Pro policy file.
func skipPolicyAllowProFile() bool { return false }
