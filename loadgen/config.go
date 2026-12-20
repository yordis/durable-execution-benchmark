package main

import (
	"flag"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Config holds the flags of all subcommands. All rates and counts are per load-generator instance:
// the orchestrator divides the total by the number of instances.
type Config struct {
	System   string
	Workload string
	RunID    string
	Instance string
	Out      string
	Seed     int64

	// Load schedule (W1–W4 and A1): one measured phase per rate, after a warmup at the first rate.
	RatesRaw     string
	Rates        []float64
	Warmup       time.Duration
	Duration     time.Duration
	DurationsRaw string          // one length per measured phase (S3, S4); default: every phase Duration
	Durations    []time.Duration // parsed DurationsRaw; nil without it
	Settle       time.Duration   // unmeasured period at the start of every measured phase after the first
	Arrivals     string          // poisson | uniform

	MaxInflight     int
	AttemptTimeout  time.Duration
	RequestDeadline time.Duration
	Drain           time.Duration
	ReattachAfter   time.Duration // F2 client: cut an attempt after this long and re-issue it at once (0: off)
	ReattachMax     time.Duration // F2 client: the cut time doubles after every cut, up to this
	MaxBackoff      time.Duration
	RequestLog      bool          // write requests.csv.gz, one row per request
	Async           bool          // W1b, W4: submit the timed variant without waiting for the result (S3, S4, F1, F2)
	Collectors      int           // async: connections that collect the results (0: none)
	CollectWait     time.Duration // async: how long one collection call waits for a result before it asks again

	// Endpoints.
	RestateIngress      string
	RestateScope        string
	RestateConnections  int           // HTTP/2 connections per instance, used round-robin
	RestateKeepAlive    time.Duration // HTTP/2 ping after this long without a frame from the server (0: no pings)
	RestateKeepAliveTO  time.Duration // close the connection if the ping isn't answered within this long
	TemporalAddress     string
	TemporalNamespace   string
	TemporalConnections int
	TemporalKeepAlive   time.Duration // gRPC keepalive ping interval (0: SDK default, 30 s)
	TemporalKeepAliveTO time.Duration // gRPC keepalive ping timeout (0: SDK default, 15 s)
	DBOSURL             string
	DBOSAppDB           string
	DurableNATSURL      string

	// A1 (WORKLOAD.md §7).
	Entities    int
	HotKeys     int
	HotShare    float64
	AcksFiles   string // verify: comma-separated a1-acks.csv files
	Part        string // preload: "k/n" preloads the k-th of n slices of the entities
	Parallelism int    // preload and verify: concurrent requests

	In string // report, outcomes: comma-separated instance output directories

	// outcomes (asynchronous runs: S3, S4, F1, F2).
	Window  time.Duration // a request that hasn't completed this long after its scheduled time has failed
	SlowRaw string        // comma-separated thresholds; completions slower than each are counted

}

func newFlagSet(name string, c *Config) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ExitOnError)
	host, _ := os.Hostname()
	fs.StringVar(&c.System, "system", "", "restate | temporal | dbos | durable-nats")
	fs.StringVar(&c.Workload, "workload", "", strings.Join(workloads, " | "))
	fs.StringVar(&c.RunID, "run-id", time.Now().UTC().Format("20060102T150405"), "run identifier, part of every request ID")
	fs.StringVar(&c.Instance, "instance", envOr("POD_NAME", host), "load-generator instance name, part of every request ID")
	fs.StringVar(&c.Out, "out", "results", "output directory")
	fs.Int64Var(&c.Seed, "seed", 1, "seed for key choice and arrivals (the A1 hot set uses it too, so keep it equal on all instances)")

	fs.StringVar(&c.RatesRaw, "rate", "100", "W1–W4 and A1: requests/s of this instance; a comma-separated list runs one measured phase per rate")
	fs.DurationVar(&c.Warmup, "warmup", 30*time.Second, "warmup before the measured phases (excluded from results)")
	fs.DurationVar(&c.Duration, "duration", 60*time.Second, "duration of each measured phase")
	fs.StringVar(&c.DurationsRaw, "durations", "", "comma-separated duration of each measured phase, one per --rate value (default: --duration for every phase)")
	fs.DurationVar(&c.Settle, "settle", 0, "unmeasured period at the new rate before every measured phase after the first, recorded as its own phase (the first one's is the warmup)")
	fs.StringVar(&c.Arrivals, "arrivals", "poisson", "poisson | uniform")
	fs.IntVar(&c.MaxInflight, "max-inflight", 50000, "requests in flight before new ones are dropped (counted as dropped)")
	fs.DurationVar(&c.AttemptTimeout, "attempt-timeout", 60*time.Second, "timeout of one attempt")
	fs.DurationVar(&c.RequestDeadline, "request-deadline", 5*time.Minute, "a request is retried, with the same ID, until this long after its scheduled time")
	fs.DurationVar(&c.Drain, "drain", 5*time.Minute, "after the last phase, wait this long for requests in flight")
	fs.DurationVar(&c.ReattachAfter, "reattach-after", 0, "F2 client: cut an attempt still unanswered after this long and re-issue it at once with the same ID, which attaches to the request the system may already have accepted. Each further cut of the same request waits twice as long, up to --reattach-max, with ±10% jitter. Replaces --attempt-timeout; re-attaches are counted separately, not as failed attempts (0: off)")
	fs.DurationVar(&c.ReattachMax, "reattach-max", time.Minute, "F2 client: the longest wait before a cut (see --reattach-after)")
	fs.DurationVar(&c.MaxBackoff, "max-backoff", time.Second, "longest backoff between failed attempts (it starts at 50 ms and doubles)")
	fs.BoolVar(&c.RequestLog, "request-log", false, "also write requests.csv.gz: one row per request with its scheduled time, latency, attempts and result")
	fs.BoolVar(&c.Async, "async", false, "W1b or W4: submit each request as the workload's timed variant, a separate workflow that returns its start and end times with its result (timed W1b, the default for S3, S4, F1, F2; timed W4, the backup), without waiting for the result: Restate's send path, Temporal's workflow start, DBOS's start endpoint. A submission succeeds once the system has accepted it durably; its latency is the submission's. The collectors then fetch every result, of accepted requests and of those whose submission failed (WORKLOAD.md §3.5)")
	fs.IntVar(&c.Collectors, "collectors", 16, "--async: connections that collect the results of accepted submissions, oldest first (Restate: attach; Temporal: wait for the workflow result; DBOS: DBOS.getResult through the app). Completion time comes from the result's end time, so collecting late doesn't change it (0: don't collect)")
	fs.DurationVar(&c.CollectWait, "collect-wait", 30*time.Second, "--async: how long one collection call waits for a result; the collector asks again until the request has a result or its --window has passed")

	fs.StringVar(&c.RestateIngress, "restate-ingress", "http://localhost:8080", "Restate ingress URL")
	fs.StringVar(&c.RestateScope, "restate-scope", "", `W1–W4 on Restate: "" calls the unscoped service; "request" calls it in a scope derived from the request ID, one scope per request`)
	fs.IntVar(&c.RestateConnections, "restate-connections", 32, "Restate: HTTP/2 connections per instance (at least 1), used round-robin. Each opens through the ingress URL (the Kubernetes Service), which picks a pod per connection; a connection opens more only at the server's stream limit")
	fs.DurationVar(&c.RestateKeepAlive, "restate-keepalive", 30*time.Second, "Restate: ping a connection after this long without a frame from the server (0: no pings). The default is gRPC's, as in Temporal's SDK")
	fs.DurationVar(&c.RestateKeepAliveTO, "restate-keepalive-timeout", 15*time.Second, "Restate: close a connection whose ping isn't answered within this long; its requests fail and are retried on another connection")
	fs.StringVar(&c.TemporalAddress, "temporal-address", "localhost:7233", "Temporal frontend; dns:///<headless-service>:7233 spreads over all frontends")
	fs.StringVar(&c.TemporalNamespace, "temporal-namespace", "default", "Temporal namespace")
	fs.IntVar(&c.TemporalConnections, "temporal-connections", 4, "Temporal clients (gRPC connections) per instance, used round-robin")
	fs.DurationVar(&c.TemporalKeepAlive, "temporal-keepalive", 0, "Temporal: gRPC keepalive ping after this long without traffic from a frontend (0: SDK default, 30 s; gRPC's and the frontend's minimum is 10 s)")
	fs.DurationVar(&c.TemporalKeepAliveTO, "temporal-keepalive-timeout", 0, "Temporal: close a connection whose keepalive ping isn't answered within this long (0: SDK default, 15 s)")
	fs.StringVar(&c.DBOSURL, "dbos-url", "http://localhost:3000", "DBOS app URL (W1–W4 and A1)")
	fs.StringVar(&c.DBOSAppDB, "dbos-appdb", "postgresql://postgres:dbos@localhost:5432/bench", "DBOS app database (A1 preload and verify)")
	fs.StringVar(&c.DurableNATSURL, "durable-nats-url", "http://localhost:3000", "durable-nats app URL (W1–W4; A1 is not supported)")

	fs.IntVar(&c.Entities, "entities", 1_000_000, "A1: number of entities")
	fs.IntVar(&c.HotKeys, "hot-keys", 100, "A1: size of the hot set")
	fs.Float64Var(&c.HotShare, "hot-share", 0.2, "A1: share of requests on the hot set; 0: every key uniform")
	fs.StringVar(&c.AcksFiles, "acks", "", "verify: comma-separated a1-acks.csv files of all instances")
	fs.StringVar(&c.Part, "part", "0/1", "preload: k/n preloads the k-th of n slices of the entities")
	fs.IntVar(&c.Parallelism, "parallelism", 256, "preload and verify: concurrent requests")

	fs.StringVar(&c.In, "in", "", "report, outcomes: comma-separated output directories of all instances of one run (or pass them as arguments)")
	fs.DurationVar(&c.Window, "window", 30*time.Minute, "run --async and outcomes: a request not completed this long after its scheduled time has failed; the collectors wait for each result until then, and look once more")
	fs.StringVar(&c.SlowRaw, "slow", "5m,10m", "outcomes: count the completions slower than each of these")

	return fs
}

