"""Owner actions for the dashboard: the work board, decisions and live sessions.

Reading is always available when a work root is configured. Writing exists
only when the server is started with actions enabled, and every write goes
through the same validated functions as ``work-items.py act`` / ``decide``.
"""

from __future__ import annotations

import hmac
import importlib.util
import os
import secrets
import subprocess
import threading
from pathlib import Path
from typing import Any, Optional

_LIB = Path(__file__).resolve().parents[1] / "agents" / "lib" / "work-items.py"
MAX_BODY_BYTES = 64 * 1024
SESSION_STATES = frozenset({"busy", "idle", "prompt", "unknown", "untmuxed"})


def _load_work_items() -> Any:
    spec = importlib.util.spec_from_file_location("shipyard_work_items", _LIB)
    if spec is None or spec.loader is None:
        raise RuntimeError("work-items module is unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Management:
    def __init__(self, work_root: Optional[Path] = None, *, actions: bool = False,
                 sessions_cmd: Optional[str] = None):
        self.work_root = Path(work_root).expanduser() if work_root else None
        if self.work_root is not None and not self.work_root.is_dir():
            raise ValueError("work root is not a directory")
        # Without a work root there is nothing to act on.
        self.actions = bool(actions and self.work_root is not None)
        self.sessions_cmd = (sessions_cmd or "").strip() or None
        self.token = secrets.token_urlsafe(32)
        self._lock = threading.Lock()
        self._items = _load_work_items()

    @property
    def error_type(self) -> type:
        return self._items.ActionError

    def token_matches(self, value: Optional[str]) -> bool:
        return bool(value) and hmac.compare_digest(value.encode("utf-8"), self.token.encode("utf-8"))

    def session(self) -> dict[str, Any]:
        return {
            "actions": self.actions,
            "token": self.token if self.actions else None,
            "work": self.work_root is not None,
            "sessions": self.sessions_cmd is not None,
        }

    def work(self) -> dict[str, Any]:
        if self.work_root is None:
            return {"configured": False, "actions": False, "generated": None, "projects": [], "items": []}
        with self._lock:
            payload = self._items.fleet(str(self.work_root))
        return {"configured": True, "actions": self.actions, **payload}

    def sessions(self) -> dict[str, Any]:
        if self.sessions_cmd is None:
            return {"configured": False, "available": False, "sessions": []}
        try:
            done = subprocess.run(self.sessions_cmd, shell=True, capture_output=True, text=True, timeout=10,
                                  stdin=subprocess.DEVNULL, env=dict(os.environ))
        except (OSError, subprocess.SubprocessError):
            return {"configured": True, "available": False, "sessions": []}
        if done.returncode != 0:
            return {"configured": True, "available": False, "sessions": []}
        rows = []
        for line in done.stdout.splitlines()[:200]:
            parts = line.split("\t")
            if len(parts) < 3 or not parts[0]:
                continue
            state = parts[1] if parts[1] in SESSION_STATES else "unknown"
            rows.append({"name": parts[0][:80], "state": state, "project": os.path.basename(parts[2].rstrip("/"))[:80],
                         "detail": (parts[3] if len(parts) > 3 else "")[:120]})
        return {"configured": True, "available": True, "sessions": rows}

    def act(self, body: dict[str, Any]) -> dict[str, Any]:
        ids = body.get("ids") if isinstance(body.get("ids"), list) else [body.get("id")]
        with self._lock:
            done = self._items.act(str(self.work_root), str(body.get("action") or ""), [str(i) for i in ids])
        return {"ok": True, "done": done}

    def decide(self, body: dict[str, Any]) -> dict[str, Any]:
        with self._lock:
            row = self._items.decide(str(self.work_root), str(body.get("id") or ""), str(body.get("decision") or ""),
                                     body.get("build_now") is True, str(body.get("reason") or ""))
        return {"ok": True, "decision": row["decision"], "build_now": row.get("build") == "now"}
