package inventory

import (
	"context"
	"sync"
)

// itemReaders is how many per-item reads (one bucket's settings, one table's
// description, one repository's images, ...) a loop runs at once. Regions
// are already scanned side by side, so this stays small; the SDK retries the
// odd throttled call.
const itemReaders = 8

// lbReaders is the same for the load balancer loops (target health,
// listeners and rules). One failed read there drops the region's load
// balancers, so they go slower and leave the client's retry budget room
// when ELB throttles.
const lbReaders = 4

// readItems calls read(i) for i = 0 .. n-1, at most limit at a time,
// starting them in that order, and waits for every read it started. It starts
// no more once ctx is done or a read returns false (for a loop whose first
// failed read ends it), and returns how many it started: the items from that
// index on were not read, and the caller handles them like a read that failed
// with ctx.Err(), without a call. A read writes only its own item's result;
// the caller then uses the results in item order, so output and skips keep
// the order of a loop that reads one item at a time.
//
// A panic in a read is raised again here, in the caller's goroutine, once the
// started reads are done: the lowest item's, the one a loop reading one item
// at a time would have hit first. So the caller's recover turns it into the
// same skip as before, and no reader goroutine can end the process.
func readItems(ctx context.Context, n, limit int, read func(i int) bool) int {
	var (
		wg     sync.WaitGroup
		mu     sync.Mutex
		halted bool // a read failed or panicked: start no more
		first  = -1 // the lowest item that panicked
		value  any  // its panic value
	)
	slots := make(chan struct{}, max(limit, 1))
	started := 0
	for ; started < n; started++ {
		select {
		case slots <- struct{}{}:
		case <-ctx.Done():
		}
		mu.Lock()
		stop := halted || ctx.Err() != nil
		mu.Unlock()
		if stop {
			break
		}
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			defer func() { <-slots }()
			defer func() {
				if v := recover(); v != nil {
					mu.Lock()
					defer mu.Unlock()
					halted = true
					if first < 0 || i < first {
						first, value = i, v
					}
				}
			}()
			if !read(i) {
				mu.Lock()
				halted = true
				mu.Unlock()
			}
		}(started)
	}
	wg.Wait()
	if first >= 0 {
		panic(value)
	}
	return started
}
