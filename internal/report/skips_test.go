package report

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
	"github.com/aws/aws-sdk-go-v2/aws"
	awsmiddleware "github.com/aws/aws-sdk-go-v2/aws/middleware"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatch"
	cwtypes "github.com/aws/aws-sdk-go-v2/service/cloudwatch/types"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs"
	logtypes "github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs/types"
	"github.com/aws/aws-sdk-go-v2/service/kms"
	kmstypes "github.com/aws/aws-sdk-go-v2/service/kms/types"
	"github.com/aws/aws-sdk-go-v2/service/lightsail"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	s3types "github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/aws-sdk-go-v2/service/wafv2"
	waftypes "github.com/aws/aws-sdk-go-v2/service/wafv2/types"
	"github.com/aws/smithy-go"
	"github.com/aws/smithy-go/middleware"
)

func dnsDownRegion(region string, extra ...inventory.Skip) []inventory.Skip {
	out := make([]inventory.Skip, 0, len(alwaysCalled)+len(extra))
	for _, c := range alwaysCalled {
		out = append(out, inventory.Skip{Region: region, What: c, Error: inventory.NoSuchHost})
	}
	return append(out, extra...)
}

func TestDNSNotOfferedWhenRegionReached(t *testing.T) {
	// DescribeVolumes etc. absent from skips ⇒ those calls succeeded.
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "apprunner:ListServices", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "appstream:DescribeFleets", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "docdb-elastic:ListClusters", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "workspaces:DescribeWorkspaces", Error: inventory.NoSuchHost},
	}
	r := New("v", "1", time.Now(), []string{"eu-north-1"}, nil, skips, 0)
	if len(r.Skipped) != 0 {
		t.Fatalf("DNS in a reached region must leave skipped: %+v", r.Skipped)
	}
	if len(r.NotOffered) != 1 || r.NotOffered[0].Region != "eu-north-1" {
		t.Fatalf("not_offered = %+v", r.NotOffered)
	}
	want := "App Runner, AppStream, DocumentDB Elastic, WorkSpaces"
	if got := strings.Join(r.NotOffered[0].Services, ", "); got != want {
		t.Fatalf("services = %q, want %q", got, want)
	}
	var buf bytes.Buffer
	WriteNotOffered(&buf, r.NotOffered)
	if got := buf.String(); got != "eu-north-1: "+want+" aren't offered here\n" {
		t.Fatalf("stderr line = %q", got)
	}
	var raw map[string]json.RawMessage
	var b bytes.Buffer
	if err := r.JSON(&b); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b.Bytes(), &raw); err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw["not_offered"], []byte(`"region": "eu-north-1"`)) ||
		!bytes.Contains(raw["not_offered"], []byte(`"App Runner"`)) ||
		!bytes.Equal(raw["skipped"], []byte("[]")) {
		t.Fatalf("JSON shape: not_offered=%s skipped=%s", raw["not_offered"], raw["skipped"])
	}
}

func TestDNSStaysSkipWhenNothingInRegionSucceeded(t *testing.T) {
	skips := dnsDownRegion("eu-north-1",
		inventory.Skip{Region: "eu-north-1", What: "apprunner:ListServices", Error: inventory.NoSuchHost},
	)
	r := New("v", "1", time.Now(), []string{"eu-north-1"}, nil, skips, 0)
	if len(r.NotOffered) != 0 {
		t.Fatalf("network-down DNS must not look like not-offered: %+v", r.NotOffered)
	}
	if len(r.Skipped) != len(skips) {
		t.Fatalf("skipped = %d, want %d: %+v", len(r.Skipped), len(skips), r.Skipped)
	}
}

func TestComprehendNotOffered(t *testing.T) {
	const op = "comprehend:ListEndpoints"
	r := New("v", "1", time.Now(), []string{"eu-north-1", "eu-west-1"}, nil, []inventory.Skip{
		{Region: "eu-north-1", What: op, Error: inventory.NoSuchHost},
		{Region: "eu-west-1", What: op, Error: "AccessDeniedException"},
	}, 0)
	if len(r.NotOffered) != 1 || r.NotOffered[0].Region != "eu-north-1" || strings.Join(r.NotOffered[0].Services, ",") != "Comprehend" ||
		len(r.Skipped) != 1 || r.Skipped[0].Region != "eu-west-1" {
		t.Fatalf("not offered = %+v, unread = %+v", r.NotOffered, r.Skipped)
	}
}

func TestAccessDeniedAndTimeoutStaySkips(t *testing.T) {
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "apprunner:ListServices", Error: "AccessDenied"},
		{Region: "eu-north-1", What: "appstream:DescribeFleets", Error: "context deadline exceeded"},
		{Region: "eu-north-1", What: "ec2:DescribeVolumes", Error: "UnauthorizedOperation"},
	}
	r := New("v", "1", time.Now(), []string{"eu-north-1"}, nil, skips, 0)
	if len(r.NotOffered) != 0 {
		t.Fatalf("non-DNS errors must stay skips, not_offered=%+v", r.NotOffered)
	}
	if len(r.Skipped) != 3 {
		t.Fatalf("skipped = %+v", r.Skipped)
	}
}

