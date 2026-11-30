// Command costhound finds the waste on an AWS, Azure or Google Cloud bill,
// prices it from the cloud's own price list, and writes the fixes. The code
// is in internal/cli and the packages beside it.
package main

import "github.com/ThePun1sh3R/costhound/internal/cli"

// version is set at build time: -ldflags "-X main.version=v0.1.0".
var version = "dev"

func main() {
	cli.Main(version)
}
