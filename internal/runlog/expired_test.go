package runlog

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials/ssocreds"
	"github.com/aws/aws-sdk-go-v2/credentials/stscreds"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	"github.com/aws/aws-sdk-go-v2/service/sts"
	"github.com/aws/smithy-go"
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
		"NotExpiredTokenCount metric missing":                                                                                    false,
		"Your certificate has expired":                                                                                           false,
		"":                                                                                                                       false,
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
// expired reaches the run log as expired, and the hook fires once per call.
// A denied or invalid-key answer doesn't fire it.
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
		"assumed role":        stscreds.NewAssumeRoleProvider(stsExpired{}, "arn:aws:iam::111122223333:role/costhound"),
	} {
		t.Run(name, func(t *testing.T) {
			l := New()
			fired := 0
			l.OnExpiredCredentials(func() { fired++ })
			h := &fakeHTTP{status: 200, body: `<DescribeVolumesResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><volumeSet/></DescribeVolumesResponse>`}
			cfg := aws.Config{Region: "eu-west-1", HTTPClient: h, RetryMaxAttempts: 1, Credentials: aws.NewCredentialsCache(provider)}
			l.Attach(&cfg)
			_, err := ec2.NewFromConfig(cfg).DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{})
			if err == nil || len(h.seen) != 0 {
				t.Fatalf("the read was sent or worked (%v)", err)
			}
			t.Log(err)
			if !IsExpiredCredentials(err) || fired != 1 {
				t.Fatalf("expired %v, hook fired %d times: %v", IsExpiredCredentials(err), fired, err)
			}
			var api smithy.APIError
			if !errors.As(err, &api) && !ExpiredCredentialsText(err.Error()) {
				t.Fatalf("the report's text of it doesn't read as expired: %v", err)
			}
		})
	}

	// AWS's own answers: an expired session token fires the hook; a denial,
	// a key it doesn't know and a skewed clock don't.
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
		if _, err := client(l, &fakeHTTP{status: 400, body: body}).DescribeVolumes(context.Background(), &ec2.DescribeVolumesInput{}); err == nil || fired != want {
			t.Errorf("%s: hook fired %d times, want %d (%v)", body, fired, want, err)
		}
	}
}