// CE messages that only name blocked regions leave Couldn't check; home-region
// denials stay and compact together.
func TestPresentSkipsHideBlockedRegions(t *testing.T) {
	regions := []string{"ap-northeast-1", "eu-north-1", "us-west-1"}
	var skips []inventory.Skip
	for _, c := range alwaysCalled {
		skips = append(skips,
			inventory.Skip{Region: "ap-northeast-1", What: c, Error: "UnauthorizedOperation"},
			inventory.Skip{Region: "us-west-1", What: c, Error: "UnauthorizedOperation"},
		)
	}
	skips = append(skips,
		inventory.Skip{Region: "eu-north-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		inventory.Skip{Region: "ap-northeast-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		inventory.Skip{Region: "us-west-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		inventory.Skip{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in ap-northeast-1: AccessDenied"},
		inventory.Skip{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in us-west-1: AccessDenied"},
		inventory.Skip{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-north-1: AccessDenied"},
	)
	r := New("v", "1", time.Now(), regions, nil, skips, 0)
	rows := PresentableSkips(r.Regions, r.skipsForDisplay(), r.blockedForDisplay())
	var b bytes.Buffer
	writeSkips(&b, r.Regions, r.skipsForDisplay(), r.blockedForDisplay())
	out := b.String()
	if strings.Contains(out, "reservation list unreadable in ap-northeast-1") {
		t.Fatalf("blocked ce line still shown:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check 2 services in eu-north-1") || !strings.Contains(out, "acm-pca, ce") {
		t.Fatalf("compact access-denied block missing:\n%s", out)
	}
	if len(rows) < 2 {
		t.Fatalf("rows = %+v", rows)
	}
}

func TestPresentSkipsFoldNoSuchHost(t *testing.T) {
	// Reached region: DNS goes to not_offered via splitSkips, not Couldn't check.
	// logs denied in both regions so it stays a real skip (not a region block).
	r := New("v", "1", time.Now(), []string{"eu-north-1", "eu-west-1"}, nil, []inventory.Skip{
		{Region: "eu-west-1", What: "lightsail:GetDisks", Error: inventory.NoSuchHost},
		{Region: "eu-west-1", What: "kendra:ListIndices", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
	}, 0)
	rows := PresentableSkips(r.Regions, r.Skipped, r.BlockedRegions)
	if len(rows) != 1 || rows[0].What != "logs:DescribeLogGroups" {
		t.Fatalf("not-offered DNS must leave Couldn't check: %+v skipped=%+v not_offered=%+v", rows, r.Skipped, r.NotOffered)
	}
	no := r.NotOffered
	if len(no) != 1 || no[0].Region != "eu-west-1" {
		t.Fatalf("not offered = %+v", no)
	}
	got := strings.Join(no[0].Services, ", ")
	if got != "Kendra, Lightsail" {
		t.Fatalf("services = %q", got)
	}
}

func TestPresentSkipsGroupByAPIReason(t *testing.T) {
	regions := []string{"eu-north-1", "eu-west-1", "us-east-1"}
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "us-east-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-north-1: AccessDenied"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-west-1: AccessDenied"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in us-east-1: AccessDenied"},
	}
	rows := PresentableSkips(regions, skips, nil)
	if len(rows) != 2 {
		t.Fatalf("want 2 grouped rows, got %+v", rows)
	}
	byWhat := map[string]SkipRow{}
	for _, r := range rows {
		byWhat[r.What] = r
	}
	if byWhat["logs:DescribeLogGroups"].Where != "all scanned regions" {
		t.Fatalf("logs where = %q", byWhat["logs:DescribeLogGroups"].Where)
	}
	ce := byWhat["ce:GetReservationUtilization"]
	if ce.Where != "all scanned regions" {
		t.Fatalf("ce where = %q (region-in-message must collapse)", ce.Where)
	}
	if !strings.Contains(ce.Reason, "reservation list unreadable") || !strings.Contains(ce.Reason, accessDeniedReason) {
		t.Fatalf("ce reason = %q", ce.Reason)
	}
}

func TestPresentSkipsShortenNetworkError(t *testing.T) {
	raw := `operation error AppStream: DescribeFleets, exceeded maximum number of attempts, 8, https response error StatusCode: 0, RequestID: , request send failed, Post "https://appstream2.us-west-1.amazonaws.com/service/PhotonAdminProxyService/operation/DescribeFleets": net/http: TLS handshake timeout`
	rows := PresentableSkips([]string{"us-west-1"}, []inventory.Skip{
		{Region: "us-west-1", What: "appstream:DescribeFleets", Error: raw},
	}, nil)
	if len(rows) != 1 || rows[0].Reason != "network error (TLS handshake timeout)" {
		t.Fatalf("rows = %+v", rows)
	}
	r := New("v", "1", time.Now(), []string{"us-west-1"}, nil, []inventory.Skip{
		{Region: "us-west-1", What: "appstream:DescribeFleets", Error: raw},
	}, 0)
	var b bytes.Buffer
	if err := r.JSON(&b); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(b.String(), "TLS handshake timeout") || !strings.Contains(b.String(), "operation error AppStream") {
		t.Fatalf("JSON must keep the raw SDK text: %s", b.String())
	}

	// A timed-out run: the reads the deadline cut off carry the SDK text, the
	// ones it stopped before they started the bare context error. One row.
	cut := `operation error S3: GetBucketLifecycleConfiguration, https response error StatusCode: 0, RequestID: , HostID: , canceled, context deadline exceeded`
	timedOut := []inventory.Skip{
		{Region: "eu-west-1", What: "s3:GetLifecycleConfiguration", Error: cut},
		{Region: "eu-west-1", What: "s3:GetLifecycleConfiguration", Error: "context deadline exceeded"},
		{Region: "us-east-2", What: "s3:GetLifecycleConfiguration", Error: "context deadline exceeded"},
		{Region: "us-east-2", What: "dynamodb:DescribeTable", Error: "context canceled"},
	}
	rows = PresentableSkips([]string{"eu-west-1", "us-east-2"}, timedOut, nil)
	if len(rows) != 2 || rows[0].What != "dynamodb:DescribeTable" || rows[0].Reason != "network error" ||
		rows[1].What != "s3:GetLifecycleConfiguration" || rows[1].Reason != "network error" || rows[1].Where != "all scanned regions" {
		t.Fatalf("timed-out rows = %+v", rows)
	}
	b.Reset()
	if err := New("v", "1", time.Now(), []string{"eu-west-1", "us-east-2"}, nil, timedOut, 0).JSON(&b); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(b.String(), `"context deadline exceeded"`) || !strings.Contains(b.String(), "operation error S3") {
		t.Fatalf("JSON must keep both raw texts: %s", b.String())
	}
}

func TestPresentSkipsPlainAccessDenied(t *testing.T) {
	for _, code := range []string{"AccessDenied", "AccessDeniedException", "NotAuthorizedException", "UnauthorizedOperation"} {
		rows := PresentableSkips([]string{"eu-north-1"}, []inventory.Skip{
			{Region: "eu-north-1", What: "svc:Op", Error: code},
		}, nil)
		if len(rows) != 1 || rows[0].Reason != accessDeniedReason || rows[0].What != "svc:Op" {
			t.Fatalf("%s -> %+v", code, rows)
		}
	}
}

func TestPresentSkipsTerminalCap12(t *testing.T) {
	// One compact access-denied block (counts as 1) plus many network rows.
	var skips []inventory.Skip
	for i := 0; i < 5; i++ {
		skips = append(skips, inventory.Skip{
			Region: "eu-north-1",
			What:   fmt.Sprintf("deny%02d:List", i),
			Error:  "AccessDeniedException",
		})
	}
	for i := 0; i < 14; i++ {
		skips = append(skips, inventory.Skip{
			Region: "eu-north-1",
			What:   fmt.Sprintf("net%02d:Op", i),
			Error:  "Throttling",
		})
	}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 5 services in eu-north-1") {
		t.Fatalf("compact block missing:\n%s", out)
	}
	if n := strings.Count(out, "Throttling"); n != 11 {
		t.Fatalf("shown network rows = %d, want 11 (12 units − 1 block):\n%s", n, out)
	}
	if !strings.Contains(out, "... and 3 more: see the HTML report or -json") {
		t.Fatalf("cap footer missing:\n%s", out)
	}
}

func TestPresentSkipsNeverCapsAccessDenied(t *testing.T) {
	for _, count := range []int{1, 13} {
		t.Run(fmt.Sprint(count), func(t *testing.T) {
			const home = "eu-north-1"
			var skips []inventory.Skip
			for i := range 12 {
				skips = append(skips, inventory.Skip{Region: home, What: fmt.Sprintf("api%02d:List", i), Error: "Throttling"})
			}
			regions := []string{home}
			for i := range count {
				region, op := home, "logs:DescribeLogGroups"
				if count > 1 {
					region = fmt.Sprintf("region-%02d", i)
					regions = append(regions, region)
					op = fmt.Sprintf("logs:Describe%02d", i)
				}
				skips = append(skips, inventory.Skip{Region: region, What: op, Error: "AccessDenied"})
			}
			var b bytes.Buffer
			writeSkips(&b, regions, skips, nil)
			out := b.String()
			if got := strings.Count(out, accessDeniedCompactReason); got != count {
				t.Errorf("showed %d of %d denial blocks:\n%s", got, count, out)
			}
			if throttle := strings.Index(out, "Throttling"); throttle >= 0 && strings.LastIndex(out, accessDeniedCompactReason) > throttle {
				t.Errorf("denials must precede throttling:\n%s", out)
			}
			if got, want := strings.Count(out, "Throttling"), max(0, 12-count); got != want {
				t.Errorf("showed %d throttled rows, want %d:\n%s", got, want, out)
			}
		})
	}
}

func TestPresentSkipsSingleAccessDeniedBlock(t *testing.T) {
	t.Run("regional", func(t *testing.T) {
		var b bytes.Buffer
		writeSkips(&b, []string{"eu-north-1"}, []inventory.Skip{
			{Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		}, nil)
		out := b.String()
		if !strings.Contains(out, "Couldn't check 1 service in eu-north-1: "+accessDeniedCompactReason) {
			t.Fatalf("single regional denial block:\n%s", out)
		}
		if strings.Contains(out, "Couldn't check (missing permission or API error):") {
			t.Fatalf("single denial must not use the generic table:\n%s", out)
		}
		if strings.Contains(out, "logs:DescribeLogGroups") {
			t.Fatalf("per-API row should be compacted away:\n%s", out)
		}
	})
	t.Run("account-wide", func(t *testing.T) {
		var b bytes.Buffer
		writeSkips(&b, []string{"eu-north-1"}, []inventory.Skip{
			{Region: "global", What: "globalaccelerator:ListAccelerators", Error: "AccessDeniedException"},
		}, nil)
		out := b.String()
		if !strings.Contains(out, "Couldn't check 1 account-wide service: "+accessDeniedCompactReason) {
			t.Fatalf("single account-wide denial block:\n%s", out)
		}
		if strings.Contains(out, "Couldn't check (missing permission or API error):") {
			t.Fatalf("single denial must not use the generic table:\n%s", out)
		}
		if !strings.Contains(out, "globalaccelerator") || strings.Contains(out, "globalaccelerator:ListAccelerators") {
			t.Fatalf("want compacted service prefix only:\n%s", out)
		}
	})
}

func TestPresentSkipsCompactAccessDenied(t *testing.T) {
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "airflow:ListEnvironments", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "dms:DescribeReplicationConfigs", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "dms:DescribeReplicationInstances", Error: "AccessDeniedException"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-north-1: AccessDenied"},
		{Region: "global", What: "compute-optimizer:GetEnrollmentStatus", Error: "AccessDeniedException"},
		{Region: "global", What: "savingsplans:DescribeSavingsPlans", Error: "AccessDeniedException"},
	}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 4 services in eu-north-1: "+accessDeniedCompactReason) ||
		!strings.Contains(out, "Couldn't check 2 account-wide services: "+accessDeniedCompactReason) {
		t.Fatalf("compact header:\n%s", out)
	}
	if !strings.Contains(out, "acm-pca, airflow, ce, dms") || !strings.Contains(out, "compute-optimizer, savingsplans") {
		t.Fatalf("service list (deduped prefixes):\n%s", out)
	}
	if strings.Contains(out, "acm-pca:ListCertificateAuthorities") {
		t.Fatalf("per-API access-denied rows should be compacted away:\n%s", out)
	}
	if !strings.Contains(out, "To check them, attach") {
		t.Fatalf("policy hint missing:\n%s", out)
	}
}

func TestPresentSkipsSingleReservationListDenial(t *testing.T) {
	skips := []inventory.Skip{{
		Region: "global",
		What:   "ce:GetReservationUtilization",
		Error:  "reservation list unreadable in eu-north-1: AccessDenied",
	}}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 1 service in eu-north-1: "+accessDeniedCompactReason) ||
		strings.Contains(out, "ce:GetReservationUtilization") || strings.Contains(out, "Couldn't check (missing permission or API error):") {
		t.Fatalf("want the reservation denial in its regional block only:\n%s", out)
	}
}

func TestPresentSkipsMixedAccessDeniedAndNetwork(t *testing.T) {
	raw := `operation error AppStream: DescribeFleets: net/http: TLS handshake timeout`
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "airflow:ListEnvironments", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "cassandra:ListKeyspaces", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "appstream:DescribeFleets", Error: raw},
	}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 3 services in eu-north-1") {
		t.Fatalf("compact AD block:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check (missing permission or API error):") {
		t.Fatalf("other-rows header missing:\n%s", out)
	}
	if !strings.Contains(out, "appstream:DescribeFleets") || !strings.Contains(out, "network error (TLS handshake timeout)") {
		t.Fatalf("network row missing:\n%s", out)
	}
	if strings.Count(out, "appstream:DescribeFleets") != 1 {
		t.Fatalf("network row should appear once:\n%s", out)
	}
}

