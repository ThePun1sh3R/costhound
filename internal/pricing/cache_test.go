package pricing

import "testing"

func TestElastiCacheSuggested(t *testing.T) {
	for typ, want := range map[string]string{
		"cache.t2.medium": "cache.t4g.medium",
		"cache.m4.large":  "cache.m7g.large",
		"cache.r4.xlarge": "cache.r7g.xlarge",
		"cache.m5.large":  "",
		"cache.t4g.small": "",
		"weird":           "",
	} {
		if got := ElastiCacheSuggested(typ); got != want {
			t.Errorf("%s: got %q want %q", typ, got, want)
		}
	}
}
