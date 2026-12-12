package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/ec2"

	"github.com/ThePun1sh3R/costhound/internal/report"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
)

// expiringStub puts the scan stub behind a counter of the requests it is
// sent. Once armed, every AWS JSON and query read after the first n answers
// with an error code (xmlCode in the query APIs, jsonCode in the JSON ones),
// as AWS does once the session token has expired; with once, only the first
// of them does. The login check and the region list always answer.
type expiringStub struct {
	mu                sync.Mutex
	stub              *awsScanStub
	sent, reads       int
	n                 int // -1: not armed
	xmlCode, jsonCode string
	once, answered    bool
}

func serveExpiring(t *testing.T, stub *awsScanStub) *expiringStub {
	t.Helper()
	e := &expiringStub{stub: stub, n: -1}
	srv := httptest.NewServer(http.HandlerFunc(e.serve))
	t.Cleanup(srv.Close)
	t.Setenv("AWS_ENDPOINT_URL", srv.URL)
	return e
}

// arm makes the next scan's reads after the first n answer with the codes.
func (e *expiringStub) arm(n int, xmlCode, jsonCode string, once bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.sent, e.reads, e.n, e.xmlCode, e.jsonCode, e.once, e.answered = 0, 0, n, xmlCode, jsonCode, once, false
}

// count is how many requests were sent since arm, and whether one was
// answered with a code; it stops answering with codes.
func (e *expiringStub) count() (int, bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	n, answered := e.sent, e.answered
	e.sent, e.reads, e.n, e.answered = 0, 0, -1, false
	return n, answered
}

func (e *expiringStub) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	r.Body = io.NopCloser(strings.NewReader(string(body)))
	form, _ := url.ParseQuery(string(body))
	action, target := form.Get("Action"), r.Header.Get("X-Amz-Target")
	read := (action != "" || target != "") && action != "GetCallerIdentity" && action != "DescribeRegions"
	e.mu.Lock()
	e.sent++
	answer := ""
	if read {
		e.reads++
		if e.n >= 0 && e.reads > e.n && !(e.once && e.answered) {
			e.answered = true
			answer = e.xmlCode
			if target != "" {
				answer = e.jsonCode
			}
		}
	}
	e.mu.Unlock()
	switch {
	case answer == "":
		e.stub.serve(w, r)
	case target != "":
		w.Header().Set("Content-Type", "application/x-amz-json-1.1")
		w.Header().Set("X-Amzn-ErrorType", answer)
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(map[string]string{"__type": answer, "message": "The security token included in the request is expired"})
	case form.Get("Version") == "2016-11-15": // EC2's own error shape
		w.Header().Set("Content-Type", "text/xml")
		w.WriteHeader(http.StatusBadRequest)
		_, _ = io.WriteString(w, `<Response><Errors><Error><Code>`+answer+`</Code><Message>The security token included in the request is expired</Message></Error></Errors><RequestID>1</RequestID></Response>`)
	default:
		w.Header().Set("Content-Type", "text/xml")
		w.WriteHeader(http.StatusForbidden)
		_, _ = io.WriteString(w, `<ErrorResponse><Error><Type>Sender</Type><Code>`+answer+`</Code><Message>The security token included in the request is expired</Message></Error><RequestId>1</RequestId></ErrorResponse>`)
	}
}

// expiringRegions are the regions these scans read (the region probe's fake
// opens them all).
const expiringRegions = "eu-west-1,us-east-1,eu-central-1"

// expiredLine is the one stderr line of a scan the login's expiry stopped.
var expiredLine = regexp.MustCompile(`(?m)^costhound: the AWS login expired during the scan after [0-9hms.]+; (log in again \(for SSO: aws sso login( --profile [a-z-]+)?\)|get fresh credentials \(export new AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN, or unset them and log in\)) and rerun$`)

