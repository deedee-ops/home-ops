#!/usr/bin/env python3
"""Write per-vdev ZFS error counters from `zpool status -j` as a node-exporter textfile."""

import json
import os
import re
import signal
import subprocess
import sys
import time

HOST_ROOT = os.environ.get("HOST_ROOT", "/host/root")
ZPOOL = os.environ.get("ZPOOL", "/usr/sbin/zpool")
OUTPUT = os.environ.get("OUTPUT", "/textfile/zfs.prom")
INTERVAL = int(os.environ.get("INTERVAL", "60"))
TIMEOUT = int(os.environ.get("TIMEOUT", "30"))

ERROR_TYPES = (("read", "read_errors"), ("write", "write_errors"), ("checksum", "checksum_errors"))
METRICS = {
    "zfs_status_up": "1 if the last zpool status run succeeded.",
    "zfs_status_timestamp_seconds": "When the last zpool status run finished.",
    "zfs_vdev_errors": "Vdev error counter since import or the last zpool clear.",
    "zfs_vdev_slow_ios": "Leaf vdev I/Os slower than zio_slow_io_ms since import or the last zpool clear.",
    "zfs_pool_data_errors": "Pool blocks with permanent (unrepaired) data errors.",
    "zfs_pool_scan_info": "Last scan (scrub/resilver) of the pool.",
    "zfs_pool_scan_start_timestamp_seconds": "When the last scan started.",
    "zfs_pool_scan_end_timestamp_seconds": "When the last scan finished (absent while it runs).",
    "zfs_pool_scan_errors": "Errors found by the last scan.",
}


def esc(value):
    return str(value).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def sample(name, labels, value):
    lbl = ",".join(f'{k}="{esc(v)}"' for k, v in labels.items())
    return f"{name}{{{lbl}}} {value}"


def num(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def block_device(path):
    """/dev/disk/by-partuuid/<uuid> -> sdb, so it joins node_disk_* and smartctl_* on device."""
    if not path or not path.startswith("/dev/"):
        return ""
    name = os.path.basename(os.path.realpath(HOST_ROOT + path))
    sys_dir = os.path.realpath(f"{HOST_ROOT}/sys/class/block/{name}")
    if os.path.exists(os.path.join(sys_dir, "partition")):
        return os.path.basename(os.path.dirname(sys_dir))
    return name if os.path.isdir(sys_dir) else ""


def short_name(name):
    """-P prints full paths; label leaves like plain `zpool status` does (files keep their path)."""
    return os.path.basename(name) if name.startswith("/dev/") else name


def walk(vdevs, pool, out):
    for name, vdev in (vdevs or {}).items():
        children = vdev.get("vdevs")
        labels = {
            "pool": pool,
            "vdev": short_name(vdev.get("name", name)),
            "vdev_type": vdev.get("vdev_type", ""),
            "class": vdev.get("class", ""),
            "device": "" if children else block_device(vdev.get("path")),
        }
        for etype, key in ERROR_TYPES:
            value = num(vdev.get(key))
            if value is not None:
                out.append(sample("zfs_vdev_errors", {**labels, "type": etype}, value))
        slow = num(vdev.get("slow_ios"))
        if slow is not None:
            out.append(sample("zfs_vdev_slow_ios", labels, slow))
        walk(children, pool, out)


def collect():
    proc = subprocess.Popen(
        ["chroot", HOST_ROOT, ZPOOL, "status", "-j", "--json-int", "-p", "-P"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    # without -P, -j can't resolve by-partuuid leaves and drops their vdev_type, class and path
    try:
        stdout, stderr = proc.communicate(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        proc.kill()
        raise RuntimeError(f"zpool status did not finish in {TIMEOUT}s") from None
    if proc.returncode != 0:
        raise RuntimeError(f"zpool status exited {proc.returncode}: {stderr.decode(errors='replace').strip()}")

    out = []
    for pool_name, pool in json.loads(stdout).get("pools", {}).items():
        pool_name = pool.get("name", pool_name)
        walk(pool.get("vdevs"), pool_name, out)
        for group in ("logs", "dedup", "special", "l2cache", "spares"):
            walk(pool.get(group), pool_name, out)
        errors = num(pool.get("error_count"))
        if errors is not None:
            out.append(sample("zfs_pool_data_errors", {"pool": pool_name}, errors))
        scan = pool.get("scan_stats") or {}
        if scan.get("function") and scan.get("function") != "NONE":
            labels = {"pool": pool_name, "function": scan["function"].lower()}
            out.append(sample("zfs_pool_scan_info", {**labels, "state": scan.get("state", "").lower()}, 1))
            start, end = num(scan.get("start_time")), num(scan.get("end_time"))
            if start:
                out.append(sample("zfs_pool_scan_start_timestamp_seconds", labels, start))
            if end and scan.get("state") != "SCANNING":
                out.append(sample("zfs_pool_scan_end_timestamp_seconds", labels, end))
            errors = num(scan.get("errors"))
            if errors is not None:
                out.append(sample("zfs_pool_scan_errors", labels, errors))
    return out


def write(lines):
    by_metric = {}
    for line in lines:
        by_metric.setdefault(re.match(r"[a-z_]+", line).group(0), []).append(line)
    text = []
    for name, help_text in METRICS.items():
        if name in by_metric:
            text += [f"# HELP {name} {help_text}", f"# TYPE {name} gauge", *by_metric[name]]
    tmp = OUTPUT + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write("\n".join(text) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUTPUT)


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    while True:
        try:
            lines = collect()
            up = 1
        except Exception as exc:  # noqa: BLE001 - report any failure as zfs_status_up 0
            print(f"zfs-status: {exc}", file=sys.stderr, flush=True)
            lines, up = [], 0
        lines += ["zfs_status_up " + str(up), f"zfs_status_timestamp_seconds {int(time.time())}"]
        write(lines)
        if INTERVAL <= 0:
            return
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
