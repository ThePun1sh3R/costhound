package pricing

// Lambda's us-east-1 On-Demand rates, the first tier (AWS's public offer file
// AWSLambda, publication 2026-11-18): per GB-second of duration (x86_64 up to
// 6 billion a month, arm64 up to 7.5 billion). Used by free lambda-x86 and
// by Pro lambda-errors / lambda-timeouts.
const (
	LambdaGBSecondX86 = 0.0000166667
	LambdaGBSecondArm = 0.0000133334
)
