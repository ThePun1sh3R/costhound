package runlog

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/credentials/ssocreds"
	"github.com/aws/aws-sdk-go-v2/credentials/stscreds"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	"github.com/aws/aws-sdk-go-v2/service/sts"
	"github.com/aws/smithy-go"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

// Only a login that ran out counts as expired: an expired session token, or
// an SSO session whose refresh was refused as expired. A not-enabled region
// or a bad key (InvalidClientTokenId, UnrecognizedClientException), a clock
// that is off (RequestExpired), a denial or a throttle don't.
func TestExpiredCredentialsCodes(t *testing.T) {
	for code, want := range map[string]bool{
		"ExpiredToken": true, "ExpiredTokenException": true, "InvalidGrantException": true,
		"InvalidClientTokenId": false, "UnrecognizedClientException": false, "RequestExpired": false,
		"InvalidAccessKeyId": false, "InvalidToken": false, "AuthFailure": false, "AccessDenied": false,
		"AccessDeniedException": false, "UnauthorizedException": false, "Throttling": false, "SignatureDoesNotMatch": false,
	} {
		err := fmt.Errorf("operation error STS: GetCallerIdentity, https response error StatusCode: 403, RequestID: 1a2b, %w",
			&smithy.GenericAPIError{Code: code, Message: "The security token included in the request is expired"})
		if got := IsExpiredCredentials(err); got != want {
			t.Errorf("IsExpiredCredentials(%s) = %v, want %v", code, got, want)
		}
		// The report keeps the code alone (inventory.ShortError) or the
		// SDK's text.
		if got := ExpiredCredentialsText(code); got != want {
			t.Errorf("ExpiredCredentialsText(%q) = %v, want %v", code, got, want)
		}
		if got := ExpiredCredentialsText(err.Error()); got != want {
			t.Errorf("ExpiredCredentialsText(%q) = %v, want %v", err.Error(), got, want)
		}
	}
	for text, want := range map[string]bool{
		"reservation list unreadable in eu-west-1: ExpiredToken": true,
		"ExpiredTokenException (ec2:instance)":                   true,
		"context canceled":                                       false,
		"operation error S3: ListBuckets, https response error StatusCode: 0, RequestID: , HostID: , canceled, context canceled": false,
		"NotExpiredTokenCount metric missing": false,
		"Your certificate has expired":        false,
		"":                                    false,
	} {
		if got := ExpiredCredentialsText(text); got != want {
			t.Errorf("ExpiredCredentialsText(%q) = %v, want %v", text, got, want)
		}
	}
	if IsExpiredCredentials(nil) || IsExpiredCredentials(context.Canceled) {
		t.Error("no error, or a cancel, is not an expired login")
	}
}

