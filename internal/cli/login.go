package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/sts"
	"github.com/aws/smithy-go"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

const defaultAWSRegion = "us-east-1"

func checkAWSIdentity(ctx context.Context, cfg *aws.Config, flagRegion bool) (*sts.GetCallerIdentityOutput, error) {
	input := &sts.GetCallerIdentityInput{}
	who, err := sts.NewFromConfig(*cfg).GetCallerIdentity(ctx, input)
	if err == nil || !flagRegion || cfg.Region == defaultAWSRegion || ctx.Err() != nil || !retryIdentityInDefaultRegion(err) {
		return who, err
	}

	fallback := *cfg
	fallback.Region = defaultAWSRegion
	who, err = sts.NewFromConfig(fallback).GetCallerIdentity(ctx, input, func(o *sts.Options) {
		o.Retryer = aws.NopRetryer{}
	})
	if err == nil {
		cfg.Region = fallback.Region
	}
	return who, err
}

func retryIdentityInDefaultRegion(err error) bool {
	if isAWSUnreachable(err) {
		return true
	}
	var endpoint *aws.EndpointNotFoundError
	if errors.As(err, &endpoint) || strings.Contains(err.Error(), "failed to resolve service endpoint") {
		return true
	}
	var api smithy.APIError
	return errors.As(err, &api) && (api.ErrorCode() == "RegionDisabledException" || api.ErrorCode() == "OptInRequired")
}

// configHelp says what to do when the AWS config can't load: on a first
// run, usually a -profile that doesn't exist.
func configHelp(err error) string {
	var missing config.SharedConfigProfileNotExistError
	if errors.As(err, &missing) {
		return fmt.Sprintf("costhound: there's no AWS profile named %q in ~/.aws/config or ~/.aws/credentials.\n"+
			"List yours with: aws configure list-profiles", missing.Profile)
	}
	return fmt.Sprintf("costhound: can't load AWS config: %v", err)
}

// applyAWSRegion keeps a configured region or picks one for STS and -check.
// It returns whether the region came from the flag.
func applyAWSRegion(cfg *aws.Config, regionsFlag string) bool {
	if cfg == nil || cfg.Region != "" {
		return false
	}
	if r := firstFlagRegion(regionsFlag); slices.Contains(knownAWSRegions, r) {
		cfg.Region = r
		return true
	}
	cfg.Region = defaultAWSRegion
	return false
}

// Region names from the SDK's partition metadata. Its endpoint resolver also
// returns URLs for unknown names, so endpoint resolution alone can't validate
// the region used for the login check.
var knownAWSRegions = strings.Fields(`
	af-south-1 ap-east-1 ap-east-2 ap-northeast-1 ap-northeast-2 ap-northeast-3
	ap-south-1 ap-south-2 ap-southeast-1 ap-southeast-2 ap-southeast-3 ap-southeast-4
	ap-southeast-5 ap-southeast-6 ap-southeast-7 ca-central-1 ca-west-1
	eu-central-1 eu-central-2 eu-north-1 eu-south-1 eu-south-2 eu-west-1 eu-west-2 eu-west-3
	il-central-1 me-central-1 me-south-1 me-west-1 mx-central-1 sa-east-1 sa-west-1
	us-east-1 us-east-2 us-west-1 us-west-2
	cn-north-1 cn-northwest-1 eusc-de-east-1 us-iso-east-1 us-iso-west-1
	us-isob-east-1 us-isob-west-1 eu-isoe-west-1 us-isof-east-1 us-isof-south-1 us-gov-east-1 us-gov-west-1
`)

func firstFlagRegion(flagValue string) string {
	for _, r := range strings.Split(flagValue, ",") {
		if r = strings.TrimSpace(r); r != "" {
			return r
		}
	}
	return ""
}

const expiredLoginHelp = "costhound: your AWS login has expired. Log in again (aws sso login or aws login), then run costhound again.\n" +
	"If AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_SESSION_TOKEN are set, unset them or export fresh values."

// loginHelp says what to do when the login check (sts:GetCallerIdentity)
// fails, before the SDK's own words: no credentials at all, an expired
// login, a denial, a network failure, or anything else.
func loginHelp(err error) string {
	msg := err.Error()
	low := strings.ToLower(msg)
	var api smithy.APIError
	hasAPI := errors.As(err, &api)
	expired := (hasAPI && (strings.Contains(api.ErrorCode(), "ExpiredToken") || api.ErrorCode() == "InvalidGrantException")) ||
		strings.Contains(low, "has expired") || strings.Contains(low, "token is expired") ||
		(strings.Contains(low, "sso session") && strings.Contains(low, "expired")) ||
		strings.Contains(low, "invalid refresh token") ||
		(strings.Contains(low, "sso/cache") && strings.Contains(low, "no such file")) ||
		(strings.Contains(low, ".aws/sso/") && strings.Contains(low, "no such file"))
	switch {
	case isAWSUnreachable(err):
		return "costhound: can't reach AWS (network or DNS failure).\n" +
			"Check your internet connection and DNS, then run costhound again."
	case expired:
		return expiredLoginHelp
	case strings.Contains(msg, "no EC2 IMDS role found") ||
		(strings.Contains(msg, "failed to retrieve credentials") && !strings.Contains(low, "assumerole") && !hasAPI):
		return "costhound: no AWS credentials found (no AWS_ variables, no profile, not on an AWS machine).\n" +
			"Log in first, then run costhound again: aws configure, aws sso login or aws login; or pass -profile <name>."
	case strings.Contains(low, "assumerole") && hasAPI && isCallerIdentityDenied(api.ErrorCode()):
		return "costhound: AWS denied sts:AssumeRole while loading this profile.\n" +
			"Check the role trust policy and your permission to assume it, or pass -profile <name>."
	case hasAPI && isCallerIdentityDenied(api.ErrorCode()) && !strings.Contains(low, "assumerole"):
		return "costhound: AWS denied sts:GetCallerIdentity for this identity.\n" +
			"Attach a read policy that allows sts:GetCallerIdentity (see docs/permissions.md), or pass -profile <name>."
	}
	// Never print the raw SDK/process body: credential_process JSON and
	// SSO cache paths can hold secrets.
	if hasAPI {
		return "costhound: the AWS login check failed: " + inventory.ShortError(err) + "\n" +
			"Log in first (aws configure, aws sso login or aws login), or pass -profile."
	}
	return "costhound: the AWS login check failed.\n" +
		"Log in first (aws configure, aws sso login or aws login), or pass -profile."
}

func isCallerIdentityDenied(code string) bool {
	switch code {
	case "AccessDenied", "AccessDeniedException", "UnauthorizedException", "AuthFailure":
		return true
	}
	return false
}

func isAWSUnreachable(err error) bool {
	if inventory.IsNoSuchHost(err) {
		return true
	}
	var op *net.OpError
	if errors.As(err, &op) {
		return true
	}
	var dns *net.DNSError
	if errors.As(err, &dns) {
		return true
	}
	low := strings.ToLower(err.Error())
	for _, n := range []string{
		"dial tcp", "connection refused", "connection reset",
		"i/o timeout", "tls handshake timeout", "network is unreachable",
		"no route to host", "temporary failure in name resolution",
		"request send failed", "server misbehaving",
	} {
		if strings.Contains(low, n) {
			return true
		}
	}
	return false
}
