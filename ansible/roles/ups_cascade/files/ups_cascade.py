#!/usr/bin/env python3
"""Ordered homelab shutdown when the UPS goes on battery.

Managed by Ansible (role: ups_cascade). The state machine, the thresholds and
the reasoning behind both live in that role's README.md - extend the README
rather than commenting this file.
"""

from __future__ import annotations

import argparse
import base64
import errno
import grp
import http.client
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote, urlencode

APID_PORT = 50000
SSH_PORT = 22
PVE_PORT = 8006
PVE_RETRY = 15
EVENT_PREFIX = "@@UPS_EVENT"

STATE_DIR = Path("/var/lib/ups-cascade")
LIB_DIR = Path("/usr/local/lib/ups-cascade")
EVENTS_PATH = STATE_DIR / "events.jsonl"
STATE_PATH = STATE_DIR / "state.json"
KUBECONFIG = STATE_DIR / "kubeconfig"
TALOSCONFIG = STATE_DIR / "talosconfig"
NAS_SSH_KEY = STATE_DIR / ".ssh" / "id_ed25519"
NAS_KNOWN_HOSTS = STATE_DIR / ".ssh" / "known_hosts"
PVE_TOKEN = STATE_DIR / "pve-token"
PVE_CA = STATE_DIR / "pve-ca.pem"
PVE_PRIVILEGE = "Sys.PowerMgmt"
TALOS_SCRIPT = LIB_DIR / "talos-shutdown.sh"
CEPH_NAMESPACE = "rook-ceph"
DATA_MODE = 0o640
DATA_GROUP = "debug"
RECOVER_POLL = 300
TEXTFILE = Path("/run/prometheus-node-exporter/ups_cascade.prom")
TALOS_ROLES = ("os:admin", "os:operator")
KUBE_PERMISSIONS = (
    ("patch", "nodes", []),
    ("list", "pods", ["--all-namespaces"]),
    ("delete", "pods", ["--all-namespaces"]),
    ("get", "cephclusters.ceph.rook.io", ["--namespace", CEPH_NAMESPACE]),
)

# Always name the credentials explicitly. Relying on the environment reaching the
# subprocess cost a whole Phase 7 run: talosctl fell back to $HOME/.talos/config,
# which systemd services do not have, and every shutdown call failed silently.
KUBECTL = ["kubectl", "--kubeconfig", str(KUBECONFIG)]
TALOSCTL = ["talosctl", "--talosconfig", str(TALOSCONFIG)]

IDLE = "idle"
RIDE_THROUGH = "ride_through"
TALOS = "talos"
NODES_DOWN = "nodes_down"
NAS = "nas"
HANDOFF = "handoff"


def iso_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def open_data(path: Path, flags: int) -> int:
    fd = os.open(path, flags | os.O_WRONLY | os.O_CREAT, DATA_MODE)
    try:
        os.fchown(fd, -1, grp.getgrnam(DATA_GROUP).gr_gid)
    except (KeyError, OSError):
        pass
    try:
        os.fchmod(fd, DATA_MODE)
    except OSError:
        pass
    return fd


def env_str(name: str, default: str = "") -> str:
    return os.environ.get(name, default).strip()


def env_int(name: str, default: int) -> int:
    raw = env_str(name)
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        return default


def env_bool(name: str, default: bool = False) -> bool:
    raw = env_str(name).lower()
    if not raw:
        return default
    return raw in ("1", "true", "yes", "on")


class Config:
    def __init__(self) -> None:
        self.ups = env_str("UPS_CASCADE_UPS", "server-room-rack")
        self.poll_interval = env_int("UPS_CASCADE_POLL_INTERVAL", 5)
        self.ride_through = env_int("UPS_CASCADE_RIDE_THROUGH", 60)
        self.ol_stable = env_int("UPS_CASCADE_OL_STABLE", 30)
        self.talos_deadline = env_int("UPS_CASCADE_TALOS_DEADLINE", 420)
        self.nodes_down_deadline = env_int("UPS_CASCADE_NODES_DOWN_DEADLINE", 120)
        self.nas_deadline = env_int("UPS_CASCADE_NAS_DEADLINE", 300)
        self.abort_cooldown = env_int("UPS_CASCADE_ABORT_COOLDOWN", 900)
        self.recover_deadline = env_int("UPS_CASCADE_RECOVER_DEADLINE", 1200)
        self.fsd_charge = env_int("UPS_CASCADE_FSD_CHARGE", 20)
        self.dry_run = env_bool("UPS_CASCADE_DRY_RUN", False)

        self.nas_host = env_str("UPS_CASCADE_NAS_HOST", "nas-k8s.internal")
        self.nas_user = env_str("UPS_CASCADE_NAS_USER", "truenas_admin")
        self.nas_shutdown_cmd = env_str("UPS_CASCADE_NAS_SHUTDOWN_CMD", "sudo midclt call system.shutdown")

        self.nodes = self._parse_nodes(env_str("UPS_CASCADE_NODES"))

        # empty address: no PVE host in the cascade
        self.pve_addr = env_str("UPS_CASCADE_PVE_ADDR")
        self.pve_name = env_str("UPS_CASCADE_PVE_NAME")
        self.pve_node = env_str("UPS_CASCADE_PVE_NODE")
        self.pve_deadline = env_int("UPS_CASCADE_PVE_DEADLINE", 300)

    @staticmethod
    def _parse_nodes(raw: str) -> list[tuple[str, str]]:
        nodes = []
        for item in raw.split(","):
            item = item.strip()
            if not item or "=" not in item:
                continue
            name, addr = item.split("=", 1)
            nodes.append((name.strip(), addr.strip()))
        return nodes

    def kube_env(self) -> dict:
        env = dict(os.environ)
        env["KUBECONFIG"] = str(KUBECONFIG)
        env["TALOSCONFIG"] = str(TALOSCONFIG)
        env.setdefault("HOME", "/root")
        return env


