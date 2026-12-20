// Command loadgen drives the benchmark workloads of WORKLOAD.md against Restate, Temporal, DBOS or durable-nats.
//
//	loadgen run     --system S --workload W [flags]   run a workload, open loop, and write results
//	loadgen preload --system S [--part k/n]           A1: create the entities (not timed)
//	loadgen verify  --system S --acks a.csv,b.csv     A1: check the counters against acknowledged deltas
//	loadgen report  --out DIR i0 i1 i2                merge the results of all instances of one run
//	loadgen outcomes --done F --out DIR i0 i1 i2      asynchronous runs: what became of each request (outcomes.go)
package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 || os.Args[1] == "-h" || os.Args[1] == "--help" {
		fmt.Fprintln(os.Stderr, "usage: loadgen run|preload|verify|report|outcomes [flags]; loadgen <command> -h lists the flags")
		os.Exit(2)
	}
	cmd := os.Args[1]
	var c Config
	fs := newFlagSet(cmd, &c)
	_ = fs.Parse(os.Args[2:])

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	var err error
	switch cmd {
	case "run":
		err = run(ctx, &c)
	case "preload":
		if err = c.validate(false); err == nil {
			err = preload(ctx, &c)
		}
	case "verify":
		if err = c.validate(false); err == nil {
			err = verify(ctx, &c)
		}
	case "report":
		err = report(&c, fs.Args())
	case "outcomes":
		err = outcomes(&c, fs.Args())
	default:
		err = fmt.Errorf("unknown command %q", cmd)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}

func newTarget(ctx context.Context, c *Config) (Target, error) {
	switch c.System {
	case "restate":
		return newRestateTarget(c), nil
	case "temporal":
		return newTemporalTarget(c)
	case "dbos":
		return newDBOSTarget(ctx, c)
	case "durable-nats":
		return newDurableNATSTarget(ctx, c)
	}
	return nil, fmt.Errorf("unknown system %q", c.System)
}

func run(ctx context.Context, c *Config) error {
	if err := c.validate(true); err != nil {
		return err
	}
	if err := os.MkdirAll(c.Out, 0o755); err != nil {
		return err
	}
	target, err := newTarget(ctx, c)
	if err != nil {
		return err
	}
	defer target.Close()

	phases := phasesFor(c)
	stats, err := newStats(c.Out, phases)
	if err != nil {
		return err
	}
	if c.RequestLog {
		if err := stats.enableRequestLog(c.Out); err != nil {
			return err
		}
	}
	src, err := newSource(c, time.Now())
	if err != nil {
		return err
	}
	for _, p := range phases {
		fmt.Printf("phase %-8s %8.1f req/s for %s\n", p.Name, p.Rate, p.Duration)
	}
	d := newDriver(c, target, src, stats)
	if d.collector != nil {
		// The per-request outcomes of an asynchronous run need the request log.
		if !c.RequestLog {
			if err := stats.enableRequestLog(c.Out); err != nil {
				return err
			}
		}
		fmt.Printf("collecting every submitted request's result with %d collectors, each waiting for one request until it has a result or %s after its scheduled time\n",
			c.Collectors, c.Window)
	}
	unfinished := d.run(ctx, phases)
	stats.close()

	if err := stats.writeSummary(filepath.Join(c.Out, "summary.json"), c, unfinished); err != nil {
		return err
	}
	switch s := src.(type) {
	case *a1Source:
		if err := s.writeAcks(filepath.Join(c.Out, "a1-acks.csv")); err != nil {
			return err
		}
	}
	stats.printSummary()
	if unfinished > 0 {
		fmt.Printf("%d requests were still in flight when the drain timed out\n", unfinished)
	}
	return nil
}
