package inventory

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	s3types "github.com/aws/aws-sdk-go-v2/service/s3/types"
	"github.com/aws/smithy-go"

	"github.com/ThePun1sh3R/costhound/internal/pricing"
)

// S3StorageListLimit is the list request budget per bucket for each check.
const S3StorageListLimit = 20

// S3RetainedStorage records bytes read and the cost of the bytes with a known rate.
type S3RetainedStorage struct {
	Bytes, PricedBytes, PricedStandardBytes int64
	MonthlyUSD                              float64
	Capped, Incomplete                      bool
}

type s3StorageAPI interface {
	ListMultipartUploads(context.Context, *s3.ListMultipartUploadsInput, ...func(*s3.Options)) (*s3.ListMultipartUploadsOutput, error)
	s3.ListPartsAPIClient
	ListObjectVersions(context.Context, *s3.ListObjectVersionsInput, ...func(*s3.Options)) (*s3.ListObjectVersionsOutput, error)
}

// LoadS3RetainedStorage reads object sizes only for the buckets flagged by
// either lifecycle check, then looks up prices once for the region.
func LoadS3RetainedStorage(ctx context.Context, r *Region, c s3StorageAPI, prices PricingAPI, now time.Time) {
	type measurement struct {
		listing s3StorageListing
		result  *S3RetainedStorage
	}
	var measurements []measurement
	meters := map[string]string{}
	read := func(listing s3StorageListing, result *S3RetainedStorage, action string, err error) {
		if err != nil {
			// Error text from ListParts can contain the object key.
			var api smithy.APIError
			message := "could not read S3 storage listing"
			if errors.As(err, &api) {
				message = api.ErrorCode()
			}
			r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: action, Error: message})
			*result = S3RetainedStorage{Incomplete: true}
			return
		}
		measurements = append(measurements, measurement{listing, result})
		for class := range listing.byClass {
			if meter := pricing.S3StorageUsageType(class); meter != "" {
				meters[class] = meter
			}
		}
	}
	// The listings run itemReaders buckets at a time; the results are used
	// below in bucket order.
	type bucketListings struct {
		uploads, versions       s3StorageListing
		uploadsAction           string
		uploadsErr, versionsErr error
	}
	got := make([]bucketListings, len(r.Buckets))
	started := readItems(ctx, len(r.Buckets), itemReaders, func(i int) bool {
		b, g := &r.Buckets[i], &got[i]
		if b.RegionUnknown {
			return true
		}
		if !b.AbortsMPU {
			g.uploads, g.uploadsAction, g.uploadsErr = readS3MultipartStorage(ctx, c, b.Name, now.Add(-7*24*time.Hour))
		}
		if b.KeepsNoncurrentVersions() {
			// S3 rounds the expiration date up to midnight UTC.
			cutoff := now.UTC().Truncate(24*time.Hour).AddDate(0, 0, -30)
			g.versions, g.versionsErr = readS3NoncurrentStorage(ctx, c, b.Name, cutoff)
		}
		return true
	})
	for i := started; i < len(got); i++ { // not reached: the scan ran out of time
		got[i].uploadsAction, got[i].uploadsErr, got[i].versionsErr = "s3:ListBucketMultipartUploads", ctx.Err(), ctx.Err()
	}
	for i := range r.Buckets {
		b, g := &r.Buckets[i], got[i]
		if b.RegionUnknown {
			b.IncompleteUploadStorage.Incomplete = true
			b.NoncurrentVersionStorage.Incomplete = true
			continue
		}
		if !b.AbortsMPU {
			read(g.uploads, &b.IncompleteUploadStorage, g.uploadsAction, g.uploadsErr)
		}
		if b.KeepsNoncurrentVersions() {
			read(g.versions, &b.NoncurrentVersionStorage, "s3:ListBucketVersions", g.versionsErr)
		}
	}
	rates, err := loadS3StorageRates(ctx, prices, r.Name, meters)
	if err != nil {
		r.Skipped = append(r.Skipped, Skip{Region: r.Name, What: "pricing:GetProducts", Error: ShortError(err)})
	}
	for _, m := range measurements {
		*m.result = m.listing.price(rates)
	}
}

type s3StorageListing struct {
	byClass            map[string]int64
	capped, incomplete bool
}

