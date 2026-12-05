package inventory

import (
	"context"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/backup"
	backuptypes "github.com/aws/aws-sdk-go-v2/service/backup/types"
)

type backupFixture struct{}

func (backupFixture) ListBackupVaults(context.Context, *backup.ListBackupVaultsInput, ...func(*backup.Options)) (*backup.ListBackupVaultsOutput, error) {
	return &backup.ListBackupVaultsOutput{BackupVaultList: []backuptypes.BackupVaultListMember{{
		BackupVaultName: aws.String("air-gap"), NumberOfRecoveryPoints: 2,
		BackupVaultArn: aws.String("arn:aws:backup:us-east-1:123456789012:backup-vault:air-gap"),
		VaultType:      backuptypes.VaultTypeLogicallyAirGappedBackupVault,
	}, {
		// A view of another account's vault: its points aren't stored here.
		BackupVaultName: aws.String("restore-view"), NumberOfRecoveryPoints: 3,
		VaultType: backuptypes.VaultTypeRestoreAccessBackupVault,
	}}}, nil
}

func (backupFixture) ListRecoveryPointsByBackupVault(context.Context, *backup.ListRecoveryPointsByBackupVaultInput, ...func(*backup.Options)) (*backup.ListRecoveryPointsByBackupVaultOutput, error) {
	return &backup.ListRecoveryPointsByBackupVaultOutput{RecoveryPoints: []backuptypes.RecoveryPointByBackupVault{
		{RecoveryPointArn: aws.String("expired-point"), Status: backuptypes.RecoveryPointStatusExpired, BackupSizeInBytes: aws.Int64(5 << 30),
			Lifecycle: &backuptypes.Lifecycle{OptInToArchiveForSupportedResources: aws.Bool(true)}},
		{RecoveryPointArn: aws.String("new-point"), Status: backuptypes.RecoveryPointStatusCreating},
	}}, nil
}

func TestLoadRecoveryPointsKeepsExpiredBackup(t *testing.T) {
	r := &Region{Name: "us-east-1"}
	if err := loadRecoveryPoints(t.Context(), r, backupFixture{}); err != nil {
		t.Fatal(err)
	}
	if len(r.RecoveryPoints) != 1 || r.RecoveryPoints[0].ARN != "expired-point" || r.RecoveryPoints[0].Bytes != 5<<30 {
		t.Fatalf("expect only the expired backup, got %+v", r.RecoveryPoints)
	}
	if got := r.RecoveryPoints[0].VaultType; got != backuptypes.VaultTypeLogicallyAirGappedBackupVault {
		t.Fatalf("expected air-gapped vault, got %q", got)
	}
	if p := r.RecoveryPoints[0]; p.VaultAccount != "123456789012" || !p.ArchiveOptIn {
		t.Fatalf("vault account and archive opt-in not kept: %+v", p)
	}
}
