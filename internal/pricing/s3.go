package pricing

// S3StorageUsageType gives the Price List storage meter for a class. A
// listing cannot tell which access tier an Intelligent-Tiering version uses.
func S3StorageUsageType(class string) string {
	switch class {
	case "STANDARD":
		return "TimedStorage-ByteHrs"
	case "STANDARD_IA":
		return "TimedStorage-SIA-ByteHrs"
	case "ONEZONE_IA":
		return "TimedStorage-ZIA-ByteHrs"
	case "REDUCED_REDUNDANCY":
		return "TimedStorage-RRS-ByteHrs"
	case "GLACIER_IR":
		return "TimedStorage-GIR-ByteHrs"
	case "GLACIER":
		return "TimedStorage-GlacierByteHrs"
	case "DEEP_ARCHIVE":
		return "TimedStorage-GDA-ByteHrs"
	default:
		return ""
	}
}