// ssoCache writes a cached SSO token that expired yesterday.
func ssoCache(t *testing.T, refresh bool) string {
	t.Helper()
	body := `{"accessToken":"fixture","expiresAt":"2026-12-11T00:00:00Z"`
	if refresh {
		body += `,"clientId":"fixture","clientSecret":"fixture","refreshToken":"fixture"`
	}
	path := filepath.Join(t.TempDir(), "token.json")
	if err := os.WriteFile(path, []byte(body+"}"), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// stsExpired answers AssumeRole the way STS does when the caller's own
// session token has expired.
type stsExpired struct{}

func (stsExpired) AssumeRole(context.Context, *sts.AssumeRoleInput, ...func(*sts.Options)) (*sts.AssumeRoleOutput, error) {
	return nil, &smithy.GenericAPIError{Code: "ExpiredToken", Message: "The security token included in the request is expired", Fault: smithy.FaultClient}
}

// The AWS SDK's own credential providers, as a scan's clients use them
// (behind the credentials cache): the error each returns once the login has
// expired reaches the run log as expired, and the second such call confirms
// it (the hook fires then, not on the first). A denied or invalid-key answer
// doesn't fire it.
func TestExpiredLoginFromTheSDKProviders(t *testing.T) {
	const account, role, start = "111122223333", "costhound", "https://example.awsapps.com/start"
	legacy := ssocreds.New(nil, account, role, start, func(o *ssocreds.Options) { o.CachedTokenFilepath = ssoCache(t, false) })
	session := ssocreds.New(nil, account, role, start, func(o *ssocreds.Options) {
		o.SSOTokenProvider = ssocreds.NewSSOTokenProvider(nil, ssoCache(t, false))
	})
	login := aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
		// credentials/logincreds (aws login) after a refresh refused as
		// expired: its error wraps no AWS code.
		return aws.Credentials{}, fmt.Errorf("create oauth2 token: %w", errors.New("login session has expired, please reauthenticate"))
	})
	grant := aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
		// SSO OIDC refusing the refresh token of an SSO session that ran out.
		return aws.Credentials{}, fmt.Errorf("refresh cached SSO token failed, unable to refresh SSO token, %w",
			&smithy.OperationError{ServiceID: "SSO OIDC", OperationName: "CreateToken", Err: &smithy.GenericAPIError{Code: "InvalidGrantException"}})
	})
	for name, provider := range map[string]aws.CredentialsProvider{
		"SSO, legacy profile": legacy, "SSO session": session, "aws login": login, "SSO refresh refused": grant,
		"assumed role": stscreds.NewAssumeRoleProvider(stsExpired{}, "arn:aws:iam::111122223333:role/costhound"),
	} {
		t.Run(name, func(t *testing.T) {
			l := New()
			fired := 0
			l.OnExpiredCredentials(func() { fired++ })
			h := &fakeHTTP{status: 200, body: `<DescribeVolumesResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><volumeSet/></DescribeVolumesResponse>`}
			cfg := aws.Config{Region: "eu-west-1", HTTPClient: h, RetryMaxAttempts: 1, Credentials: aws.NewCredentialsCache(provider)}
			l.Attach(&cfg)
			c := ec2.NewFromConfig(cfg)
			for want := range 2 {
				_, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
				if err == nil || len(h.seen) != 0 {
					t.Fatalf("the read was sent or worked (%v)", err)
				}
				if !IsExpiredCredentials(err) || fired != want {
					t.Fatalf("read %d: expired %v, hook fired %d times: %v", want+1, IsExpiredCredentials(err), fired, err)
				}
			}
			_, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
			var api smithy.APIError
			if !errors.As(err, &api) && !ExpiredCredentialsText(err.Error()) {
				t.Fatalf("the report's text of it doesn't read as expired: %v", err)
			}
		})
	}

	// AWS's own answers: an expired session token twice fires the hook; a
	// denial, a key it doesn't know and a skewed clock don't.
	for body, want := range map[string]int{
		`<Response><Errors><Error><Code>ExpiredToken</Code><Message>expired</Message></Error></Errors><RequestID>1</RequestID></Response>`:         1,
		`<Response><Errors><Error><Code>UnauthorizedOperation</Code><Message>no</Message></Error></Errors><RequestID>1</RequestID></Response>`:     0,
		`<Response><Errors><Error><Code>InvalidClientTokenId</Code><Message>invalid</Message></Error></Errors><RequestID>1</RequestID></Response>`: 0,
		`<Response><Errors><Error><Code>AuthFailure</Code><Message>invalid</Message></Error></Errors><RequestID>1</RequestID></Response>`:          0,
		`<Response><Errors><Error><Code>RequestExpired</Code><Message>skew</Message></Error></Errors><RequestID>1</RequestID></Response>`:          0,
	} {
		l := New()
		fired := 0
		l.OnExpiredCredentials(func() { fired++ })
		c := client(l, &fakeHTTP{status: 400, body: body})
		for range 2 {
			if _, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{}); err == nil {
				t.Fatalf("%s: the read worked", body)
			}
		}
		if fired != want {
			t.Errorf("%s: hook fired %d times, want %d", body, fired, want)
		}
	}
}

// tokenJudge is AWS judging session tokens: a token it has marked expired is
// refused with ExpiredToken; when timed, a token is refused once the local
// clock passes its expiry, a latency after the read was signed.
type tokenJudge struct {
	mu      sync.Mutex
	latency time.Duration
	expires map[string]time.Time
	dead    map[string]bool
	sent    int
}

func (j *tokenJudge) Do(r *http.Request) (*http.Response, error) {
	time.Sleep(j.latency)
	tok := r.Header.Get("X-Amz-Security-Token")
	j.mu.Lock()
	j.sent++
	exp, timed := j.expires[tok]
	refused := j.dead[tok] || timed && time.Now().After(exp)
	j.mu.Unlock()
	status, body := 200, `<DescribeVolumesResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><volumeSet/></DescribeVolumesResponse>`
	if refused {
		status, body = 400, `<Response><Errors><Error><Code>ExpiredToken</Code><Message>The security token included in the request is expired</Message></Error></Errors><RequestID>1</RequestID></Response>`
	}
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"text/xml"}}, Body: io.NopCloser(strings.NewReader(body))}, nil
}

func (j *tokenJudge) kill(tok string) {
	j.mu.Lock()
	defer j.mu.Unlock()
	j.dead[tok] = true
}

// judged is an EC2 client on j whose run log counts the hook's calls.
func judged(j *tokenJudge, creds aws.CredentialsProvider) (*ec2.Client, *int) {
	l := New()
	fired := new(int)
	l.OnExpiredCredentials(func() { *fired++ })
	cfg := aws.Config{Region: "eu-west-1", HTTPClient: j, RetryMaxAttempts: 8, Credentials: creds}
	l.Attach(&cfg)
	return ec2.NewFromConfig(cfg), fired
}

