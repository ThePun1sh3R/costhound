package pricing

import "strings"

// cacheSuggestedFamily maps a previous-generation ElastiCache family to the
// current Graviton family of the same class (the move old-cache-nodes suggests).
var cacheSuggestedFamily = map[string]string{
	"t1": "t4g", "t2": "t4g",
	"m1": "m7g", "m3": "m7g", "m4": "m7g",
	"m2": "r7g", "r3": "r7g", "r4": "r7g",
	"c1": "m7g",
}

// ElastiCacheSuggested returns the current Graviton node type an old
// ElastiCache type should move to (same size name), or "" when the type
// isn't a previous-generation one costhound compares.
func ElastiCacheSuggested(nodeType string) string {
	typ := strings.TrimPrefix(nodeType, "cache.")
	fam, size, ok := strings.Cut(typ, ".")
	if !ok || size == "" {
		return ""
	}
	twin, ok := cacheSuggestedFamily[fam]
	if !ok {
		return ""
	}
	return "cache." + twin + "." + size
}
