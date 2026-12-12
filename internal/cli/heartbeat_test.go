package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// fakeTicker stands in for the heartbeat's ticker: the test sends the ticks.
type fakeTicker struct {
	ticks          chan time.Time
	starts, stops  atomic.Int32
	wrongIntervals atomic.Int32
}

func installFakeTicker(t *testing.T) *fakeTicker {
	t.Helper()
	f := &fakeTicker{ticks: make(chan time.Time)}
	old := newHeartbeatTicker
	newHeartbeatTicker = func(d time.Duration) (<-chan time.Time, func()) {
		if d != heartbeatEvery {
			f.wrongIntervals.Add(1)
		}
		f.starts.Add(1)
		return f.ticks, func() { f.stops.Add(1) }
	}
	t.Cleanup(func() { newHeartbeatTicker = old })
	return f
}

// tick hands a running heartbeat one tick, and says whether one took it.
func (f *fakeTicker) tick(at time.Time) bool {
	select {
	case f.ticks <- at:
		return true
	case <-time.After(200 * time.Millisecond):
		return false
	}
}

func TestHeartbeatSaysWhatRuns(t *testing.T) {
	var out bytes.Buffer
	t0 := time.Date(2026, 12, 12, 1, 0, 0, 0, time.UTC)
	calls := 1811
	p := &scanProgress{}
	h := &heartbeat{w: &out, prefix: "costhound", start: t0, p: p, calls: func() int { calls++; return calls }}
	at := func(s int) time.Time { return t0.Add(time.Duration(s) * time.Second) }

	p.startAccount()
	h.tick(at(20))
	p.readBuckets(context.Background(), 17)
	h.tick(at(40))
	p.setPhase("")
	h.tick(at(60))
	p.regionDone()
	p.regionDone()
	h.tick(at(80)) // a region line said enough
	h.tick(at(100))
	p.setPhase("account-wide reads")
	h.tick(at(120))
	p.startAccount() // the next account of -org
	h.tick(at(140))
	h.tick(at(160))
	want := strings.Join([]string{
		"costhound: still reading after 20s: checking region access; 1,812 read calls",
		"costhound: still reading after 40s: listing S3 buckets; 0/17 regions done; 1,813 read calls",
		"costhound: still reading after 1m0s: 0/17 regions done; 1,814 read calls",
		"costhound: still reading after 1m40s: 2/17 regions done; 1,815 read calls",
		"costhound: still reading after 2m0s: account-wide reads; 2/17 regions done; 1,816 read calls",
		"costhound: still reading after 2m40s: checking region access; 1,817 read calls",
	}, "\n") + "\n"
	if out.String() != want {
		t.Fatalf("got:\n%s\nwant:\n%s", out.String(), want)
	}

	// Azure and GCP: how long it has run, nothing else.
	var cloud bytes.Buffer
	(&heartbeat{w: &cloud, prefix: "costhound gcp", start: t0}).tick(at(65))
	if cloud.String() != "costhound gcp: still reading after 1m5s\n" {
		t.Fatalf("got %q", cloud.String())
	}
	for n, s := range map[int64]string{0: "0", 999: "999", 1000: "1,000", 1812: "1,812", 1234567: "1,234,567", -4200: "-4,200"} {
		if got := thousands(n); got != s {
			t.Errorf("thousands(%d) = %q, want %q", n, got, s)
		}
	}
}

func TestHeartbeatPrintsOnlyUntilStop(t *testing.T) {
	ticker := installFakeTicker(t)
	var out lockedBuffer
	stop := startHeartbeat(&out, "costhound gcp", nil, nil)
	if !ticker.tick(time.Now().Add(time.Minute)) {
		t.Fatal("no heartbeat took the tick")
	}
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(out.String(), "costhound gcp: still reading after 1m0s\n") {
		if time.Now().After(deadline) {
			t.Fatalf("no line after a tick: %q", out.String())
		}
		time.Sleep(5 * time.Millisecond)
	}
	stop()
	stop()
	if ticker.tick(time.Now()) {
		t.Fatal("the heartbeat took a tick after stop")
	}
	if ticker.stops.Load() != 1 || ticker.wrongIntervals.Load() != 0 {
		t.Fatalf("ticker stopped %d times, %d wrong intervals", ticker.stops.Load(), ticker.wrongIntervals.Load())
	}
	if n := strings.Count(out.String(), "\n"); n != 1 {
		t.Fatalf("%d lines: %q", n, out.String())
	}
}