func (c *Config) validate(needWorkload bool) error {
	c.Rates = nil
	for _, f := range strings.Split(c.RatesRaw, ",") {
		r, err := strconv.ParseFloat(strings.TrimSpace(f), 64)
		if err != nil || r <= 0 {
			return fmt.Errorf("invalid rate %q", f)
		}
		c.Rates = append(c.Rates, r)
	}
	c.Durations = nil
	if strings.TrimSpace(c.DurationsRaw) != "" {
		for _, f := range strings.Split(c.DurationsRaw, ",") {
			d, err := time.ParseDuration(strings.TrimSpace(f))
			if err != nil || d <= 0 {
				return fmt.Errorf("invalid duration %q in --durations", f)
			}
			c.Durations = append(c.Durations, d)
		}
		want := len(c.Rates)
		if len(c.Durations) != want {
			return fmt.Errorf("--durations has %d values, want %d (one per measured phase)", len(c.Durations), want)
		}
	}
	if c.Settle < 0 {
		return fmt.Errorf("--settle must not be negative")
	}
	if !slices.Contains([]string{"restate", "temporal", "dbos", "durable-nats"}, c.System) {
		return fmt.Errorf("--system must be restate, temporal, dbos or durable-nats")
	}
	if c.System == "durable-nats" && c.Workload == A1 {
		return errA1Unsupported
	}
	if needWorkload && !slices.Contains(workloads, c.Workload) {
		return fmt.Errorf("--workload must be one of %s", strings.Join(workloads, ", "))
	}
	if c.Arrivals != "poisson" && c.Arrivals != "uniform" {
		return fmt.Errorf("--arrivals must be poisson or uniform")
	}
	if c.MaxBackoff <= 0 {
		return fmt.Errorf("--max-backoff must be positive")
	}
	if c.ReattachAfter < 0 {
		return fmt.Errorf("--reattach-after must not be negative")
	}
	if c.ReattachAfter > 0 && c.ReattachMax < c.ReattachAfter {
		return fmt.Errorf("--reattach-max (%s) must not be shorter than --reattach-after (%s)", c.ReattachMax, c.ReattachAfter)
	}
	if c.RestateConnections < 0 {
		return fmt.Errorf("--restate-connections must not be negative")
	}
	if c.Async && needWorkload && !slices.Contains(asyncWorkloads, c.Workload) {
		return fmt.Errorf("--async runs the workload's timed variant, which W1b and W4 have")
	}
	if c.RestateScope != "" && c.RestateScope != "request" {
		return fmt.Errorf(`--restate-scope must be "" or "request"`)
	}
	return nil
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}
