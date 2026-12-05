package inventory

// CostAnomalyDetection holds the monitor status and anomaly history visible to
// the scanned account's Cost Explorer credentials.
type CostAnomalyDetection struct {
	NoMonitors             bool // a complete, successful list found none
	WindowStart, WindowEnd string
	ReadNotes              []string
	Anomalies              []CostAnomaly
}

type CostAnomaly struct {
	ID, Start, End string
	ImpactUSD      float64
	RootCauses     []CostAnomalyCause
}

type CostAnomalyCause struct {
	Service, Region, UsageType, LinkedAccount string
}
