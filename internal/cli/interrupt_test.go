package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"slices"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/ec2"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

// fakeSignals stands in for the OS: send hands a signal to the watcher that
// listens, and exits records the code a second signal would have exited with.
// Its clock moves two gaps on at each reading, so signals sent one after the
// other count as two Ctrl-Cs, unless setClock holds it.
type fakeSignals struct {
	mu    sync.Mutex
	c     chan<- os.Signal
	exits chan int
	now   time.Time      // the next clock reading
	step  time.Duration  // how far the clock moves after a reading
	reads chan time.Time // every clock reading
}

func installFakeSignals(t *testing.T) *fakeSignals {
	t.Helper()
	f := &fakeSignals{exits: make(chan int, 4), now: time.Date(2026, 12, 12, 1, 0, 0, 0, time.UTC), step: 2 * doubleSignalGap, reads: make(chan time.Time, 16)}
	oldNotify, oldExit, oldClock := notifySignals, exitNow, signalClock
	notifySignals = func(c chan<- os.Signal) func() {
		f.mu.Lock()
		f.c = c
		f.mu.Unlock()
		return func() {
			f.mu.Lock()
			if f.c == c {
				f.c = nil
			}
			f.mu.Unlock()
		}
	}
	exitNow = func(code int) { f.exits <- code }
	signalClock = func() time.Time {
		f.mu.Lock()
		at := f.now
		f.now = f.now.Add(f.step)
		f.mu.Unlock()
		select {
		case f.reads <- at:
		default:
		}
		return at
	}
	t.Cleanup(func() { notifySignals, exitNow, signalClock = oldNotify, oldExit, oldClock })
	return f
}

// setClock stops the clock at at.
func (f *fakeSignals) setClock(at time.Time) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.now, f.step = at, 0
}

// clockRead waits until the watcher has read the clock for a signal.
func (f *fakeSignals) clockRead(t *testing.T) {
	t.Helper()
	select {
	case <-f.reads:
	case <-time.After(5 * time.Second):
		t.Fatal("the watcher did not time the signal")
	}
}

func (f *fakeSignals) listening() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.c != nil
}

func (f *fakeSignals) send(t *testing.T, sig os.Signal) {
	t.Helper()
	f.mu.Lock()
	c := f.c
	f.mu.Unlock()
	if c == nil {
		t.Fatal("no scan is listening for signals")
	}
	select {
	case c <- sig:
	case <-time.After(5 * time.Second):
		t.Fatal("the watcher did not take the signal")
	}
}

