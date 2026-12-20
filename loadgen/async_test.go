package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"go.temporal.io/sdk/client"
)

// recorder is a stub HTTP server that records the paths and idempotency keys it receives.
type recorder struct {
	mu    sync.Mutex
	paths []string
	keys  []string
	code  int
	body  string
}

func (r *recorder) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	r.paths = append(r.paths, req.URL.Path)
	r.keys = append(r.keys, req.Header.Get("idempotency-key"))
	r.mu.Unlock()
	w.WriteHeader(r.code)
	_, _ = w.Write([]byte(r.body))
}

func TestRestateAsyncPaths(t *testing.T) {
	rec := &recorder{code: http.StatusAccepted, body: `{"invocationId":"inv_1","status":"Accepted"}`}
	srv := newH2CServer(t, rec, nil) // the Restate client speaks HTTP/2 without TLS
	h := sha256.Sum256([]byte("req-1"))
	scope := hex.EncodeToString(h[:16])
	cases := []struct {
		scoped   bool
		workload string
		want     string
	}{
		{false, W4, "/W/fanoutRemoteTimed/send"},
		{true, W4, "/restate/scope/" + scope + "/send/W/fanoutRemoteTimed"},
		{false, W1b, "/W/seqTimed/send"},
		{true, W1b, "/restate/scope/" + scope + "/send/W/seqTimed"},
	}
	for _, c := range cases {
		mode := ""
		if c.scoped {
			mode = "request"
		}
		tg := newRestateTarget(&Config{RestateIngress: srv.URL, RestateScope: mode, Async: true})
		// The send's body isn't the handler's result, so no result check may fail it.
		if err := tg.Do(context.Background(), c.workload, &Op{ID: "req-1", N: 3}); err != nil {
			t.Fatalf("%s scoped=%v: %v", c.workload, c.scoped, err)
		}
		rec.mu.Lock()
		got, key := rec.paths[len(rec.paths)-1], rec.keys[len(rec.keys)-1]
		rec.mu.Unlock()
		if got != c.want || key != "req-1" {
			t.Errorf("%s scoped=%v: path %q key %q, want %q key req-1", c.workload, c.scoped, got, key, c.want)
		}
	}
	// Other workloads aren't submitted asynchronously.
	tg := newRestateTarget(&Config{RestateIngress: srv.URL, Async: true})
	if oe := classify(context.Background(), tg.Do(context.Background(), W1a, &Op{ID: "req-1", N: 1})); oe == nil || oe.Retryable {
		t.Errorf("async W1a: got %v, want a permanent error", oe)
	}
	// Synchronous calls keep W4's path.
	tg = newRestateTarget(&Config{RestateIngress: srv.URL, RestateScope: "request"})
	_ = tg.Do(context.Background(), W4, &Op{ID: "req-1"})
	if got := rec.paths[len(rec.paths)-1]; got != "/restate/scope/"+scope+"/call/W/fanoutRemote" {
		t.Errorf("sync scoped path %q", got)
	}
}

func TestDBOSAsyncPaths(t *testing.T) {
	rec := &recorder{code: http.StatusAccepted, body: `{"workflowID":"req-2"}`}
	srv := httptest.NewServer(rec)
	defer srv.Close()
	tg, err := newDBOSTarget(context.Background(), &Config{DBOSURL: srv.URL, Workload: W4, Async: true})
	if err != nil {
		t.Fatal(err)
	}
	for workload, want := range map[string]string{W4: "/w/fanoutRemoteTimed/start", W1b: "/w/seqTimed/10/start"} {
		if err := tg.Do(context.Background(), workload, &Op{ID: "req-2", N: 10}); err != nil {
			t.Fatal(err)
		}
		rec.mu.Lock()
		got := rec.paths[len(rec.paths)-1]
		rec.mu.Unlock()
		if got != want {
			t.Errorf("%s: path %q, want %q", workload, got, want)
		}
	}
	if oe := classify(context.Background(), tg.Do(context.Background(), W1a, &Op{ID: "req-2", N: 1})); oe == nil || oe.Retryable {
		t.Errorf("async W1a: got %v, want a permanent error", oe)
	}
	// A server error is retried, as for synchronous requests.
	rec.code = http.StatusInternalServerError
	err = tg.Do(context.Background(), W4, &Op{ID: "req-2"})
	if oe := classify(context.Background(), err); oe == nil || !oe.Retryable || oe.Cause != "http_500" {
		t.Errorf("500: got %v", err)
	}
}