// The AWS login expires mid-scan: the second read AWS refuses for it (one
// that started after the first was refused) stops the scan, so it sends a
// fraction of a full scan's calls. The report says
// "credentials" in its JSON and its banner, lists the refused reads as one
// row and the reads the stop cancelled not at all; stderr has one line
// that says to log in again (naming -profile); with no gate the run exits
// 0, as a -timeout cut does.
func TestAWSScanStopsWhenTheLoginExpires(t *testing.T) {
	stub := startAWSScanStub(t)
	e := serveExpiring(t, stub)
	scan := func(args ...string) (int, string, string, int) {
		t.Helper()
		code, stdout, stderr := startScan(t, append([]string{"-regions", expiringRegions, "-no-history", "-ignore-file", "none", "-timeout", "1m"}, args...)...).wait(t)
		sent, _ := e.count()
		return code, stdout, stderr, sent
	}

	code, stdout, stderr, full := scan("-json")
	if code != 0 || reportIncomplete(t, stdout) != "" || full < 100 {
		t.Fatalf("full scan: exit %d, %d calls; stderr:\n%s", code, full, stderr)
	}

	e.arm(10, "ExpiredToken", "ExpiredTokenException", false)
	code, stdout, stderr, sent := scan("-json")
	t.Logf("a full scan sent %d calls; the one whose login expired after 10 reads sent %d", full, sent)
	if code != 0 || reportIncomplete(t, stdout) != report.CutCredentials || sent*4 > full {
		t.Fatalf("exit %d, %d of %d calls sent; stderr:\n%s", code, sent, full, stderr)
	}
	if lines := expiredLine.FindAllString(stderr, -1); len(lines) != 1 || strings.Contains(stderr, "timed out") ||
		strings.Contains(stderr, "the report below is incomplete") || strings.Contains(lines[0], "--profile") {
		t.Fatalf("stderr:\n%s", stderr)
	}
	var rep struct {
		Skipped []struct{ Error string } `json:"skipped"`
	}
	if err := json.Unmarshal([]byte(stdout), &rep); err != nil {
		t.Fatal(err)
	}
	expired := 0
	for _, s := range rep.Skipped {
		if s.Error == "ExpiredToken" || s.Error == "ExpiredTokenException" {
			expired++
		}
	}
	if expired < 2 {
		t.Fatalf("%d expired reads in the JSON skips:\n%s", expired, stdout)
	}

	// Temporary keys in the environment can't renew: the hint says to get
	// fresh ones.
	t.Setenv("AWS_SESSION_TOKEN", "fixture")
	e.arm(10, "ExpiredToken", "ExpiredTokenException", false)
	if code, stdout, stderr, _ := scan("-json"); code != 0 || reportIncomplete(t, stdout) != report.CutCredentials ||
		len(expiredLine.FindAllString(stderr, -1)) != 1 || !strings.Contains(stderr, "; get fresh credentials (export new AWS_ACCESS_KEY_ID") {
		t.Fatalf("keys in the environment: exit %d; stderr:\n%s", code, stderr)
	}
	t.Setenv("AWS_SESSION_TOKEN", "")

	// The text: the banner first, one row for the refused reads, no row for
	// the cancelled ones; the hint names the profile.
	config := filepath.Join(t.TempDir(), "config")
	if err := os.WriteFile(config, []byte("[profile ci-scan]\nregion = us-east-1\naws_access_key_id = AKIDEXAMPLE\naws_secret_access_key = secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AWS_CONFIG_FILE", config)
	e.arm(10, "ExpiredToken", "ExpiredTokenException", false)
	code, text, stderr, _ := scan("-profile", "ci-scan")
	rows := regexp.MustCompile(`(?m)^  [0-9]+ AWS reads? +credentials expired during the scan +`).FindAllString(text, -1)
	if code != 0 || !strings.HasPrefix(text, report.IncompleteBanner(report.CutCredentials)+"\n") || len(rows) != 1 ||
		strings.Contains(text, "network error") || !strings.Contains(stderr, "(for SSO: aws sso login --profile ci-scan) and rerun\n") {
		t.Fatalf("exit %d; text:\n%s\nstderr:\n%s", code, text, stderr)
	}
}

// A read denied, or answered as from a key AWS doesn't know (what a region
// the account hasn't enabled answers), is not an expired login: the scan
// reads on and its report is complete. Nor is one read refused as expired
// that the next read proves wrong: a login that renews itself, at its
// renewal (the read was signed just before the old credentials expired).
func TestAWSScanReadsOnPastDeniedAndInvalidKeys(t *testing.T) {
	stub := startAWSScanStub(t)
	e := serveExpiring(t, stub)
	scan := func() (int, string, string, int, bool) {
		t.Helper()
		code, stdout, stderr := startScan(t, "-regions", expiringRegions, "-no-history", "-ignore-file", "none", "-timeout", "1m", "-json").wait(t)
		sent, answered := e.count()
		return code, stdout, stderr, sent, answered
	}
	_, _, _, full, _ := scan()
	for _, tc := range []struct {
		xml, json string
		once      bool
	}{
		{"AccessDenied", "AccessDeniedException", true},
		{"InvalidClientTokenId", "UnrecognizedClientException", true},
		{"InvalidClientTokenId", "UnrecognizedClientException", false}, // every read after the tenth
		{"RequestExpired", "RequestExpired", false},
		{"ExpiredToken", "ExpiredTokenException", true},
	} {
		e.arm(10, tc.xml, tc.json, tc.once)
		code, stdout, stderr, sent, answered := scan()
		if code != 0 || !answered || reportIncomplete(t, stdout) != "" || expiredLine.MatchString(stderr) || sent*4 < full*3 ||
			strings.Contains(stdout, "credentials expired") {
			t.Fatalf("%s (once %v): exit %d, %d of %d calls; stderr:\n%s\nstdout:\n%s", tc.xml, tc.once, code, sent, full, stderr, stdout)
		}
	}
}

// expiredHTTP is AWS refusing every EC2 read as signed with an expired
// session token.
type expiredHTTP struct{}

func (expiredHTTP) Do(*http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: http.StatusBadRequest, Header: http.Header{"Content-Type": {"text/xml"}}, Body: io.NopCloser(strings.NewReader(
		`<Response><Errors><Error><Code>ExpiredToken</Code><Message>The security token included in the request is expired</Message></Error></Errors><RequestID>1</RequestID></Response>`))}, nil
}

