#!/usr/bin/env python3
"""Run a signed, already installed IUA driver build. Only print diagnostic counts."""
import argparse
import re
import subprocess
import sys
import time

parser = argparse.ArgumentParser()
parser.add_argument("--device", required=True)
parser.add_argument("--bundle", default="site.izumedonabe.IUA.dev")
parser.add_argument("--mode", choices=["stress", "cold"], default="stress",
                    help="stress opens Calendar and swipes the week strip. cold stays in IUA.")
parser.add_argument("--expect-route", type=int, choices=[0, 1, 2],
                    help="Require a verified cold open on this node (0 is primary).")
parser.add_argument("--max-open-ms", type=int,
                    help="Limit total in-app open time including unsuccessful probes and CoreDevice.")
args = parser.parse_args()
if args.max_open_ms is not None and args.max_open_ms <= 0:
    parser.error("--max-open-ms must be positive")
flag = "--verify-ax-stress" if args.mode == "stress" else "--verify-bridge-open"
cmd = ["xcrun","devicectl","device","process","launch","--device",args.device,
       "--terminate-existing","--console","--timeout","250",args.bundle,"--",flag]
start = time.monotonic()
expected = 22 if args.mode == "stress" else 3
seen = set()
reads = set()
route = open_ms = None
status = 2
with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                      text=True, errors="replace") as proc:
    try:
        for line in proc.stdout:
            if "ERROR:" in line:
                print("devicectl:", "device locked" if "lock" in line.lower() else
                      re.sub(r"[A-Za-z0-9.-]{18,}","…",line.strip())[:150],flush=True)
            match = re.search(r"IUA_(?:AX_STRESS_\w+|BRIDGE_(?:WAKE|OPEN|WAIT))\b.*",line)
            if not match:
                continue
            event = match.group().split(" err=")[0].split(" wrong_error=")[0]
            print(f"{time.monotonic()-start:6.2f}s {event}",flush=True)
            repeat = re.search(r"STRESS_REPEAT n=(\d+) count=([1-9]\d*)", event)
            if repeat:
                reads.add(int(repeat[1]))
            cold = re.fullmatch(r"IUA_BRIDGE_OPEN mode=cold code=1 ms=\d+(?: route=([012]))?", event)
            if cold:
                route = int(cold[1]) if cold[1] else None
                seen.add("cold")
            opened = re.fullmatch(r"IUA_AX_STRESS_OPEN ms=(\d+)", event)
            if opened:
                open_ms = int(opened[1])
            if "mode=resume code=1" in event:
                seen.add("resume")
            if "STRESS_FRAME" in event:
                seen.add("frame")
            if "STRESS_DONE" in event:
                ok = event == f"IUA_AX_STRESS_DONE passed={expected} failed=0"
                ok = ok and {"cold", "frame"} <= seen
                if args.expect_route is not None and route != args.expect_route:
                    print(f"expected route {args.expect_route}, verified {route}")
                    ok = False
                if args.max_open_ms is not None and (open_ms is None or open_ms > args.max_open_ms):
                    print(f"open {open_ms} ms exceeds or misses limit {args.max_open_ms} ms")
                    ok = False
                if args.mode == "stress":
                    ok = ok and "resume" in seen and reads == set(range(1, 11))
                status = 0 if ok else 1
                break
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
sys.exit(status)
