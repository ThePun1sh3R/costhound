package cli

import (
	"context"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// heartbeatEvery is how often a scan that has printed nothing says it is
// still reading. Like the other progress lines it always goes to stderr, so
// a CI log gets at most one such line per this long.
const heartbeatEvery = 20 * time.Second

// newHeartbeatTicker is the heartbeat's clock; tests replace it.
var newHeartbeatTicker = func(d time.Duration) (<-chan time.Time, func()) {
	t := time.NewTicker(d)
	return t.C, t.Stop
}

// scanProgress is what the heartbeat line tells about an AWS scan: the phase
// that runs and how far it got. A nil *scanProgress ignores every call.
type scanProgress struct {
	mu          sync.Mutex
	phase       string               // "" while the regions are read
	buckets     *inventory.ItemCount // the S3 bucket reads, while they run
	regions     int                  // regions to scan, once known
	regionsDone int
}

type scanProgressKey struct{}

func withProgress(ctx context.Context, p *scanProgress) context.Context {
	return context.WithValue(ctx, scanProgressKey{}, p)
}

func progressOf(ctx context.Context) *scanProgress {
	p, _ := ctx.Value(scanProgressKey{}).(*scanProgress)
	return p
}

func (p *scanProgress) set(fn func()) {
	if p == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	fn()
}

// startAccount starts one account's scan (each account of -org in turn).
func (p *scanProgress) startAccount() {
	p.set(func() { p.phase, p.buckets, p.regions, p.regionsDone = "checking region access", nil, 0, 0 })
}

// readBuckets starts the S3 bucket reads before the regions; the bucket
// loop counts its reads through the context it returns.
func (p *scanProgress) readBuckets(ctx context.Context, regions int) context.Context {
	if p == nil {
		return ctx
	}
	c := &inventory.ItemCount{}
	p.set(func() { p.phase, p.buckets, p.regions = "S3 buckets", c, regions })
	return inventory.CountItems(ctx, c)
}

func (p *scanProgress) setPhase(phase string) {
	p.set(func() { p.phase, p.buckets = phase, nil })
}

func (p *scanProgress) regionDone() {
	p.set(func() { p.regionsDone++ })
}

// line is the heartbeat's text after the prefix, and how many regions are
// done.
func (p *scanProgress) line() (text string, regionsDone int) {
	if p == nil {
		return "", 0
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	var parts []string
	switch {
	case p.buckets != nil:
		if done, items := p.buckets.Counts(); items > 0 {
			parts = append(parts, "S3 buckets "+thousands(done)+"/"+thousands(items))
		} else {
			parts = append(parts, "listing S3 buckets")
		}
	case p.phase != "":
		parts = append(parts, p.phase)
	}
	if p.regions > 0 {
		parts = append(parts, fmt.Sprintf("%d/%d regions done", p.regionsDone, p.regions))
	}
	return strings.Join(parts, "; "), p.regionsDone
}

// heartbeat prints, at each tick, that the scan is still reading and how
// far it got, unless a region finished since the last tick: that region's
// own line already showed progress.
type heartbeat struct {
	w        io.Writer
	prefix   string
	start    time.Time
	p        *scanProgress
	calls    func() int // nil: not counted
	lastDone int
}

func (h *heartbeat) tick(now time.Time) {
	text, done := h.p.line()
	moved := done != h.lastDone
	h.lastDone = done
	if moved {
		return
	}
	if h.calls != nil {
		if text != "" {
			text += "; "
		}
		text += thousands(int64(h.calls())) + " read calls"
	}
	line := fmt.Sprintf("%s: still reading after %s", h.prefix, now.Sub(h.start).Round(time.Second))
	if text != "" {
		line += ": " + text
	}
	fmt.Fprintln(h.w, line)
}

// startHeartbeat runs the heartbeat until stop. After stop returns it prints
// nothing more, so stop before the report is written.
func startHeartbeat(w io.Writer, prefix string, p *scanProgress, calls func() int) (stop func()) {
	ticks, stopTicker := newHeartbeatTicker(heartbeatEvery)
	h := &heartbeat{w: w, prefix: prefix, start: time.Now(), p: p, calls: calls}
	done, finished := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(finished)
		for {
			select {
			case <-done:
				return
			case now := <-ticks:
				h.tick(now)
			}
		}
	}()
	var once sync.Once
	return func() {
		once.Do(func() {
			stopTicker()
			close(done)
			<-finished
		})
	}
}

// lockedWriter writes one line at a time for the goroutines that share a
// scan's stderr: the Ctrl-C watcher and the heartbeat.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(b []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(b)
}

// watchScan starts what runs beside a scan until stop: the Ctrl-C watcher
// (see watchInterrupt) and the heartbeat. p and calls may be nil: the line
// then says only how long the scan has run.
func watchScan(ctx context.Context, stderr io.Writer, prefix string, p *scanProgress, calls func() int) (context.Context, func()) {
	w := &lockedWriter{w: stderr}
	ctx, stopWatch := watchInterrupt(ctx, w, prefix)
	stopBeat := startHeartbeat(w, prefix, p, calls)
	return ctx, func() {
		stopBeat()
		stopWatch()
	}
}

// sentCalls is how many AWS calls the run has made so far (the ones
// costhound refused were never sent).
func sentCalls(run *runlog.Log) int {
	n := 0
	for _, c := range run.Calls() {
		if c.Outcome != "refused" {
			n += c.Count
		}
	}
	return n
}

// thousands writes n with a comma every three digits: 1812 is "1,812".
func thousands(n int64) string {
	s := strconv.FormatInt(n, 10)
	if n < 0 {
		return "-" + thousands(-n)
	}
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}
