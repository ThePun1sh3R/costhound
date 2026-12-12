package cli

import (
	"context"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
)

func TestPickRegionsFlag(t *testing.T) {
	got, err := pickRegions(context.Background(), aws.Config{}, "eu-west-1, us-east-1 ,")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0] != "eu-west-1" || got[1] != "us-east-1" {
		t.Fatalf("flag list: %v", got)
	}
	// Duplicates in the flag are kept as given (caller asked for them twice).
	dup, err := pickRegions(context.Background(), aws.Config{}, "eu-west-1,eu-west-1")
	if err != nil {
		t.Fatal(err)
	}
	if len(dup) != 2 || dup[0] != "eu-west-1" || dup[1] != "eu-west-1" {
		t.Fatalf("duplicates: %v", dup)
	}
	// Unknown names are not validated here: they pass through for the scan to skip/deny.
	unk, err := pickRegions(context.Background(), aws.Config{}, "not-a-region-xyz")
	if err != nil {
		t.Fatal(err)
	}
	if len(unk) != 1 || unk[0] != "not-a-region-xyz" {
		t.Fatalf("unknown: %v", unk)
	}
}

func TestPickRegionsDefaultDescribe(t *testing.T) {
	h := &regionsHTTP{body: `<DescribeRegionsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/">
  <regionInfo>
    <item><regionName>eu-north-1</regionName></item>
    <item><regionName>eu-west-1</regionName></item>
  </regionInfo>
</DescribeRegionsResponse>`}
	cfg := aws.Config{
		Region:           "us-east-1",
		HTTPClient:       h,
		RetryMaxAttempts: 1,
		Credentials:      credentials.NewStaticCredentialsProvider("AKIDEXAMPLE", "secret", ""),
	}
	got, err := pickRegions(context.Background(), cfg, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0] != "eu-north-1" || got[1] != "eu-west-1" {
		t.Fatalf("defaults sorted: %v", got)
	}
	if h.calls == 0 {
		t.Fatal("DescribeRegions must be called when the flag is empty")
	}
}

// regionList is a DescribeRegions answer with AllRegions: every name with
// its opt-in status for the account.
func regionList(status map[string]string) string {
	var b strings.Builder
	b.WriteString(`<DescribeRegionsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><regionInfo>`)
	for name, s := range status {
		b.WriteString("<item><regionName>" + name + "</regionName><optInStatus>" + s + "</optInStatus></item>")
	}
	b.WriteString("</regionInfo></DescribeRegionsResponse>")
	return b.String()
}

func regionsCfg(h aws.HTTPClient, region string) aws.Config {
	return aws.Config{Region: region, HTTPClient: h, RetryMaxAttempts: 1,
		Credentials: credentials.NewStaticCredentialsProvider("AKIDEXAMPLE", "secret", "")}
}

const regionsDenied = `<Response><Errors><Error><Code>UnauthorizedOperation</Code><Message>denied</Message></Error></Errors></Response>`