func (l *s3StorageListing) add(class string, size *int64) {
	if size == nil || *size < 0 {
		l.incomplete = true
		return
	}
	if *size == 0 {
		return
	}
	if l.byClass == nil {
		l.byClass = map[string]int64{}
	}
	l.byClass[class] += *size
}

func (l s3StorageListing) price(rates s3StorageRates) S3RetainedStorage {
	result := S3RetainedStorage{Capped: l.capped, Incomplete: l.incomplete}
	classes := make([]string, 0, len(l.byClass))
	for class := range l.byClass {
		classes = append(classes, class)
	}
	slices.Sort(classes)
	for _, class := range classes {
		bytes := l.byClass[class]
		result.Bytes += bytes
		if class == "STANDARD" && len(rates.standard) > 0 {
			result.PricedBytes += bytes
			result.PricedStandardBytes = bytes
			result.MonthlyUSD += s3StandardMonthly(float64(bytes), rates.standard)
		} else if rate := rates.other[class]; rate > 0 {
			result.PricedBytes += bytes
			result.MonthlyUSD += float64(bytes) / (1 << 30) * rate
		}
	}
	result.Incomplete = result.Incomplete || result.PricedBytes < result.Bytes
	return result
}

// Each list operation is one request, including failures and throttling.
func s3ListWithoutRetries(o *s3.Options) { o.Retryer = aws.NopRetryer{} }

var errS3ListingMarker = errors.New("S3 returned an invalid continuation marker")

func readS3MultipartStorage(ctx context.Context, c s3StorageAPI, name string, cutoff time.Time) (s3StorageListing, string, error) {
	var listing s3StorageListing
	bucket := aws.String(name)
	uploads := &s3.ListMultipartUploadsInput{Bucket: bucket}
	remaining := S3StorageListLimit
	for remaining > 0 {
		page, err := c.ListMultipartUploads(ctx, uploads, s3ListWithoutRetries)
		remaining--
		if err != nil {
			return listing, "s3:ListBucketMultipartUploads", err
		}
		for _, upload := range page.Uploads {
			if upload.Initiated == nil || upload.Initiated.IsZero() {
				listing.incomplete = true
				continue
			}
			if upload.Initiated.After(cutoff) {
				continue
			}
			if err := listing.readParts(ctx, c, bucket, upload, &remaining); err != nil {
				return listing, "s3:ListMultipartUploadParts", err
			}
			if listing.capped {
				return listing, "", nil
			}
		}
		if !aws.ToBool(page.IsTruncated) {
			return listing, "", nil
		}
		if !advanceS3Markers(&uploads.KeyMarker, &uploads.UploadIdMarker, page.NextKeyMarker, page.NextUploadIdMarker) {
			return listing, "s3:ListBucketMultipartUploads", errS3ListingMarker
		}
	}
	listing.capped = true
	return listing, "", nil
}

func (l *s3StorageListing) readParts(ctx context.Context, c s3.ListPartsAPIClient, bucket *string, upload s3types.MultipartUpload, remaining *int) error {
	in := &s3.ListPartsInput{Bucket: bucket, Key: upload.Key, UploadId: upload.UploadId}
	for *remaining > 0 {
		page, err := c.ListParts(ctx, in, s3ListWithoutRetries)
		*remaining -= 1
		if err != nil {
			return err
		}
		class := page.StorageClass
		if class == "" {
			class = upload.StorageClass
		}
		// Glacier Flexible Retrieval and Deep Archive parts are billed as
		// Standard storage while the multipart upload is incomplete.
		if class == s3types.StorageClassGlacier || class == s3types.StorageClassDeepArchive {
			class = s3types.StorageClassStandard
		}
		for _, part := range page.Parts {
			l.add(string(class), part.Size)
		}
		if !aws.ToBool(page.IsTruncated) {
			return nil
		}
		if aws.ToString(page.NextPartNumberMarker) == "" || aws.ToString(page.NextPartNumberMarker) == aws.ToString(in.PartNumberMarker) {
			return errS3ListingMarker
		}
		in.PartNumberMarker = page.NextPartNumberMarker
	}
	l.capped = true
	return nil
}

