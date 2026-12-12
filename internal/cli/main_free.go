//go:build !pro

package cli

import (
	"context"
	"errors"
	"fmt"
	"os"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/pricing"

	"github.com/ThePun1sh3R/costhound/internal/checks"
	"github.com/ThePun1sh3R/costhound/internal/inventory"
	"github.com/ThePun1sh3R/costhound/internal/license"
	"github.com/ThePun1sh3R/costhound/internal/owner"
	"github.com/ThePun1sh3R/costhound/internal/report"
)

// This file stands in for the paid features in source builds of the
// open-source tree. The official release is built with -tags pro.

const proOnly = "is in the official costhound release (Pro/Team), not in builds from source"
const proOnlyPlural = "are in the official costhound release (Pro/Team), not in builds from source"

// cloudProOnly is shown when a build from source is asked to scan Azure or GCP.
const cloudProOnly = "costhound: Azure and Google Cloud checks are in the downloaded release, free on one subscription or project (preview); this open-source build covers AWS. Download it: https://github.com/ThePun1sh3R/costhound/releases/latest"

func run(args []string) int {
	if len(args) > 0 && (args[0] == "azure" || args[0] == "gcp") {
		fmt.Fprintln(os.Stderr, cloudProOnly)
		return 2
	}
	return runDefault(args)
}

func mapTerraform(*report.Report, []string) error {
	return errors.New("Terraform state mapping (-tf-state) " + proOnly)
}

func writeICS(*report.Report, string) error {
	return errors.New("the cost-cliff calendar (-ics) " + proOnly)
}

func signReport(*report.Report, string, string) error {
	return errors.New("signed reports (-sign) " + proOnlyPlural)
}

func redactReport(*report.Report, string, string) (*report.Report, error) {
	return nil, errors.New("redacted reports (-redact) " + proOnlyPlural)
}

func writeFullReport(*report.Report, string) error {
	return errors.New("redacted reports (-redact) " + proOnlyPlural)
}

func teamActions(ctx context.Context, rep *report.Report, hook string, failOver float64, failOnNew bool, failOnUnowned float64, scope string) int {
	if hook != "" || failOver > 0 || failOnNew || failOnUnowned > 0 {
		fmt.Fprintln(os.Stderr, "costhound: Slack posting and the CI gate "+proOnlyPlural+".")
	}
	return 0
}

func writeHTML(rep *report.Report, path string) error {
	fmt.Fprintln(os.Stderr, "costhound: the HTML report "+proOnly+"; no HTML file was written.")
	return nil
}

func keepHistory(rep *report.Report, dir string, complete bool) bool { return false }

func stampCreated(*inventory.Region, []checks.Finding) {}

func findCreators(context.Context, aws.Config, *report.Report, owner.Keys) {
	fmt.Fprintln(os.Stderr, "costhound: -creators (who created a resource with no owner tag) "+proOnly+".")
}

func scanOrganization(ctx context.Context, cfg aws.Config, self string, lic license.Status, role, only string, st settings) (*report.Report, error) {
	return nil, errors.New("scanning a whole Organization " + proOnly)
}

func serve(args []string) int {
	fmt.Fprintln(os.Stderr, "costhound: the dashboard (costhound serve) "+proOnly+".")
	return 1
}

func planBundle(args []string) int {
	fmt.Fprintln(os.Stderr, "costhound: fix bundles (costhound plan) "+proOnlyPlural+".")
	return 1
}

func applyBundle(args []string) int {
	fmt.Fprintln(os.Stderr, "costhound: running fix bundles (costhound apply) "+proOnlyPlural+".")
	return 1
}

// savedReports: source builds keep no history; use explain -from report.json.
func savedReports(dir string) []*report.Report { return nil }

// acceleratorUsage: paid plans read the accelerators' traffic.
func acceleratorUsage(context.Context, aws.Config, *inventory.Region, checks.Options) {}

// youngZonesOut: -creators is part of the paid plans.
func youngZonesOut(_ context.Context, _ aws.Config, _ checks.Options, _ *inventory.Region, fs []checks.Finding) []checks.Finding {
	return fs
}