func TestWatchInterruptFirstSignalCancelsSecondExits(t *testing.T) {
	for _, tc := range []struct {
		sig  os.Signal
		code int
	}{{os.Interrupt, 130}, {syscall.SIGTERM, 143}} {
		sigs := installFakeSignals(t)
		var stderr bytes.Buffer
		ctx, stop := watchInterrupt(context.Background(), &stderr, "costhound")
		sigs.send(t, tc.sig)
		select {
		case <-ctx.Done():
		case <-time.After(5 * time.Second):
			t.Fatalf("%v: the first signal did not cancel the scan", tc.sig)
		}
		if !interrupted(ctx) || stoppedEarly(ctx) != "interrupted" || !errors.Is(ctx.Err(), context.Canceled) {
			t.Fatalf("%v: cause=%v err=%v", tc.sig, context.Cause(ctx), ctx.Err())
		}
		// The run ends with the signal's code, whatever it would return.
		if exitAfter(ctx, 0) != tc.code || exitAfter(ctx, 3) != tc.code {
			t.Fatalf("%v: exitAfter %d/%d, want %d", tc.sig, exitAfter(ctx, 0), exitAfter(ctx, 3), tc.code)
		}
		select {
		case code := <-sigs.exits:
			t.Fatalf("%v: the first signal exited %d", tc.sig, code)
		default:
		}
		sigs.send(t, tc.sig)
		select {
		case code := <-sigs.exits:
			if code != tc.code {
				t.Fatalf("%v: second signal exit %d, want %d", tc.sig, code, tc.code)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("%v: the second signal did not exit", tc.sig)
		}
		stop()
		stop()
		if sigs.listening() {
			t.Fatalf("%v: stop must hand the signals back to the OS", tc.sig)
		}
		out := stderr.String()
		if !strings.Contains(out, "costhound: interrupted: stopping the reads") ||
			!strings.Contains(out, "costhound: interrupted again: quitting without a report") {
			t.Fatalf("%v: stderr:\n%s", tc.sig, out)
		}
	}
}

func TestWatchInterruptStopWithoutSignal(t *testing.T) {
	sigs := installFakeSignals(t)
	var stderr bytes.Buffer
	ctx, stop := watchInterrupt(context.Background(), &stderr, "costhound")
	if !sigs.listening() {
		t.Fatal("the scan must listen for Ctrl-C")
	}
	stop()
	if ctx.Err() != nil || stderr.Len() != 0 || sigs.listening() || exitAfter(ctx, 3) != 3 {
		t.Fatalf("stop without a signal: err=%v stderr=%q listening=%v", ctx.Err(), stderr.String(), sigs.listening())
	}

	// The deadline is still "timed out", not an interrupt.
	past, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()
	ctx, stop = watchInterrupt(past, &stderr, "costhound")
	defer stop()
	<-ctx.Done()
	if interrupted(ctx) || stoppedEarly(ctx) != "timed out" || exitAfter(ctx, 0) != 0 || exitAfter(ctx, 1) != 1 {
		t.Fatalf("deadline: cause=%v", context.Cause(ctx))
	}
}

// One Ctrl-C that reaches costhound twice (the terminal sends it to a
// wrapper too, which passes it on) is one: the report still prints. A real
// second one, a second or more later, quits at once.
func TestWatchInterruptIgnoresADoubledSignal(t *testing.T) {
	sigs := installFakeSignals(t)
	t0 := time.Date(2026, 12, 12, 2, 0, 0, 0, time.UTC)
	sigs.setClock(t0)
	var stderr lockedBuffer
	ctx, stop := watchInterrupt(context.Background(), &stderr, "costhound")
	defer stop()
	sigs.send(t, os.Interrupt)
	sigs.clockRead(t)
	select {
	case <-ctx.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("the first signal did not cancel the scan")
	}
	sigs.setClock(t0.Add(300 * time.Millisecond))
	sigs.send(t, os.Interrupt)
	sigs.clockRead(t)
	sigs.setClock(t0.Add(doubleSignalGap + 500*time.Millisecond))
	sigs.send(t, syscall.SIGTERM)
	select {
	case code := <-sigs.exits:
		if code != 143 {
			t.Fatalf("exit %d: the doubled Ctrl-C quit; want the later SIGTERM's 143", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the signal after the gap did not exit")
	}
	if n := strings.Count(stderr.String(), "interrupted again"); n != 1 || exitAfter(ctx, 0) != 130 {
		t.Fatalf("%d quit lines, exitAfter %d; stderr:\n%s", n, exitAfter(ctx, 0), stderr.String())
	}
}

func TestWatchInterruptLetsAnEscalationThrough(t *testing.T) {
	sigs := installFakeSignals(t)
	t0 := time.Date(2026, 12, 12, 2, 0, 0, 0, time.UTC)
	sigs.setClock(t0)
	var stderr lockedBuffer
	ctx, stop := watchInterrupt(context.Background(), &stderr, "costhound")
	defer stop()
	sigs.send(t, os.Interrupt)
	sigs.clockRead(t)
	select {
	case <-ctx.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("the first signal did not cancel the scan")
	}
	sigs.setClock(t0.Add(200 * time.Millisecond))
	sigs.send(t, syscall.SIGTERM) // a supervisor escalating inside the doubled-signal window
	select {
	case code := <-sigs.exits:
		if code != 143 {
			t.Fatalf("exit %d after SIGINT then SIGTERM; want 143", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("a SIGTERM right after the Ctrl-C was swallowed as a doubled signal")
	}
}

// awsScanStub is a local AWS endpoint for a whole scan: the caller is
// account 111122223333, which has three buckets in eu-west-1 with no
// lifecycle rules. holdLifecycle makes lifecycle reads wait.
type awsScanStub struct {
	mu      sync.Mutex
	held    *heldReads    // nil: every read answers at once
	regions *heldReads    // set: the region listing waits
	enabled []string      // set: the regions the account has enabled...
	optIn   []string      // ...and the ones it could enable but hasn't
	signed  []string      // the region each request was signed for
	closed  chan struct{} // closed when the test ends
}

// heldReads are the lifecycle reads of one bucket (every bucket when
// bucket is "") that wait until the client gives up or free is called.
type heldReads struct {
	bucket   string
	reached  chan struct{} // closed by the first held read
	released chan struct{}
	once     sync.Once
}

func (h *heldReads) free() { close(h.released) }

const awsStubAccount = "111122223333"

func startAWSScanStub(t *testing.T) *awsScanStub {
	t.Helper()
	s := &awsScanStub{closed: make(chan struct{})}
	srv := httptest.NewServer(http.HandlerFunc(s.serve))
	t.Cleanup(srv.Close)
	t.Cleanup(func() { close(s.closed) }) // before srv.Close: free held reads
	dir := t.TempDir()
	for k, v := range map[string]string{
		"AWS_ACCESS_KEY_ID": "AKIDEXAMPLE", "AWS_SECRET_ACCESS_KEY": "secret", "AWS_SESSION_TOKEN": "",
		"AWS_REGION": "us-east-1", "AWS_DEFAULT_REGION": "", "AWS_PROFILE": "", "AWS_EC2_METADATA_DISABLED": "true",
		"AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null", "AWS_ENDPOINT_URL": srv.URL,
		"XDG_CONFIG_HOME": dir, "HOME": dir, "COSTHOUND_LICENSE": "", "COSTHOUND_SLACK_WEBHOOK": "",
	} {
		t.Setenv(k, v)
	}
	// The region probe answers from a fake: eu-west-1 is open.
	old := newRegionProbeEC2
	newRegionProbeEC2 = func(context.Context, aws.Config, string) inventory.EC2API { return &probeFakeEC2{} }
	t.Cleanup(func() { newRegionProbeEC2 = old })
	return s
}

// holdLifecycle makes the next scan's lifecycle reads of bucket ("": of
// every bucket) wait.
func (s *awsScanStub) holdLifecycle(bucket string) *heldReads {
	h := &heldReads{bucket: bucket, reached: make(chan struct{}), released: make(chan struct{})}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = h
	return h
}

// holdRegionList makes the next scan's region listing wait.
func (s *awsScanStub) holdRegionList() *heldReads {
	h := &heldReads{reached: make(chan struct{}), released: make(chan struct{})}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.regions = h
	return h
}

func (s *awsScanStub) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	q := r.URL.Query()
	s.mu.Lock()
	regions, enabled, optIn := s.regions, s.enabled, s.optIn
	if _, scope, ok := strings.Cut(r.Header.Get("Authorization"), "Credential="); ok {
		if parts := strings.Split(scope, "/"); len(parts) > 2 {
			s.signed = append(s.signed, parts[2])
		}
	}
	s.mu.Unlock()
	if regions != nil && strings.Contains(string(body), "Action=DescribeRegions") {
		regions.once.Do(func() { close(regions.reached) })
		select {
		case <-r.Context().Done():
		case <-s.closed:
		}
		return
	}
	switch {
	case enabled != nil && strings.Contains(string(body), "Action=DescribeRegions"):
		w.Header().Set("Content-Type", "text/xml")
		_, _ = io.WriteString(w, `<DescribeRegionsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><regionInfo>`)
		for _, name := range enabled {
			_, _ = io.WriteString(w, "<item><regionName>"+name+"</regionName><optInStatus>opt-in-not-required</optInStatus></item>")
		}
		if strings.Contains(string(body), "AllRegions=true") {
			for _, name := range optIn {
				_, _ = io.WriteString(w, "<item><regionName>"+name+"</regionName><optInStatus>not-opted-in</optInStatus></item>")
			}
		}
		_, _ = io.WriteString(w, "</regionInfo></DescribeRegionsResponse>")
	case strings.Contains(string(body)+r.URL.RawQuery, "Action=GetCallerIdentity"):
		w.Header().Set("Content-Type", "text/xml")
		_, _ = io.WriteString(w, `<GetCallerIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/"><GetCallerIdentityResult><Account>`+awsStubAccount+`</Account><Arn>arn:aws:iam::`+awsStubAccount+`:user/fixture</Arn></GetCallerIdentityResult></GetCallerIdentityResponse>`)
	case r.Method == http.MethodGet && r.URL.Path == "/" && q.Has("max-buckets"):
		w.Header().Set("Content-Type", "application/xml")
		var b strings.Builder
		b.WriteString(`<ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Owner><ID>fixture</ID></Owner><Buckets>`)
		for _, name := range []string{"fixture-a", "fixture-b", "fixture-c"} {
			b.WriteString(`<Bucket><Name>` + name + `</Name><CreationDate>2025-01-01T00:00:00.000Z</CreationDate><BucketRegion>eu-west-1</BucketRegion></Bucket>`)
		}
		b.WriteString(`</Buckets></ListAllMyBucketsResult>`)
		_, _ = io.WriteString(w, b.String())
	case q.Has("lifecycle"):
		bucket := strings.Trim(r.URL.Path, "/")
		s.mu.Lock()
		h := s.held
		s.mu.Unlock()
		if h != nil && (h.bucket == "" || h.bucket == bucket) {
			h.once.Do(func() { close(h.reached) })
			select {
			case <-r.Context().Done():
				return
			case <-s.closed:
				return
			case <-h.released:
			}
		}
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `<Error><Code>NoSuchLifecycleConfiguration</Code><Message>none</Message><BucketName>`+bucket+`</BucketName></Error>`)
	default:
		// An empty answer in the caller's protocol, so the read succeeds with
		// nothing in it: a read that can't be parsed is a failed read, and
		// the CI gates refuse a scan with one.
		form, _ := url.ParseQuery(string(body))
		switch action := form.Get("Action"); {
		case r.Header.Get("Smithy-Protocol") == "rpc-v2-cbor":
			w.Header().Set("Smithy-Protocol", "rpc-v2-cbor")
			w.Header().Set("Content-Type", "application/cbor")
			_, _ = w.Write([]byte{0xa0}) // an empty CBOR map
		case action != "":
			w.Header().Set("Content-Type", "text/xml")
			_, _ = io.WriteString(w, "<"+action+"Response><"+action+"Result></"+action+"Result></"+action+"Response>")
		default:
			w.Header().Set("Content-Type", "application/x-amz-json-1.1")
			_ = json.NewEncoder(w).Encode(map[string]any{})
		}
	}
}

// lockedBuffer is a stderr that the scan, the Ctrl-C watcher and the
// heartbeat may write to while the test reads it.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// scanRun is runDefault running in the background with os.Stdout and
// os.Stderr captured.
type scanRun struct {
	returned chan struct{}
	code     int
	finish   sync.Once
	restore  func()
	stdout   lockedBuffer
	stderr   lockedBuffer
}

func startScan(t *testing.T, args ...string) *scanRun {
	t.Helper()
	outR, outW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	r := &scanRun{returned: make(chan struct{})}
	oldOut, oldErr := os.Stdout, os.Stderr
	os.Stdout, os.Stderr = outW, errW
	var readers sync.WaitGroup
	readers.Add(2)
	go func() { defer readers.Done(); _, _ = io.Copy(&r.stdout, outR) }()
	go func() { defer readers.Done(); _, _ = io.Copy(&r.stderr, errR) }()
	r.restore = func() {
		os.Stdout, os.Stderr = oldOut, oldErr
		_ = outW.Close()
		_ = errW.Close()
		readers.Wait()
		_ = outR.Close()
		_ = errR.Close()
	}
	go func() {
		defer close(r.returned)
		r.code = runDefault(args)
	}()
	t.Cleanup(func() {
		select {
		case <-r.returned:
		case <-time.After(30 * time.Second):
		}
		r.finish.Do(r.restore)
	})
	return r
}

// await waits for ch, and fails if the scan returns first.
func (r *scanRun) await(t *testing.T, ch <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-ch:
	case <-r.returned:
		code, _, stderr := r.wait(t)
		t.Fatalf("the scan returned %d before %s; stderr:\n%s", code, what, stderr)
	case <-time.After(30 * time.Second):
		t.Fatalf("no %s after 30s", what)
	}
}

func (r *scanRun) wait(t *testing.T) (code int, stdout, stderr string) {
	t.Helper()
	select {
	case <-r.returned:
	case <-time.After(60 * time.Second):
		t.Fatal("the scan did not return within 60s")
	}
	r.finish.Do(r.restore)
	return r.code, r.stdout.String(), r.stderr.String()
}

// lifecycleSkips counts the buckets whose lifecycle rules the JSON report
// says were not read.
func lifecycleSkips(t *testing.T, stdout string) int {
	t.Helper()
	var rep struct {
		Account string           `json:"account"`
		Skipped []inventory.Skip `json:"skipped"`
	}
	if err := json.Unmarshal([]byte(stdout), &rep); err != nil {
		t.Fatalf("stdout is not one JSON report: %v\n%s", err, stdout)
	}
	if rep.Account != awsStubAccount {
		t.Fatalf("account %q", rep.Account)
	}
	n := 0
	for _, s := range rep.Skipped {
		if s.What == "s3:GetLifecycleConfiguration" && s.Region == "eu-west-1" {
			n++
		}
	}
	return n
}

var awsStubScanArgs = []string{"-regions", "eu-west-1", "-json", "-no-history", "-ignore-file", "none"}

// Ctrl-C during the bucket reads ends the scan like -timeout does: the
// report prints what was read, the bucket reads it cut short are skips, the
// stderr line says interrupted. The exit code is 130, not the timeout's 0:
// the report is partial.
func TestAWSScanInterruptPrintsPartialReport(t *testing.T) {
	stub := startAWSScanStub(t)
	sigs := installFakeSignals(t)

	held := stub.holdLifecycle("")
	run := startScan(t, append(awsStubScanArgs, "-timeout", "1m")...)
	run.await(t, held.reached, "held bucket read")
	sigs.send(t, os.Interrupt)
	code, stdout, stderr := run.wait(t)
	if !strings.Contains(stderr, "costhound: interrupted: stopping the reads") ||
		!strings.Contains(stderr, "costhound: interrupted after ") ||
		!strings.Contains(stderr, "the report below is incomplete") ||
		strings.Contains(stderr, "timed out") {
		t.Fatalf("stderr:\n%s", stderr)
	}
	if n := lifecycleSkips(t, stdout); n != 3 {
		t.Fatalf("lifecycle skips = %d, want 3 (every bucket)\n%s", n, stdout)
	}
	if got := reportIncomplete(t, stdout); got != "interrupted" {
		t.Fatalf(`JSON "incomplete" = %q, want "interrupted"`, got)
	}
	if sigs.listening() {
		t.Fatal("Ctrl-C must end the process again once the scan is done")
	}

	// The same scan cut by -timeout: "timed out" instead, and exit 0 (no gate).
	held = stub.holdLifecycle("")
	timedOut := startScan(t, append(awsStubScanArgs, "-timeout", "3s")...)
	timedOut.await(t, held.reached, "held bucket read")
	tCode, tStdout, tStderr := timedOut.wait(t)
	if !strings.Contains(tStderr, "costhound: timed out after 3s; the report below is incomplete") || strings.Contains(tStderr, "interrupted") {
		t.Fatalf("timeout stderr:\n%s", tStderr)
	}
	if n := lifecycleSkips(t, tStdout); n != 3 {
		t.Fatalf("timeout lifecycle skips = %d, want 3", n)
	}
	if got := reportIncomplete(t, tStdout); got != "timeout" {
		t.Fatalf(`timeout JSON "incomplete" = %q, want "timeout"`, got)
	}
	if code != 130 || tCode != 0 {
		t.Fatalf("interrupt exit %d, timeout exit %d: want 130 and 0", code, tCode)
	}
}

// Ctrl-C while the regions are listed says so, not "can't list regions".
func TestAWSScanInterruptBeforeRegions(t *testing.T) {
	stub := startAWSScanStub(t)
	sigs := installFakeSignals(t)
	held := stub.holdRegionList()
	run := startScan(t, "-json", "-no-history", "-ignore-file", "none", "-timeout", "1m")
	run.await(t, held.reached, "region listing")
	sigs.send(t, os.Interrupt)
	code, stdout, stderr := run.wait(t)
	if code != 130 || stdout != "" ||
		!strings.Contains(stderr, "costhound: interrupted before the regions were listed; nothing was scanned") ||
		strings.Contains(stderr, "can't list regions") {
		t.Fatalf("exit %d, stdout %q, stderr:\n%s", code, stdout, stderr)
	}
}

// stuckProbeEC2 is a region probe whose first read ignores the context and
// waits for release.
type stuckProbeEC2 struct {
	probeFakeEC2
	once             sync.Once
	reached, release chan struct{}
}

func (s *stuckProbeEC2) DescribeVolumes(context.Context, *ec2.DescribeVolumesInput, ...func(*ec2.Options)) (*ec2.DescribeVolumesOutput, error) {
	s.once.Do(func() { close(s.reached) })
	<-s.release
	return &ec2.DescribeVolumesOutput{}, nil
}

// A second Ctrl-C exits at once, even when a read does not stop.
func TestAWSScanSecondInterruptExitsAtOnce(t *testing.T) {
	startAWSScanStub(t)
	stuck := &stuckProbeEC2{reached: make(chan struct{}), release: make(chan struct{})}
	newRegionProbeEC2 = func(context.Context, aws.Config, string) inventory.EC2API { return stuck }
	sigs := installFakeSignals(t)

	run := startScan(t, append(awsStubScanArgs, "-timeout", "1m")...)
	run.await(t, stuck.reached, "stuck region probe")
	sigs.send(t, os.Interrupt)
	sigs.send(t, os.Interrupt)
	select {
	case code := <-sigs.exits:
		if code != 130 {
			t.Fatalf("exit %d, want 130", code)
		}
	case <-run.returned:
		t.Fatal("the scan returned first: the second Ctrl-C must not wait for it")
	case <-time.After(10 * time.Second):
		t.Fatal("the second Ctrl-C did not exit")
	}
	select {
	case <-run.returned:
		t.Fatal("the stuck read should still hold the scan")
	default:
	}
	close(stuck.release)
	_, _, stderr := run.wait(t)
	if !strings.Contains(stderr, "costhound: interrupted again: quitting without a report") {
		t.Fatalf("stderr:\n%s", stderr)
	}
}

// A name in -regions that AWS doesn't list is a typo: the run stops with
// exit 2 before any region is read, whether or not the other names are good.
// (Scanning the rest would read as a clean run of the region that was meant.)
func TestAWSUnknownRegionStopsTheRun(t *testing.T) {
	stub := startAWSScanStub(t)
	stub.mu.Lock()
	stub.enabled, stub.optIn = []string{"eu-west-1", "us-east-1"}, []string{"me-south-1"}
	stub.mu.Unlock()
	for flag, want := range map[string]string{
		"eu-west-1,eu-west-l":         "costhound: unknown region \"eu-west-l\" in -regions (not a region this login's AWS partition lists: a typo?); nothing was scanned\n",
		"eu-west-l":                   "costhound: unknown region \"eu-west-l\" in -regions (not a region this login's AWS partition lists: a typo?); nothing was scanned\n",
		"eu-wset-1,me-south-1,mars-1": "costhound: unknown region \"eu-wset-1\", \"mars-1\" in -regions (not a region this login's AWS partition lists: a typo?); nothing was scanned\n",
	} {
		stub.mu.Lock()
		stub.signed = nil
		stub.mu.Unlock()
		code, stdout, stderr := startScan(t, "-regions", flag, "-json", "-ignore-file", "none", "-no-history").wait(t)
		if code != 2 || stdout != "" || !strings.HasSuffix(stderr, want) {
			t.Fatalf("-regions %s: exit %d, stdout %q; stderr:\n%s", flag, code, stdout, stderr)
		}
		// Only the login check and the region list were asked, both in the
		// login's own region.
		stub.mu.Lock()
		signed := slices.Clone(stub.signed)
		stub.mu.Unlock()
		if len(signed) == 0 || len(signed) > 3 || slices.ContainsFunc(signed, func(r string) bool { return r != "us-east-1" }) {
			t.Fatalf("-regions %s: calls were signed for %v; want only the login's us-east-1", flag, signed)
		}
	}
}
