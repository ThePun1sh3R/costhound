package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/report"
)

// interruptError is the cause of a scan context that Ctrl-C (SIGINT) or
// SIGTERM ended; it keeps the signal for the exit code.
type interruptError struct{ sig os.Signal }

func (interruptError) Error() string { return "interrupted" }

// notifySignals relays Ctrl-C (SIGINT) and SIGTERM to c until stop runs;
// after stop they end the process again, as they do outside a scan. Tests
// replace it with a channel they send on.
var notifySignals = func(c chan<- os.Signal) (stop func()) {
	signal.Notify(c, os.Interrupt, syscall.SIGTERM)
	return func() { signal.Stop(c) }
}

// exitNow ends the process at a second signal; tests replace it.
var exitNow = os.Exit

// signalClock times the signals; tests replace it.
var signalClock = time.Now

// doubleSignalGap: a second signal this soon after the first is the same
// Ctrl-C, delivered twice (the terminal sends it to costhound and to a
// wrapper that passes it on), so it doesn't quit without the report.
const doubleSignalGap = time.Second

// watchInterrupt returns a context that the first Ctrl-C (SIGINT) or SIGTERM
// cancels. The scan's reads then stop and it takes the -timeout path: the
// report prints what was read, stderr says it is incomplete, and the run is
// not kept as complete (no history, nothing booked); exitAfter then gives the
// signal's exit code. A second signal (a second or more after the first,
// or a different signal at any time) exits at once, 130 after Ctrl-C (143 after SIGTERM), without a report. Call
// stop before the report is written; it doesn't cancel the context.
func watchInterrupt(parent context.Context, stderr io.Writer, prefix string) (ctx context.Context, stop func()) {
	ctx, cancel := context.WithCancelCause(parent)
	sigs := make(chan os.Signal, 2)
	stopNotify := notifySignals(sigs)
	done, finished := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(finished)
		var first os.Signal
		select {
		case first = <-sigs:
		case <-done:
			return
		}
		at := signalClock()
		fmt.Fprintf(stderr, "%s: interrupted: stopping the reads, the report shows what was read so far (Ctrl-C again quits at once)\n", prefix)
		cancel(interruptError{first})
		for {
			select {
			case sig := <-sigs:
				if sig == first && signalClock().Sub(at) < doubleSignalGap { // a forwarded copy; SIGTERM after SIGINT is an escalation
					continue
				}
				fmt.Fprintf(stderr, "%s: interrupted again: quitting without a report\n", prefix)
				exitNow(exitCode(sig))
				return
			case <-done:
				return
			}
		}
	}()
	var once sync.Once
	return ctx, func() {
		once.Do(func() {
			stopNotify()
			close(done)
			<-finished
		})
	}
}

// exitCode is the shell's code for a process a signal ended: 128 + its number.
func exitCode(sig os.Signal) int {
	if sig == syscall.SIGTERM {
		return 143
	}
	return 130
}

// interrupted reports whether Ctrl-C or SIGTERM, not the -timeout deadline,
// ended ctx.
func interrupted(ctx context.Context) bool {
	var e interruptError
	return errors.As(context.Cause(ctx), &e)
}

// exitAfter is the exit code of a run that would end with code: the shell's
// code for the signal (130 after Ctrl-C, 143 after SIGTERM) when one cut the
// scan, so a partial report never passes for a finished run.
func exitAfter(ctx context.Context, code int) int {
	var e interruptError
	if errors.As(context.Cause(ctx), &e) {
		return exitCode(e.sig)
	}
	return code
}

// cutReason is the report's incomplete mark for a scan run under ctx:
// report.CutInterrupted after Ctrl-C or SIGTERM, report.CutCredentials after
// the AWS login expired, report.CutTimeout after the -timeout deadline, ""
// while ctx is live (a full scan).
func cutReason(ctx context.Context) string {
	switch {
	case ctx.Err() == nil:
		return ""
	case interrupted(ctx):
		return report.CutInterrupted
	}
	if _, expired := loginExpired(ctx); expired {
		return report.CutCredentials
	}
	return report.CutTimeout
}

// stoppedEarly says how a scan that didn't finish ended: "interrupted",
// "login expired" or "timed out".
func stoppedEarly(ctx context.Context) string {
	if interrupted(ctx) {
		return "interrupted"
	}
	if _, expired := loginExpired(ctx); expired {
		return "login expired"
	}
	return "timed out"
}
