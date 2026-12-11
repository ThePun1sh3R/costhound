package inventory

import (
	"context"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatch"
	"github.com/aws/aws-sdk-go-v2/service/ecr"
	ecrtypes "github.com/aws/aws-sdk-go-v2/service/ecr/types"
)

type pagedAlarms struct{ sizes []int32 }

func (f *pagedAlarms) DescribeAlarms(_ context.Context, in *cloudwatch.DescribeAlarmsInput, _ ...func(*cloudwatch.Options)) (*cloudwatch.DescribeAlarmsOutput, error) {
	f.sizes = append(f.sizes, aws.ToInt32(in.MaxRecords))
	return &cloudwatch.DescribeAlarmsOutput{}, nil
}

type pagedECR struct{ repos, images []int32 }

func (f *pagedECR) DescribeRepositories(_ context.Context, in *ecr.DescribeRepositoriesInput, _ ...func(*ecr.Options)) (*ecr.DescribeRepositoriesOutput, error) {
	f.repos = append(f.repos, aws.ToInt32(in.MaxResults))
	return &ecr.DescribeRepositoriesOutput{Repositories: []ecrtypes.Repository{{RepositoryName: aws.String("app")}}}, nil
}

func (f *pagedECR) DescribeImages(_ context.Context, in *ecr.DescribeImagesInput, _ ...func(*ecr.Options)) (*ecr.DescribeImagesOutput, error) {
	f.images = append(f.images, aws.ToInt32(in.MaxResults))
	return &ecr.DescribeImagesOutput{ImageDetails: []ecrtypes.ImageDetail{{ImageSizeInBytes: aws.Int64(7)}}}, nil
}

func (*pagedECR) GetLifecyclePolicy(context.Context, *ecr.GetLifecyclePolicyInput, ...func(*ecr.Options)) (*ecr.GetLifecyclePolicyOutput, error) {
	return nil, &ecrtypes.LifecyclePolicyNotFoundException{}
}

// The list calls whose default page is smaller than the API allows ask for
// the biggest page, so an account with many alarms or images takes fewer calls.
func TestListsAskForTheBiggestPage(t *testing.T) {
	regional := &pagedAlarms{}
	var r Region
	loadAlarms(context.Background(), &r, regional, func(string, error) {})
	if len(regional.sizes) != 1 || regional.sizes[0] != 100 {
		t.Errorf("region alarms: page sizes %v, want one call asking for 100", regional.sizes)
	}

	global := &pagedAlarms{}
	LoadGlobal(context.Background(), GlobalClients{Route53: &fakeRoute53{}, Alarms: global})
	if len(global.sizes) != 1 || global.sizes[0] != 100 {
		t.Errorf("health-check alarms: page sizes %v, want one call asking for 100", global.sizes)
	}

	repos := &pagedECR{}
	var rr Region
	if err := loadRepos(context.Background(), &rr, repos); err != nil {
		t.Fatal(err)
	}
	if len(repos.repos) != 1 || repos.repos[0] != 1000 || len(repos.images) != 1 || repos.images[0] != 1000 {
		t.Errorf("ECR: repository page sizes %v, image page sizes %v, want one call each asking for 1000", repos.repos, repos.images)
	}
	if len(rr.Repos) != 1 || rr.Repos[0].UntaggedCount != 1 || rr.Repos[0].UntaggedBytes != 7 {
		t.Errorf("ECR repos read: %+v", rr.Repos)
	}
}
