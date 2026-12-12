package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"

	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// awsLoadOptions are the options the scan loads its AWS config with: the
// SDK's retries, -profile, and a login that renews itself early.
func awsLoadOptions(profile string) []func(*config.LoadOptions) error {
	opts := []func(*config.LoadOptions) error{config.WithRetryMaxAttempts(8), config.WithCredentialsCacheOptions(renewEarly)}
	if profile != "" {
		opts = append(opts, config.WithSharedConfigProfile(profile))
	}
	return opts
}

// renewEarly renews a login that renews itself (an assumed role, SSO, aws
// login, credential_process) at least a minute before it expires, not at
// the last second: a read signed just before the expiry would reach AWS
// just after it and be refused as expired while the login is fine. A
// longer window the SDK sets (5 minutes for a container's credentials)
// stays.
func renewEarly(o *aws.CredentialsCacheOptions) {
	o.ExpiryWindow = max(o.ExpiryWindow, time.Minute)
}

// loginExpiredError is the cause of a scan context that a read ended
// because the AWS login expired; at is when the first such read failed.
type loginExpiredError struct{ at time.Time }

func (loginExpiredError) Error() string { return "the AWS login expired" }

// stopOnExpiredLogin returns a context that the run cancels once its calls
// show the AWS login expired (an SSO session or assumed-role credentials
// that ran out mid-scan): a call refused as expired, and the next call
// refused too (runlog's checkLogin). The scan then stops like a -timeout cut
// does (the report prints what was read, the run is not kept, a CI gate
// refuses it) instead of sending every read that is left to fail the same
// way.
func stopOnExpiredLogin(ctx context.Context, run *runlog.Log) context.Context {
	ctx, cancel := context.WithCancelCause(ctx)
	run.OnExpiredCredentials(func() { cancel(loginExpiredError{at: time.Now()}) })
	return ctx
}

// loginExpired reports when the AWS login expired, if that ended ctx.
func loginExpired(ctx context.Context) (at time.Time, ok bool) {
	var e loginExpiredError
	if errors.As(context.Cause(ctx), &e) {
		return e.at, true
	}
	return time.Time{}, false
}

// expiredLoginLine is the stderr line of a scan the AWS login's expiry
// stopped after the given time; profile is -profile.
func expiredLoginLine(after time.Duration, profile string) string {
	return fmt.Sprintf("costhound: the AWS login expired during the scan after %s; %s and rerun", after, renewLogin(profile))
}

// renewLogin says how to get a login that works again. Without -profile,
// keys in the environment win over any profile (the SDK's order); with a
// session token they are temporary keys that can't renew themselves.
func renewLogin(profile string) string {
	if profile == "" && os.Getenv("AWS_ACCESS_KEY_ID") != "" && os.Getenv("AWS_SESSION_TOKEN") != "" {
		return "get fresh credentials (export new AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN, or unset them and log in)"
	}
	if profile == "" {
		profile = os.Getenv("AWS_PROFILE")
	}
	login := "aws sso login"
	if profile != "" {
		login += " --profile " + profile
	}
	return "log in again (for SSO: " + login + ")"
}