// A login that renews itself, at its renewal: a read signed just before the
// credentials expire reaches AWS just after it and is refused as expired,
// and the next read works with the renewed credentials. That is not an
// expired login: the hook never fires, every time it happens.
func TestRenewalBoundaryIsNotAnExpiredLogin(t *testing.T) {
	// Timed, as the AWS SDK's credentials cache renews: a short lifetime and
	// a latency; read 2 is signed just before the expiry.
	j := &tokenJudge{latency: 100 * time.Millisecond, expires: map[string]time.Time{}, dead: map[string]bool{}}
	gen := 0
	c, fired := judged(j, aws.NewCredentialsCache(aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
		gen++
		tok, exp := fmt.Sprintf("token-%d", gen), time.Now().Add(250*time.Millisecond)
		j.mu.Lock()
		j.expires[tok] = exp
		j.mu.Unlock()
		return aws.Credentials{AccessKeyID: "AKIDEXAMPLE", SecretAccessKey: "secret", SessionToken: tok, CanExpire: true, Expires: exp}, nil
	})))
	_, err1 := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
	time.Sleep(100 * time.Millisecond)
	_, err2 := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
	_, err3 := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
	if *fired != 0 || err1 != nil || err3 != nil {
		t.Fatalf("hook fired %d times; reads: %v / %v / %v", *fired, err1, err2, err3)
	}

	// The same, without the clock: the provider hands out the token AWS
	// has just stopped taking once, then the renewed one; twice over, so a
	// renewal clears the earlier refusal.
	j = &tokenJudge{expires: map[string]time.Time{}, dead: map[string]bool{}}
	tok := "token-1"
	c, fired = judged(j, aws.CredentialsProviderFunc(func(context.Context) (aws.Credentials, error) {
		return aws.Credentials{AccessKeyID: "AKIDEXAMPLE", SecretAccessKey: "secret", SessionToken: tok}, nil
	}))
	read := func() error {
		_, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
		return err
	}
	for _, next := range []string{"token-2", "token-3"} {
		if err := read(); err != nil {
			t.Fatal(err)
		}
		j.kill(tok)
		if err := read(); !IsExpiredCredentials(err) {
			t.Fatalf("the boundary read wasn't refused as expired: %v", err)
		}
		tok = next
	}
	if err := read(); err != nil || *fired != 0 {
		t.Fatalf("hook fired %d times (%v)", *fired, err)
	}
}

// A login that really expired (a session token that can't renew) fails the
// next read too: the hook fires on that second read, and every later one.
func TestExpiredLoginFiresOnTheNextRead(t *testing.T) {
	j := &tokenJudge{expires: map[string]time.Time{}, dead: map[string]bool{}}
	c, fired := judged(j, credentials.NewStaticCredentialsProvider("AKIDEXAMPLE", "secret", "token-1"))
	if _, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{}); err != nil {
		t.Fatal(err)
	}
	j.kill("token-1")
	for want := range 3 {
		if _, err := c.DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{}); !IsExpiredCredentials(err) || *fired != want {
			t.Fatalf("read %d: hook fired %d times, want %d (%v)", want+2, *fired, want, err)
		}
	}
	if j.sent != 4 {
		t.Fatalf("%d reads sent", j.sent)
	}
}

// A login that expired can get other answers between its expired ones: a
// throttle, a server fault, a key a region doesn't know, a network error.
// None of those shows AWS took the login, so they don't clear the noted
// refusal: strictly alternating with them, the hook fires on the second
// expired read (call 3). A worked read or a denial does show it, and clears
// the note each time.
func TestDeadLoginAmongOtherAnswers(t *testing.T) {
	status503 := &smithyhttp.ResponseError{Response: &smithyhttp.Response{Response: &http.Response{StatusCode: 503}},
		Err: &smithy.GenericAPIError{Code: "SlowDownPlease"}}
	for name, tc := range map[string]struct {
		other error
		first int // the call the hook first fires on; 0: never
	}{
		"invalid key":     {&smithy.GenericAPIError{Code: "InvalidClientTokenId"}, 3},
		"unknown client":  {&smithy.GenericAPIError{Code: "UnrecognizedClientException"}, 3},
		"auth failure":    {&smithy.GenericAPIError{Code: "AuthFailure"}, 3},
		"bad signature":   {&smithy.GenericAPIError{Code: "SignatureDoesNotMatch"}, 3},
		"clock off":       {&smithy.GenericAPIError{Code: "RequestExpired"}, 3},
		"throttle":        {&smithy.GenericAPIError{Code: "ThrottlingException"}, 3},
		"server fault":    {&smithy.GenericAPIError{Code: "ServiceUnavailable"}, 3},
		"fault set":       {&smithy.GenericAPIError{Code: "Odd", Fault: smithy.FaultServer}, 3},
		"5xx status":      {status503, 3},
		"network error":   {errors.New("dial tcp: i/o timeout"), 3},
		"denied (judged)": {&smithy.GenericAPIError{Code: "AccessDenied"}, 0},
		"worked":          {nil, 0},
	} {
		l := New()
		fired, first := 0, 0
		l.OnExpiredCredentials(func() { fired++ })
		for call := 1; call <= 200; call++ {
			err := error(&smithy.GenericAPIError{Code: "ExpiredToken"})
			if call%2 == 0 {
				err = tc.other
			}
			start := time.Now()
			time.Sleep(time.Microsecond)
			if f := l.checkLogin(start, err); f != nil {
				f()
				if first == 0 {
					first = call
				}
			}
		}
		if first != tc.first || (tc.first == 0) != (fired == 0) {
			t.Errorf("%s: hook first fired on call %d (want %d), %d times in all", name, first, tc.first, fired)
		}
	}
}
