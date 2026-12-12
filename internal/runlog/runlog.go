// Package runlog records every AWS API call a costhound run makes, and
// refuses, before anything is sent, any call that could change something or
// that returns secret values or data. The run's ID goes into the user agent,
// so the account's own CloudTrail can confirm what the run did.
package runlog

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"maps"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsmiddleware "github.com/aws/aws-sdk-go-v2/aws/middleware"
	"github.com/aws/aws-sdk-go-v2/aws/retry"
	"github.com/aws/aws-sdk-go-v2/service/pricing"
	"github.com/aws/smithy-go"
	"github.com/aws/smithy-go/middleware"
)

// Call is one kind of call the run made, with how often and how it ended:
// ok, denied (no permission), throttled, error, or refused (by costhound,
// never sent).
type Call struct {
	Service   string `json:"service"`
	Operation string `json:"operation"`
	Region    string `json:"region"`
	Outcome   string `json:"outcome"`
	Count     int    `json:"count"`
}

// AccountRegion identifies one account's regional scan.
type AccountRegion struct {
	Account string
	Region  string
}

// RegionActivity summarizes the outcomes used in the human report.
type RegionActivity struct {
	Succeeded bool
	Denied    int
}

type scanScopeKey struct{}

// WithAccount identifies the account whose resources the scan is reading.
func WithAccount(ctx context.Context, account string) context.Context {
	return context.WithValue(ctx, scanScopeKey{}, AccountRegion{Account: account})
}

// InRegion marks reads of regional resources. An empty region marks a global
// read, even when the SDK sends it to a regional endpoint.
func InRegion(ctx context.Context, region string) context.Context {
	scope, ok := ctx.Value(scanScopeKey{}).(AccountRegion)
	if !ok {
		return ctx
	}
	scope.Region = region
	return context.WithValue(ctx, scanScopeKey{}, scope)
}

// Log is one run's record.
type Log struct {
	ID      string
	mu      sync.Mutex
	n       map[Call]int    // Count unset in the key
	allowed map[string]bool // opt-in reads this run's flags allow
	regions map[AccountRegion]RegionActivity
	expired func() // called once a call's failure confirms the login expired
	// expiredSince is when a call last failed because the login expired,
	// not yet confirmed by a later call (zero: none pending).
	expiredSince time.Time
}

// New starts a run record with a random ID.
func New() *Log {
	b := make([]byte, 6)
	if _, err := rand.Read(b); err != nil {
		b = []byte("norand")
	}
	return &Log{ID: hex.EncodeToString(b), n: map[Call]int{}, regions: map[AccountRegion]RegionActivity{}}
}

// UserAgent is the part of every request's user agent that names this run.
func (l *Log) UserAgent() string { return "costhound-run/" + l.ID }

// Attach makes every client built from cfg (or a copy of it) record its
// calls, refuse the ones costhound must never make, and name the run in its
// user agent.
func (l *Log) Attach(cfg *aws.Config) {
	cfg.APIOptions = append(cfg.APIOptions,
		awsmiddleware.AddUserAgentKeyValue("costhound-run", l.ID),
		func(st *middleware.Stack) error {
			// After: the service and operation names are set by then.
			return st.Initialize.Add(middleware.InitializeMiddlewareFunc("CosthoundRunLog", l.handle), middleware.After)
		})
}

func (l *Log) handle(ctx context.Context, in middleware.InitializeInput, next middleware.InitializeHandler) (middleware.InitializeOutput, middleware.Metadata, error) {
	c := Call{Service: awsmiddleware.GetServiceID(ctx), Operation: awsmiddleware.GetOperationName(ctx), Region: awsmiddleware.GetRegion(ctx)}
	if why := l.refused(c.Operation); why != "" {
		c.Outcome = "refused"
		l.add(ctx, c)
		return middleware.InitializeOutput{}, middleware.Metadata{}, fmt.Errorf("costhound refused to call %s %s: %s", c.Service, c.Operation, why)
	}
	start := time.Now()
	out, md, err := next.HandleInitialize(ctx, in)
	c.Outcome = outcome(err)
	l.add(ctx, c)
	if expired := l.checkLogin(start, err); expired != nil {
		expired()
	}
	return out, md, err
}

// checkLogin returns the expired-login hook when the failure of a call
// that started at start confirms that the login expired: the call failed
// as expired (IsExpiredCredentials) and started after an earlier call
// failed that way, with no call in between that shows AWS took the login
// (loginTaken).
// One such failure is not enough: a login that renews itself (an assumed
// role, SSO, aws login, credential_process) can have a read signed just
// before its expiry reach AWS just after it, and the next read then works
// with the renewed login. A login that really expired fails the next read
// too, renewal included, so the scan still stops within a few calls.
func (l *Log) checkLogin(start time.Time, err error) func() {
	expired, taken := IsExpiredCredentials(err), loginTaken(err)
	l.mu.Lock()
	defer l.mu.Unlock()
	switch {
	case expired && l.expiredSince.IsZero():
		l.expiredSince = time.Now()
	case expired && start.After(l.expiredSince):
		return l.expired
	case taken && !l.expiredSince.IsZero() && start.After(l.expiredSince):
		l.expiredSince = time.Time{} // the login was renewed
	}
	return nil
}

