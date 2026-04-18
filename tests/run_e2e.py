#!/usr/bin/env python3
"""End-to-end test: spin up a delayed Python server and validate ritmo output."""

import os
import re
import socket
import subprocess
import sys
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RITMO_EXE = os.path.join(REPO_ROOT, "zig-out", "bin", "ritmo")
ECHO_SERVER = os.path.join(REPO_ROOT, "tests", "echo_server.py")
HOST = "127.0.0.1"
PORT = 18090


def build_ritmo():
    print("Building ritmo...")
    result = subprocess.run(
        ["zig", "build"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        print("zig build failed:")
        print(result.stdout)
        print(result.stderr)
        sys.exit(1)


def wait_for_port(host: str, port: int, timeout: float = 3.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection((host, port), timeout=0.2):
                return True
        except OSError:
            time.sleep(0.05)
    return False


def parse_time_ms(s: str) -> float:
    """Return milliseconds from a ritmo time string."""
    s = s.strip()
    if s.endswith("ms"):
        return float(s[:-2])
    if s.endswith("s"):
        return float(s[:-1]) * 1000.0
    if s.endswith("us"):
        return float(s[:-2]) / 1000.0
    return float(s)


def run_test():
    if not os.path.exists(RITMO_EXE):
        build_ritmo()

    server_proc = subprocess.Popen(
        [sys.executable, ECHO_SERVER, "--delay-ms", "50", "--port", str(PORT)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    output = ""
    try:
        if not wait_for_port(HOST, PORT):
            print("Server did not start within timeout")
            sys.exit(1)

        print("Running ritmo...")
        ritmo_result = subprocess.run(
            [
                RITMO_EXE,
                "-t", "1",
                "-c", "4",
                "-d", "5s",
                "-R", "60",
                "-L",
                f"http://{HOST}:{PORT}/",
            ],
            capture_output=True,
            text=True,
            cwd=REPO_ROOT,
            timeout=60,
        )
        output = ritmo_result.stdout
    except subprocess.TimeoutExpired:
        print("ritmo timed out")
        sys.exit(1)
    finally:
        server_proc.terminate()
        try:
            server_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            server_proc.kill()
            server_proc.wait()

    if ritmo_result.returncode != 0:
        print("ritmo exited with code", ritmo_result.returncode)
        print("stdout:", output)
        print("stderr:", ritmo_result.stderr)
        sys.exit(1)

    # Parse report — search the entire output for these patterns.
    req_sec_match = re.search(r"Requests/sec:\s+(\d+\.\d+)", output)
    requests_match = re.search(r"(\d+)\s+requests\s+in", output)

    # HdrHistogram percentile block (values are in ms because of the 1000.0 scale).
    p50_match = re.search(r"50\.000%\s+(\d+\.\d+)(ms|s|us)?", output)
    p99_match = re.search(r"99\.000%\s+(\d+\.\d+)(ms|s|us)?", output)

    # HdrHistogram mean from the trailing summary line.
    mean_match = re.search(r"#\[Mean\s+=\s+([\d\.]+),", output)

    def safe_time(m):
        if not m:
            return None
        val = float(m.group(1))
        unit = m.group(2) if len(m.groups()) > 1 and m.group(2) else ""
        if unit == "s":
            return val * 1000.0
        if unit == "us":
            return val / 1000.0
        return val  # default ms

    latency_avg = safe_time(mean_match)
    p50 = safe_time(p50_match)
    p99 = safe_time(p99_match)
    req_sec = float(req_sec_match.group(1)) if req_sec_match else None
    requests = int(requests_match.group(1)) if requests_match else None

    failures = []

    if latency_avg is None:
        failures.append("Could not parse Latency Avg (HdrHistogram Mean)")
    elif not (45.0 <= latency_avg <= 100.0):
        failures.append(f"Latency Avg {latency_avg:.2f}ms not in [45, 100]")

    if p50 is None:
        failures.append("Could not parse p50")
    elif not (45.0 <= p50 <= 100.0):
        failures.append(f"p50 {p50:.2f}ms not in [45, 100]")

    if req_sec is None:
        failures.append("Could not parse Requests/sec")
    elif not (45.0 <= req_sec <= 75.0):
        failures.append(f"Requests/sec {req_sec:.2f} not in [45, 75]")

    if requests is None:
        failures.append("Could not parse request count")
    elif requests < 600:
        failures.append(f"Requests {requests} < 600")

    summary = (
        f"avg_latency={latency_avg:.2f}ms "
        f"p50={p50:.2f}ms p99={p99:.2f}ms "
        f"throughput={req_sec:.2f}req/s requests={requests}"
    )

    if failures:
        print("FAILURES:")
        for f in failures:
            print("  -", f)
        print("\nritmo output:")
        print(output)
        print("\nparsed:", summary)
        sys.exit(1)

    print(f"PASS: {summary}")
    sys.exit(0)


if __name__ == "__main__":
    run_test()
