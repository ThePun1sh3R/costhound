package inventory

import (
	"context"
	"fmt"
	"math"
	"strconv"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/pricing"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	s3types "github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/smithy-go"

	costpricing "github.com/ThePun1sh3R/costhound/internal/pricing"
)

type s3StorageFixture struct {
	fakeS3
	uploads  func(*s3.ListMultipartUploadsInput) *s3.ListMultipartUploadsOutput
	parts    func(*s3.ListPartsInput) (*s3.ListPartsOutput, error)
	versions func(*s3.ListObjectVersionsInput) *s3.ListObjectVersionsOutput
}

func (c s3StorageFixture) ListMultipartUploads(_ context.Context, in *s3.ListMultipartUploadsInput, _ ...func(*s3.Options)) (*s3.ListMultipartUploadsOutput, error) {
	return c.uploads(in), nil
}

func (c s3StorageFixture) ListParts(_ context.Context, in *s3.ListPartsInput, _ ...func(*s3.Options)) (*s3.ListPartsOutput, error) {
	return c.parts(in)
}

func (c s3StorageFixture) ListObjectVersions(_ context.Context, in *s3.ListObjectVersionsInput, _ ...func(*s3.Options)) (*s3.ListObjectVersionsOutput, error) {
	return c.versions(in), nil
}

type s3StoragePriceList struct {
	t     *testing.T
	calls int
}

func (p *s3StoragePriceList) GetProducts(_ context.Context, in *pricing.GetProductsInput, _ ...func(*pricing.Options)) (*pricing.GetProductsOutput, error) {
	p.calls++
	filters := map[string]string{}
	for _, filter := range in.Filters {
		filters[aws.ToString(filter.Field)] = aws.ToString(filter.Value)
	}
	if aws.ToString(in.ServiceCode) != "AmazonS3" || filters["regionCode"] != "eu-west-1" || filters["productFamily"] != "Storage" {
		p.t.Fatalf("unexpected price request: %v, %v", aws.ToString(in.ServiceCode), filters)
	}
	product := func(usage, usd, end, extra string) string {
		return fmt.Sprintf(`{"product":{"attributes":{"usagetype":%q}},"terms":{"OnDemand":{"offer":{"priceDimensions":{
			"base":{"beginRange":"0","endRange":%q,"unit":"GB-Mo","pricePerUnit":{"USD":%q}}%s
		}}}}}`, usage, end, usd, extra)
	}
	return &pricing.GetProductsOutput{PriceList: []string{
		product("EU-TimedStorage-ByteHrs", "0.031", "51200", `,"nextTier":{"beginRange":"51200","endRange":"Inf","unit":"GB-Mo","pricePerUnit":{"USD":"0.01"}}`),
		product("EU-TimedStorage-SIA-ByteHrs", "0.018", "Inf", ""),
	}}, nil
}

func TestS3RetainedMultipartRegionalPrice(t *testing.T) {
	c := &s3StorageFixture{}
	pages := 0
	c.uploads = func(in *s3.ListMultipartUploadsInput) *s3.ListMultipartUploadsOutput {
		pages++
		if pages == 1 {
			return &s3.ListMultipartUploadsOutput{
				Uploads:     []s3types.MultipartUpload{{Key: aws.String("first"), UploadId: aws.String("1"), StorageClass: s3types.StorageClassStandard}},
				IsTruncated: aws.Bool(true), NextKeyMarker: aws.String("first"), NextUploadIdMarker: aws.String("1"),
			}
		}
		if aws.ToString(in.KeyMarker) != "first" || aws.ToString(in.UploadIdMarker) != "1" {
			t.Fatalf("wrong upload markers: %v", in)
		}
		return &s3.ListMultipartUploadsOutput{Uploads: []s3types.MultipartUpload{
			{Key: aws.String("second"), UploadId: aws.String("2"), StorageClass: s3types.StorageClassStandardIa},
		}}
	}
	partCalls := 0
	c.parts = func(in *s3.ListPartsInput) (*s3.ListPartsOutput, error) {
		partCalls++
		wantID := "1"
		if partCalls == 3 {
			wantID = "2"
		}
		if aws.ToString(in.UploadId) != wantID || (partCalls == 2 && aws.ToString(in.PartNumberMarker) != "1") {
			t.Fatalf("wrong part listing: %v", in)
		}
		return &s3.ListPartsOutput{
			Parts: []s3types.Part{{Size: aws.Int64(1 << 29)}}, IsTruncated: aws.Bool(partCalls == 1), NextPartNumberMarker: aws.String("1"),
		}, nil
	}
	r := &Region{Name: "eu-west-1", Buckets: []Bucket{{Name: "uploads"}}}
	prices := &s3StoragePriceList{t: t}
	LoadS3RetainedStorage(context.Background(), r, c, prices)
	wantBytes := int64(3 << 29)
	storage := r.Buckets[0].IncompleteUploadStorage
	if pages != 2 || partCalls != 3 || prices.calls != 1 || storage.Bytes != wantBytes || storage.PricedBytes != wantBytes ||
		math.Abs(storage.MonthlyUSD-(0.031+0.5*0.018)) > 1e-10 || storage.Capped || storage.Incomplete {
		t.Fatalf("storage %+v, upload/part/price calls %d/%d/%d", storage, pages, partCalls, prices.calls)
	}
}