// The scan's context: a run whose reads are refused as expired cancels it,
// on the second refusal, with the expiry as its cause (the time it was
// confirmed), and the report's mark and the org line say so. A cancel that
// came first (the deadline, Ctrl-C) stays the cause.
func TestStopOnExpiredLoginCause(t *testing.T) {
	for k, v := range map[string]string{"AWS_PROFILE": "", "AWS_ACCESS_KEY_ID": "", "AWS_SESSION_TOKEN": ""} {
		t.Setenv(k, v)
	}
	expire := func(parent context.Context) context.Context {
		t.Helper()
		run := runlog.New()
		ctx := stopOnExpiredLogin(parent, run)
		cfg := aws.Config{Region: "eu-west-1", RetryMaxAttempts: 1, HTTPClient: expiredHTTP{},
			Credentials: credentials.NewStaticCredentialsProvider("AKIDEXAMPLE", "secret", "fixture")}
		run.Attach(&cfg)
		c := ec2.NewFromConfig(cfg)
		for read := 1; read <= 2; read++ {
			if _, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{}); err == nil {
				t.Fatal("the read worked")
			}
			if _, ok := loginExpired(ctx); parent.Err() == nil && ok != (read == 2) {
				t.Fatalf("after %d refused read(s): expired %v", read, ok)
			}
		}
		return ctx
	}
	ctx := expire(context.Background())
	if at, ok := loginExpired(ctx); !ok || at.IsZero() || cutReason(ctx) != report.CutCredentials || stoppedEarly(ctx) != "login expired" ||
		exitAfter(ctx, 0) != 0 || interrupted(ctx) {
		t.Fatalf("expired: at %v %v, cut %q, %q", at, ok, cutReason(ctx), stoppedEarly(ctx))
	}
	deadline, cancel := context.WithTimeout(context.Background(), time.Nanosecond)
	defer cancel()
	<-deadline.Done()
	if ctx := stopOnExpiredLogin(deadline, runlog.New()); cutReason(ctx) != report.CutTimeout {
		t.Fatalf("the deadline came first: %q", cutReason(ctx))
	}
	sig, stop := context.WithCancelCause(context.Background())
	stop(interruptError{os.Interrupt})
	if ctx := stopOnExpiredLogin(sig, runlog.New()); cutReason(ctx) != report.CutInterrupted || exitAfter(ctx, 0) != 130 {
		t.Fatalf("Ctrl-C came first: %q %d", cutReason(ctx), exitAfter(ctx, 0))
	}
	if _, ok := loginExpired(context.Background()); ok || errors.Is(context.Cause(ctx), context.Canceled) {
		t.Fatal("a live context has no expiry")
	}
	const line = "costhound: the AWS login expired during the scan after 1m23s; %s and rerun"
	const fresh = "get fresh credentials (export new AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN, or unset them and log in)"
	for _, tc := range []struct{ flag, envProfile, envKey, envToken, want string }{
		{"", "", "", "", "log in again (for SSO: aws sso login)"},
		{"", "dev", "", "", "log in again (for SSO: aws sso login --profile dev)"},
		{"prod", "dev", "AKIDEXAMPLE", "fixture", "log in again (for SSO: aws sso login --profile prod)"}, // -profile wins over keys
		{"", "dev", "AKIDEXAMPLE", "fixture", fresh},                                                      // keys win over $AWS_PROFILE
		{"", "", "AKIDEXAMPLE", "", "log in again (for SSO: aws sso login)"},                              // long-term keys don't expire
	} {
		t.Setenv("AWS_PROFILE", tc.envProfile)
		t.Setenv("AWS_ACCESS_KEY_ID", tc.envKey)
		t.Setenv("AWS_SESSION_TOKEN", tc.envToken)
		if got, want := expiredLoginLine(83*time.Second, tc.flag), fmt.Sprintf(line, tc.want); got != want || !expiredLine.MatchString(got) {
			t.Errorf("%+v: line %q, want %q", tc, got, want)
		}
	}
}