// fakeTemporal implements client.Client by embedding the interface; only ExecuteWorkflow is used.
type fakeTemporal struct {
	client.Client
	starts []string
}

type fakeRun struct{ client.WorkflowRun }

func (f *fakeTemporal) ExecuteWorkflow(_ context.Context, o client.StartWorkflowOptions, wf any, _ ...any) (client.WorkflowRun, error) {
	f.starts = append(f.starts, o.ID+" "+wf.(string))
	return fakeRun{}, nil // Get would panic: an async request must not wait for the result
}

func TestTemporalAsyncStartsWithoutWaiting(t *testing.T) {
	fc := &fakeTemporal{}
	tg := &temporalTarget{clients: []client.Client{fc}, async: true}
	for workload, wf := range map[string]string{W4: "fanoutRemoteTimed", W1b: "seqTimed"} {
		if err := tg.Do(context.Background(), workload, &Op{ID: "req-3", N: 10}); err != nil {
			t.Fatal(err)
		}
		if got := fc.starts[len(fc.starts)-1]; got != "req-3 "+wf {
			t.Errorf("%s: started %q, want %q", workload, got, "req-3 "+wf)
		}
	}
	if oe := classify(context.Background(), tg.Do(context.Background(), W1a, &Op{ID: "req-3", N: 1})); oe == nil || oe.Retryable {
		t.Errorf("async W1a: got %v, want a permanent error", oe)
	}
}

func TestAsyncValidation(t *testing.T) {
	c := &Config{System: "restate", Workload: A1, RatesRaw: "1", Arrivals: "poisson", MaxBackoff: 1, Async: true}
	for _, w := range []string{A1, W1a, W3a} {
		c.Workload = w
		if err := c.validate(true); err == nil {
			t.Errorf("--async with %s must be rejected", w)
		}
	}
	for _, w := range []string{W1b, W4} {
		c.Workload = w
		if err := c.validate(true); err != nil {
			t.Errorf("--async with %s: %v", w, err)
		}
	}
}

func TestDurableNATSTarget(t *testing.T) {
	rec := &recorder{code: http.StatusAccepted, body: `{"workflowID":"req-3"}`}
	srv := httptest.NewServer(rec)
	defer srv.Close()
	tg, err := newDurableNATSTarget(context.Background(), &Config{DurableNATSURL: srv.URL + "/", Workload: W4, Async: true})
	if err != nil {
		t.Fatal(err)
	}
	// The async paths are the DBOS app's.
	for workload, want := range map[string]string{W4: "/w/fanoutRemoteTimed/start", W1b: "/w/seqTimed/10/start"} {
		if err := tg.Do(context.Background(), workload, &Op{ID: "req-3", N: 10}); err != nil {
			t.Fatal(err)
		}
		rec.mu.Lock()
		got := rec.paths[len(rec.paths)-1]
		rec.mu.Unlock()
		if got != want {
			t.Errorf("%s: path %q, want %q", workload, got, want)
		}
	}
	// A1 is unsupported: a permanent error, and no request reaches the app.
	rec.mu.Lock()
	n := len(rec.paths)
	rec.mu.Unlock()
	oe := classify(context.Background(), tg.Do(context.Background(), A1, &Op{ID: "req-3", Entity: "e-1"}))
	if oe == nil || oe.Retryable {
		t.Fatalf("A1: got %v, want a permanent error", oe)
	}
	rec.mu.Lock()
	defer rec.mu.Unlock()
	if len(rec.paths) != n {
		t.Errorf("A1 sent a request: %v", rec.paths[n:])
	}
}

func TestDurableNATSConfig(t *testing.T) {
	c := &Config{System: "durable-nats", Workload: A1, RatesRaw: "100", Warmup: time.Second, Duration: time.Second,
		Arrivals: "poisson", MaxBackoff: time.Second}
	if err := c.validate(true); err == nil {
		t.Error("A1 on durable-nats passed validation")
	}
	c.Workload = W1a
	if err := c.validate(true); err != nil {
		t.Errorf("W1a on durable-nats: %v", err)
	}
	if err := preload(context.Background(), c); err == nil {
		t.Error("preload on durable-nats succeeded")
	}
}