func TestS3RetainedMultipartEmptyOrDenied(t *testing.T) {
	for _, denied := range []bool{false, true} {
		t.Run(fmt.Sprintf("denied=%v", denied), func(t *testing.T) {
			partsCalls := 0
			c := s3StorageFixture{
				uploads: func(*s3.ListMultipartUploadsInput) *s3.ListMultipartUploadsOutput {
					out := &s3.ListMultipartUploadsOutput{}
					if denied {
						out.Uploads = []s3types.MultipartUpload{{Key: aws.String("object"), UploadId: aws.String("id")}}
					}
					return out
				},
				parts: func(*s3.ListPartsInput) (*s3.ListPartsOutput, error) {
					partsCalls++
					return nil, &smithy.GenericAPIError{Code: "AccessDenied"}
				},
			}
			r := &Region{Name: "eu-west-1", Buckets: []Bucket{{Name: "uploads"}}}
			prices := &s3StoragePriceList{t: t}
			LoadS3RetainedStorage(context.Background(), r, c, prices)
			if storage := r.Buckets[0].IncompleteUploadStorage; storage != (S3RetainedStorage{Incomplete: denied}) || prices.calls != 0 {
				t.Fatalf("storage %+v, price calls %d", storage, prices.calls)
			}
			if denied {
				if partsCalls != 1 || len(r.Skipped) != 1 || r.Skipped[0].What != "s3:ListMultipartUploadParts" || r.Skipped[0].Error != "AccessDenied" {
					t.Fatalf("parts calls %d, skips %+v", partsCalls, r.Skipped)
				}
			} else if partsCalls != 0 || len(r.Skipped) != 0 {
				t.Fatalf("parts calls %d, skips %+v", partsCalls, r.Skipped)
			}
		})
	}
}

func TestS3RetainedStorageListLimits(t *testing.T) {
	const gib = 1 << 30
	for _, more := range []bool{false, true} {
		t.Run(fmt.Sprintf("more=%v", more), func(t *testing.T) {
			uploads, parts, versions := 0, 0, 0
			c := s3StorageFixture{
				uploads: func(*s3.ListMultipartUploadsInput) *s3.ListMultipartUploadsOutput {
					uploads++
					return &s3.ListMultipartUploadsOutput{Uploads: []s3types.MultipartUpload{
						{Key: aws.String("upload"), UploadId: aws.String("id"), StorageClass: s3types.StorageClassStandard},
					}}
				},
				parts: func(in *s3.ListPartsInput) (*s3.ListPartsOutput, error) {
					if parts > 0 && aws.ToString(in.PartNumberMarker) != strconv.Itoa(parts) {
						t.Fatalf("wrong part marker: %v", in.PartNumberMarker)
					}
					parts++
					return &s3.ListPartsOutput{
						IsTruncated: aws.Bool(parts < 19 || more), NextPartNumberMarker: aws.String(strconv.Itoa(parts)),
						Parts: []s3types.Part{{Size: aws.Int64(gib)}},
					}, nil
				},
				versions: func(in *s3.ListObjectVersionsInput) *s3.ListObjectVersionsOutput {
					if versions > 0 && (aws.ToString(in.KeyMarker) != "one-key" || aws.ToString(in.VersionIdMarker) != strconv.Itoa(versions)) {
						t.Fatalf("wrong version markers: %v", in)
					}
					versions++
					return &s3.ListObjectVersionsOutput{
						IsTruncated: aws.Bool(versions < 20 || more), NextKeyMarker: aws.String("one-key"), NextVersionIdMarker: aws.String(strconv.Itoa(versions)),
						Versions: []s3types.ObjectVersion{{IsLatest: aws.Bool(false), Size: aws.Int64(gib), StorageClass: "STANDARD"}},
					}
				},
			}
			r := &Region{Name: "eu-west-1", Buckets: []Bucket{{Name: "both", Versioning: "Suspended"}}}
			prices := &s3StoragePriceList{t: t}
			LoadS3RetainedStorage(context.Background(), r, c, prices)
			bucket := r.Buckets[0]
			mpu, old := bucket.IncompleteUploadStorage, bucket.NoncurrentVersionStorage
			if uploads+parts != 20 || versions != 20 || prices.calls != 1 || mpu.Capped != more || old.Capped != more ||
				mpu.Bytes != 19*gib || old.Bytes != 20*gib || math.Abs(mpu.MonthlyUSD-19*0.031) > 1e-10 || math.Abs(old.MonthlyUSD-20*0.031) > 1e-10 {
				t.Fatalf("uploads %+v, versions %+v, calls %d/%d/%d/%d", mpu, old, uploads, parts, versions, prices.calls)
			}
		})
	}
}

