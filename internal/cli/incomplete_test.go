package cli

import (
	"context"
	"encoding/json"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/report"
)

// cutReason is the mark a scan's report gets: none while the scan's context
// is live, the deadline's or the signal's once it ended, also in a context
// made from the cut one.
func TestCutReason(t *testing.T) {
	if got := cutReason(context.Background()); got != "" {
		t.Errorf("live context: %q, want none", got)
	}
	deadline, cancel := context.WithTimeout(context.Background(), time.Nanosecond)
	defer cancel()
	<-deadline.Done()
	if got := cutReason(deadline); got != report.CutTimeout {
		t.Errorf("deadline: %q, want %q", got, report.CutTimeout)
	}
	for _, sig := range []os.Signal{os.Interrupt, syscall.SIGTERM} {
		ctx, stop := context.WithCancelCause(context.Background())
		stop(interruptError{sig})
		child, cancelChild := context.WithCancel(ctx)
		if got := cutReason(child); got != report.CutInterrupted {
			t.Errorf("%v: %q, want %q", sig, got, report.CutInterrupted)
		}
		cancelChild()
	}
}

// reportIncomplete is the "incomplete" value of the one JSON report on
// stdout ("" when the key is not there).
func reportIncomplete(t *testing.T, stdout string) string {
	t.Helper()
	var rep struct {
		Incomplete *string `json:"incomplete"`
	}
	if err := json.Unmarshal([]byte(stdout), &rep); err != nil {
		t.Fatalf("stdout is not one JSON report: %v\n%s", err, stdout)
	}
	if rep.Incomplete == nil {
		return ""
	}
	if *rep.Incomplete == "" {
		t.Fatal(`the report has "incomplete": "", want the key left out`)
	}
	return *rep.Incomplete
}