func globalIndexes(fs []checks.Finding, _ []string) ([]checks.Finding, []string) { return fs, nil }

// loadPaid: source builds read no usage, prices or commitments.
func recordOpenSearchDataNodes(*inventory.Region, map[string]inventory.NodeGroup)             {}
func recordRedshiftClusters(*inventory.Region, map[string]inventory.Warehouse)                {}
func recordEC2SQLServer(*inventory.Region, map[string]map[string]report.EC2SQLServerInstance) {}
func recordRDSInstanceClasses(*inventory.Region, map[string]map[string]string)                {}
func recordRDSDeployments(*inventory.Region, map[string]map[string]report.RDSDeployment)      {}
func recordAuroraStorageTypes(*inventory.Region, map[string]map[string]string)                {}
func recordCacheGroupEngines(*inventory.Region, map[string]map[string]string)                 {}
func recordS3BucketTiering(*inventory.Region, map[string]map[string]report.S3BucketTiering)   {}
func recordNATShareAssets(*inventory.Region, map[string]report.NATShareAssets)                {}
func recordNATTraffic(*inventory.Region, map[string]inventory.NATTraffic)                     {}
func recordDynamoDBBilling(*inventory.Region, map[string]map[string]string)                   {}
func recordFlowLogIDs(*inventory.Region, map[string]map[string]bool)                          {}
func recordECSClusterCounts(*inventory.Region, map[string]map[string]int)                     {}
func recordEKSClusterNodes(*inventory.Region, map[string]map[string]int)                      {}
func recordOffHoursASGs(*inventory.Region, map[string]map[string]report.OffHoursASGState)     {}
func recordOffHoursECS(*inventory.Region, map[string]map[string]report.OffHoursECSState)      {}
func recordOffHoursEC2(*inventory.Region, map[string]map[string]report.OffHoursEC2State)      {}
func recordOffHoursDBs(*inventory.Region, map[string]map[string]report.OffHoursDBState)       {}
func recordEKSNodeGroups(*inventory.Region, map[string]report.EKSNodeGroupLists)              {}
func recordEMRClusters(*inventory.Region, map[string]map[string]bool)                         {}

func recordEBSPerformance(*inventory.Region, map[string]map[string]report.EBSVolumePerformance) {}

func loadPaid(context.Context, aws.Config, *inventory.Region, checks.Options, string, *pricing.Client) {
}

// paidAccount: source builds have no account-wide paid findings.
func paidAccount(_ context.Context, _ aws.Config, _ settings, _ string, _ []string, findings []checks.Finding, cliffs []checks.Cliff, skipped []inventory.Skip, _ map[string]map[string]string, _ map[string]inventory.NATTraffic) ([]checks.Finding, []checks.Cliff, []inventory.Skip, []string, int, map[string]string) {
	return findings, cliffs, skipped, nil, 0, nil
}

func paidAccountWithReservations(ctx context.Context, cfg aws.Config, st settings, account string, regions, _ []string, findings []checks.Finding, cliffs []checks.Cliff, skipped []inventory.Skip, asgMembers map[string]map[string]string, natTraffic map[string]inventory.NATTraffic) ([]checks.Finding, []checks.Cliff, []inventory.Skip, []string, int, map[string]string) {
	return paidAccount(ctx, cfg, st, account, regions, findings, cliffs, skipped, asgMembers, natTraffic)
}

// orgPlans: source builds don't scan Organizations.
type orgPlans struct{}

// orgHub: source builds don't scan Organizations.
type orgHub struct{}

func (*orgHub) ok() bool { return false }

func loadGlobalShield(context.Context, aws.Config, *inventory.Region, checks.Options)     {}
func loadGlobalCloudFront(context.Context, aws.Config, *inventory.Region, checks.Options) {}

func serviceOwnerTags(context.Context, aws.Config, *inventory.Region, []checks.Finding) map[string]map[string]string {
	return nil
}