func TestS3RetainedStorageOnlyNoncurrentVersions(t *testing.T) {
	const gib = 1 << 30
	c := s3StorageFixture{versions: func(in *s3.ListObjectVersionsInput) *s3.ListObjectVersionsOutput {
		if aws.ToString(in.Bucket) != "b-keep" {
			t.Fatal("only buckets keeping old versions should be listed")
		}
		return &s3.ListObjectVersionsOutput{
			Versions: []s3types.ObjectVersion{
				{Size: aws.Int64(100 * gib), IsLatest: aws.Bool(true), StorageClass: "STANDARD"},
				{Size: aws.Int64(2 * gib), IsLatest: aws.Bool(false), StorageClass: "STANDARD_IA"},
				{Size: aws.Int64(gib), IsLatest: aws.Bool(false), StorageClass: "STANDARD"},
				{Size: aws.Int64(3 * gib), IsLatest: aws.Bool(false), StorageClass: "INTELLIGENT_TIERING"},
			},
			DeleteMarkers: []s3types.DeleteMarkerEntry{{Key: aws.String("deleted-object"), IsLatest: aws.Bool(false)}},
		}
	}}
	ctx := context.Background()
	buckets, _ := LoadBuckets(ctx, &c, func(string) S3API { return &c }, nil)
	r := &Region{Name: "eu-west-1"}
	for _, b := range buckets {
		if b.Name == "b-expires" || b.Name == "b-keep" {
			b.AbortsMPU = true
			r.Buckets = append(r.Buckets, b)
		}
	}
	LoadS3RetainedStorage(ctx, r, c, &s3StoragePriceList{t: t})
	got := r.Buckets[1].NoncurrentVersionStorage
	if got.Bytes != 6*gib || got.PricedBytes != 3*gib || !got.Incomplete || got.Capped ||
		math.Abs(got.MonthlyUSD-(0.031+2*0.018)) > 1e-10 {
		t.Fatalf("noncurrent storage %+v", got)
	}
}

func TestS3RetainedStorageStandardVolumeTiers(t *testing.T) {
	const gib = 1 << 30
	c := s3StorageFixture{versions: func(*s3.ListObjectVersionsInput) *s3.ListObjectVersionsOutput {
		versions := make([]s3types.ObjectVersion, 60)
		for i := range versions {
			versions[i] = s3types.ObjectVersion{
				Size: aws.Int64(1000 * gib), IsLatest: aws.Bool(false), StorageClass: s3types.ObjectVersionStorageClassStandard,
			}
		}
		return &s3.ListObjectVersionsOutput{Versions: versions}
	}}
	for _, tc := range []struct {
		region string
		prices PricingAPI
		want   float64
	}{
		{"us-east-1", nil, 1371.20},
		{"eu-west-1", &s3StoragePriceList{t: t}, 1675.20},
	} {
		t.Run(tc.region, func(t *testing.T) {
			r := &Region{Name: tc.region, Buckets: []Bucket{{Name: "versions", Versioning: "Enabled", AbortsMPU: true}}}
			LoadS3RetainedStorage(t.Context(), r, c, tc.prices)
			got := r.Buckets[0].NoncurrentVersionStorage
			if got.PricedBytes != 60000*gib || got.Incomplete || math.Abs(got.MonthlyUSD-tc.want) > 0.00001 {
				t.Fatalf("storage %+v, want $%.2f", got, tc.want)
			}
		})
	}
}

func TestS3RetainedStorageUsesOnlyApplicableFallback(t *testing.T) {
	c := s3StorageFixture{versions: func(*s3.ListObjectVersionsInput) *s3.ListObjectVersionsOutput {
		return &s3.ListObjectVersionsOutput{Versions: []s3types.ObjectVersion{
			{Size: aws.Int64(1 << 30), IsLatest: aws.Bool(false), StorageClass: "STANDARD"},
			{Size: aws.Int64(1 << 30), IsLatest: aws.Bool(false), StorageClass: "STANDARD_IA"},
		}}
	}}
	for region, want := range map[string]float64{"us-east-1": costpricing.S3StandardGBMonth, "eu-west-1": 0} {
		t.Run(region, func(t *testing.T) {
			r := &Region{Name: region, Buckets: []Bucket{{Name: "versions", Versioning: "Enabled", AbortsMPU: true}}}
			LoadS3RetainedStorage(context.Background(), r, c, nil)
			if got := r.Buckets[0].NoncurrentVersionStorage; got.Bytes != 2<<30 || !got.Incomplete || got.MonthlyUSD != want {
				t.Fatalf("with unavailable price list, storage %+v, want $%v", got, want)
			}
		})
	}
}
