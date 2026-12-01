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
	rows := PresentableSkips(r.Regions, r.Skipped, r.BlockedRegions)
	var b bytes.Buffer
	writeSkips(&b, r.Regions, r.Skipped, r.BlockedRegions)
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
	no := PresentableNotOffered(r.NotOffered, r.Skipped, r.BlockedRegions)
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
	if !strings.Contains(out, "To check them, attach") {
		t.Fatalf("policy hint missing:\n%s", out)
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
	if len(r.BlockedRegions) != 0 {
		t.Fatalf("eu-west-1 had successful reads, must not be blocked: %+v", r.BlockedRegions)
	}
	rows := PresentableSkips(r.Regions, r.Skipped, r.BlockedRegions)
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
	no := PresentableNotOffered(r.NotOffered, r.Skipped, r.BlockedRegions)
	if len(no) != 0 {
		t.Fatalf("must not fold unread DNS into not offered: %+v", no)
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
	if !strings.Contains(out, "logs:DescribeLogGroups") || !strings.Contains(out, "12 EKS clusters") {
		t.Fatalf("cap must not hide the permission failure:\n%s", out)
	}
	if strings.Contains(out, "... and") {
		t.Fatalf("two units must not truncate:\n%s", out)
	}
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
	blockedRegions := []string{
		"ap-northeast-1", "ap-northeast-2", "ap-northeast-3", "ap-south-1",
		"ap-southeast-1", "ap-southeast-2", "ca-central-1", "eu-central-1",
		"eu-west-1", "eu-west-2", "eu-west-3", "sa-east-1",
		"us-east-1", "us-east-2", "us-west-1", "us-west-2",
	}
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
		skips = append(skips, inventory.Skip{Region: region, What: "logs:DescribeLogGroups", Error: "AccessDeniedException"})
	}
	skips = append(skips, blockedOnly...)
	for _, what := range homeDenied {
		skips = append(skips, inventory.Skip{Region: home, What: what, Error: "AccessDeniedException"})
	}

	r := New("v", "1", time.Now(), regions, nil, skips, 0)
	if len(r.BlockedRegions) != 16 {
		t.Fatalf("blocked = %d %+v", len(r.BlockedRegions), r.BlockedRegions)
	}
	for _, s := range r.Skipped {
		if s.Region != home {
			t.Fatalf("skip leaked from blocked region: %+v", s)
		}
	}

	var calls []runlog.Call
	for _, region := range blockedRegions {
		calls = append(calls, runlog.Call{Service: "EC2", Operation: "DescribeVolumes", Region: region, Outcome: "denied", Count: 5})
		calls = append(calls, runlog.Call{Service: "AppRunner", Operation: "ListServices", Region: region, Outcome: "denied", Count: 1})
	}
	calls = append(calls, runlog.Call{Service: "ACMPCA", Operation: "ListCertificateAuthorities", Region: home, Outcome: "denied", Count: 2})
	r.Run = &RunInfo{ID: "run4", UserAgent: "costhound/test", Calls: calls}
	blockedDenied := 16 * (5 + 1)
	if n := r.Run.DeniedInBlocked(r.BlockedRegions); n != blockedDenied {
		t.Fatalf("DeniedInBlocked = %d, want %d", n, blockedDenied)
	}

	var b bytes.Buffer
	r.Text(&b, true)
	out := b.String()
	if !strings.Contains(out, "16 region(s) blocked for this account by a region restriction") {
		t.Fatalf("blocked banner missing:\n%s", out)
	}
	if !strings.Contains(out, fmt.Sprintf("%d in blocked regions", blockedDenied)) {
		t.Fatalf("blocked denial count missing:\n%s", out)
	}
	if !strings.Contains(out, "Couldn't check 5 services in eu-north-1") {
		t.Fatalf("home access-denied block missing or wrong count:\n%s", out)
	}
	for _, leak := range []string{"apprunner", "appstream", "kendra", "workspaces", "network error", "ap-northeast-3", "us-west-1"} {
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