func TestCloudTrailUsesScannedRegion(t *testing.T) {
	r := New("v", "1", time.Now(), []string{"ap-northeast-1", "eu-north-1", "us-west-1"}, nil, nil, 0)
	r.BlockedRegions = []Blocked{{Region: "ap-northeast-1"}, {Region: "us-west-1"}}
	r.Run = &RunInfo{
		ID: "abc", UserAgent: "costhound/test",
		Started:  time.Date(2026, 12, 1, 8, 0, 0, 0, time.UTC),
		Finished: time.Date(2026, 12, 1, 8, 5, 0, 0, time.UTC),
	}
	if got := r.CloudTrailRegion(); got != "eu-north-1" {
		t.Fatalf("CloudTrailRegion = %q, want eu-north-1", got)
	}
	var b bytes.Buffer
	r.writeRun(&b)
	out := b.String()
	if !strings.Contains(out, "--region eu-north-1") {
		t.Fatalf("CloudTrail command must use scanned region:\n%s", out)
	}
	if strings.Contains(out, "--region ap-northeast-1") || strings.Contains(out, "--region us-west-1") {
		t.Fatalf("CloudTrail command used a blocked region:\n%s", out)
	}
}

func TestCloudTrailNoneWhenAllBlocked(t *testing.T) {
	r := New("v", "1", time.Now(), []string{"ap-northeast-1", "eu-west-1"}, nil, nil, 0)
	r.BlockedRegions = []Blocked{{Region: "ap-northeast-1"}, {Region: "eu-west-1"}}
	r.Run = &RunInfo{ID: "x", UserAgent: "costhound/test",
		Started: time.Date(2026, 12, 1, 8, 0, 0, 0, time.UTC), Finished: time.Date(2026, 12, 1, 8, 1, 0, 0, time.UTC)}
	if got := r.CloudTrailRegion(); got != "" {
		t.Fatalf("CloudTrailRegion = %q, want empty", got)
	}
	var b bytes.Buffer
	r.writeRun(&b)
	out := b.String()
	if !strings.Contains(out, "No region was reachable to check in CloudTrail.") {
		t.Fatalf("missing unreachable note:\n%s", out)
	}
	if strings.Contains(out, "lookup-events") {
		t.Fatalf("must not print a CloudTrail example:\n%s", out)
	}
}