class Ups:
    def __init__(self, name: str) -> None:
        self.name = name

    def read(self) -> dict | None:
        try:
            proc = subprocess.run(
                ["upsc", self.name],
                capture_output=True,
                text=True,
                timeout=10,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if proc.returncode != 0:
            return None
        data = {}
        for line in proc.stdout.splitlines():
            if ":" not in line:
                continue
            key, value = line.split(":", 1)
            data[key.strip()] = value.strip()
        return data


def telemetry(raw: dict | None) -> dict:
    if not raw:
        return {"status": None, "charge": None, "runtime": None, "load": None}

    def num(key):
        try:
            return float(raw[key])
        except (KeyError, TypeError, ValueError):
            return None

    charge = num("battery.charge")
    runtime = num("battery.runtime")
    load = num("ups.load")
    return {
        "status": raw.get("ups.status"),
        "charge": int(charge) if charge is not None else None,
        "runtime": int(runtime) if runtime is not None else None,
        "load": int(load) if load is not None else None,
    }


class EventLog:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)

    def _append(self, record: dict) -> None:
        line = json.dumps(record, separators=(",", ":"), sort_keys=False)
        with os.fdopen(open_data(self.path, os.O_APPEND), "a", encoding="utf-8") as handle:
            handle.write(line + "\n")
            handle.flush()
            os.fsync(handle.fileno())
        print(line, file=sys.stderr, flush=True)

    def event(self, name: str, snap: dict | None = None, phase: str | None = None, **fields) -> None:
        record = {"ts": iso_now(), "type": "event", "event": name}
        if phase:
            record["phase"] = phase
        record.update(fields)
        record.update(telemetry(snap))
        self._append(record)

    def sample(self, snap: dict | None, phase: str) -> None:
        record = {"ts": iso_now(), "type": "sample", "phase": phase}
        record.update(telemetry(snap))
        self._append(record)


class State:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.data = {"cascade_committed": False, "last_abort": 0.0}
        if path.exists():
            try:
                self.data.update(json.loads(path.read_text(encoding="utf-8")))
            except (OSError, ValueError):
                pass

    def reload(self) -> None:
        try:
            self.data.update(json.loads(self.path.read_text(encoding="utf-8")))
        except (OSError, ValueError):
            pass

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(".tmp")
        with os.fdopen(open_data(tmp, os.O_TRUNC), "w", encoding="utf-8") as handle:
            handle.write(json.dumps(self.data))
        os.replace(tmp, self.path)

    @property
    def committed(self) -> bool:
        return bool(self.data.get("cascade_committed"))

    @committed.setter
    def committed(self, value: bool) -> None:
        self.data["cascade_committed"] = bool(value)
        self.save()

    @property
    def last_abort(self) -> float:
        return float(self.data.get("last_abort") or 0.0)

    @last_abort.setter
    def last_abort(self, value: float) -> None:
        self.data["last_abort"] = float(value)
        self.save()


def tcp_open(host: str, port: int, timeout: float = 2.0) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def run(argv: list[str], env: dict | None = None, timeout: int = 60) -> tuple[int, str]:
    try:
        proc = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
        )
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except OSError as exc:
        return 127, str(exc)
    return proc.returncode, (proc.stdout + proc.stderr).strip()


