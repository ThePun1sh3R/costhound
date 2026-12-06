package checks

import (
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	logstypes "github.com/aws/aws-sdk-go-v2/service/cloudwatchlogs/types"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"

	"github.com/ThePun1sh3R/costhound/internal/inventory"
)

func k8sVol(id string, kv ...string) ec2types.Volume {
	v := ec2types.Volume{VolumeId: aws.String(id), State: ec2types.VolumeStateAvailable, VolumeType: ec2types.VolumeTypeGp3, Size: aws.Int32(50),
		CreateTime: aws.Time(now.AddDate(0, 0, -90))}
	for i := 0; i+1 < len(kv); i += 2 {
		v.Tags = append(v.Tags, ec2types.Tag{Key: aws.String(kv[i]), Value: aws.String(kv[i+1])})
	}
	return v
}

// Volumes and load balancers a Kubernetes cluster made outlive it: when EKS
// has no cluster of that name here, the findings say so instead of "it may
// just be scaled to zero" or "delete its Service".
func TestLeftBehindByAGoneCluster(t *testing.T) {
	r := &inventory.Region{Name: "eu-west-1", EKSListed: true, EKSNames: []string{"live"},
		Volumes: []ec2types.Volume{
			k8sVol("vol-gone", "kubernetes.io/cluster/old", "owned", "kubernetes.io/created-for/pv/name", "pvc-1"),
			k8sVol("vol-live", "kubernetes.io/cluster/live", "owned"),
			k8sVol("vol-shared", "kubernetes.io/cluster/old", "shared"),
			k8sVol("vol-kops", "KubernetesCluster", "old", "kops.k8s.io/instancegroup", "nodes"),
			k8sVol("vol-dotted", "KubernetesCluster", "k8s.example.com"),
			k8sVol("vol-selfmanaged", "kubernetes.io/cluster/diy", "owned"),
		},
		Instances: []ec2types.Instance{{InstanceId: aws.String("i-1"), State: &ec2types.InstanceState{Name: ec2types.InstanceStateNameRunning},
			Tags: []ec2types.Tag{{Key: aws.String("kubernetes.io/cluster/diy"), Value: aws.String("owned")}}}},
		LoadBalancers: []inventory.LoadBalancer{
			{ARN: "arn:aws:elasticloadbalancing:eu-west-1:1:loadbalancer/app/lb-gone/1", Name: "lb-gone", Type: "application", Kubernetes: "old"},
			{ARN: "arn:aws:elasticloadbalancing:eu-west-1:1:loadbalancer/app/lb-live/2", Name: "lb-live", Type: "application", Kubernetes: "live"},
			{ARN: "arn:aws:elasticloadbalancing:eu-west-1:1:loadbalancer/app/lb-gone-redirect/3", Name: "lb-gone-redirect", Type: "application", Kubernetes: "old", Responds: 1},
			{ARN: "arn:aws:elasticloadbalancing:eu-west-1:1:loadbalancer/app/lb-gone-unread/4", Name: "lb-gone-unread", Type: "application", Kubernetes: "old", ListenersUnknown: true},
		},
	}
	vols := byResource(UnattachedVolumes(r, opts()))
	f := vols["vol-gone"]
	if !strings.Contains(f.Why, "no EKS cluster named old") || f.Confidence != "medium" || f.Facts["kubernetes_pv"] != "pvc-1" {
		t.Errorf("a gone cluster's volume: %+v", f)
	}
	wantUSD(t, f, 4)
	if len(f.Fix) != 2 || !strings.HasPrefix(f.Fix[0], "aws ec2 create-snapshot --region eu-west-1 --volume-id vol-gone ") ||
		f.Fix[1] != "aws ec2 delete-volume --region eu-west-1 --volume-id vol-gone" {
		t.Errorf("a gone cluster's volume should get snapshot and delete advice: %q", f.Fix)
	}
	for _, id := range []string{"vol-live", "vol-shared", "vol-kops", "vol-dotted", "vol-selfmanaged"} {
		if strings.Contains(vols[id].Why, "left behind") {
			t.Errorf("%s isn't left behind by a gone EKS cluster: %q", id, vols[id].Why)
		}
	}
	lbs := byResource(IdleLoadBalancers(r, opts()))
	if f := lbs["lb-gone"]; f.Confidence == "low" || !strings.Contains(f.Why, "left behind by Kubernetes cluster old") || !strings.Contains(f.Why, "delete the load balancer itself") || strings.HasPrefix(f.Fix[0], "#") {
		t.Errorf("a gone cluster's load balancer is a plain idle one, with the reason: %+v", f)
	}
	// Its listeners' reason set the confidence, so it stays first, and nothing
	// says to delete a load balancer that may still answer users.
	if f := lbs["lb-gone-redirect"]; f.Confidence != "low" || !strings.HasPrefix(f.Fix[0], "#") || !strings.HasPrefix(f.Why, "it may still be in use") ||
		!strings.Contains(f.Why, "left behind by Kubernetes cluster old") || strings.Contains(f.Why, "delete the load balancer itself") {
		t.Errorf("a gone cluster's load balancer that redirects: %+v", f)
	}
	if f := lbs["lb-gone-unread"]; f.Confidence != "medium" || !strings.HasPrefix(f.Why, "its listeners couldn't be read") ||
		!strings.Contains(f.Why, "left behind by Kubernetes cluster old") || strings.Contains(f.Why, "delete the load balancer itself") {
		t.Errorf("a gone cluster's load balancer whose listeners couldn't be read: %+v", f)
	}
	if f := lbs["lb-live"]; f.Confidence != "low" {
		t.Errorf("a live cluster's load balancer may get targets back: %+v", f)
	}
	r.EKSListed = false
	f = byResource(UnattachedVolumes(r, opts()))["vol-gone"]
	if strings.Contains(f.Why, "left behind") || f.Priced || f.MonthlyUSD != 0 || len(f.Fix) != 1 || !strings.HasPrefix(f.Fix[0], "#") {
		t.Errorf("when EKS couldn't be listed, the volume should still require manual review: %+v", f)
	}
}

