package main

import (
	"context"
	"encoding/csv"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	enumspb "go.temporal.io/api/enums/v1"
	"go.temporal.io/sdk/client"
)

// ---------------------------------------------------------------------------------------------
// preload: A1's 1M entities, all counters 0 (not timed).

func parsePart(s string) (int, int, error) {
	var k, n int
	if _, err := fmt.Sscanf(s, "%d/%d", &k, &n); err != nil || n < 1 || k < 0 || k >= n {
		return 0, 0, fmt.Errorf("--part must be k/n with 0 <= k < n, got %q", s)
	}
	return k, n, nil
}

func preload(ctx context.Context, c *Config) error {
	if c.System == "durable-nats" {
		return errA1Unsupported
	}
	k, n, err := parsePart(c.Part)
	if err != nil {
		return err
	}
	lo, hi := c.Entities*k/n, c.Entities*(k+1)/n
	fmt.Printf("preloading entities e-%d … e-%d on %s\n", lo, hi-1, c.System)
	start := time.Now()

	if c.System == "dbos" {
		conn, err := pgx.Connect(ctx, c.DBOSAppDB)
		if err != nil {
			return err
		}
		defer conn.Close(ctx)
		const batch = 50_000
		for a := lo; a < hi; a += batch {
			b := min(a+batch, hi) - 1
			if _, err := conn.Exec(ctx, `INSERT INTO entity (id, vals)
				SELECT 'e-' || g, array_fill(0::bigint, ARRAY[10]) FROM generate_series($1::int, $2::int) g
				ON CONFLICT (id) DO NOTHING`, a, b); err != nil {
				return err
			}
		}
		fmt.Printf("done: %d entities in %s\n", hi-lo, time.Since(start).Round(time.Second))
		return nil
	}

	var do func(ctx context.Context, i int) error
	switch c.System {
	case "restate":
		hc, ingress := newHTTPClient(), strings.TrimRight(c.RestateIngress, "/")
		zeros := make([]int64, 10)
		do = func(ctx context.Context, i int) error {
			e := entityID(i)
			_, err := post(ctx, hc, ingress+"/Counter/"+url.PathEscape(e)+"/init", zeros, "preload-"+e)
			return err
		}
	case "temporal":
		clients, err := dialTemporal(c)
		if err != nil {
			return err
		}
		defer func() {
			for _, x := range clients {
				x.Close()
			}
		}()
		do = func(ctx context.Context, i int) error {
			_, err := clients[i%len(clients)].ExecuteWorkflow(ctx, client.StartWorkflowOptions{
				ID: entityID(i), TaskQueue: tqEntities,
				WorkflowIDConflictPolicy: enumspb.WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING,
			}, "entity", entityInit())
			return temporalError(err)
		}
	}
	done := parallel(ctx, c.Parallelism, lo, hi, func(ctx context.Context, i int) error {
		return withRetries(ctx, func(ctx context.Context) error { return do(ctx, i) })
	})
	if done.err != nil {
		return done.err
	}
	fmt.Printf("done: %d entities in %s\n", hi-lo, time.Since(start).Round(time.Second))
	return nil
}

type parallelResult struct{ err error }

// parallel runs fn for every i in [lo, hi) on `workers` goroutines, printing progress every 10 s, and
// stops at the first error.
func parallel(ctx context.Context, workers, lo, hi int, fn func(ctx context.Context, i int) error) parallelResult {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var next, finished atomic.Int64
	next.Store(int64(lo))
	var once sync.Once
	var firstErr error
	var wg sync.WaitGroup
	tick := time.NewTicker(10 * time.Second)
	defer tick.Stop()
	go func() {
		for range tick.C {
			fmt.Printf("  %d / %d\n", finished.Load(), hi-lo)
		}
	}()
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				i := int(next.Add(1) - 1)
				if i >= hi || ctx.Err() != nil {
					return
				}
				if err := fn(ctx, i); err != nil {
					once.Do(func() { firstErr = fmt.Errorf("item %d: %w", i, err); cancel() })
					return
				}
				finished.Add(1)
			}
		}()
	}
	wg.Wait()
	return parallelResult{firstErr}
}

// withRetries retries retryable errors for up to 5 minutes (preload and verify are not timed).
func withRetries(ctx context.Context, fn func(ctx context.Context) error) error {
	deadline := time.Now().Add(5 * time.Minute)
	backoff := 100 * time.Millisecond
	for {
		actx, cancel := context.WithTimeout(ctx, 60*time.Second)
		err := fn(actx)
		oe := (*OpError)(nil)
		if err != nil {
			oe = classify(actx, err)
		}
		cancel()
		if oe == nil {
			return nil
		}
		if !oe.Retryable || time.Now().Add(backoff).After(deadline) || ctx.Err() != nil {
			return oe
		}
		time.Sleep(backoff)
		backoff = min(2*backoff, 2*time.Second)
	}
}

// ---------------------------------------------------------------------------------------------
// verify: every counter equals its preloaded value (0) plus the sum of acknowledged deltas. Failed
// requests may or may not have applied, so a counter may exceed that by at most their deltas.

type counterExpect struct{ acked, unknown int64 }