// notAuthenticatedCodes are AWS answers given without taking the login: a
// key, token or signature it didn't accept (InvalidClientTokenId and
// UnrecognizedClientException are also what a region the account hasn't
// enabled answers), or a clock that is off.
var notAuthenticatedCodes = map[string]bool{
	"InvalidClientTokenId":        true,
	"UnrecognizedClientException": true,
	"AuthFailure":                 true,
	"InvalidAccessKeyId":          true,
	"InvalidToken":                true,
	"RequestExpired":              true,
	"SignatureDoesNotMatch":       true,
}

// serverFaultCodes are the codes of a 5xx answer: AWS itself failed, maybe
// before it looked at the login.
var serverFaultCodes = map[string]bool{
	"ServiceUnavailable":          true,
	"ServiceUnavailableException": true,
	"Unavailable":                 true,
	"InternalFailure":             true,
	"InternalError":               true,
	"InternalServerError":         true,
	"InternalServerException":     true,
	"InternalServiceError":        true,
	"ServiceException":            true,
}

// loginTaken reports whether a call's outcome shows AWS took the run's
// login: it worked, or AWS judged it on its merits (a denial, a missing
// resource). Not a throttle, a server fault, an expired login or a key,
// signature or clock AWS refused: AWS can answer those to a login that has
// expired. A failure without an AWS answer (the network) shows nothing.
func loginTaken(err error) bool {
	if err == nil {
		return true
	}
	var api smithy.APIError
	if !errors.As(err, &api) || IsExpiredCredentials(err) {
		return false
	}
	code := api.ErrorCode()
	if IsThrottledCode(code) || notAuthenticatedCodes[code] || serverFaultCodes[code] || api.ErrorFault() == smithy.FaultServer {
		return false
	}
	var resp interface{ HTTPStatusCode() int }
	return !errors.As(err, &resp) || resp.HTTPStatusCode() < 500
}

// OnExpiredCredentials calls f each time a call's failure confirms that the
// AWS login expired (see checkLogin), so the scan can stop then instead of
// sending every read that is left to fail the same way.
func (l *Log) OnExpiredCredentials(f func()) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.expired = f
}

func (l *Log) add(ctx context.Context, c Call) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.n[c]++
	scope, _ := ctx.Value(scanScopeKey{}).(AccountRegion)
	// Price List reads use a shared endpoint even inside a region scan.
	if scope.Region == "" || scope.Region == "global" || scope.Region != c.Region || c.Service == pricing.ServiceID {
		return
	}
	activity := l.regions[scope]
	switch c.Outcome {
	case "ok":
		activity.Succeeded = true
	case "denied":
		activity.Denied++
	default:
		return
	}
	l.regions[scope] = activity
}

// RegionalCalls returns the per-account regional activity for presentation.
func (l *Log) RegionalCalls() map[AccountRegion]RegionActivity {
	l.mu.Lock()
	defer l.mu.Unlock()
	return maps.Clone(l.regions)
}

// Calls lists what the run called, by service, operation, region and outcome.
func (l *Log) Calls() []Call {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := make([]Call, 0, len(l.n))
	for c, n := range l.n {
		c.Count = n
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.Service != b.Service {
			return a.Service < b.Service
		}
		if a.Operation != b.Operation {
			return a.Operation < b.Operation
		}
		if a.Region != b.Region {
			return a.Region < b.Region
		}
		return a.Outcome < b.Outcome
	})
	return out
}

// readPrefixes are the operations that only read. Anything else is refused,
// except AssumeRole, which an Organization scan needs to read each member
// account (it changes nothing there).
var readPrefixes = []string{"Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search"}

// neverCalled are reads that return secret values, user data or customer
// data: costhound never needs them, so it refuses them even if a permission
// would allow it.
var neverCalled = map[string]string{
	"GetSecretValue":                            "secret values",
	"BatchGetSecretValue":                       "secret values",
	"GetParameter":                              "parameter values",
	"GetParameters":                             "parameter values",
	"GetParametersByPath":                       "parameter values",
	"GetParameterHistory":                       "parameter values",
	"GetObject":                                 "object data",
	"GetObjectTorrent":                          "object data",
	"GetLogEvents":                              "log contents",
	"GetQueryResults":                           "log contents",
	"GetLogRecord":                              "log contents",
	"GetPasswordData":                           "an instance's password",
	"GetConsoleOutput":                          "an instance's console output",
	"GetConsoleScreenshot":                      "an instance's screen",
	"DescribeInstanceAttribute":                 "user data",
	"GetLaunchTemplateData":                     "user data",
	"DescribeLaunchTemplateVersions":            "user data",
	"DescribeVpnConnections":                    "VPN tunnel keys",
	"GetVpnConnectionDeviceSampleConfiguration": "VPN tunnel keys",
	"DescribeVirtualInterfaces":                 "Direct Connect BGP auth keys",
	"DescribeRouterConfiguration":               "Direct Connect customer router config",
	"GetFunction":                               "function code",
}