// EKS's control-plane logs (/aws/eks/<cluster>/cluster) outlive the cluster:
// when EKS has no cluster of that name here, the whole group is left behind.
func TestLeftBehindLogGroup(t *testing.T) {
	lg := func(name string) logstypes.LogGroup {
		return logstypes.LogGroup{LogGroupName: aws.String(name), StoredBytes: aws.Int64(5 << 30)}
	}
	r := &inventory.Region{Name: "eu-west-1", EKSListed: true, EKSNames: []string{"live"},
		LogGroups: []logstypes.LogGroup{lg("/aws/eks/old/cluster"), lg("/aws/eks/live/cluster"), lg("/aws/eks/old/application"),
			lg("/aws/eks/k8s.example.com/cluster"), lg("/aws/eks/cluster")}}
	got := byResource(LogRetention(r, opts()))
	if f := got["/aws/eks/old/cluster"]; !strings.Contains(f.Why, "no EKS cluster named old") || f.Facts["kubernetes_cluster"] != "old" ||
		!strings.Contains(strings.Join(f.Fix, "\n"), "aws logs delete-log-group --region eu-west-1 --log-group-name '/aws/eks/old/cluster'") ||
		!strings.HasPrefix(f.Fix[0], "#") || f.MonthlyUSD <= 0 {
		t.Errorf("a gone cluster's control-plane logs: %+v", f)
	}
	for _, n := range []string{"/aws/eks/live/cluster", "/aws/eks/old/application", "/aws/eks/k8s.example.com/cluster", "/aws/eks/cluster"} {
		if f := got[n]; f.Resource == "" || strings.Contains(f.Why, "left behind") {
			t.Errorf("%s is a plain never-expiring log group: %+v", n, f)
		}
	}
	r.EKSListed = false
	if f := byResource(LogRetention(r, opts()))["/aws/eks/old/cluster"]; strings.Contains(f.Why, "left behind") {
		t.Error("when EKS couldn't be listed, nothing is known to be gone")
	}
}