class _PinnedHTTPS(http.client.HTTPSConnection):
    """Dials the address and verifies the certificate against the name: no DNS mid power cut."""

    def __init__(self, addr: str, name: str, context: ssl.SSLContext, timeout: float) -> None:
        super().__init__(addr, PVE_PORT, timeout=timeout, context=context)
        self.server_name = name

    def connect(self) -> None:
        sock = socket.create_connection((self.host, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.server_name)


def pve_request(cfg: Config, method: str, path: str, form: dict | None = None,
                timeout: float = 15) -> tuple[int, str]:
    """(HTTP status, body) of a PVE API call; status 0 when the API did not answer."""
    try:
        token = PVE_TOKEN.read_text(encoding="utf-8").strip()
        context = ssl.create_default_context(cafile=str(PVE_CA))
        conn = _PinnedHTTPS(cfg.pve_addr, cfg.pve_name, context, timeout)
        headers = {"Authorization": f"PVEAPIToken={token}"}
        body = None
        if form is not None:
            body = urlencode(form)
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        conn.request(method, "/api2/json" + path, body=body, headers=headers)
        resp = conn.getresponse()
        text = resp.read().decode("utf-8", "replace")
        conn.close()
        return resp.status, text
    except (OSError, ssl.SSLError, http.client.HTTPException) as exc:
        return 0, str(exc)


class Cascade:
    def __init__(self, cfg: Config, log: EventLog, state: State) -> None:
        self.cfg = cfg
        self.log = log
        self.state = state
        self.ups = Ups(cfg.ups)

        self.phase = IDLE
        self.phase_started = time.monotonic()
        self.ol_since: float | None = None
        self.allow_abort = True
        self.committed = False

        self.proc: subprocess.Popen | None = None
        self.proc_buffer = b""
        self.nas_begun = False
        self.nas_fired = False
        self.nas_unreachable_logged = False
        self.nodes_down_escalated = False
        self.handoff_logged = False
        self.fsd_sent = False
        self.ups_unreachable_logged = False
        self.recover_checked = time.monotonic()
        self.recover_detail = ""
        self.pve_started: float | None = None
        self.pve_last_try = 0.0
        self.pve_issued = False
        self.pve_done = False
        self.pve_unreachable_logged = False

    def set_phase(self, phase: str) -> None:
        self.phase = phase
        self.phase_started = time.monotonic()

    def reset_run(self) -> None:
        self.committed = False
        self.allow_abort = True
        self.nas_begun = False
        self.nas_fired = False
        self.nas_unreachable_logged = False
        self.nodes_down_escalated = False
        self.handoff_logged = False
        self.fsd_sent = False
        self.proc = None
        self.proc_buffer = b""
        self.pve_started = None
        self.pve_last_try = 0.0
        self.pve_issued = False
        self.pve_done = False
        self.pve_unreachable_logged = False

    def elapsed(self) -> float:
        return time.monotonic() - self.phase_started

    def run_forever(self) -> None:
        self.log.event(
            "daemon_start",
            self.ups.read(),
            phase=self.phase,
            dry_run=self.cfg.dry_run,
        )
        while True:
            self.drain_script_output()
            snap = self.ups.read()
            if snap is None:
                if not self.ups_unreachable_logged:
                    self.log.event("ups_unreachable", None, phase=self.phase)
                    self.ups_unreachable_logged = True
                time.sleep(self.cfg.poll_interval)
                continue
            if self.ups_unreachable_logged:
                self.log.event("ups_reachable", snap, phase=self.phase)
                self.ups_unreachable_logged = False

            if self.phase != IDLE:
                self.log.sample(snap, self.phase)
            self.tick(snap)
            time.sleep(self.cfg.poll_interval)

    @staticmethod
    def on_battery(snap: dict) -> bool:
        return "OB" in (snap.get("ups.status") or "").split()

    def tick(self, snap: dict) -> None:
        ob = self.on_battery(snap)
        if ob:
            self.ol_since = None
        elif self.ol_since is None:
            self.ol_since = time.monotonic()

        if self.committed and not self.pve_done:
            self.tick_pve(snap)

        handler = {
            IDLE: self.tick_idle,
            RIDE_THROUGH: self.tick_ride_through,
            TALOS: self.tick_talos,
            NODES_DOWN: self.tick_nodes_down,
            NAS: self.tick_nas,
            HANDOFF: self.tick_handoff,
        }[self.phase]
        handler(snap, ob)

    def tick_idle(self, snap: dict, ob: bool) -> None:
        if not ob:
            self.recover_if_pending(snap)
            return
        in_cooldown = (time.time() - self.state.last_abort) < self.cfg.abort_cooldown
        self.allow_abort = not in_cooldown
        self.log.event("mains_lost", snap, phase=RIDE_THROUGH, cooldown=in_cooldown)
        self.set_phase(RIDE_THROUGH)
        if in_cooldown:
            self.log.event("ride_through_skipped", snap, phase=RIDE_THROUGH)
            self.start_talos(snap)

    def recover_if_pending(self, snap: dict) -> None:
        if self.cfg.dry_run or (time.monotonic() - self.recover_checked) < RECOVER_POLL:
            return
        self.recover_checked = time.monotonic()
        self.state.reload()
        if not self.state.committed:
            self.recover_detail = ""
            return
        ok, detail = nodes_ready(self.cfg, timeout=20)
        if not ok:
            if detail != self.recover_detail:
                self.log.event("recover_waiting", snap, phase=IDLE, stage="nodes", detail=detail, source="monitor")
                self.recover_detail = detail
            return
        self.log.event("recover_nodes_ready", snap, phase=IDLE, source="monitor")
        if self.uncordon(snap):
            self.state.committed = False
            self.recover_detail = ""
            self.log.event("recover_done", snap, phase=IDLE, source="monitor")

    def tick_ride_through(self, snap: dict, ob: bool) -> None:
        if not ob:
            self.log.event(
                "mains_restored",
                snap,
                phase=IDLE,
                outage_seconds=round(self.elapsed()),
            )
            self.set_phase(IDLE)
            return
        if self.elapsed() >= self.cfg.ride_through:
            self.log.event("ride_through_expired", snap, phase=TALOS)
            self.start_talos(snap)

    def start_talos(self, snap: dict) -> None:
        self.set_phase(TALOS)
        argv = [str(TALOS_SCRIPT), "--ups"]
        if self.cfg.dry_run:
            argv.append("--dry-run")
        env = self.cfg.kube_env()
        env["UPS_DEADLINE"] = str(self.cfg.talos_deadline)
        env["UPS_NODES"] = ",".join(f"{name}={addr}" for name, addr in self.cfg.nodes)
        self.log.event("talos_begin", snap, phase=TALOS, dry_run=self.cfg.dry_run)
        try:
            self.proc = subprocess.Popen(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                env=env,
                start_new_session=True,
            )
            os.set_blocking(self.proc.stdout.fileno(), False)
        except OSError as exc:
            self.proc = None
            self.log.event("talos_spawn_failed", snap, phase=TALOS, error=str(exc))
            self.commit(snap)
            self.force_shutdown_nodes(snap)
            self.set_phase(NODES_DOWN)

    def drain_script_output(self) -> None:
        if not self.proc or not self.proc.stdout:
            return
        try:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
        except BlockingIOError:
            return
        except OSError as exc:
            if exc.errno != errno.EAGAIN:
                self.proc_buffer = b""
            return
        if not chunk:
            return
        self.proc_buffer += chunk
        while b"\n" in self.proc_buffer:
            line, self.proc_buffer = self.proc_buffer.split(b"\n", 1)
            self.handle_script_line(line.decode("utf-8", "replace").strip())

    def handle_script_line(self, line: str) -> None:
        if not line.startswith(EVENT_PREFIX):
            if line:
                print(line, file=sys.stderr, flush=True)
            return
        parts = line[len(EVENT_PREFIX):].split()
        if not parts:
            return
        name, fields = parts[0], {}
        for token in parts[1:]:
            if "=" in token:
                key, value = token.split("=", 1)
                fields[key] = value
        snap = self.ups.read()
        self.log.event(name, snap, phase=self.phase, **fields)
        if name == "talos_point_of_no_return":
            self.commit(snap)

    def commit(self, snap: dict | None) -> None:
        if self.committed:
            return
        self.committed = True
        self.allow_abort = False
        if not self.cfg.dry_run:
            self.state.committed = True
        self.log.event("point_of_no_return", snap, phase=self.phase, dry_run=self.cfg.dry_run)
        self.start_pve(snap)

    def start_pve(self, snap: dict | None) -> None:
        # Committed only: a PVE host that was told to shut down stays off until someone
        # powers it on, so a blip the cascade aborts must never reach it.
        if not self.cfg.pve_addr:
            self.pve_done = True
            return
        self.pve_started = time.monotonic()
        self.log.event("pve_begin", snap, phase=self.phase, host=self.cfg.pve_name, node=self.cfg.pve_node)
        if self.cfg.dry_run:
            self.log.event("pve_shutdown_skipped", snap, phase=self.phase, reason="dry_run")
            self.log.event("pve_down", snap, phase=self.phase, reason="dry_run")
            self.pve_done = True
            return
        self.tick_pve(snap)

    def tick_pve(self, snap: dict | None) -> None:
        if self.pve_started is None:
            return
        timed_out = (time.monotonic() - self.pve_started) >= self.cfg.pve_deadline
        if not self.pve_issued:
            # Like the NAS: unreachable is not down. Only an API that accepted the
            # shutdown and then went away counts as down.
            if time.monotonic() - self.pve_last_try >= PVE_RETRY:
                self.pve_last_try = time.monotonic()
                status, body = pve_request(
                    self.cfg, "POST", f"/nodes/{quote(self.cfg.pve_node)}/status", {"command": "shutdown"},
                )
                if status == 200:
                    self.pve_issued = True
                    self.log.event("pve_shutdown_issued", snap, phase=self.phase, status=status)
                    return
                if not self.pve_unreachable_logged or status != 0:
                    self.pve_unreachable_logged = True
                    event = "pve_unreachable" if status == 0 else "pve_shutdown_failed"
                    self.log.event(event, snap, phase=self.phase, status=status, output=body[:200])
            if timed_out:
                self.log.event("pve_timeout", snap, phase=self.phase, reason="not_issued")
                self.pve_done = True
            return
        if not tcp_open(self.cfg.pve_addr, PVE_PORT):
            self.log.event("pve_down", snap, phase=self.phase)
            self.pve_done = True
            return
        if timed_out:
            self.log.event("pve_timeout", snap, phase=self.phase)
            self.pve_done = True

    def tick_talos(self, snap: dict, ob: bool) -> None:
        if self.should_abort(ob):
            self.abort(snap)
            return

        if self.proc and self.proc.poll() is None:
            if self.elapsed() > self.cfg.talos_deadline + 60:
                self.log.event("talos_daemon_deadline", snap, phase=TALOS)
                self.kill_script()
                self.commit(snap)
                self.force_shutdown_nodes(snap)
                self.set_phase(NODES_DOWN)
            return

        rc = self.proc.returncode if self.proc else 127
        self.drain_script_output()
        self.proc = None
        self.log.event("talos_script_exit", snap, phase=TALOS, rc=rc)
        if not self.committed:
            self.commit(snap)
            self.force_shutdown_nodes(snap)
        self.set_phase(NODES_DOWN)

    def should_abort(self, ob: bool) -> bool:
        if ob or not self.allow_abort or self.committed:
            return False
        if self.ol_since is None:
            return False
        return (time.monotonic() - self.ol_since) >= self.cfg.ol_stable

    def kill_script(self) -> None:
        if not self.proc:
            return
        try:
            os.killpg(os.getpgid(self.proc.pid), 15)
            self.proc.wait(timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            try:
                os.killpg(os.getpgid(self.proc.pid), 9)
            except OSError:
                pass
        self.proc = None

    def abort(self, snap: dict) -> None:
        self.log.event("cascade_aborted", snap, phase=TALOS)
        self.kill_script()
        self.uncordon(snap)
        self.state.last_abort = time.time()
        self.set_phase(IDLE)

    def uncordon(self, snap: dict | None) -> bool:
        ok = True
        for name, _ in self.cfg.nodes:
            if self.cfg.dry_run:
                self.log.event("uncordon_skipped", snap, phase=self.phase, node=name, reason="dry_run")
                continue
            rc, out = run(KUBECTL + ["uncordon", name], env=self.cfg.kube_env(), timeout=60)
            if rc != 0:
                ok = False
            self.log.event("uncordon", snap, phase=self.phase, node=name, rc=rc, output=out[:200])
        self.log.event("uncordon_done", snap, phase=self.phase, ok=ok)
        return ok

    def force_shutdown_nodes(self, snap: dict | None) -> None:
        for name, addr in self.cfg.nodes:
            if self.cfg.dry_run:
                self.log.event("force_shutdown_skipped", snap, phase=self.phase, node=name, reason="dry_run")
                continue
            rc, out = run(
                TALOSCTL + ["-n", addr, "shutdown", "--force", "--wait=false"],
                env=self.cfg.kube_env(),
                timeout=60,
            )
            self.log.event("force_shutdown", snap, phase=self.phase, node=name, rc=rc, output=out[:200])

    def tick_nodes_down(self, snap: dict, ob: bool) -> None:
        if self.cfg.dry_run:
            self.log.event("talos_nodes_down", snap, phase=NAS, reason="dry_run")
            self.set_phase(NAS)
            return
        pending = [name for name, addr in self.cfg.nodes if tcp_open(addr, APID_PORT)]
        if not pending:
            self.log.event("talos_nodes_down", snap, phase=NAS)
            self.set_phase(NAS)
            return
        if self.elapsed() < self.cfg.nodes_down_deadline:
            return

        # The script reports only that it ran the commands. If the nodes are still
        # answering, the shutdown did not take - retry from here, where the per-node
        # exit status is logged, before writing them off.
        if not self.nodes_down_escalated:
            self.nodes_down_escalated = True
            self.log.event(
                "talos_nodes_down_timeout", snap, phase=NODES_DOWN,
                pending=",".join(pending), action="escalate",
            )
            self.force_shutdown_nodes(snap)
            self.set_phase(NODES_DOWN)
            return

        self.log.event("talos_nodes_down_giving_up", snap, phase=NAS, pending=",".join(pending))
        self.set_phase(NAS)

    def tick_nas(self, snap: dict, ob: bool) -> None:
        # PBS, which PVE backs up to, is a VM on the NAS: PVE goes first.
        if not self.pve_done:
            return
        if not self.nas_begun:
            self.nas_begun = True
            # the NAS deadline counts from here, not from the wait for PVE
            self.phase_started = time.monotonic()
            self.log.event("nas_begin", snap, phase=NAS, host=self.cfg.nas_host)
            if self.cfg.dry_run:
                self.log.event("nas_shutdown_skipped", snap, phase=NAS, reason="dry_run")
                self.log.event("nas_down", snap, phase=HANDOFF, reason="dry_run")
                self.set_phase(HANDOFF)
                return

        if not self.nas_fired:
            if not tcp_open(self.cfg.nas_host, SSH_PORT):
                if not self.nas_unreachable_logged:
                    self.nas_unreachable_logged = True
                    self.log.event("nas_unreachable", snap, phase=NAS, host=self.cfg.nas_host)
                if self.elapsed() >= self.cfg.nas_deadline:
                    self.log.event("nas_timeout", snap, phase=HANDOFF, reason="unreachable")
                    self.set_phase(HANDOFF)
                return
            self.nas_fired = True
            rc, out = run(self.nas_ssh_argv(), timeout=60)
            self.log.event("nas_shutdown_issued", snap, phase=NAS, rc=rc, output=out[:200])
            return

        if not tcp_open(self.cfg.nas_host, SSH_PORT):
            self.log.event("nas_down", snap, phase=HANDOFF)
            self.set_phase(HANDOFF)
            return
        if self.elapsed() >= self.cfg.nas_deadline:
            self.log.event("nas_timeout", snap, phase=HANDOFF)
            self.set_phase(HANDOFF)

    def nas_ssh_argv(self) -> list[str]:
        return ["ssh"] + nas_ssh_options(self.cfg) + [self.cfg.nas_shutdown_cmd]

    def tick_handoff(self, snap: dict, ob: bool) -> None:
        if not self.handoff_logged:
            self.handoff_logged = True
            self.log.event("handoff", snap, phase=HANDOFF)
            return

        # Normally the Pi is shut down moments from here and this state dies with
        # it. If mains comes back first the bank is never cut, so the servers stay
        # off and the Pi stays up: return to IDLE rather than wedging, and leave
        # the committed marker for recover_if_pending to uncordon once they are back.
        if not ob and self.ol_since is not None:
            if (time.monotonic() - self.ol_since) >= self.cfg.ol_stable:
                self.log.event("cascade_ended", snap, phase=IDLE, reason="mains_restored_after_handoff")
                self.reset_run()
                self.set_phase(IDLE)
            return

        # Own the timing of the final shutdown rather than waiting for upsmon's
        # LB. On this UPS the LB flag comes only from the device's HID status bits
        # and trips at runtime <= 300 - a signal measured as quantised to 60s
        # steps and non-monotonic, which flickered across its own threshold during
        # a real run. battery.charge is monotonic and well behaved, so gate on it.
        # upsmon still does all the actual work: FSD, POWERDOWNFLAG, SHUTDOWNCMD
        # and killpower. We only choose when. This arms strictly after the servers
        # are down, so it cannot fire mid-drain.
        if self.fsd_sent:
            return
        charge = telemetry(snap).get("charge")
        if charge is None or charge > self.cfg.fsd_charge:
            return

        self.fsd_sent = True
        self.log.event("fsd_triggered", snap, phase=HANDOFF, floor=self.cfg.fsd_charge)
        # FSD ends in killpower, which cuts the whole rack
        if self.cfg.dry_run:
            self.log.event("fsd_skipped", snap, phase=HANDOFF, reason="dry_run")
            return
        rc, out = run(["upsmon", "-c", "fsd"], timeout=30)
        self.log.event("fsd_issued", snap, phase=HANDOFF, rc=rc, output=out[:200])


def ceph_health(cfg: Config) -> tuple[bool, str]:
    """Read health from the CephCluster CR.

    Deliberately not `kubectl exec` into rook-ceph-tools: the toolbox does not
    carry the rook_cluster label, so the drain deletes it, and it cannot come
    back until the nodes are uncordoned. Anything that execs into it therefore
    deadlocks against the very uncordon it is gating.
    """
    rc, out = run(
        KUBECTL + ["-n", CEPH_NAMESPACE, "get", "cephcluster", "-o", "json"],
        env=cfg.kube_env(),
        timeout=60,
    )
    if rc != 0:
        return False, f"cephcluster unreadable (rc={rc})"
    try:
        payload = json.loads(out[out.index("{"):out.rindex("}") + 1])
        items = payload.get("items", [])
        health = items[0]["status"]["ceph"]["health"] if items else ""
    except (ValueError, KeyError, IndexError):
        return False, "unparseable cephcluster status"
    if health == "HEALTH_OK":
        return True, health
    return False, health or "no health reported"


def nodes_ready(cfg: Config, timeout: int = 60) -> tuple[bool, str]:
    rc, out = run(KUBECTL + ["get", "nodes", "-o", "json"], env=cfg.kube_env(), timeout=timeout)
    if rc != 0:
        return False, f"api unreachable (rc={rc})"
    try:
        payload = json.loads(out[out.index("{"):out.rindex("}") + 1])
    except (ValueError, KeyError):
        return False, "unparseable node list"
    ready = set()
    for item in payload.get("items", []):
        name = item.get("metadata", {}).get("name")
        for cond in item.get("status", {}).get("conditions", []):
            if cond.get("type") == "Ready" and cond.get("status") == "True":
                ready.add(name)
    missing = [name for name, _ in cfg.nodes if name not in ready]
    if missing:
        return False, "not ready: " + ",".join(missing)
    return True, "all nodes ready"


def cmd_recover(cfg: Config, log: EventLog, state: State) -> int:
    ups = Ups(cfg.ups)
    snap = ups.read()
    log.event("boot", snap, phase=IDLE, committed=state.committed)
    if not state.committed:
        log.event("recover_skipped", snap, phase=IDLE, reason="no committed cascade")
        return 0

    log.event("recover_begin", snap, phase=IDLE)
    cascade = Cascade(cfg, log, state)
    deadline = time.monotonic() + cfg.recover_deadline

    # Nodes Ready is the ONLY precondition. After a power cycle nothing can
    # schedule until the cordon is lifted - including every Ceph daemon - so any
    # gate on Ceph being healthy first can never be satisfied.
    last = ""
    while time.monotonic() < deadline:
        ok, detail = nodes_ready(cfg)
        if ok:
            log.event("recover_nodes_ready", ups.read(), phase=IDLE)
            break
        if detail != last:
            log.event("recover_waiting", ups.read(), phase=IDLE, stage="nodes", detail=detail)
            last = detail
        time.sleep(15)
    else:
        log.event("recover_timeout", ups.read(), phase=IDLE, stage="nodes")
        return 1

    if not cascade.uncordon(ups.read()):
        log.event("recover_failed", ups.read(), phase=IDLE, reason="uncordon failed")
        return 1

    state.committed = False
    log.event("recover_done", ups.read(), phase=IDLE)

    # Informational only, after the marker is cleared: report when storage is
    # actually serving again so the log shows how long the cold start took.
    last = ""
    while time.monotonic() < deadline:
        ok, detail = ceph_health(cfg)
        if ok:
            log.event("recover_ceph_healthy", ups.read(), phase=IDLE, detail=detail)
            return 0
        if detail != last:
            log.event("recover_ceph_waiting", ups.read(), phase=IDLE, detail=detail)
            last = detail
        time.sleep(30)

    log.event("recover_ceph_timeout", ups.read(), phase=IDLE, detail=last)
    return 0


def cert_info(pem: bytes) -> tuple[float | None, list[str]]:
    try:
        proc = subprocess.run(
            ["openssl", "x509", "-noout", "-enddate", "-subject", "-dateopt", "iso_8601", "-nameopt", "RFC2253"],
            input=pem,
            capture_output=True,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None, []
    if proc.returncode != 0:
        return None, []
    expiry, orgs = None, []
    for line in proc.stdout.decode(errors="replace").splitlines():
        key, _, value = line.partition("=")
        if key == "notAfter":
            expiry = datetime.strptime(value.strip(), "%Y-%m-%d %H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
        elif key == "subject":
            orgs = re.findall(r"(?:^|,)O=([^,]+)", value.strip())
    return expiry, orgs


def load_certs(name: str) -> dict[str, bytes]:
    import yaml

    if name == "talosconfig":
        data = yaml.safe_load(TALOSCONFIG.read_text(encoding="utf-8"))
        ctx = data["contexts"][data["context"]]
        pems = {"client": ctx.get("crt"), "ca": ctx.get("ca")}
    else:
        data = yaml.safe_load(KUBECONFIG.read_text(encoding="utf-8"))
        ctx = next(c["context"] for c in data["contexts"] if c["name"] == data["current-context"])
        user = next(u["user"] for u in data["users"] if u["name"] == ctx["user"])
        cluster = next(c["cluster"] for c in data["clusters"] if c["name"] == ctx["cluster"])
        pems = {"client": user.get("client-certificate-data"), "ca": cluster.get("certificate-authority-data")}
    return {kind: base64.b64decode(value) for kind, value in pems.items() if value}


def nas_ssh_authenticates(cfg: Config) -> bool:
    argv = ["ssh", "-v", "-N", "-o", "ClearAllForwardings=yes"] + nas_ssh_options(cfg)
    try:
        proc = subprocess.run(argv, capture_output=True, timeout=20)
        stderr = proc.stderr
    except subprocess.TimeoutExpired as exc:
        stderr = exc.stderr or b""
    except OSError:
        return False
    return b"Authenticated to" in stderr


def nas_ssh_options(cfg: Config) -> list[str]:
    return [
        "-i", str(NAS_SSH_KEY),
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", f"UserKnownHostsFile={NAS_KNOWN_HOSTS}",
        "-o", "ConnectTimeout=10",
        f"{cfg.nas_user}@{cfg.nas_host}",
    ]


def prom_labels(labels: dict[str, str]) -> str:
    if not labels:
        return ""
    inner = ",".join(f'{key}="{value}"' for key, value in labels.items())
    return "{" + inner + "}"


def cmd_check(cfg: Config) -> int:
    checks: list[tuple[dict[str, str], bool]] = []
    expiries: list[tuple[dict[str, str], float]] = []

    def record(ok: bool, **labels: str) -> None:
        checks.append((labels, ok))
        print(f"{'ok  ' if ok else 'FAIL'} {' '.join(f'{k}={v}' for k, v in labels.items())}", file=sys.stderr)

    for name in ("talosconfig", "kubeconfig"):
        try:
            certs = load_certs(name)
        except (OSError, ValueError, KeyError, StopIteration, TypeError) as exc:
            print(f"{name}: {exc!r}", file=sys.stderr)
            certs = {}
        record(bool(certs), check="config_readable", file=name)
        for kind, pem in certs.items():
            expiry, orgs = cert_info(pem)
            record(expiry is not None, check="cert_parsable", file=name, cert=kind)
            if expiry is not None:
                expiries.append(({"file": name, "cert": kind}, expiry))
            if name == "talosconfig" and kind == "client":
                record(any(org in TALOS_ROLES for org in orgs), check="talos_role")

    env = cfg.kube_env()
    for name, addr in cfg.nodes:
        rc, _ = run(TALOSCTL + ["-e", addr, "-n", addr, "version", "--short"], env=env, timeout=30)
        record(rc == 0, check="talos_api", target=name)

    rc, _ = run(KUBECTL + ["--request-timeout=20s", "get", "--raw=/readyz"], env=env, timeout=30)
    record(rc == 0, check="kube_api")
    for verb, resource, extra in KUBE_PERMISSIONS:
        # --quiet: answer by exit code only. kubectl warns on stderr for cluster-scoped resources.
        rc, _ = run(KUBECTL + ["--request-timeout=20s", "auth", "can-i", "--quiet", verb, resource] + extra, env=env, timeout=30)
        record(rc == 0, check="kube_rbac", verb=verb, resource=resource)

    record(nas_ssh_authenticates(cfg), check="nas_ssh")

    if cfg.pve_addr:
        status, body = pve_request(cfg, "GET", "/access/permissions?" + urlencode({"path": f"/nodes/{cfg.pve_node}"}))
        record(status == 200, check="pve_api")
        try:
            privileges = json.loads(body)["data"].get(f"/nodes/{cfg.pve_node}", {})
        except (ValueError, KeyError, AttributeError, TypeError):
            privileges = {}
        record(bool(privileges.get(PVE_PRIVILEGE)), check="pve_permission")

    lines = [
        "# HELP ups_cascade_check_success 1 if a check of the UPS cascade's credentials and reach passed.",
        "# TYPE ups_cascade_check_success gauge",
    ]
    lines += [f"ups_cascade_check_success{prom_labels(labels)} {int(ok)}" for labels, ok in checks]
    lines += [
        "# HELP ups_cascade_cert_expiry_timestamp_seconds notAfter of a certificate the UPS cascade uses.",
        "# TYPE ups_cascade_cert_expiry_timestamp_seconds gauge",
    ]
    lines += [f"ups_cascade_cert_expiry_timestamp_seconds{prom_labels(labels)} {int(ts)}" for labels, ts in expiries]
    lines += [
        "# HELP ups_cascade_check_timestamp_seconds When the UPS cascade check last ran.",
        "# TYPE ups_cascade_check_timestamp_seconds gauge",
        f"ups_cascade_check_timestamp_seconds {int(time.time())}",
    ]

    TEXTFILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = TEXTFILE.with_suffix(".tmp")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o644)
    os.replace(tmp, TEXTFILE)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode", required=True)
    sub.add_parser("monitor")
    sub.add_parser("recover")
    sub.add_parser("check")
    note = sub.add_parser("note")
    note.add_argument("event")
    args = parser.parse_args()

    if args.mode == "check":
        return cmd_check(Config())

    os.umask(0o027)
    cfg = Config()
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    log = EventLog(EVENTS_PATH)
    state = State(STATE_PATH)

    if args.mode == "note":
        log.event(args.event, Ups(cfg.ups).read())
        return 0
    if args.mode == "recover":
        return cmd_recover(cfg, log, state)

    try:
        Cascade(cfg, log, state).run_forever()
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
