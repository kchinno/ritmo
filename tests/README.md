# End-to-End Test

This folder contains an integration test that verifies ritmo against a real HTTP/1.1 server with an artificial 50ms processing delay. The test spins up a Python server, runs ritmo against it, and asserts that the reported latency and throughput fall within sensible ranges.

## How to run

From the repo root:

```bash
python3 tests/run_e2e.py
```

The script will build ritmo if needed, start the server, run the benchmark, terminate the server, and check the results.

## Test parameters

`-t 1 -c 4 -d 5s -R 60` against a server with `--delay-ms 50`. The target rate (60 req/s) is held below the connection-bounded ceiling (4 connections × 1000/50ms = 80 req/s) so the server keeps up; this verifies that ritmo measures the server's true latency rather than CO blow-up under saturation.

## Thresholds

- **Avg latency**: [45ms, 100ms] — server adds 50ms; the lower bound allows a small margin for clock/measurement noise, the upper for OS + ritmo overhead.
- **p50 latency**: [45ms, 100ms] — same rationale.
- **Throughput**: [45, 75] req/s — target is 60 req/s; bounds allow for calibration warm-up sample loss and CO-corrected pacing slack.
- **Request count**: ≥ 600 — 5s × 60 req/s = 300 nominal, but the calibration phase contributes additional samples; 600 is a generous floor.

## When to update thresholds

If ritmo's internal overhead profile changes materially (event loop integration, I/O batching, parser changes that add/remove per-request work), the thresholds may need to be widened or tightened. Discuss before changing them.