func readS3NoncurrentStorage(ctx context.Context, c s3StorageAPI, name string, cutoff time.Time) (s3StorageListing, error) {
	var listing s3StorageListing
	var key string
	var newer int
	var successor time.Time
	type event struct {
		key      string
		modified time.Time
		version  *s3types.ObjectVersion
	}
	in := &s3.ListObjectVersionsInput{Bucket: aws.String(name)}
	for range S3StorageListLimit {
		page, err := c.ListObjectVersions(ctx, in, s3ListWithoutRetries)
		if err != nil {
			return listing, err
		}
		// S3 lists each key newest first, but returns versions and delete
		// markers in separate slices. Either can make a version noncurrent.
		events := make([]event, 0, len(page.Versions)+len(page.DeleteMarkers))
		unknown := map[string]bool{}
		add := func(k *string, modified *time.Time, v *s3types.ObjectVersion) {
			if k == nil || modified == nil || modified.IsZero() {
				listing.incomplete = true
				unknown[aws.ToString(k)] = true
				return
			}
			events = append(events, event{*k, *modified, v})
		}
		for i := range page.Versions {
			v := &page.Versions[i]
			add(v.Key, v.LastModified, v)
		}
		for _, marker := range page.DeleteMarkers {
			add(marker.Key, marker.LastModified, nil)
		}
		slices.SortStableFunc(events, func(a, b event) int {
			if a.key != b.key {
				return cmp.Compare(a.key, b.key)
			}
			return b.modified.Compare(a.modified)
		})
		for _, e := range events {
			if e.key != key {
				key, newer, successor = e.key, 0, time.Time{}
			}
			if v := e.version; v != nil {
				if v.IsLatest == nil {
					listing.incomplete = true
				} else if !*v.IsLatest {
					if newer >= 3 && !unknown[key] && !successor.IsZero() && successor.Before(cutoff) {
						listing.add(string(v.StorageClass), v.Size)
					}
					newer++
				}
			}
			successor = e.modified
		}
		if !aws.ToBool(page.IsTruncated) {
			return listing, nil
		}
		if !advanceS3Markers(&in.KeyMarker, &in.VersionIdMarker, page.NextKeyMarker, page.NextVersionIdMarker) {
			return listing, errS3ListingMarker
		}
	}
	listing.capped = true
	return listing, nil
}

func advanceS3Markers(key, id **string, nextKey, nextID *string) bool {
	if aws.ToString(nextKey) == "" || (aws.ToString(nextKey) == aws.ToString(*key) && aws.ToString(nextID) == aws.ToString(*id)) {
		return false
	}
	*key, *id = nextKey, nextID
	return true
}

type s3StorageRates struct {
	standard []s3StandardTier
	other    map[string]float64
}

func loadS3StorageRates(ctx context.Context, c PricingAPI, region string, meters map[string]string) (s3StorageRates, error) {
	rates := s3StorageRates{other: map[string]float64{}}
	if len(meters) == 0 {
		return rates, nil
	}
	var err error
	if c != nil {
		conflicts := map[string]bool{}
		err = eachPriceProduct(ctx, c, "AmazonS3", map[string]string{"regionCode": region, "productFamily": "Storage"}, func(raw string) {
			var product priceProduct
			if json.Unmarshal([]byte(raw), &product) != nil {
				return
			}
			usage := product.Product.Attributes["usagetype"]
			for class, meter := range meters {
				if usage != meter && !strings.HasSuffix(usage, "-"+meter) {
					continue
				}
				if class == "STANDARD" {
					rates.standard = appendS3StandardTiers(rates.standard, product)
					continue
				}
				for _, term := range product.Terms.OnDemand {
					for _, dimension := range term.PriceDimensions {
						begin, beginErr := strconv.ParseFloat(dimension.BeginRange, 64)
						usd, usdErr := strconv.ParseFloat(dimension.PricePerUnit["USD"], 64)
						if dimension.Unit != "GB-Mo" || beginErr != nil || begin != 0 || usdErr != nil || !(usd > 0) || math.IsInf(usd, 0) {
							continue
						}
						if old := rates.other[class]; old != 0 && old != usd {
							conflicts[class] = true
						}
						rates.other[class] = usd
					}
				}
			}
		})
		for class := range conflicts {
			delete(rates.other, class)
		}
		if err != nil {
			rates = s3StorageRates{}
		} else {
			rates.standard = completeS3StandardTiers(rates.standard)
		}
	}
	if region == "us-east-1" && meters["STANDARD"] != "" && len(rates.standard) == 0 {
		rates.standard = s3StandardUSEast1
	}
	return rates, err
}
