package report

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/runlog"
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

// Real-run shape: home eu-north-1, other regions blocked; leftover skips that
// still name blocked regions must not appear in "Couldn't check".
func TestPresentSkipsHideBlockedRegions(t *testing.T) {
	regions := []string{"ap-northeast-1", "eu-north-1", "us-west-1"}
	blocked := []Blocked{{Region: "ap-northeast-1"}, {Region: "us-west-1"}}
	skips := []inventory.Skip{
		{Region: "ap-northeast-1", What: "apprunner:ListServices", Error: "AccessDeniedException"},
		{Region: "us-west-1", What: "apprunner:ListServices", Error: "AccessDeniedException"},
		{Region: "us-west-1", What: "kendra:ListIndices", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in ap-northeast-1: AccessDenied"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in us-west-1: AccessDenied"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-north-1: AccessDenied"},
	}
	rows := PresentableSkips(regions, skips, blocked)
	var b bytes.Buffer
	writeSkips(&b, regions, skips, blocked)
	out := b.String()
	for _, bad := range []string{"ap-northeast-1", "us-west-1", "kendra:ListIndices", "no such host", "apprunner:ListServices"} {
		if strings.Contains(out, bad) {
			t.Errorf("blocked/noise %q still in Couldn't check:\n%s", bad, out)
		}
	}
	if len(rows) != 2 {
		t.Fatalf("rows = %+v", rows)
	}
	if rows[0].What != "acm-pca:ListCertificateAuthorities" || rows[0].Where != "eu-north-1" {
		t.Fatalf("home denial = %+v", rows[0])
	}
	if rows[1].What != "ce:GetReservationUtilization" || rows[1].Where != "eu-north-1" {
		t.Fatalf("ce home-only = %+v", rows[1])
	}
	if strings.Contains(out, "reservation list unreadable in ap-northeast-1") {
		t.Fatalf("blocked ce line still shown:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check 2 services in eu-north-1") || !strings.Contains(out, "acm-pca, ce") {
		t.Fatalf("compact access-denied block missing:\n%s", out)
	}
}

func TestPresentSkipsFoldNoSuchHost(t *testing.T) {
	regions := []string{"eu-north-1", "eu-west-1"}
	skips := []inventory.Skip{
		{Region: "eu-west-1", What: "lightsail:GetDisks", Error: inventory.NoSuchHost},
		{Region: "eu-west-1", What: "kendra:ListIndices", Error: inventory.NoSuchHost},
		{Region: "eu-north-1", What: "logs:DescribeLogGroups", Error: "AccessDeniedException"},
	}
	blocked := []Blocked{}
	rows := PresentableSkips(regions, skips, blocked)
	if len(rows) != 1 || rows[0].What != "logs:DescribeLogGroups" {
		t.Fatalf("no such host must leave Couldn't check: %+v", rows)
	}
	no := PresentableNotOffered(nil, skips, blocked)
	if len(no) != 1 || no[0].Region != "eu-west-1" {
		t.Fatalf("not offered = %+v", no)
	}
	got := strings.Join(no[0].Services, ", ")
	if got != "Kendra, Lightsail" {
		t.Fatalf("services = %q", got)
	}
	var buf bytes.Buffer
	WriteNotOffered(&buf, no)
	if !strings.Contains(buf.String(), "eu-west-1: Kendra, Lightsail aren't offered here") {
		t.Fatalf("line = %q", buf.String())
	}
	// Blocked-region DNS never becomes an "aren't offered" line.
	blockedNO := PresentableNotOffered(nil, []inventory.Skip{
		{Region: "us-west-1", What: "kendra:ListIndices", Error: inventory.NoSuchHost},
	}, []Blocked{{Region: "us-west-1"}})
	if len(blockedNO) != 0 {
		t.Fatalf("blocked DNS must stay out of not-offered: %+v", blockedNO)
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

func TestPresentSkipsCompactAccessDenied(t *testing.T) {
	skips := []inventory.Skip{
		{Region: "eu-north-1", What: "acm-pca:ListCertificateAuthorities", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "airflow:ListEnvironments", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "dms:DescribeReplicationConfigs", Error: "AccessDeniedException"},
		{Region: "eu-north-1", What: "dms:DescribeReplicationInstances", Error: "AccessDeniedException"},
		{Region: "global", What: "ce:GetReservationUtilization", Error: "reservation list unreadable in eu-north-1: AccessDenied"},
		{Region: "global", What: "compute-optimizer:GetEnrollmentStatus", Error: "AccessDeniedException"},
	}
	var b bytes.Buffer
	writeSkips(&b, []string{"eu-north-1"}, skips, nil)
	out := b.String()
	if !strings.Contains(out, "Couldn't check 5 services in eu-north-1: "+accessDeniedCompactReason) {
		t.Fatalf("compact header:\n%s", out)
	}
	if !strings.Contains(out, "acm-pca, airflow, ce, compute-optimizer, dms") {
		t.Fatalf("service list (deduped prefixes):\n%s", out)
	}
	if strings.Contains(out, "acm-pca:ListCertificateAuthorities") {
		t.Fatalf("per-API access-denied rows should be compacted away:\n%s", out)
	}
	if !strings.Contains(out, skipPolicyHint()) {
		t.Fatalf("policy hint missing:\n%s", out)
	}
	if !strings.Contains(out, skipPolicyFile()) {
		t.Fatalf("policy file %q not named:\n%s", skipPolicyFile(), out)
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

func TestDeniedCountMentionsBlockedRegions(t *testing.T) {
	r := New("v", "1", time.Now(), []string{"ap-northeast-1", "eu-north-1"}, nil, nil, 0)
	r.BlockedRegions = []Blocked{{Region: "ap-northeast-1"}}
	r.Run = &RunInfo{
		ID: "run1", UserAgent: "costhound/test",
		Calls: []runlog.Call{
			{Service: "EC2", Operation: "DescribeVolumes", Region: "eu-north-1", Outcome: "ok", Count: 1},
			{Service: "EC2", Operation: "DescribeVolumes", Region: "ap-northeast-1", Outcome: "denied", Count: 10},
			{Service: "Logs", Operation: "DescribeLogGroups", Region: "eu-north-1", Outcome: "denied", Count: 2},
		},
	}
	var b bytes.Buffer
	r.writeRun(&b)
	out := b.String()
	if !strings.Contains(out, "12 of them denied (10 in blocked regions)") {
		t.Fatalf("denial line:\n%s", out)
	}
}
