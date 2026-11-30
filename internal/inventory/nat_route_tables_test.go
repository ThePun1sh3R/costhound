package inventory

import (
	"context"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"
	"github.com/aws/smithy-go"
)

type fakeRoutesNAT struct {
	fail bool
}

func (f fakeRoutesNAT) DescribeRouteTables(_ context.Context, in *ec2.DescribeRouteTablesInput, _ ...func(*ec2.Options)) (*ec2.DescribeRouteTablesOutput, error) {
	if f.fail {
		return nil, &smithy.GenericAPIError{Code: "RequestLimitExceeded"}
	}
	return &ec2.DescribeRouteTablesOutput{RouteTables: []ec2types.RouteTable{{
		VpcId: aws.String("vpc-1"),
		Associations: []ec2types.RouteTableAssociation{
			{Main: aws.Bool(true)},
			{SubnetId: aws.String("sn-explicit")},
		},
		Routes: []ec2types.Route{
			{NatGatewayId: aws.String("nat-1"), DestinationCidrBlock: aws.String("0.0.0.0/0"), State: ec2types.RouteStateActive},
			// A narrower route and a blackhole default don't make a NAT carry the subnets' traffic.
			{NatGatewayId: aws.String("nat-2"), DestinationCidrBlock: aws.String("198.51.100.0/24"), State: ec2types.RouteStateActive},
			{NatGatewayId: aws.String("nat-3"), DestinationIpv6CidrBlock: aws.String("64:ff9b::/96"), State: ec2types.RouteStateBlackhole},
			{TransitGatewayId: aws.String("tgw-1"), DestinationCidrBlock: aws.String("10.2.0.0/16")},
			{TransitGatewayId: aws.String("tgw-1"), DestinationPrefixListId: aws.String("pl-1")},
			{GatewayId: aws.String("vgw-1"), DestinationCidrBlock: aws.String("192.168.0.0/16")},
			{GatewayId: aws.String("local"), DestinationCidrBlock: aws.String("10.0.0.0/16")},
			{GatewayId: aws.String("local"), DestinationIpv6CidrBlock: aws.String("2600:1f18:2::/56")},
		},
	}, {
		// A VPN gateway's routes propagate here, even with none up right now.
		VpcId: aws.String("vpc-2"), PropagatingVgws: []ec2types.PropagatingVgw{{GatewayId: aws.String("vgw-2")}},
	}}}, nil
}

func TestNATRouteTablesFromRoutes(t *testing.T) {
	r := Load(context.Background(), "eu-west-1", "", Clients{EC2: &fakeEC2{}, Routes: fakeRoutesNAT{}})
	if len(r.NATRouteTables) != 2 {
		t.Fatalf("NATRouteTables = %+v", r.NATRouteTables)
	}
	rt := r.NATRouteTables[0]
	if rt.VPC != "vpc-1" || !rt.Main || len(rt.NATs) != 1 || rt.NATs[0] != "nat-1" {
		t.Fatalf("got %+v", rt)
	}
	if len(r.TGWRoutes) != 2 || r.TGWRoutes[0] != (GatewayRoute{VPC: "vpc-1", Gateway: "tgw-1", Dest: "10.2.0.0/16"}) || r.TGWRoutes[1].Dest != "pl-1" {
		t.Fatalf("TGWRoutes = %+v", r.TGWRoutes)
	}
	if got := r.VPCCIDRs["vpc-1"]; len(got) != 2 || got[0] != "10.0.0.0/16" || got[1] != "2600:1f18:2::/56" {
		t.Fatalf("VPCCIDRs = %+v", r.VPCCIDRs)
	}
	if !r.VPCRemoteRoutes["vpc-1"] || !r.VPCRemoteRoutes["vpc-2"] || len(r.VPCRemoteRoutes) != 2 {
		t.Fatalf("VPCRemoteRoutes = %+v", r.VPCRemoteRoutes)
	}
	if !r.NATRouted["nat:nat-2"] || !r.NATRouted["nat:nat-3"] {
		t.Fatalf("every route still marks its NAT gateway as routed: %+v", r.NATRouted)
	}
	if len(rt.Subnets) != 1 || rt.Subnets[0] != "sn-explicit" {
		t.Fatalf("explicit subnet association: %+v", rt.Subnets)
	}
	r = Load(context.Background(), "eu-west-1", "", Clients{EC2: &fakeEC2{}, Routes: fakeRoutesNAT{fail: true}})
	if r.NATRouteTables != nil || r.TGWRoutes != nil || r.VPCRemoteRoutes != nil || r.VPCCIDRs != nil {
		t.Errorf("failed route read leaves NATRouteTables and TGWRoutes nil: %+v %+v", r.NATRouteTables, r.TGWRoutes)
	}
}
