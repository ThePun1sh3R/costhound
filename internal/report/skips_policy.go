package report

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

const (
	policyFileBase = "iam-policy.json"
	policyFilePro  = "iam-policy-pro-services.json"
)

var (
	policyOnce   sync.Once
	policyBase   map[string]bool
	policyPro    map[string]bool
	policyLoaded bool
)

func loadPolicyActions() {
	policyOnce.Do(func() {
		policyBase = readPolicyActions(policyFileBase)
		policyPro = readPolicyActions(policyFilePro)
		policyLoaded = len(policyBase) > 0 || len(policyPro) > 0
	})
}

func readPolicyActions(name string) map[string]bool {
	out := map[string]bool{}
	b, err := readRepoFile(name)
	if err != nil {
		return out
	}
	var doc struct {
		Statement []struct {
			Action any `json:"Action"`
		} `json:"Statement"`
	}
	if json.Unmarshal(b, &doc) != nil {
		return out
	}
	for _, st := range doc.Statement {
		switch a := st.Action.(type) {
		case string:
			out[a] = true
		case []any:
			for _, v := range a {
				if s, ok := v.(string); ok {
					out[s] = true
				}
			}
		}
	}
	return out
}

func readRepoFile(name string) ([]byte, error) {
	candidates := []string{name, filepath.Join("..", "..", name)}
	if wd, err := os.Getwd(); err == nil {
		candidates = append(candidates,
			filepath.Join(wd, name),
			filepath.Join(wd, "..", "..", name),
		)
	}
	var last error
	for _, p := range candidates {
		b, err := os.ReadFile(p)
		if err == nil {
			return b, nil
		}
		last = err
	}
	return nil, last
}

// policyFileForAction returns the policy file that grants action, or "".
// Prefer the base file when both list it.
func policyFileForAction(action string) string {
	loadPolicyActions()
	if policyBase[action] {
		return policyFileBase
	}
	if policyPro[action] {
		return policyFilePro
	}
	return ""
}

// skipPolicyHintForActions names the policy file(s) that grant the denied
// actions. Free builds never mention the Pro policy file.
func skipPolicyHintForActions(actions []string) string {
	needBase, needPro, needOther := false, false, false
	for _, a := range actions {
		switch policyFileForAction(a) {
		case policyFileBase:
			needBase = true
		case policyFilePro:
			if skipPolicyAllowProFile() {
				needPro = true
			} else {
				needOther = true
			}
		default:
			needOther = true
		}
	}
	var files []string
	if needBase {
		files = append(files, policyFileBase)
	}
	if needPro {
		files = append(files, policyFilePro+" (Pro)")
	}
	var attach string
	switch {
	case len(files) == 0:
		attach = "the matching permission"
	case len(files) == 1 && !needOther:
		attach = files[0]
	case len(files) >= 1 && needOther:
		attach = strings.Join(files, " and ") + ", or the matching permission"
	case len(files) > 1:
		attach = strings.Join(files, " and ")
	default:
		attach = files[0]
	}
	if len(files) == 0 {
		return "To check them, attach " + attach + ". Some services can't be used on the AWS Free plan; nothing to fix then."
	}
	if needOther && len(files) >= 1 {
		return "To check them, attach " + attach + ". Some services can't be used on the AWS Free plan; nothing to fix then."
	}
	if len(files) == 1 {
		return "To check them, attach " + attach + " or the matching permissions. Some services can't be used on the AWS Free plan; nothing to fix then."
	}
	return "To check them, attach " + attach + ". Some services can't be used on the AWS Free plan; nothing to fix then."
}
