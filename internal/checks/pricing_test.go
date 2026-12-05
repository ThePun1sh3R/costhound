package checks

import "testing"

func TestPricingOf(t *testing.T) {
	if PricingOf("unattached-ebs") != PriceLiveList {
		t.Fatal(PricingOf("unattached-ebs"))
	}
	if PricingOf("s3-standard-no-tiering") != PriceCostOnly {
		t.Fatal(PricingOf("s3-standard-no-tiering"))
	}
	if PricingOf("old-instance-type") != PriceLiveList {
		t.Fatal(PricingOf("old-instance-type"))
	}
	if PricingOf("old-cache-nodes") != "live list price in Pro" {
		t.Fatal(PricingOf("old-cache-nodes"))
	}
	if PricingOf("lambda-x86") != "live list price in Pro" {
		t.Fatal(PricingOf("lambda-x86"))
	}
}
