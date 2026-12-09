#!/usr/bin/env python3
"""Simbr latency bench.

HONEST SCOPE: true glass-to-glass latency (tap on a local mouse -> photons on
the local display) can only be measured with a high-speed camera filming the
window (scrcpy PR #646 method). This harness measures the software-side input
round-trip it can observe automatically (time to send one injection command and
get the ack over the warm SSH master).

The iOS Simulator window is baguette's web UI, so there is no local video pipe
to profile; use a high-speed camera for the visual half. Run:
  simbr bench android
"""
import argparse
import statistics
import subprocess
import sys
import time


def pct(xs, p):
    if not xs:
        return float("nan")
    xs = sorted(xs)
    k = max(0, min(len(xs) - 1, int(round((p / 100.0) * (len(xs) - 1)))))
    return xs[k]


def bench_input(argv, n):
    rtts = []
    for _ in range(n):
        t0 = time.time()
        rc = subprocess.run(argv, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL).returncode
        if rc == 0:
            rtts.append((time.time() - t0) * 1000.0)
    return rtts


def bench_android(alias, serial):
    if not serial:
        serial = subprocess.run(
            ["ssh", alias, "adb", "devices"], capture_output=True, text=True
        ).stdout
        serial = next((l.split()[0] for l in serial.splitlines()[1:]
                       if l.strip().endswith("device")), "")
        if not serial:
            sys.exit("no emulator visible via the Mac's adb")
    print("\nAndroid Emulator (%s)" % serial)
    rtts = bench_input(["ssh", alias, "adb", "-s", serial, "shell", "input", "tap", "1", "1"], 20)
    _print_rtt("adb input tap round-trip", rtts)
    print("  stream fps/latency : run `scrcpy --print-fps` for the live window; use a"
          "\n                       high-speed camera for true glass-to-glass.")


def _print_rtt(label, rtts):
    if rtts:
        print("  %-18s : mean %.1f ms  p50 %.1f  p95 %.1f  (n=%d)"
              % (label, statistics.mean(rtts), pct(rtts, 50), pct(rtts, 95), len(rtts)))
    else:
        print("  %-18s : no successful samples" % label)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ssh-alias", required=True)
    ap.add_argument("--target", required=True, choices=["ios", "android"])
    ap.add_argument("--udid", default="")
    ap.add_argument("--serial", default="")
    args = ap.parse_args()

    print("Simbr bench — software-side input round-trip (NOT true glass-to-glass; add a camera).")
    if args.target == "ios":
        sys.exit("the iOS window is baguette's web UI — there is no local video pipe to bench. "
                 "Measure the visual half with a high-speed camera.")
    bench_android(args.ssh_alias, args.serial)


if __name__ == "__main__":
    main()
