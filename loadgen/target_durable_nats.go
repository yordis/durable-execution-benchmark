package main

import (
	"context"
	"fmt"
	"strings"
)

// durableNATSTarget calls the durable-nats app over HTTP (durable-nats/). The app has the routes and semantics of
// the DBOS app, so it reuses dbosTarget's requests, async paths and result collection. It has no counter
// endpoint: A1 is not part of the test, and a request for it fails permanently.
type durableNATSTarget struct {
	*dbosTarget
}

func newDurableNATSTarget(ctx context.Context, c *Config) (*durableNATSTarget, error) {
	return &durableNATSTarget{&dbosTarget{http: newHTTPClient(), base: strings.TrimRight(c.DurableNATSURL, "/"), async: c.Async}}, nil
}

func (t *durableNATSTarget) Do(ctx context.Context, workload string, op *Op) error {
	if workload == A1 {
		return permanent("unsupported", errA1Unsupported)
	}
	return t.dbosTarget.Do(ctx, workload, op)
}

var errA1Unsupported = fmt.Errorf("A1 is not supported on durable-nats (no counter endpoint; WORKLOAD.md §2)")