// optIn are reads costhound makes only when a flag asks for them.
var optIn = map[string]string{"LookupEvents": "audit-log records: pass -creators to allow it"}

// Allow lets one opt-in read through for this run.
func (l *Log) Allow(op string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.allowed == nil {
		l.allowed = map[string]bool{}
	}
	l.allowed[op] = true
}

func (l *Log) refused(op string) string {
	if why, ok := optIn[op]; ok {
		l.mu.Lock()
		allowed := l.allowed[op]
		l.mu.Unlock()
		if !allowed {
			return "it returns " + why
		}
	}
	return Refused(op)
}

// Refused says why costhound won't make a call ("" when it will).
func Refused(op string) string {
	if why, ok := neverCalled[op]; ok {
		return "it returns " + why
	}
	if op == "AssumeRole" {
		return ""
	}
	for _, p := range readPrefixes {
		if strings.HasPrefix(op, p) {
			return ""
		}
	}
	return "not a read-only call"
}

func outcome(err error) string {
	if err == nil {
		return "ok"
	}
	var api smithy.APIError
	if errors.As(err, &api) {
		c := api.ErrorCode()
		switch {
		case IsDeniedCode(c):
			return "denied"
		case IsThrottledCode(c), strings.Contains(c, "Throttl"):
			return "throttled"
		}
	}
	return "error"
}

// IsDeniedCode reports an AWS error code that means "not allowed here": no
// permission, or a region or service the account has not turned on. The CI
// gates read the same list, so a denied call is one thing everywhere.
func IsDeniedCode(c string) bool {
	return strings.Contains(c, "AccessDenied") || strings.Contains(c, "Unauthorized") || c == "AuthFailure" || c == "OptInRequired"
}

// IsThrottledCode reports an AWS error code that means the call was
// throttled: the list the AWS SDK itself retries as throttling. The CI gates
// read the same list.
func IsThrottledCode(c string) bool {
	_, ok := retry.DefaultThrottleErrorCodes[c]
	return ok
}

// expiredCodes are the error codes of an AWS login that expired: AWS's
// answer to an expired session token (ExpiredToken in the query and XML
// APIs, ExpiredTokenException in the JSON ones), and SSO OIDC's answer when
// the refresh token of an SSO session has run out (InvalidGrantException;
// costhound calls SSO OIDC only to refresh the login). Not
// InvalidClientTokenId or UnrecognizedClientException: a region the account
// hasn't enabled, or a key AWS doesn't know, answers those. Not
// RequestExpired: a clock that is off answers that.
var expiredCodes = map[string]bool{
	"ExpiredToken":          true,
	"ExpiredTokenException": true,
	"InvalidGrantException": true,
}

// expiredTexts are the AWS SDK's own words (lower case) when a login it
// refreshes during the run has expired; these errors carry no AWS code.
var expiredTexts = []string{
	"the sso session has expired or is invalid", // credentials/ssocreds InvalidTokenError: the cached SSO token is past its expiry (or gone)
	"cached sso token is expired",               // credentials/ssocreds SSOTokenProvider: expired, with no refresh token to renew it
	"login session has expired",                 // credentials/logincreds (aws login): the refresh was refused as expired
}

// IsExpiredCredentials reports whether err is a call that failed because
// the run's AWS login expired: an expired session token, SSO session or
// aws login session. An error that carries an AWS code is judged by that
// code alone.
func IsExpiredCredentials(err error) bool {
	if err == nil {
		return false
	}
	var api smithy.APIError
	if errors.As(err, &api) {
		return expiredCodes[api.ErrorCode()]
	}
	return hasExpiredText(err.Error())
}

// ExpiredCredentialsText is IsExpiredCredentials for the text a report
// keeps of a failed read: a bare code ("ExpiredTokenException"), a code
// inside a longer text (whole words only), or the SDK's own words.
func ExpiredCredentialsText(text string) bool {
	for _, word := range strings.FieldsFunc(text, func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9')
	}) {
		if expiredCodes[word] {
			return true
		}
	}
	return hasExpiredText(text)
}

func hasExpiredText(text string) bool {
	low := strings.ToLower(text)
	for _, t := range expiredTexts {
		if strings.Contains(low, t) {
			return true
		}
	}
	return false
}
