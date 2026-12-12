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
)

// errInterrupted is the cause of a scan context that Ctrl-C (SIGINT) or
// SIGTERM ended.
var errInterrupted = errors.New("interrupted")

// notifySignals relays Ctrl-C (SIGINT) and SIGTERM to c until stop runs;
// after stop they end the process again, as they do outside a scan. Tests
// replace it with a channel they send on.
var notifySignals = func(c chan<- os.Signal) (stop func()) {
	signal.Notify(c, os.Interrupt, syscall.SIGTERM)
	return func() { signal.Stop(c) }
}

// exitNow ends the process at a second signal; tests replace it.
var exitNow = os.Exit

// watchInterrupt returns a context that the first Ctrl-C (SIGINT) or SIGTERM
// cancels. The scan's reads then stop and it takes the -timeout path: the
// report prints what was read, marked incomplete, and the run is not kept as
// complete (no history, nothing booked). A second signal exits at once, 130
// after Ctrl-C (143 after SIGTERM), without a report. Call stop before the
// report is written; it doesn't cancel the context.
func watchInterrupt(parent context.Context, stderr io.Writer, prefix string) (ctx context.Context, stop func()) {
	ctx, cancel := context.WithCancelCause(parent)
	sigs := make(chan os.Signal, 2)
	stopNotify := notifySignals(sigs)
	done, finished := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(finished)
		select {
		case <-sigs:
		case <-done:
			return
		}
		fmt.Fprintf(stderr, "%s: interrupted: stopping the reads, the report shows what was read so far (Ctrl-C again quits at once)\n", prefix)
		cancel(errInterrupted)
		select {
		case sig := <-sigs:
			fmt.Fprintf(stderr, "%s: interrupted again: quitting without a report\n", prefix)
			exitNow(exitCode(sig))
		case <-done:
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
	return errors.Is(context.Cause(ctx), errInterrupted)
}

// stoppedEarly says how a scan that didn't finish ended: "interrupted" or
// "timed out".
func stoppedEarly(ctx context.Context) string {
	if interrupted(ctx) {
		return "interrupted"
	}
	return "timed out"
}
