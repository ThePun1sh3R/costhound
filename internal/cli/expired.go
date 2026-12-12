package cli

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// loginExpiredError is the cause of a scan context that a read ended
// because the AWS login expired; at is when the first such read failed.
type loginExpiredError struct{ at time.Time }

func (loginExpiredError) Error() string { return "the AWS login expired" }

// stopOnExpiredLogin returns a context that the run's first call refused
// because the AWS login expired (an SSO session or assumed-role credentials
// that ran out mid-scan) cancels. The scan then stops like a -timeout cut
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
// stopped after the given time.
func expiredLoginLine(after time.Duration, profile string) string {
	login := "aws sso login"
	if profile != "" {
		login += " --profile " + profile
	}
	return fmt.Sprintf("costhound: the AWS login expired during the scan after %s; log in again (for SSO: %s) and rerun", after, login)
}

// loginProfile is the AWS profile the run logs in with: -profile, else
// $AWS_PROFILE ("" for the default login).
func loginProfile(flag string) string {
	if flag != "" {
		return flag
	}
	return os.Getenv("AWS_PROFILE")
}
