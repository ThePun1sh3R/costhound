package inventory

import (
	"context"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"
)

// BaselineEC2Calls are the free-plan EC2 reads Load always makes in every
// region. A region where every one of them is denied, while EC2 works in
// another region of the same account, is treated as blocked by a region
// restriction.
var BaselineEC2Calls = []string{
	"ec2:DescribeVolumes",
	"ec2:DescribeInstances",
	"ec2:DescribeAddresses",
	"ec2:DescribeSnapshots",
	"ec2:DescribeImages",
	"ec2:DescribeNatGateways",
	"ec2:DescribeVpcEndpoints",
}

// ProbeEC2 runs the baseline EC2 reads for one region. The result is reused by
// LoadAfterProbe so an open region is not asked twice; a blocked region's
// skips alone are enough for the report.
func ProbeEC2(ctx context.Context, region string, c EC2API) *Region {
	r := &Region{Name: region}
	skip := func(what string, err error) {
		r.Skipped = append(r.Skipped, Skip{Region: region, What: what, Error: ShortError(err)})
	}
	loadEC2Baseline(ctx, r, c, skip)
	return r
}

func loadEC2Baseline(ctx context.Context, r *Region, c EC2API, skip func(string, error)) {
	p1 := ec2.NewDescribeVolumesPaginator(c, &ec2.DescribeVolumesInput{})
	if err := drain(ctx, p1.HasMorePages, p1.NextPage, func(o *ec2.DescribeVolumesOutput) {
		r.Volumes = append(r.Volumes, o.Volumes...)
	}); err != nil {
		skip("ec2:DescribeVolumes", err)
	} else {
		r.exists("VolumeId", liveIDs(r.Volumes, func(v ec2types.Volume) (string, bool) {
			return aws.ToString(v.VolumeId), v.State != ec2types.VolumeStateDeleting && v.State != ec2types.VolumeStateDeleted
		}))
	}

	p2 := ec2.NewDescribeInstancesPaginator(c, &ec2.DescribeInstancesInput{})
	if err := drain(ctx, p2.HasMorePages, p2.NextPage, func(o *ec2.DescribeInstancesOutput) {
		for _, res := range o.Reservations {
			r.Instances = append(r.Instances, res.Instances...)
		}
	}); err != nil {
		skip("ec2:DescribeInstances", err)
	} else {
		r.exists("InstanceId", liveIDs(r.Instances, func(in ec2types.Instance) (string, bool) {
			gone := in.State != nil && (in.State.Name == ec2types.InstanceStateNameTerminated || in.State.Name == ec2types.InstanceStateNameShuttingDown)
			return aws.ToString(in.InstanceId), !gone
		}))
	}

	if out, err := c.DescribeAddresses(ctx, &ec2.DescribeAddressesInput{}); err != nil {
		skip("ec2:DescribeAddresses", err)
	} else {
		r.Addresses = out.Addresses
	}

	// OwnerIds=self is essential: without it EC2 returns every public snapshot.
	p3 := ec2.NewDescribeSnapshotsPaginator(c, &ec2.DescribeSnapshotsInput{OwnerIds: []string{"self"}})
	if err := drain(ctx, p3.HasMorePages, p3.NextPage, func(o *ec2.DescribeSnapshotsOutput) {
		r.Snapshots = append(r.Snapshots, o.Snapshots...)
	}); err != nil {
		skip("ec2:DescribeSnapshots", err)
	}

	// Our own AMIs, including deprecated and disabled ones: they all keep their
	// snapshots alive, so those snapshots must not be reported as deletable.
	p4 := ec2.NewDescribeImagesPaginator(c, &ec2.DescribeImagesInput{
		Owners:            []string{"self"},
		IncludeDeprecated: aws.Bool(true),
		IncludeDisabled:   aws.Bool(true),
	})
	if err := drain(ctx, p4.HasMorePages, p4.NextPage, func(o *ec2.DescribeImagesOutput) {
		r.Images = append(r.Images, o.Images...)
	}); err != nil {
		skip("ec2:DescribeImages", err)
	}

	p5 := ec2.NewDescribeNatGatewaysPaginator(c, &ec2.DescribeNatGatewaysInput{})
	if err := drain(ctx, p5.HasMorePages, p5.NextPage, func(o *ec2.DescribeNatGatewaysOutput) {
		r.NatGateways = append(r.NatGateways, o.NatGateways...)
	}); err != nil {
		skip("ec2:DescribeNatGateways", err)
	} else {
		r.exists("NatGatewayId", liveIDs(r.NatGateways, func(n ec2types.NatGateway) (string, bool) {
			s := n.State
			return aws.ToString(n.NatGatewayId), s != ec2types.NatGatewayStateDeleted && s != ec2types.NatGatewayStateDeleting && s != ec2types.NatGatewayStateFailed
		}))
	}

	p6 := ec2.NewDescribeVpcEndpointsPaginator(c, &ec2.DescribeVpcEndpointsInput{})
	if err := drain(ctx, p6.HasMorePages, p6.NextPage, func(o *ec2.DescribeVpcEndpointsOutput) {
		r.VpcEndpoints = append(r.VpcEndpoints, o.VpcEndpoints...)
	}); err != nil {
		skip("ec2:DescribeVpcEndpoints", err)
	}
}
