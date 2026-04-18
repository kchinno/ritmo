# ritmo

A research-oriented HTTP/1.1 benchmarking tool. A re-implementation of [wrk2](https://github.com/giltene/wrk2) in Zig 0.15.1, built on `libxev` for cross-platform async I/O. Optimised for accurate, coordinated-omission-corrected latency reporting at fixed request rates.

## Build

```sh
zig build
./zig-out/bin/ritmo --help
```

Requires Zig 0.15.1.

## Usage

```sh
ritmo -t 4 -c 100 -d 30s -R 10000 http://localhost:8080/
```

Run `ritmo --help` for the full flag list. Notable flags: `-R/--rate` (target req/s, required), `-c/--connections`, `-t/--threads`, `-d/--duration`, `-L/--latency` (detailed percentile distribution), `--jsonl PATH` (read request bodies from a JSONL file, one per request).

## Differences from wrk2

ritmo matches wrk2's measurement methodology — coordinated-omission correction, HdrHistogram-backed latency tracking, calibrated rate pacing — but deliberately diverges in three places:

### 1. Test duration excludes the calibration warm-up

wrk2 begins its `--duration` countdown immediately, so a 30s wrk2 test includes the ~10s calibration phase and yields ~20s of steady-state samples. ritmo runs `--duration` of measurement *after* calibration completes, so a 30s ritmo test takes ~40s wall-clock and yields a full 30s of steady-state samples.

The rationale is reporting clarity: when a user asks for 30s of measurement, they get 30s of measurement. The calibration window contains warm-up artefacts (TCP slow-start, JIT effects on the server, pacing not yet locked) that bias the early percentiles, and including it inside the requested duration means short tests can be dominated by warm-up noise.

### 2. Pipelining is not supported

wrk2 supports `--pipeline N` to write up to *N* requests onto a keep-alive connection before reading any responses, which can drive higher throughput against fast servers by amortising per-request syscall overhead. ritmo issues exactly one request per write and waits for the response before sending the next request on the same connection.

This is a feature gap, not a design choice — it has not been implemented yet. Throughput against very fast endpoints will be lower than wrk2 at the same `-c` / `-t` settings; compensate by increasing `-c`.

### 3. Latency histogram is CO-corrected only

wrk2 maintains two latency histograms per worker — one CO-corrected (`now_done - expected_start`) and one uncorrected (`now_done - actual_send_time`) — selectable at report time via `-U`. ritmo reports only the CO-corrected histogram.

The use case ritmo is built for is fixed-rate latency characterisation under load, where the CO-corrected number is the one that exposes server back-pressure. Uncorrected service time is useful for diagnosing ritmo's own pacing or the network path, but is rarely the headline metric for the workloads ritmo targets. If you need both, wrk2 remains the right tool.