func readAcks(files string) (map[string]*[10]counterExpect, error) {
	exp := map[string]*[10]counterExpect{}
	for _, path := range strings.Split(files, ",") {
		f, err := os.Open(strings.TrimSpace(path))
		if err != nil {
			return nil, err
		}
		rows, err := csv.NewReader(f).ReadAll()
		f.Close()
		if err != nil {
			return nil, fmt.Errorf("%s: %w", path, err)
		}
		for _, r := range rows[1:] {
			idx, _ := strconv.Atoi(r[1])
			a, _ := strconv.ParseInt(r[2], 10, 64)
			u, _ := strconv.ParseInt(r[3], 10, 64)
			v := exp[r[0]]
			if v == nil {
				v = &[10]counterExpect{}
				exp[r[0]] = v
			}
			v[idx].acked += a
			v[idx].unknown += u
		}
	}
	return exp, nil
}

type verifyResult struct {
	System        string   `json:"system"`
	Entities      int      `json:"entities_checked"`
	Counters      int      `json:"counters_checked"`
	Exact         int      `json:"exact"`
	WithinUnknown int      `json:"within_unknown"` // above the acknowledged sum by no more than the failed requests' deltas
	Mismatches    int      `json:"mismatches"`
	Examples      []string `json:"mismatch_examples,omitempty"`
	OK            bool     `json:"ok"`
}

func verify(ctx context.Context, c *Config) error {
	if c.System == "durable-nats" {
		return errA1Unsupported
	}
	if c.AcksFiles == "" {
		return fmt.Errorf("--acks is required")
	}
	exp, err := readAcks(c.AcksFiles)
	if err != nil {
		return err
	}
	entities := slices.Sorted(func(yield func(string) bool) {
		for e := range exp {
			if !yield(e) {
				return
			}
		}
	})
	fmt.Printf("verifying %d entities on %s\n", len(entities), c.System)
	actual, err := readCounters(ctx, c, entities)
	if err != nil {
		return err
	}
	res := verifyResult{System: c.System, Entities: len(entities)}
	for _, e := range entities {
		got := actual[e]
		for i := 0; i < 10; i++ {
			res.Counters++
			x := exp[e][i]
			d := got[i] - x.acked
			switch {
			case d == 0:
				res.Exact++
			case d > 0 && d <= x.unknown:
				res.WithinUnknown++
			default:
				res.Mismatches++
				if len(res.Examples) < 20 {
					res.Examples = append(res.Examples, fmt.Sprintf("%s[%d]: got %d, acknowledged %d, unknown %d", e, i, got[i], x.acked, x.unknown))
				}
			}
		}
	}
	res.OK = res.Mismatches == 0
	if err := os.MkdirAll(c.Out, 0o755); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(res, "", "  ")
	if err := os.WriteFile(filepath.Join(c.Out, "verify.json"), append(b, '\n'), 0o644); err != nil {
		return err
	}
	fmt.Println(string(b))
	if !res.OK {
		return fmt.Errorf("%d counters don't match", res.Mismatches)
	}
	return nil
}

// readCounters reads the 10 counters of each entity from the system.
func readCounters(ctx context.Context, c *Config, entities []string) (map[string][10]int64, error) {
	out := make(map[string][10]int64, len(entities))
	var mu sync.Mutex
	set := func(e string, vals []int64) error {
		if len(vals) != 10 {
			return fmt.Errorf("%s: %d counters", e, len(vals))
		}
		mu.Lock()
		out[e] = [10]int64(vals)
		mu.Unlock()
		return nil
	}

	switch c.System {
	case "dbos":
		conn, err := pgx.Connect(ctx, c.DBOSAppDB)
		if err != nil {
			return nil, err
		}
		defer conn.Close(ctx)
		for a := 0; a < len(entities); a += 10_000 {
			rows, err := conn.Query(ctx, `SELECT id, vals FROM entity WHERE id = ANY($1)`, entities[a:min(a+10_000, len(entities))])
			if err != nil {
				return nil, err
			}
			for rows.Next() {
				var e string
				var vals []int64
				if err := rows.Scan(&e, &vals); err != nil {
					return nil, err
				}
				if err := set(e, vals); err != nil {
					return nil, err
				}
			}
			if rows.Err() != nil {
				return nil, rows.Err()
			}
		}
		return out, nil

	case "restate":
		hc, ingress := newHTTPClient(), strings.TrimRight(c.RestateIngress, "/")
		r := parallel(ctx, c.Parallelism, 0, len(entities), func(ctx context.Context, i int) error {
			return withRetries(ctx, func(ctx context.Context) error {
				body, err := post(ctx, hc, ingress+"/Counter/"+url.PathEscape(entities[i])+"/get", nil, "")
				if err != nil {
					return err
				}
				var vals []int64
				if err := json.Unmarshal(body, &vals); err != nil {
					return permanent("bad_result", err)
				}
				return set(entities[i], vals)
			})
		})
		return out, r.err

	case "temporal":
		clients, err := dialTemporal(c)
		if err != nil {
			return nil, err
		}
		defer func() {
			for _, x := range clients {
				x.Close()
			}
		}()
		r := parallel(ctx, c.Parallelism, 0, len(entities), func(ctx context.Context, i int) error {
			return withRetries(ctx, func(ctx context.Context) error {
				v, err := clients[i%len(clients)].QueryWorkflow(ctx, entities[i], "", "vals")
				if err != nil {
					return temporalError(err)
				}
				var vals []int64
				if err := v.Get(&vals); err != nil {
					return permanent("bad_result", err)
				}
				return set(entities[i], vals)
			})
		})
		return out, r.err
	}
	return nil, fmt.Errorf("unknown system %q", c.System)
}