func TestDeniedCountMentionsBlockedRegions(t *testing.T) {
	r := New("v", "1", time.Now(), []string{"ap-northeast-1", "eu-north-1"}, nil, nil, 0)
	r.BlockedRegions = []Blocked{{Region: "ap-northeast-1", Calls: []string{"ec2:DescribeVolumes", "apprunner:ListServices"}}}
	r.Run = &RunInfo{
		ID: "run1", UserAgent: "costhound/test",
		Calls: []runlog.Call{
			{Service: "EC2", Operation: "DescribeVolumes", Region: "eu-north-1", Outcome: "ok", Count: 1},
			{Service: "EC2", Operation: "DescribeVolumes", Region: "ap-northeast-1", Outcome: "denied", Count: 10},
			{Service: "AppRunner", Operation: "ListServices", Region: "ap-northeast-1", Outcome: "denied", Count: 4},
			{Service: "Logs", Operation: "DescribeLogGroups", Region: "eu-north-1", Outcome: "denied", Count: 2},
		},
	}
	var b bytes.Buffer
	r.writeRun(&b)
	out := b.String()
	// Every denial in the blocked region counts, not only Blocked.Calls ops.
	if !strings.Contains(out, "16 of them denied (14 in blocked regions)") {
		t.Fatalf("denial line:\n%s", out)
	}
}

