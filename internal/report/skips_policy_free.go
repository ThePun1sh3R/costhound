//go:build !pro

package report

// skipPolicyHint is the free-build line under a compact access-denied block.
// It names only iam-policy.json (never a Pro policy file).
func skipPolicyHint() string {
	return "To check them, attach iam-policy.json or the matching permissions. Some services can't be used on the AWS Free plan; nothing to fix then."
}

// skipPolicyFile is the IAM policy file named in human skip hints (free build).
func skipPolicyFile() string {
	return "iam-policy.json"
}
