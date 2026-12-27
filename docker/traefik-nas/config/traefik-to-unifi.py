"""Replacement for traefiktounifi.runner that survives short UniFi/Traefik outages."""

import logging
import time

from traefiktounifi import app

logger = logging.getLogger("traefik-to-unifi")

SYNC_INTERVAL = 60
RETRY_INTERVAL = 15
MAX_OUTAGE = 600

syncer = app.TraefikToUnifi()
failing_since = None

while True:
    try:
        syncer.sync()
    except Exception as exc:
        now = time.monotonic()
        if failing_since is None:
            failing_since = now
        if now - failing_since >= MAX_OUTAGE:
            raise
        logger.warning("Sync failed, retrying in %ss: %s", RETRY_INTERVAL, exc)
        # sync() records the hostnames as synced before it talks to UniFi, start clean to force a full sync
        syncer = app.TraefikToUnifi()
        time.sleep(RETRY_INTERVAL)
    else:
        if failing_since is not None:
            logger.info("Sync recovered.")
            failing_since = None
        time.sleep(SYNC_INTERVAL)
