//go:build unix

package cli

import (
	"context"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"
)

// A real SIGINT to this process reaches the watcher through signal.Notify,
// and stop hands it back.
func TestWatchInterruptRealSIGINT(t *testing.T) {
	exits := make(chan int, 1)
	oldExit := exitNow
	exitNow = func(code int) { exits <- code }
	t.Cleanup(func() { exitNow = oldExit })

	var stderr lockedBuffer
	ctx, stop := watchInterrupt(context.Background(), &stderr, "costhound")
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		stop()
		t.Fatal(err)
	}
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		stop()
		t.Fatal("SIGINT did not reach the watcher")
	}
	stop()
	if !interrupted(ctx) || exitAfter(ctx, 0) != 130 || !strings.Contains(stderr.String(), "costhound: interrupted: stopping the reads") {
		t.Fatalf("cause=%v exit=%d stderr=%q", context.Cause(ctx), exitAfter(ctx, 0), stderr.String())
	}
	select {
	case code := <-exits:
		t.Fatalf("one SIGINT exited %d", code)
	default:
	}
}