// The scan's AWS config renews a login that renews itself a minute before
// it expires, not at the last second: credentials (from a profile's
// credential_process here) with 30 seconds left are fetched again for the
// next read; ones with 10 minutes left are not.
func TestAWSConfigRenewsTheLoginEarly(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the credential process is a shell command")
	}
	for left, want := range map[time.Duration]int{30 * time.Second: 2, 10 * time.Minute: 1} {
		dir := t.TempDir()
		runs, creds, cfgFile := filepath.Join(dir, "runs"), filepath.Join(dir, "creds.json"), filepath.Join(dir, "config")
		body := fmt.Sprintf(`{"Version":1,"AccessKeyId":"AKIDEXAMPLE","SecretAccessKey":"secret","SessionToken":"fixture","Expiration":%q}`,
			time.Now().Add(left).UTC().Format(time.RFC3339))
		profile := fmt.Sprintf("[profile renew]\nregion = eu-west-1\ncredential_process = sh -c 'echo run >> \"%s\"; cat \"%s\"'\n", runs, creds)
		if os.WriteFile(creds, []byte(body), 0o600) != nil || os.WriteFile(cfgFile, []byte(profile), 0o600) != nil {
			t.Fatal("write")
		}
		for k, v := range map[string]string{"AWS_CONFIG_FILE": cfgFile, "AWS_SHARED_CREDENTIALS_FILE": os.DevNull, "AWS_PROFILE": "",
			"AWS_ACCESS_KEY_ID": "", "AWS_SECRET_ACCESS_KEY": "", "AWS_SESSION_TOKEN": "", "AWS_EC2_METADATA_DISABLED": "true"} {
			t.Setenv(k, v)
		}
		cfg, err := config.LoadDefaultConfig(context.Background(), awsLoadOptions("renew")...)
		if err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if _, err := cfg.Credentials.Retrieve(context.Background()); err != nil {
				t.Fatal(err)
			}
		}
		out, _ := os.ReadFile(runs)
		if got := strings.Count(string(out), "run"); got != want {
			t.Errorf("%v left: the credential process ran %d times, want %d", left, got, want)
		}
	}
}

// A longer window the SDK sets itself stays.
func TestRenewEarlyKeepsALongerWindow(t *testing.T) {
	for set, want := range map[time.Duration]time.Duration{0: time.Minute, 5 * time.Minute: 5 * time.Minute} {
		o := aws.CredentialsCacheOptions{ExpiryWindow: set}
		if renewEarly(&o); o.ExpiryWindow != want {
			t.Errorf("window %v: %v, want %v", set, o.ExpiryWindow, want)
		}
	}
}
