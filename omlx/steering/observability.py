"""Structured event log and counters for the model ECG detector.

One JSON object per line in ``~/omlx-ecg-data/logs/steer.jsonl``
(``OMLX_ECG_LOG_DIR`` overrides the directory, ``OMLX_ECG_LOG=0`` turns
writing off). The serving path never raises because of a log write.

Those two variables and ``OMLX_ECG_PINS`` exist for debugging a running
server. They change where the trace or the pin file is read; a pin file that
does not match the tree disables the aliases, but a stock request still returns
what it would without steering.
"""

from __future__ import annotations

import json
import logging
import os
import time
import threading
from collections import deque
from datetime import datetime
from pathlib import Path

logger = logging.getLogger("omlx.steering")

LOG_DIR = Path(os.environ.get("OMLX_ECG_LOG_DIR") or Path.home() / "omlx-ecg-data" / "logs")
LOG_FILE = LOG_DIR / "steer.jsonl"
MAX_BYTES = 8 * 1024 * 1024
RECENT_ERRORS = 20
MAX_DETAIL = 300
ENABLED = os.environ.get("OMLX_ECG_LOG", "1") != "0"

_lock = threading.Lock()
_stats = {"requests": 0, "errors": 0}
_started = time.time()
_recent: deque = deque(maxlen=RECENT_ERRORS)


def _clip(value: str) -> str:
    return value if len(value) <= MAX_DETAIL else value[:MAX_DETAIL] + "..."


def event(name: str, **fields) -> None:
    """Append one record. A failed write is debug-logged, never raised."""
    record = {
        "ts": datetime.now().astimezone().isoformat(timespec="seconds"),
        "event": name,
        **fields,
    }
    if name == "error" and isinstance(record.get("detail"), str):
        record["detail"] = _clip(record["detail"])
    try:
        line = json.dumps(record, ensure_ascii=False) + "\n"
    except (TypeError, ValueError) as exc:
        logger.debug("steering: log record not serialisable: %s", exc)
        line = None
    with _lock:
        if name == "error":
            _stats["errors"] += 1
            _recent.append(record)
        if line is None or not ENABLED:
            return
        try:
            LOG_DIR.mkdir(parents=True, exist_ok=True)
            if LOG_FILE.exists() and LOG_FILE.stat().st_size >= MAX_BYTES:
                LOG_FILE.replace(LOG_FILE.with_suffix(".jsonl.1"))
            with LOG_FILE.open("a", encoding="utf-8") as fh:
                fh.write(line)
        except OSError as exc:
            logger.debug("steering: log write failed: %s", exc)


def started_at() -> float:
    """Unix time of the first counted event since the last reset."""
    with _lock:
        return _started


def reset() -> None:
    """Drop every counter and restart the window."""
    global _started
    with _lock:
        _stats.clear()
        _stats.update({"requests": 0, "errors": 0})
        _started = time.time()


def count(key: str, n: int = 1, *, alias: str | None = None) -> None:
    """Add to a counter, optionally scoped to one alias with ``key@alias``."""
    with _lock:
        if alias:
            key = f"{key}@{alias}"
        _stats[key] = _stats.get(key, 0) + n


def counts() -> dict:
    """Copy of the counters, taken under the lock that guards them."""
    with _lock:
        return dict(_stats)


def snapshot() -> dict:
    with _lock:
        return {"log_file": LOG_FILE.name, "stats": dict(_stats), "recent_errors": list(_recent)}