var heartbeatBucketLine = regexp.MustCompile(`(?m)^costhound: still reading after \S+: S3 buckets 2/3; 0/1 regions done; [0-9,]+ read calls$`)

// During the bucket reads before the regions the heartbeat says how many
// buckets are read; it stops with the scan and never writes to stdout.
func TestAWSScanHeartbeatDuringBucketReads(t *testing.T) {
	stub := startAWSScanStub(t)
	ticker := installFakeTicker(t)
	held := stub.holdLifecycle("fixture-c")
	run := startScan(t, append(awsStubScanArgs, "-timeout", "1m")...)
	run.await(t, held.reached, "held bucket read")
	deadline := time.Now().Add(10 * time.Second)
	for !heartbeatBucketLine.MatchString(run.stderr.String()) {
		if time.Now().After(deadline) {
			t.Fatalf("no bucket heartbeat; stderr:\n%s", run.stderr.String())
		}
		ticker.tick(time.Now())
		time.Sleep(10 * time.Millisecond)
	}
	held.free()
	code, stdout, stderr := run.wait(t)
	if code != 0 {
		t.Fatalf("exit %d; stderr:\n%s", code, stderr)
	}
	if ticker.tick(time.Now()) {
		t.Fatal("a heartbeat still runs after the scan returned")
	}
	if ticker.starts.Load() != 1 || ticker.stops.Load() != 1 {
		t.Fatalf("ticker started %d, stopped %d times", ticker.starts.Load(), ticker.stops.Load())
	}
	if strings.Contains(stdout, "still reading") {
		t.Fatal("a heartbeat line on stdout")
	}
}

// stableReport is a JSON report with the run ID and the times taken out:
// what two runs of the same scan must have alike.
func stableReport(t *testing.T, stdout string) string {
	t.Helper()
	var rep struct {
		Run struct {
			ID string `json:"id"`
		} `json:"run"`
	}
	if err := json.Unmarshal([]byte(stdout), &rep); err != nil || rep.Run.ID == "" {
		t.Fatalf("no JSON report with a run ID (%v):\n%s", err, stdout)
	}
	out := strings.ReplaceAll(stdout, rep.Run.ID, "RUN-ID")
	return regexp.MustCompile(`\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)`).ReplaceAllString(out, "TIME")
}

// The -json report is the same with and without heartbeat lines.
func TestAWSScanStdoutSameWithHeartbeat(t *testing.T) {
	stub := startAWSScanStub(t)
	ticker := installFakeTicker(t)
	scanOnce := func(beat bool) (stdout, stderr string) {
		t.Helper()
		held := stub.holdLifecycle("fixture-c")
		run := startScan(t, append(awsStubScanArgs, "-timeout", "1m")...)
		run.await(t, held.reached, "held bucket read")
		if beat {
			deadline := time.Now().Add(10 * time.Second)
			for !strings.Contains(run.stderr.String(), "still reading") {
				if time.Now().After(deadline) {
					t.Fatalf("no heartbeat; stderr:\n%s", run.stderr.String())
				}
				ticker.tick(time.Now())
				time.Sleep(5 * time.Millisecond)
			}
			// and ticks until the scan returns
			go func() {
				for {
					select {
					case ticker.ticks <- time.Now():
						time.Sleep(time.Millisecond)
					case <-run.returned:
						return
					}
				}
			}()
		}
		held.free()
		code, stdout, stderr := run.wait(t)
		if code != 0 {
			t.Fatalf("exit %d; stderr:\n%s", code, stderr)
		}
		return stdout, stderr
	}
	quiet, quietErr := scanOnce(false)
	beating, beatingErr := scanOnce(true)
	if strings.Contains(quietErr, "still reading") || !strings.Contains(beatingErr, "still reading") {
		t.Fatalf("heartbeat lines: without ticks %q, with ticks %q", quietErr, beatingErr)
	}
	if a, b := stableReport(t, quiet), stableReport(t, beating); a != b {
		t.Fatalf("stdout differs with the heartbeat:\n--- without\n%s\n--- with\n%s", a, b)
	}
}
