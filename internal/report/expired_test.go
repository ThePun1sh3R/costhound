package report

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

// The SDK's text of a throttled read names its code ("..., api error
// Throttling: Rate exceeded"): that reads "throttled", not "network error",
// for every code the AWS SDK retries as throttling. Texts that differ only by
// request ID or region are one row. A bare code is shown as it always was.
func TestDisplayReasonThrottledSDKText(t *testing.T) {
	const sdk = "operation error %s, exceeded maximum number of attempts, 8, https response error StatusCode: 400, RequestID: %s, api error %s: Rate exceeded"
	for _, code := range []string{"Throttling", "ThrottlingException", "RequestLimitExceeded", "TooManyRequestsException"} {
		text := strings.NewReplacer("%s, exceeded", "EC2: DescribeVolumes, exceeded", "RequestID: %s", "RequestID: 1a2b", "api error %s", "api error "+code).Replace(sdk)
		if got := displayReason(text); got != throttledReason {
			t.Errorf("%s: %q, want %q", code, got, throttledReason)
		}
	}
	for text, want := range map[string]string{
		"Throttling": "Throttling", // the bare code, as before
		"operation error EC2: DescribeVolumes, https response error StatusCode: 0, RequestID: , request send failed":           "network error",
		"operation error EC2: DescribeVolumes, https response error StatusCode: 500, RequestID: 1, api error InternalError: x": "network error",
	} {
		if got := displayReason(text); got != want {
			t.Errorf("displayReason(%q) = %q, want %q", text, got, want)
		}
	}
	rows := PresentableSkips([]string{"eu-west-1", "us-east-1"}, []inventory.Skip{
		{Region: "eu-west-1", What: "ec2:DescribeVolumes", Error: "operation error EC2: DescribeVolumes, https response error StatusCode: 400, RequestID: 1a, api error RequestLimitExceeded: Request limit exceeded."},
		{Region: "us-east-1", What: "ec2:DescribeVolumes", Error: "operation error EC2: DescribeVolumes, https response error StatusCode: 400, RequestID: 2b, api error RequestLimitExceeded: Request limit exceeded."},
	}, nil)
	if len(rows) != 1 || rows[0].Reason != throttledReason || rows[0].Where != "all scanned regions" {
		t.Fatalf("rows = %+v", rows)
	}
}

// expiredSkips are the reads of a scan whose AWS login expired: two refused
// as expired by AWS, one by the SDK's SSO provider, then the reads the stop
// cancelled; plus a denied and a throttled read from before.
func expiredSkips() []inventory.Skip {
	return []inventory.Skip{
		{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "us-east-1", What: "ec2:DescribeSnapshots", Error: "RequestLimitExceeded"},
		{Region: "eu-west-1", What: "rds:DescribeDBInstances", Error: "ExpiredToken"},
		{Region: "us-east-1", What: "lambda:ListFunctions", Error: "ExpiredTokenException"},
		{Region: "global", What: "ce:GetAnomalies", Error: "operation error Cost Explorer: GetAnomalies, get identity: get credentials: failed to refresh cached credentials, the SSO session has expired or is invalid"},
		{Region: "eu-west-1", What: "s3:GetLifecycleConfiguration", Error: "operation error S3: GetBucketLifecycleConfiguration, https response error StatusCode: 0, RequestID: , HostID: , canceled, context canceled"},
		{Region: "us-east-1", What: "dynamodb:DescribeTable", Error: "context canceled"},
	}
}

// The reads refused because the login expired are one row with their
// count, wherever they were; every other skip is shown as before.
func TestExpiredSkipsAreOneRow(t *testing.T) {
	rows := PresentableSkips([]string{"eu-west-1", "us-east-1"}, expiredSkips(), nil)
	var expired []SkipRow
	for _, r := range rows {
		if r.Reason == expiredReason {
			expired = append(expired, r)
		}
	}
	if len(expired) != 1 || expired[0] != (SkipRow{What: "3 AWS reads", Reason: expiredReason, Where: "all scanned regions"}) || len(rows) != 5 {
		t.Fatalf("rows = %+v", rows)
	}
	one := PresentableSkips([]string{"eu-west-1"}, []inventory.Skip{{Region: "eu-west-1", What: "rds:DescribeDBInstances", Error: "ExpiredToken"}}, nil)
	if len(one) != 1 || one[0] != (SkipRow{What: "1 AWS read", Reason: expiredReason, Where: "eu-west-1"}) {
		t.Fatalf("one expired read: %+v", one)
	}
}

// A scan the login's expiry cut lists the expired reads as one row and the
// reads its stop cancelled not at all (they are the cut the banner names);
// its JSON keeps every skip. A scan -timeout cut still lists its cancelled
// reads, as before.
func TestCredentialsCutListsOneRow(t *testing.T) {
	at := time.Date(2026, 12, 12, 0, 0, 0, 0, time.UTC)
	for _, reason := range []string{CutCredentials, CutTimeout} {
		r := New("v", "111122223333", at, []string{"eu-west-1", "us-east-1"}, nil, expiredSkips(), 0)
		r.SetIncomplete(reason)
		var text bytes.Buffer
		r.Text(&text, true)
		out := text.String()
		if !strings.HasPrefix(out, IncompleteBanner(reason)+"\n") || strings.Count(out, expiredReason) != 1 ||
			!strings.Contains(out, "3 AWS reads") || !strings.Contains(out, "RequestLimitExceeded") ||
			!strings.Contains(out, "Couldn't check 1 service in eu-west-1") {
			t.Fatalf("%s: text:\n%s", reason, out)
		}
		if cancelledShown := strings.Contains(out, "network error"); cancelledShown != (reason == CutTimeout) {
			t.Fatalf("%s: cancelled reads listed %v:\n%s", reason, cancelledShown, out)
		}
		var js bytes.Buffer
		if err := r.JSON(&js); err != nil {
			t.Fatal(err)
		}
		var back struct {
			Incomplete string           `json:"incomplete"`
			Skipped    []inventory.Skip `json:"skipped"`
		}
		if err := json.Unmarshal(js.Bytes(), &back); err != nil || back.Incomplete != reason || len(back.Skipped) != len(r.Skipped) ||
			strings.Count(js.String(), "context canceled") != 2 || strings.Count(js.String(), `"ExpiredToken`) != 2 {
			t.Fatalf("%s: JSON keeps %d of %d skips, incomplete %q (%v):\n%s", reason, len(back.Skipped), len(r.Skipped), back.Incomplete, err, js.String())
		}
	}
}