// A region where some calls still succeed is not blocked: denials there stay visible.
func TestPresentSkipsKeepsDenialInPartiallyBlockedRegion(t *testing.T) {
	skips := []inventory.Skip{
		{Region: "eu-west-1", What: "ec2:DescribeVolumes", Error: "UnauthorizedOperation"},
		{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
	}
	r := New("v", "1", time.Now(), []string{"eu-west-1", "eu-north-1"}, nil, skips, 0)
	blocked := r.blockedForDisplay()
	if len(blocked) != 0 {
		t.Fatalf("eu-west-1 had successful reads, must not appear blocked: %+v", blocked)
	}
	rows := PresentableSkips(r.Regions, r.skipsForDisplay(), blocked)
	if !slices.ContainsFunc(rows, func(row SkipRow) bool { return row.What == "ec2:DescribeVolumes" }) {
		t.Fatalf("regional volume denial missing: %+v", rows)
	}
	var where string
	for _, row := range rows {
		if row.What == "logs:DescribeLogGroups" {
			where = row.Where
		}
	}
	if where != "all scanned regions" && !strings.Contains(where, "eu-west-1") {
		t.Fatalf("logs denial must still name eu-west-1: rows=%+v", rows)
	}
}

func TestSkipJSONKeepsPerCallRegionRestrictions(t *testing.T) {
	const region = "eu-west-1"
	const other = "eu-north-1"
	denied := inventory.Skip{Region: region, What: "ec2:DescribeVolumes", Error: "UnauthorizedOperation"}
	timeout := inventory.Skip{Region: region, What: "logs:DescribeLogGroups", Error: "RequestLimitExceeded"}
	global := inventory.Skip{Region: "global", What: "iam:ListRoles", Error: "AccessDenied"}
	regions := []string{region, other}
	for _, fullyBlocked := range []bool{false, true} {
		input := []inventory.Skip{denied, timeout, global}
		wantCalls := []string{denied.What}
		if fullyBlocked {
			for _, call := range alwaysCalled {
				if call != denied.What {
					input = append(input, inventory.Skip{Region: region, What: call, Error: denied.Error})
					wantCalls = append(wantCalls, call)
				}
			}
		}
		slices.Sort(wantCalls)
		r := New("v", "1", time.Time{}, regions, nil, input, 0)
		var b bytes.Buffer
		if err := r.JSON(&b); err != nil {
			t.Fatal(err)
		}
		var decoded Report
		if err := json.Unmarshal(b.Bytes(), &decoded); err != nil {
			t.Fatal(err)
		}
		if len(decoded.BlockedRegions) != 1 || decoded.BlockedRegions[0].Region != region || !slices.Equal(decoded.BlockedRegions[0].Calls, wantCalls) {
			t.Errorf("fully blocked %t: blocked_regions = %+v, want %s %v", fullyBlocked, decoded.BlockedRegions, region, wantCalls)
		}
		if !slices.Equal(decoded.Skipped, []inventory.Skip{timeout, global}) {
			t.Errorf("fully blocked %t: skipped = %+v, want %v", fullyBlocked, decoded.Skipped, []inventory.Skip{timeout, global})
		}
	}
}

// Account A's blocked region must not hide account B's denial there.
func TestPresentSkipsBlockedIsPerAccount(t *testing.T) {
	blocked := []Blocked{{Region: "111111111111/eu-west-1", Calls: []string{"ec2:DescribeVolumes"}}}
	skips := []inventory.Skip{
		{Region: "222222222222/eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
	}
	rows := PresentableSkips([]string{"eu-west-1"}, skips, blocked)
	if len(rows) != 1 || rows[0].What != "logs:DescribeLogGroups" {
		t.Fatalf("account B denial hidden: %+v", rows)
	}
}

// Finding 4: unread-region / global DNS stay as network errors, not "not offered".
func TestPresentSkipsDNSNetworkErrorsStayVisible(t *testing.T) {
	down := dnsDownRegion("eu-west-1",
		inventory.Skip{Region: "eu-west-1", What: "apprunner:ListServices", Error: inventory.NoSuchHost},
	)
	r := New("v", "1", time.Now(), []string{"eu-west-1"}, nil, down, 0)
	if len(r.NotOffered) != 0 {
		t.Fatalf("unread region must not be not_offered: %+v", r.NotOffered)
	}
	rows := PresentableSkips(r.Regions, r.Skipped, r.BlockedRegions)
	if len(rows) == 0 {
		t.Fatal("DNS failures disappeared from Couldn't check")
	}
	for _, row := range rows {
		if !strings.Contains(row.Reason, "network error") {
			t.Fatalf("want network error reason, got %+v", row)
		}
	}
	global := []inventory.Skip{{Region: "global", What: "s3:ListAllMyBuckets", Error: inventory.NoSuchHost}}
	grow := PresentableSkips([]string{"eu-north-1"}, global, nil)
	if len(grow) != 1 || grow[0].Reason != "network error (no such host)" {
		t.Fatalf("global DNS must stay visible: %+v", grow)
	}
}

// Finding 5: EKS per-cluster notes group; permission rows sort first so the cap keeps them.
func TestPresentSkipsGroupsResourceNotesBeforeCap(t *testing.T) {
	var skips []inventory.Skip
	for i := 0; i < 12; i++ {
		skips = append(skips, inventory.Skip{
			Region: "eu-north-1", What: "cloudwatch:ContainerInsights",
			Resource: fmt.Sprintf("cluster-%02d", i),
			Error:    "Container Insights not installed or partial, or the cluster is changing: requests vs use not judged",
		})
	}
	skips = append(skips, inventory.Skip{
		Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException",
	})
	rows := PresentableSkips([]string{"eu-north-1"}, skips, nil)
	if len(rows) != 2 {
		t.Fatalf("want permission + one grouped EKS row, got %+v", rows)
	}
	if rows[0].What != "logs:DescribeLogGroups" {
		t.Fatalf("permission row must sort first: %+v", rows)
	}
	if rows[1].What != "12 EKS clusters" {
		t.Fatalf("EKS notes must group: %+v", rows[1])
	}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 1 service in eu-north-1: "+accessDeniedCompactReason) ||
		!strings.Contains(out, "logs") || !strings.Contains(out, "12 EKS clusters") {
		t.Fatalf("cap must not hide the permission failure:\n%s", out)
	}
	if strings.Contains(out, "... and") {
		t.Fatalf("two units must not truncate:\n%s", out)
	}
}

func TestPresentSkipsCountsEKSClustersByAccountAndRegion(t *testing.T) {
	first := inventory.Skip{Region: "111111111111/eu-north-1", What: "cloudwatch:ContainerInsights", Resource: "prod", Error: "Container Insights not installed"}
	second, third := first, first
	second.Region = "111111111111/eu-west-1"
	third.Region = "222222222222/eu-north-1"
	regions := []string{"eu-north-1", "eu-west-1"}
	for _, tc := range []struct {
		skips []inventory.Skip
		want  string
	}{
		{[]inventory.Skip{first, first, second}, "2 EKS clusters"},
		{[]inventory.Skip{first, third}, "2 EKS clusters"},
	} {
		rows := PresentableSkips(regions, tc.skips, nil)
		if len(rows) != 1 || rows[0].What != tc.want {
			t.Errorf("EKS rows = %+v, want one row for %s", rows, tc.want)
		}
	}
}

func TestSkipPolicyHintsOutsideCheckout(t *testing.T) {
	const child = "COSTHOUND_TEST_POLICY_HINTS"
	if os.Getenv(child) != "1" {
		exe, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(exe, "-test.run=^TestSkipPolicyHintsOutsideCheckout$")
		cmd.Dir = t.TempDir()
		cmd.Env = append(os.Environ(), child+"=1")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("policy hints from an empty directory: %v\n%s", err, out)
		}
		return
	}
	for _, tc := range []struct {
		actions []string
		base    bool
		pro     bool
	}{
		{[]string{"logs:DescribeLogGroups", "lambda:ListFunctions"}, true, false},
		{[]string{"airflow:ListEnvironments"}, false, skipPolicyAllowProFile()},
		{[]string{"logs:DescribeLogGroups", "airflow:ListEnvironments"}, true, skipPolicyAllowProFile()},
	} {
		hint := skipPolicyHintForActions(tc.actions)
		if strings.Contains(hint, "iam-policy.json") != tc.base ||
			strings.Contains(hint, "iam-policy-pro-services.json") != tc.pro {
			t.Errorf("hint for %v = %q, want base=%t and Pro=%t", tc.actions, hint, tc.base, tc.pro)
		}
	}
	var out bytes.Buffer
	writeSkips(&out, []string{"eu-west-1"}, []inventory.Skip{
		{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
	}, nil)
	if !strings.Contains(out.String(), "iam-policy.json") || strings.Contains(out.String(), "iam-policy-pro-services.json") {
		t.Errorf("single Logs denial must name the base policy: %s", out.String())
	}
}

func TestEmbeddedSkipPoliciesMatchDistributedFiles(t *testing.T) {
	for name, embedded := range map[string]string{
		policyFileBase: policyBaseJSON,
		policyFilePro:  policyProJSON,
	} {
		if name == policyFilePro && !skipPolicyAllowProFile() {
			continue
		}
		data, err := os.ReadFile(filepath.Join("..", "..", name))
		if err != nil {
			t.Fatal(err)
		}
		if string(data) != embedded {
			t.Errorf("embedded %s has drifted, run go generate ./internal/report", name)
		}
	}
}

func TestRegionalLogsSuccessKeepsEC2RegionBlocked(t *testing.T) {
	const region, home = "eu-west-1", "eu-north-1"
	for _, tc := range []struct {
		name string
		ops  []string
		logs []logtypes.LogGroup
	}{
		{name: "empty logs and one other denied service", ops: []string{"lambda:ListFunctions"}},
		{name: "logs inventory despite broad denials", ops: []string{"lambda:ListFunctions", "rds:DescribeDBInstances"},
			logs: []logtypes.LogGroup{{LogGroupName: aws.String("regional-group")}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var skips []inventory.Skip
			for _, op := range alwaysCalled {
				skips = append(skips, inventory.Skip{Region: region, What: op, Error: "UnauthorizedOperation"})
			}
			for _, op := range tc.ops {
				skips = append(skips, inventory.Skip{Region: region, What: op, Error: "AccessDeniedException"})
			}
			r := New("v", "111111111111", time.Time{}, []string{region, home}, nil, skips, 0)
			log := runlog.New()
			ctx := runlog.WithAccount(t.Context(), r.Account)
			recordScanCall(t, log, runlog.InRegion(ctx, home), home, "EC2", "DescribeVolumes", nil, nil)
			recordScanCall(t, log, runlog.InRegion(ctx, region), region, "CloudWatch Logs", "DescribeLogGroups", &cloudwatchlogs.DescribeLogGroupsOutput{LogGroups: tc.logs}, nil)
			r.Run = &RunInfo{CallerAccount: r.Account, Calls: log.Calls(), RegionalCalls: log.RegionalCalls()}
			blocked := r.blockedForDisplay()
			if len(blocked) != 1 || blocked[0].Region != region {
				t.Errorf("blocked regions = %+v, want %s despite the successful Logs read", blocked, region)
			}
			rows := PresentableSkips(r.Regions, r.skipsForDisplay(), blocked)
			if len(rows) != 0 {
				t.Errorf("visible rows = %+v, want every regional denial hidden", rows)
			}
			var b bytes.Buffer
			r.Text(&b, false)
			if out := b.String(); !strings.Contains(out, "Not scanned, 1 region(s) blocked") || !strings.Contains(out, region) || strings.Contains(out, "Couldn't check") {
				t.Errorf("want %s listed as not scanned with no skip rows:\n%s", region, out)
			}
			if len(r.BlockedRegions) != 1 || len(r.BlockedRegions[0].Calls) != len(skips) || len(r.Skipped) != 0 {
				t.Errorf("JSON classification changed: blocked=%+v skips=%+v", r.BlockedRegions, r.Skipped)
			}
		})
	}
}

func TestRegionRestrictionRequiresWorkingEC2InAnotherRegion(t *testing.T) {
	const region, other = "eu-west-1", "eu-north-1"
	skips := []inventory.Skip{{Region: region, What: "lambda:ListFunctions", Error: "AccessDeniedException"}}
	for _, probe := range alwaysCalled {
		skips = append(skips,
			inventory.Skip{Region: region, What: probe, Error: "UnauthorizedOperation"},
			inventory.Skip{Region: other, What: probe, Error: "context deadline exceeded"},
		)
	}
	r := New("v", "1", time.Time{}, []string{region, other}, nil, skips, 0)
	if blocked := r.blockedForDisplay(); len(blocked) != 0 {
		t.Fatalf("blocked regions = %+v, want none when every EC2 probe failed", blocked)
	}
	rows := PresentableSkips(r.Regions, r.skipsForDisplay(), r.blockedForDisplay())
	if !slices.ContainsFunc(rows, func(row SkipRow) bool { return row.What == "lambda:ListFunctions" && row.Where == region }) {
		t.Fatalf("regional Lambda denial missing: %+v", rows)
	}
}

// When EC2 is denied in every region, every region is still fully scanned.
// A Lambda denial in only one of them must stay a per-call region restriction
// in blocked_regions (partial), not move to skipped.
func TestLambdaRegionRestrictionWhenEC2DeniedEverywhere(t *testing.T) {
	const a, b = "eu-west-1", "eu-north-1"
	var skips []inventory.Skip
	for _, region := range []string{a, b} {
		for _, c := range alwaysCalled {
			skips = append(skips, inventory.Skip{Region: region, What: c, Error: "UnauthorizedOperation"})
		}
	}
	skips = append(skips, inventory.Skip{Region: a, What: "lambda:ListFunctions", Error: "AccessDeniedException"})
	r := New("v", "1", time.Time{}, []string{a, b}, nil, skips, 0)
	if len(r.blockedForDisplay()) != 0 {
		t.Fatalf("no full region block when EC2 failed everywhere: %+v", r.blockedForDisplay())
	}
	if len(r.BlockedRegions) != 1 || r.BlockedRegions[0].Region != a || !slices.Equal(r.BlockedRegions[0].Calls, []string{"lambda:ListFunctions"}) {
		t.Fatalf("blocked_regions = %+v, want partial %s lambda denial", r.BlockedRegions, a)
	}
	if slices.ContainsFunc(r.Skipped, func(s inventory.Skip) bool { return s.What == "lambda:ListFunctions" }) {
		t.Fatalf("lambda denial moved to skipped: %+v", r.Skipped)
	}
}

// Upfront skip omits non-EC2 calls in a fully blocked region. Absence must not
// count as success, or a denial in the open region is misfiled into
// blocked_regions and the ledger treats that whole region as unread.
func TestOmittedCallInFullyBlockedRegionDoesNotBlockOpenRegion(t *testing.T) {
	const blocked, home = "eu-west-1", "eu-north-1"
	var skips []inventory.Skip
	for _, c := range alwaysCalled {
		skips = append(skips, inventory.Skip{Region: blocked, What: c, Error: "UnauthorizedOperation"})
	}
	skips = append(skips, inventory.Skip{Region: home, What: "lambda:ListFunctions", Error: "AccessDeniedException"})
	r := New("v", "1", time.Time{}, []string{blocked, home}, nil, skips, 0)
	for _, b := range r.BlockedRegions {
		if bareRegion(b.Region) == home {
			t.Fatalf("open region wrongly listed in blocked_regions: %+v", r.BlockedRegions)
		}
	}
	if !slices.ContainsFunc(r.Skipped, func(s inventory.Skip) bool {
		return s.Region == home && s.What == "lambda:ListFunctions"
	}) {
		t.Fatalf("home Lambda denial must stay in skipped: skipped=%+v blocked=%+v", r.Skipped, r.BlockedRegions)
	}
	if len(r.blockedForDisplay()) != 1 || r.blockedForDisplay()[0].Region != blocked {
		t.Fatalf("display blocked = %+v, want only %s", r.blockedForDisplay(), blocked)
	}
}

func TestFullyBlockedRegionsUpfront(t *testing.T) {
	home := "eu-north-1"
	blocked := []string{
		"ap-northeast-1", "ap-northeast-2", "ap-northeast-3", "ap-south-1",
		"ap-southeast-1", "ap-southeast-2", "ca-central-1", "eu-central-1",
		"eu-west-1", "eu-west-2", "eu-west-3", "sa-east-1",
		"us-east-1", "us-east-2", "us-west-1", "us-west-2",
	}
	regions := append([]string{home}, blocked...)
	var skips []inventory.Skip
	for _, region := range blocked {
		for _, c := range alwaysCalled {
			skips = append(skips, inventory.Skip{Region: region, What: c, Error: "UnauthorizedOperation"})
		}
	}
	got := FullyBlockedRegions(regions, skips)
	if !slices.Equal(got, sortedCopy(blocked)) {
		t.Fatalf("FullyBlockedRegions = %v, want %v", got, blocked)
	}

	allDenied := slices.Clone(skips)
	for _, c := range alwaysCalled {
		allDenied = append(allDenied, inventory.Skip{Region: home, What: c, Error: "UnauthorizedOperation"})
	}
	if got := FullyBlockedRegions(regions, allDenied); len(got) != 0 {
		t.Fatalf("EC2 denied everywhere must skip nothing up front: %v", got)
	}

	net := slices.Clone(skips)
	for i := range alwaysCalled {
		net[i] = inventory.Skip{Region: blocked[0], What: alwaysCalled[i], Error: "context deadline exceeded"}
	}
	if got := FullyBlockedRegions(regions, net); slices.Contains(got, blocked[0]) {
		t.Fatalf("network probe error must not block %s: %v", blocked[0], got)
	}
}

func sortedCopy(in []string) []string {
	out := slices.Clone(in)
	slices.Sort(out)
	return out
}

// Finding 6: policy hint names the file(s) that actually grant the APIs.
func TestPresentSkipsPolicyHintPerAPI(t *testing.T) {
	hint := skipPolicyHintForActions([]string{"logs:DescribeLogGroups", "lambda:ListFunctions"})
	if !strings.Contains(hint, "iam-policy.json") {
		t.Fatalf("base APIs must name iam-policy.json: %q", hint)
	}
	if strings.Contains(hint, "iam-policy-pro-services.json") {
		t.Fatalf("base-only APIs must not name the Pro file: %q", hint)
	}
	mixed := skipPolicyHintForActions([]string{"logs:DescribeLogGroups", "airflow:ListEnvironments"})
	if skipPolicyAllowProFile() {
		if !strings.Contains(mixed, "iam-policy.json") || !strings.Contains(mixed, "iam-policy-pro-services.json") {
			t.Fatalf("mixed APIs must name both files: %q", mixed)
		}
	} else if strings.Contains(mixed, "pro-services") {
		t.Fatalf("free build must not name Pro file: %q", mixed)
	}
	unknown := skipPolicyHintForActions([]string{"made-up:DoThing"})
	if !strings.Contains(unknown, "the matching permission") {
		t.Fatalf("unknown API: %q", unknown)
	}
}

// Real Free-plan shape (round 3 regression): 16 blocked regions with mixed
// AccessDenied, no-such-host and TLS timeout; only eu-north-1 reachable.
// Text must show home denials only, no blocked-region network rows, and the
// blocked denial count must include every denial in those regions.
func TestRegionRestrictionHidesAllBlockedSkips(t *testing.T) {
	home := "eu-north-1"
	denialsByRegion := map[string]int{
		"ap-northeast-1": 84, "ap-northeast-2": 82, "ap-northeast-3": 74, "ap-south-1": 84,
		"ap-southeast-1": 84, "ap-southeast-2": 84, "ca-central-1": 83, "eu-central-1": 83,
		"eu-west-1": 84, "eu-west-2": 84, "eu-west-3": 82, "sa-east-1": 81,
		"us-east-1": 78, "us-east-2": 84, "us-west-1": 74, "us-west-2": 85,
	}
	blockedRegions := make([]string, 0, len(denialsByRegion))
	for region := range denialsByRegion {
		blockedRegions = append(blockedRegions, region)
	}
	slices.Sort(blockedRegions)
	regions := append([]string{home}, blockedRegions...)
	homeDenied := []string{
		"acm-pca:ListCertificateAuthorities",
		"airflow:ListEnvironments",
		"cassandra:ListKeyspaces",
		"cloudhsm:DescribeClusters",
		"dax:DescribeClusters",
	}
	// Offered only outside the home region on this plan: denials / DNS there
	// must not leak into the eu-north-1 access-denied block.
	blockedOnly := []inventory.Skip{
		{Region: "ap-northeast-3", What: "apprunner:ListServices", Error: inventory.NoSuchHost},
		{Region: "us-west-1", What: "apprunner:ListServices", Error: inventory.NoSuchHost},
		{Region: "us-west-1", What: "appstream:DescribeFleets", Error: "operation error AppStream: DescribeFleets: net/http: TLS handshake timeout"},
		{Region: "ap-northeast-3", What: "kendra:ListIndices", Error: inventory.NoSuchHost},
		{Region: "us-west-1", What: "workspaces:DescribeWorkspaces", Error: "AccessDeniedException"},
		{Region: "ap-northeast-1", What: "workspaces:DescribeWorkspaces", Error: "AccessDeniedException"},
	}
	var skips []inventory.Skip
	for _, region := range blockedRegions {
		for _, c := range alwaysCalled {
			skips = append(skips, inventory.Skip{Region: region, What: c, Error: "UnauthorizedOperation"})
		}
		for _, op := range []string{"lambda:ListFunctions", "rds:DescribeDBInstances"} {
			skips = append(skips, inventory.Skip{Region: region, What: op, Error: "AccessDeniedException"})
		}
		if region != "us-east-1" {
			skips = append(skips,
				inventory.Skip{Region: region, What: "kms:ListKeys", Error: "AccessDeniedException"},
				inventory.Skip{Region: region, What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
			)
		}
	}
	skips = append(skips, blockedOnly...)
	for _, what := range homeDenied {
		skips = append(skips, inventory.Skip{Region: home, What: what, Error: "AccessDeniedException"})
	}
	for _, op := range []string{"compute-optimizer:GetEnrollmentStatus", "globalaccelerator:ListAccelerators", "savingsplans:DescribeSavingsPlans", "shield:DescribeSubscription"} {
		skips = append(skips, inventory.Skip{Region: "global", What: op, Error: "AccessDeniedException"})
	}

	r := New("v", "1", time.Now(), regions, nil, skips, 0)
	log := runlog.New()
	ctx := runlog.WithAccount(t.Context(), r.Account)
	denial := &smithy.GenericAPIError{Code: "AccessDenied"}
	for _, region := range blockedRegions {
		regional := runlog.InRegion(ctx, region)
		for _, probe := range alwaysCalled {
			_, op, _ := strings.Cut(probe, ":")
			recordScanCall(t, log, regional, region, "EC2", op, nil, denial)
		}
		for range denialsByRegion[region] - len(alwaysCalled) - 1 {
			recordScanCall(t, log, regional, region, "EC2", "DescribeVolumes", nil, denial)
		}
		recordScanCall(t, log, regional, region, "AppRunner", "ListServices", nil, denial)
	}
	homeCtx := runlog.InRegion(ctx, home)
	recordScanCall(t, log, homeCtx, home, "EC2", "DescribeVolumes", nil, nil)
	for range 15 {
		recordScanCall(t, log, homeCtx, home, "ACMPCA", "ListCertificateAuthorities", nil, denial)
	}
	for range 4 {
		recordScanCall(t, log, ctx, home, "Global Accelerator", "ListAccelerators", nil, denial)
	}
	// These fixed-endpoint reads are part of the call audit, including when
	// their configured endpoint is a blocked region.
	recordScanCall(t, log, ctx, "us-east-1", "CloudFront", "ListDistributions", nil, nil)
	recordScanCall(t, log, ctx, "us-east-1", "Route 53", "ListHealthChecks", nil, nil)
	recordScanCall(t, log, ctx, "us-east-1", "Route 53", "ListHostedZones", nil, nil)
	recordScanCall(t, log, runlog.InRegion(ctx, "us-east-1"), "us-east-1", "Pricing", "GetProducts", nil, nil)
	recordScanCall(t, log, ctx, "us-east-1", "WAFV2", "ListWebACLs", &wafv2.ListWebACLsOutput{}, nil)
	recordScanCall(t, log, ctx, "us-west-2", "S3", "ListBuckets", nil, nil)
	// The live audit also had these successes in the regional inventory pass.
	for _, region := range []string{"us-east-1", "us-west-2"} {
		recordScanCall(t, log, runlog.InRegion(ctx, region), region, "KMS", "ListAliases", &kms.ListAliasesOutput{
			Aliases: []kmstypes.AliasListEntry{{AliasName: aws.String("alias/aws/ebs")}},
		}, nil)
	}
	east := runlog.InRegion(ctx, "us-east-1")
	recordScanCall(t, log, east, "us-east-1", "CloudWatch", "DescribeAlarms", &cloudwatch.DescribeAlarmsOutput{}, nil)
	recordScanCall(t, log, east, "us-east-1", "CloudWatch", "ListMetrics", &cloudwatch.ListMetricsOutput{
		Metrics: []cwtypes.Metric{{Namespace: aws.String("AWS/Billing"), MetricName: aws.String("EstimatedCharges")}},
	}, nil)
	recordScanCall(t, log, east, "us-east-1", "CloudWatch Logs", "DescribeLogGroups", &cloudwatchlogs.DescribeLogGroupsOutput{
		LogGroups: []logtypes.LogGroup{{LogGroupName: aws.String("regional-group")}},
	}, nil)
	recordScanCall(t, log, east, "us-east-1", "Lightsail", "GetDisks", &lightsail.GetDisksOutput{}, nil)
	recordScanCall(t, log, east, "us-east-1", "Lightsail", "GetInstances", &lightsail.GetInstancesOutput{}, nil)
	recordScanCall(t, log, east, "us-east-1", "Lightsail", "GetLoadBalancers", &lightsail.GetLoadBalancersOutput{}, nil)
	recordScanCall(t, log, east, "us-east-1", "Lightsail", "GetStaticIps", &lightsail.GetStaticIpsOutput{}, nil)
	recordScanCall(t, log, east, "us-east-1", "WAFV2", "ListWebACLs", &wafv2.ListWebACLsOutput{
		WebACLs: []waftypes.WebACLSummary{{Name: aws.String("example-acl")}},
	}, nil)
	recordScanCall(t, log, east, "us-east-1", "KMS", "ListKeys", &kms.ListKeysOutput{
		Keys: []kmstypes.KeyListEntry{{KeyId: aws.String("example")}},
	}, nil)
	recordScanCall(t, log, east, "us-east-1", "S3", "ListBuckets", &s3.ListBucketsOutput{
		Buckets: []s3types.Bucket{{Name: aws.String("example-bucket")}},
	}, nil)
	r.Run = &RunInfo{ID: "run5", UserAgent: log.UserAgent(), Calls: log.Calls(), CallerAccount: r.Account, RegionalCalls: log.RegionalCalls()}
	blocked := r.blockedForDisplay()
	if len(blocked) != 16 {
		t.Errorf("blocked = %d, want 16", len(blocked))
	}
	const blockedDenied = 1310
	if n := r.Run.DeniedInBlocked(blocked); n != blockedDenied {
		t.Errorf("DeniedInBlocked = %d, want %d", n, blockedDenied)
	}
	r.Regions = append(slices.Clone(blockedRegions), home)
	if region := r.CloudTrailRegion(); region != home {
		t.Errorf("CloudTrail region = %q, want %s", region, home)
	}

	var b bytes.Buffer
	r.Text(&b, true)
	out := b.String()
	if !strings.Contains(out, "16 region(s) blocked for this account by a region restriction") {
		t.Fatalf("blocked banner missing:\n%s", out)
	}
	if !strings.Contains(out, "1329 of them denied (1310 in blocked regions)") {
		t.Fatalf("blocked denial count missing:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check 5 services in eu-north-1") {
		t.Fatalf("home access-denied block missing or wrong count:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check 4 account-wide services: "+accessDeniedCompactReason) {
		t.Fatalf("account-wide access-denied block missing:\n%s", out)
	}
	for _, leak := range []string{"apprunner", "appstream", "kendra", "workspaces", "network error", "ap-northeast-3", "us-west-1", "us-east-1", "us-west-2"} {
		if idx := strings.Index(out, "Couldn't check"); idx >= 0 {
			chunk := out[idx:]
			if end := strings.Index(chunk, "Not scanned"); end > 0 {
				chunk = chunk[:end]
			}
			if strings.Contains(chunk, leak) {
				t.Fatalf("blocked-region noise %q in Couldn't check:\n%s", leak, chunk)
			}
		}
	}
	for _, svc := range []string{"acm-pca", "airflow", "cassandra", "cloudhsm", "dax"} {
		if !strings.Contains(out, svc) {
			t.Fatalf("home service %q missing:\n%s", svc, out)
		}
	}
}

func recordScanCall(t *testing.T, log *runlog.Log, ctx context.Context, region, service, op string, result any, callErr error) {
	t.Helper()
	var cfg aws.Config
	log.Attach(&cfg)
	stack := middleware.NewStack(op, func() any { return nil })
	for _, option := range cfg.APIOptions {
		if err := option(stack); err != nil {
			t.Fatal(err)
		}
	}
	ctx = awsmiddleware.SetRegion(awsmiddleware.SetServiceID(awsmiddleware.SetOperationName(ctx, op), service), region)
	_, _, err := stack.Initialize.HandleMiddleware(ctx, nil, middleware.HandlerFunc(func(context.Context, any) (any, middleware.Metadata, error) {
		return result, middleware.Metadata{}, callErr
	}))
	if err != callErr {
		t.Fatalf("%s %s: got %v, want %v", service, op, err, callErr)
	}
}

// fargate-oversized's "no usable CPU or memory peak" notes: one service is
// named, several of one reason are one counted row (the same name in another
// region is another service), and they sort after a permission failure.
func TestPresentSkipsFargateNoSignal(t *testing.T) {
	const why = "no MemoryUtilization data for the whole 14-day window: can't tell if it's oversized"
	one := inventory.Skip{Region: "eu-west-1", What: "cloudwatch:ECSUtilization", Resource: "ecs-service/prod/web", Error: why}
	rows := PresentableSkips([]string{"eu-west-1"}, []inventory.Skip{one}, nil)
	if len(rows) != 1 || rows[0].What != "Fargate service" || rows[0].Resource != "prod/web" || rows[0].Reason != why || rows[0].Where != "eu-west-1" {
		t.Fatalf("one service is named: %+v", rows)
	}
	var out bytes.Buffer
	writeSkips(&out, []string{"eu-west-1"}, []inventory.Skip{one}, nil)
	if !strings.Contains(out.String(), "Fargate service (prod/web)") || !strings.Contains(out.String(), why) {
		t.Fatalf("text report:\n%s", out.String())
	}
	other, api := one, one
	other.Region = "eu-north-1"
	api.Resource = "ecs-service/prod/api"
	denied := inventory.Skip{Region: "eu-west-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"}
	rows = PresentableSkips([]string{"eu-west-1", "eu-north-1"}, []inventory.Skip{one, other, api, one, denied}, nil)
	if len(rows) != 2 || rows[0].What != "logs:DescribeLogGroups" || rows[1].What != "3 Fargate services" || rows[1].Resource != "" || !isResourceNoteRow(rows[1]) {
		t.Fatalf("grouped after the permission row: %+v", rows)
	}
}
