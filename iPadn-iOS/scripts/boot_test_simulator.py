#!/usr/bin/env python3
"""Boot and wait for the simulator used by XCTest; print only its UDID.

The runner image occasionally lists a device whose runtime bundle is missing, which makes
`simctl boot` fail with "we cannot determine the runtime bundle". Pick only devices whose
runtime is actually installed, fall back to another iPhone on the newest runtime, and try
each candidate before giving up.
"""
import argparse
import json
import re
import subprocess
import sys


def runtime_version(identifier):
    match = re.search(r"iOS-(\d+)-(\d+)(?:-(\d+))?", identifier)
    if not match:
        return (0, 0, 0)
    return tuple(int(part or 0) for part in match.groups())


def available_runtimes(data):
    identifiers = set()
    for runtime in data.get("runtimes", []):
        if runtime.get("isAvailable", True) and ".iOS-" in runtime.get("identifier", ""):
            identifiers.add(runtime["identifier"])
    return identifiers


def candidates(data, runtimes, name="iPhone 18 Pro"):
    preferred, fallback = [], []
    for runtime, devices in data["devices"].items():
        if runtime not in runtimes:
            continue
        version = runtime_version(runtime)
        for device in devices:
            if not device.get("isAvailable", True):
                continue
            entry = (version, device)
            if device["name"] == name:
                preferred.append(entry)
            elif device["name"].startswith("iPhone"):
                fallback.append(entry)
    chosen = sorted(preferred, key=lambda item: item[0], reverse=True)
    if chosen:
        return chosen
    return sorted(fallback, key=lambda item: item[0], reverse=True)


def boot(udid):
    subprocess.run(["xcrun", "simctl", "boot", udid], check=True, stdout=sys.stderr, timeout=60)
    subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, stdout=sys.stderr, timeout=300)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--name", default="iPhone 18 Pro")
    args = parser.parse_args()
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
    runtimes = available_runtimes(
        json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "--json"]))
    )
    if not runtimes:
        subprocess.run(["xcrun", "simctl", "list", "runtimes"], check=False, stdout=sys.stderr)
        raise RuntimeError("No available iOS simulator runtime on this runner")
    ordered = candidates(devices, runtimes, args.name)
    if not ordered:
        raise RuntimeError(f"No available simulator for runtimes {sorted(runtimes)}")
    errors = []
    for _, device in ordered:
        udid = device["udid"]
        for attempt in range(2):
            try:
                if device["state"] != "Booted":
                    subprocess.run(["xcrun", "simctl", "boot", udid], check=True, stdout=sys.stderr, timeout=60)
                # xcodebuild can otherwise race a freshly restarted CoreSimulator.
                subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, stdout=sys.stderr, timeout=300)
            except subprocess.CalledProcessError as error:
                errors.append(f"{device['name']} {udid}: attempt {attempt + 1} exit {error.returncode}")
                continue
            print(f"{device['name']} ({udid})", file=sys.stderr)
            print(udid)
            return
    raise RuntimeError("No simulator could be booted: " + "; ".join(errors))


if __name__ == "__main__":
    main()