// -regions names a region the account could enable but hasn't
// (not-opted-in): it is dropped with one skip and never scanned. With -org
// and one -regions list, each member account keeps the regions it has. A
// name the answer doesn't list is scanned as given here (main refuses a typo
// before any scan), and so is the whole flag when the list can't be read.
func TestEnabledRegions(t *testing.T) {
	flag := []string{"eu-west-1", "me-south-1", "af-south-1"}
	for _, tc := range []struct {
		name    string
		cfg     aws.Config
		keep    []string
		dropped []string
	}{
		{name: "-org member A opted in to both", keep: flag,
			cfg: regionsCfg(&regionsHTTP{body: regionList(map[string]string{"eu-west-1": "opt-in-not-required", "me-south-1": "opted-in", "af-south-1": "opted-in"})}, "us-east-1")},
		{name: "-org member B opted in to neither", keep: []string{"eu-west-1"}, dropped: []string{"me-south-1", "af-south-1"},
			cfg: regionsCfg(&regionsHTTP{body: regionList(map[string]string{"eu-west-1": "opt-in-not-required", "me-south-1": "not-opted-in", "af-south-1": "not-opted-in"})}, "us-east-1")},
		{name: "no default region: asks in the first one named", keep: []string{"eu-west-1", "af-south-1"}, dropped: []string{"me-south-1"},
			cfg: regionsCfg(&regionsHTTP{body: regionList(map[string]string{"eu-west-1": "opt-in-not-required", "me-south-1": "not-opted-in", "af-south-1": "opted-in"})}, "")},
		{name: "a name the answer doesn't list is scanned", keep: flag,
			cfg: regionsCfg(&regionsHTTP{body: regionList(map[string]string{"eu-west-1": "opt-in-not-required"})}, "us-east-1")},
		{name: "ec2:DescribeRegions denied", keep: flag, cfg: regionsCfg(&regionsHTTP{status: 403, body: regionsDenied}, "us-east-1")},
		{name: "empty answer", keep: flag, cfg: regionsCfg(&regionsHTTP{body: regionList(nil)}, "us-east-1")},
	} {
		keep, skips := enabledRegions(context.Background(), tc.cfg, flag)
		var dropped []string
		for _, s := range skips {
			if s.What != "ec2:DescribeRegions" || s.Error != "region not enabled for this account" || s.Resource != "" {
				t.Errorf("%s: skip %+v", tc.name, s)
			}
			dropped = append(dropped, s.Region)
		}
		if !slices.Equal(keep, tc.keep) || !slices.Equal(dropped, tc.dropped) {
			t.Errorf("%s: keep %v, dropped %v; want %v and %v", tc.name, keep, dropped, tc.keep, tc.dropped)
		}
	}
}

// Only a name AWS doesn't list at all is unknown; a region the account
// hasn't enabled is known. The question is asked with AllRegions, and when
// it can't be answered no name is called unknown.
func TestUnknownRegions(t *testing.T) {
	all := map[string]string{"eu-west-1": "opt-in-not-required", "us-east-1": "opt-in-not-required", "me-south-1": "not-opted-in"}
	for _, tc := range []struct {
		name, flag string
		h          *regionsHTTP
		want       []string
		calls      int
	}{
		{name: "good names", flag: "eu-west-1, me-south-1", h: &regionsHTTP{body: regionList(all)}, calls: 1},
		{name: "typo next to a good name", flag: "eu-west-1,eu-west-l", h: &regionsHTTP{body: regionList(all)}, want: []string{"eu-west-l"}, calls: 1},
		{name: "typo alone", flag: "eu-west-l", h: &regionsHTTP{body: regionList(all)}, want: []string{"eu-west-l"}, calls: 1},
		{name: "no -regions: nothing to check", flag: "", h: &regionsHTTP{body: regionList(all)}},
		{name: "ec2:DescribeRegions denied: as given", flag: "eu-west-1,eu-west-l", h: &regionsHTTP{status: 403, body: regionsDenied}, calls: 1},
		{name: "empty answer: as given", flag: "eu-west-l", h: &regionsHTTP{body: regionList(nil)}, calls: 1},
	} {
		got := unknownRegions(context.Background(), regionsCfg(tc.h, "us-east-1"), tc.flag)
		if !slices.Equal(got, tc.want) || tc.h.calls != tc.calls {
			t.Errorf("%s: unknown %v after %d call(s); want %v after %d", tc.name, got, tc.h.calls, tc.want, tc.calls)
		}
		if tc.calls > 0 && !strings.Contains(tc.h.sent, "AllRegions=true") {
			t.Errorf("%s: DescribeRegions was sent without AllRegions: %q", tc.name, tc.h.sent)
		}
	}
}

type regionsHTTP struct {
	status int // 0: 200
	body   string
	calls  int
	sent   string // the last request's body
}

func (h *regionsHTTP) Do(r *http.Request) (*http.Response, error) {
	h.calls++
	if r.Body != nil {
		b, _ := io.ReadAll(r.Body)
		h.sent = string(b)
	}
	return &http.Response{
		StatusCode: max(h.status, 200),
		Header:     http.Header{"Content-Type": {"text/xml"}},
		Body:       io.NopCloser(strings.NewReader(h.body)),
		Request:    r,
	}, nil
}
