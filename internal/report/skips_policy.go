package report

import (
	_ "embed"
	"encoding/json"
	"strings"
)

const (
	policyFileBase = "iam-policy.json"
	policyFilePro  = "iam-policy-pro-services.json"
)

//go:generate cp ../../iam-policy.json iam-policy.json
//go:generate cp ../../iam-policy-pro-services.json iam-policy-pro-services.json

//go:embed iam-policy.json
var policyBaseJSON string

var (
	policyBase = parsePolicyActions(policyBaseJSON)
	policyPro  = parsePolicyActions(policyProJSON)
)

func parsePolicyActions(data string) map[string]bool {
	var doc struct {
		Statement []struct {
			Action any `json:"Action"`
		} `json:"Statement"`
	}
	if data == "" {
		return nil
	}
	if err := json.Unmarshal([]byte(data), &doc); err != nil {
		panic(err)
	}
	out := map[string]bool{}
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

// policyFileForAction returns the policy file that grants action, or "".
// Prefer the base file when both list it.
func policyFileForAction(action string) string {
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
