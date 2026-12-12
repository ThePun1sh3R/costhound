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

// -regions names a region the account hasn't enabled: it is dropped with one
// skip and never scanned. With -org and one -regions list, each account
// keeps the regions it has. If the enabled regions can't be listed, the flag
// is taken as given.
func TestEnabledRegions(t *testing.T) {
	list := func(names ...string) string {
		var b strings.Builder
		b.WriteString(`<DescribeRegionsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/"><regionInfo>`)
		for _, n := range names {
			b.WriteString("<item><regionName>" + n + "</regionName></item>")
		}
		b.WriteString("</regionInfo></DescribeRegionsResponse>")
		return b.String()
	}
	cfg := func(h aws.HTTPClient, region string) aws.Config {
		return aws.Config{Region: region, HTTPClient: h, RetryMaxAttempts: 1,
			Credentials: credentials.NewStaticCredentialsProvider("AKIDEXAMPLE", "secret", "")}
	}
	flag := []string{"eu-west-1", "me-south-1", "af-south-1"}
	denied := &regionsHTTP{status: 403, body: `<Response><Errors><Error><Code>UnauthorizedOperation</Code><Message>denied</Message></Error></Errors></Response>`}
	for _, tc := range []struct {
		name    string
		cfg     aws.Config
		keep    []string
		dropped []string
	}{
		{name: "account A enabled all three", cfg: cfg(&regionsHTTP{body: list("af-south-1", "eu-west-1", "me-south-1", "us-east-1")}, "us-east-1"), keep: flag},
		{name: "account B enabled one", cfg: cfg(&regionsHTTP{body: list("eu-west-1", "us-east-1")}, "us-east-1"), keep: []string{"eu-west-1"}, dropped: []string{"me-south-1", "af-south-1"}},
		{name: "no default region: asks in the first one named", cfg: cfg(&regionsHTTP{body: list("eu-west-1")}, ""), keep: []string{"eu-west-1"}, dropped: []string{"me-south-1", "af-south-1"}},
		{name: "ec2:DescribeRegions denied", cfg: cfg(denied, "us-east-1"), keep: flag},
		{name: "empty answer", cfg: cfg(&regionsHTTP{body: list()}, "us-east-1"), keep: flag},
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

type regionsHTTP struct {
	status int // 0: 200
	body   string
	calls  int
}

func (h *regionsHTTP) Do(r *http.Request) (*http.Response, error) {
	h.calls++
	return &http.Response{
		StatusCode: max(h.status, 200),
		Header:     http.Header{"Content-Type": {"text/xml"}},
		Body:       io.NopCloser(strings.NewReader(h.body)),
		Request:    r,
	}, nil
}
