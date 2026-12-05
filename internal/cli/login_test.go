package cli

import (
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/smithy-go"
)

// A first run's errors say what to do, not only what the SDK saw.
func TestFirstRunHelp(t *testing.T) {
	missing := fmt.Errorf("load: %w", config.SharedConfigProfileNotExistError{Profile: "nope"})
	if s := configHelp(missing); !strings.Contains(s, `no AWS profile named "nope"`) || !strings.Contains(s, "aws configure list-profiles") {
		t.Errorf("unknown profile: %s", s)
	}
	none := errors.New("operation error STS: GetCallerIdentity, get identity: get credentials: failed to refresh cached credentials, no EC2 IMDS role found, operation error ec2imds: GetMetadata, request canceled, context deadline exceeded")
	if s := loginHelp(none); !strings.HasPrefix(s, "costhound: no AWS credentials found") || !strings.Contains(s, "aws login") {
		t.Errorf("no credentials: %s", s)
	}
	if strings.Contains(loginHelp(none), "ec2imds") || strings.Contains(loginHelp(none), "GetMetadata") {
		t.Errorf("no credentials must not dump the SDK error: %s", loginHelp(none))
	}
	exp := fmt.Errorf("operation error STS: GetCallerIdentity, %w", &smithy.GenericAPIError{Code: "ExpiredToken", Message: "The security token included in the request is expired"})
	if s := loginHelp(exp); !strings.HasPrefix(s, "costhound: your AWS login has expired") {
		t.Errorf("expired: %s", s)
	}
	if s := loginHelp(exp); !strings.Contains(s, "AWS_ACCESS_KEY_ID") || !strings.Contains(s, "unset") {
		t.Errorf("expired must mention clearing env credentials: %s", s)
	}
	sso := errors.New("failed to refresh cached credentials: the SSO session has expired or is invalid")
	if s := loginHelp(sso); !strings.HasPrefix(s, "costhound: your AWS login has expired") {
		t.Errorf("expired SSO: %s", s)
	}
	denied := &smithy.GenericAPIError{Code: "AccessDenied", Message: "User is not authorized to perform: sts:GetCallerIdentity"}
	if s := loginHelp(denied); !strings.HasPrefix(s, "costhound: AWS denied sts:GetCallerIdentity") || !strings.Contains(s, "docs/permissions.md") {
		t.Errorf("denied: %s", s)
	}
	dns := fmt.Errorf("operation error STS: GetCallerIdentity: %w", &net.DNSError{Err: "no such host", Name: "sts.amazonaws.com", IsNotFound: true})
	if s := loginHelp(dns); !strings.HasPrefix(s, "costhound: can't reach AWS") || !strings.Contains(s, "DNS") {
		t.Errorf("dns: %s", s)
	}
	dial := errors.New("operation error STS: GetCallerIdentity, exceeded maximum number of attempts, https response error StatusCode: 0, request send failed, dial tcp: i/o timeout")
	if s := loginHelp(dial); !strings.HasPrefix(s, "costhound: can't reach AWS") {
		t.Errorf("network: %s", s)
	}
	other := &smithy.GenericAPIError{Code: "ServiceUnavailable", Message: "nope"}
	if s := loginHelp(other); !strings.HasPrefix(s, "costhound: the AWS login check failed") {
		t.Errorf("other: %s", s)
	}
}

func TestLoginHelpCredentialProcessNoSecretDump(t *testing.T) {
	secret := "ASIASECRETVALUE999999"
	err := errors.New(`get identity: get credentials: failed to refresh cached credentials, process "cred-helper" returned bad JSON: {"AccessKeyId":"AKIAEXAMPLE","SecretAccessKey":"` + secret + `","SessionToken":"tok"}`)
	s := loginHelp(err)
	if strings.Contains(s, secret) || strings.Contains(s, "SecretAccessKey") || strings.Contains(s, "SessionToken") {
		t.Fatalf("must not print credential_process secrets: %s", s)
	}
	if !strings.HasPrefix(s, "costhound:") {
		t.Fatalf("want costhound prefix: %s", s)
	}
}

func TestLoginHelpSSOCacheAndInvalidGrant(t *testing.T) {
	cache := "/home/user/.aws/sso/cache/deadbeef.json"
	missing := errors.New("failed to refresh cached credentials: open " + cache + ": no such file or directory")
	s := loginHelp(missing)
	if !strings.HasPrefix(s, "costhound: your AWS login has expired") {
		t.Fatalf("missing SSO cache: %s", s)
	}
	if strings.Contains(s, cache) || strings.Contains(s, "sso/cache") {
		t.Fatalf("must not dump SSO cache path: %s", s)
	}
	grant := fmt.Errorf("failed to refresh cached credentials: %w", &smithy.GenericAPIError{Code: "InvalidGrantException", Message: "Invalid refresh token provided"})
	if s := loginHelp(grant); !strings.HasPrefix(s, "costhound: your AWS login has expired") {
		t.Fatalf("InvalidGrantException: %s", s)
	}
}

func TestLoginHelpAssumeRoleDenied(t *testing.T) {
	err := fmt.Errorf("operation error STS: GetCallerIdentity, get identity: get credentials: failed to refresh cached credentials, operation error STS: AssumeRole, %w",
		&smithy.GenericAPIError{Code: "AccessDenied", Message: "User is not authorized to perform: sts:AssumeRole on resource: arn:aws:iam::123456789012:role/CosthoundReadOnly"})
	s := loginHelp(err)
	if strings.Contains(s, "sts:GetCallerIdentity") {
		t.Fatalf("AssumeRole deny must not blame GetCallerIdentity: %s", s)
	}
	if !strings.Contains(s, "AssumeRole") || !strings.Contains(s, "-profile") {
		t.Fatalf("AssumeRole deny: %s", s)
	}
}

func TestLoginHelpWebIdentityDNS(t *testing.T) {
	err := fmt.Errorf("get identity: get credentials: failed to retrieve credentials: operation error STS: AssumeRoleWithWebIdentity: %w",
		&net.DNSError{Err: "no such host", Name: "sts.amazonaws.com", IsNotFound: true})
	s := loginHelp(err)
	if strings.HasPrefix(s, "costhound: no AWS credentials found") {
		t.Fatalf("wrapped DNS must not look like missing credentials: %s", s)
	}
	if !strings.HasPrefix(s, "costhound: can't reach AWS") {
		t.Fatalf("wrapped DNS: %s", s)
	}
}

func TestApplyAWSRegionDefaults(t *testing.T) {
	cfg := aws.Config{}
	applyAWSRegion(&cfg, "")
	if cfg.Region != "us-east-1" {
		t.Fatalf("empty must default to us-east-1 for STS, got %q", cfg.Region)
	}
	cfg = aws.Config{}
	applyAWSRegion(&cfg, " eu-west-1 , us-east-1")
	if cfg.Region != "eu-west-1" {
		t.Fatalf("flag region: %q", cfg.Region)
	}
	cfg = aws.Config{Region: "ap-south-1"}
	applyAWSRegion(&cfg, "eu-west-1")
	if cfg.Region != "ap-south-1" {
		t.Fatalf("configured region must win: %q", cfg.Region)
	}
}
