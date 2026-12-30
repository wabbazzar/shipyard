"""The Work view's endpoints: reads, and writes that exist only when enabled."""

from __future__ import annotations

import http.client
import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from dashboard.management import _load_work_items
from dashboard.tests.test_server import RunningServer, encode, row

wi = _load_work_items()
PROPOSED = "mentat:alpha:aaaaaaaa"
TICKETED = "mentat:alpha:bbbbbbbb"
SHIPPED = "mentat:alpha:cccccccc"


class ManagementTest(unittest.TestCase):
    actions = True
    sessions_cmd: str | None = "printf 'travel\\tbusy\\t/code/alpha\\ttmux:travel:0.0 (claude)\\nodd\\tweird\\t/code/beta\\n'"

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        base = Path(self.temporary.name).resolve()
        self.events = base / "events"
        self.events.mkdir()
        (self.events / (datetime.now(timezone.utc).strftime("%Y-%m-%d") + ".jsonl")).write_bytes(
            encode(row("job.start", seconds_ago=3)))
        self.fleet = base / "fleet"
        self.project = self.fleet / "alpha"
        for folder in ("data", ".agents", "docs/tickets/pending"):
            (self.project / folder).mkdir(parents=True)
        (self.project / ".agents/config.toml").write_text("[build]\nticket_mode = true\n")
        (self.project / "docs/tickets/pending/007.md").write_text(
            f"# Fix the widget\n\n- **Status**: Ready\n- **Item**: `{TICKETED}`\n")
        wi.append_events(str(self.project), [
            wi.make_event(PROPOSED, "proposed", "design", {"title": "Trim the cache"}),
            wi.make_event(TICKETED, "proposed", "design", {"title": "Fix the widget"}),
            wi.make_event(TICKETED, "approved", "owner", {}),
            wi.make_event(TICKETED, "ticketed", "build", {
                "path": "docs/tickets/pending/007.md", "number": 7, "title": "Fix the widget", "status": "Ready"}),
            wi.make_event(SHIPPED, "proposed", "design", {"title": "Old work"}),
            wi.make_event(SHIPPED, "approved", "owner", {}),
            wi.make_event(SHIPPED, "shipped", "build", {}),
        ])
        self.running = RunningServer(self.events, work_root=self.fleet, actions=self.actions,
                                     sessions_cmd=self.sessions_cmd)
        self.origin = f"http://127.0.0.1:{self.running.port}"

    def tearDown(self) -> None:
        self.running.close()
        self.temporary.cleanup()

    def call(self, method: str, path: str, body: object = None, headers: dict[str, str] | None = None):
        connection = http.client.HTTPConnection("127.0.0.1", self.running.port, timeout=5)
        payload = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
        connection.request(method, path, body=payload, headers=headers or {})
        response = connection.getresponse()
        raw = response.read()
        connection.close()
        return response.status, json.loads(raw) if raw else None

    def good_headers(self) -> dict[str, str]:
        token = self.call("GET", "/api/session")[1]["token"]
        return {"Content-Type": "application/json", "Origin": self.origin, "X-Shipyard-Token": token}

    def states(self) -> dict[str, str]:
        return {i["id"]: i["state"] for i in self.call("GET", "/api/work")[1]["items"]}

    def ledger(self) -> bytes:
        decisions = self.project / "data" / "decisions.jsonl"
        return (self.project / "data" / "work-items.jsonl").read_bytes() + (
            decisions.read_bytes() if decisions.exists() else b"")


class ReadEndpoints(ManagementTest):
    def test_work_lists_the_fleet_with_item_states(self) -> None:
        status, body = self.call("GET", "/api/work")
        self.assertEqual(status, 200)
        self.assertTrue(body["configured"] and body["actions"])
        self.assertEqual(self.states(), {PROPOSED: "proposed", TICKETED: "ticketed", SHIPPED: "shipped"})
        self.assertEqual(body["projects"][0]["name"], "alpha")

    def test_sessions_come_from_the_configured_command_with_bounded_fields(self) -> None:
        status, body = self.call("GET", "/api/sessions")
        self.assertEqual(status, 200)
        self.assertEqual(body["sessions"], [
            {"name": "travel", "state": "busy", "project": "alpha", "detail": "tmux:travel:0.0 (claude)"},
            {"name": "odd", "state": "unknown", "project": "beta", "detail": ""}])

    def test_session_issues_a_token_and_reads_take_no_query(self) -> None:
        status, body = self.call("GET", "/api/session")
        self.assertEqual(status, 200)
        self.assertTrue(body["actions"] and len(body["token"]) >= 32)
        self.assertEqual(self.call("GET", "/api/work?x=1")[0], 400)


class WriteEndpoints(ManagementTest):
    def refuse(self, expected: int, path: str, body: object, headers: dict[str, str]) -> dict:
        before = self.ledger()
        status, payload = self.call("POST", path, body, headers)
        self.assertEqual(status, expected, payload)
        self.assertEqual(self.ledger(), before, "a refused request must write nothing")
        return payload

    def test_each_missing_safeguard_refuses_and_writes_nothing(self) -> None:
        good = self.good_headers()
        body = {"id": PROPOSED, "decision": "approve"}
        without = lambda key: {k: v for k, v in good.items() if k != key}  # noqa: E731
        self.assertEqual(self.refuse(403, "/api/decision", body, without("X-Shipyard-Token"))["error"]["code"], "missing_token")
        self.refuse(403, "/api/decision", body, dict(good, **{"X-Shipyard-Token": "x" * 43}))
        self.assertEqual(self.refuse(403, "/api/decision", body, without("Origin"))["error"]["code"], "foreign_origin")
        self.refuse(403, "/api/decision", body, dict(good, Origin="http://evil.example"))
        self.refuse(415, "/api/decision", body, dict(good, **{"Content-Type": "text/plain"}))
        self.refuse(400, "/api/decision", b"[1]", good)
        self.refuse(400, "/api/decision", b"{not json", good)
        self.refuse(405, "/api/events", body, good)
        self.refuse(405, "/api/decision?x=1", body, good)

    def test_invalid_and_wrong_state_requests_are_refused(self) -> None:
        good = self.good_headers()
        self.refuse(400, "/api/decision", {"id": PROPOSED, "decision": "maybe"}, good)
        self.refuse(404, "/api/decision", {"id": "mentat:alpha:ffffffff", "decision": "approve"}, good)
        self.assertEqual(self.refuse(409, "/api/decision", {"id": SHIPPED, "decision": "approve"}, good)["error"]["code"], "wrong_state")
        self.refuse(400, "/api/work/action", {"action": "launch", "id": TICKETED}, good)
        self.refuse(409, "/api/work/action", {"action": "build_now", "id": PROPOSED}, good)
        self.refuse(409, "/api/work/action", {"action": "drop", "id": SHIPPED}, good)
        self.refuse(404, "/api/work/action", {"action": "drop", "ids": [PROPOSED, "mentat:alpha:ffffffff"]}, good)
        self.refuse(400, "/api/work/action", {"action": "build_now", "ids": [TICKETED, SHIPPED]}, good)

    def test_approve_and_build_records_the_decision_line_the_crews_read(self) -> None:
        status, body = self.call("POST", "/api/decision",
                                 {"id": PROPOSED, "decision": "approve", "build_now": True, "reason": "go"},
                                 self.good_headers())
        self.assertEqual((status, body), (200, {"ok": True, "decision": "approve", "build_now": True}))
        line = json.loads((self.project / "data" / "decisions.jsonl").read_text().strip())
        self.assertEqual({k: line[k] for k in ("proposal_id", "decision", "reason", "build")},
                         {"proposal_id": PROPOSED, "decision": "approve", "reason": "go", "build": "now"})
        self.assertEqual(self.states()[PROPOSED], "approved")

    def test_deny_build_now_drop_and_undo_change_the_board(self) -> None:
        good = self.good_headers()
        self.assertEqual(self.call("POST", "/api/decision", {"id": PROPOSED, "decision": "deny", "reason": "no"}, good)[0], 200)
        self.assertEqual(self.states()[PROPOSED], "denied")
        self.assertEqual(self.call("POST", "/api/work/action", {"action": "build_now", "id": TICKETED}, good)[0], 200)
        item = next(i for i in self.call("GET", "/api/work")[1]["items"] if i["id"] == TICKETED)
        self.assertTrue(item["build_now"])
        self.assertEqual(self.call("POST", "/api/work/action", {"action": "drop", "ids": [TICKETED]}, good)[1], {"ok": True, "done": 1})
        self.assertEqual(self.states()[TICKETED], "superseded")
        self.assertEqual(self.call("POST", "/api/work/action", {"action": "reopen", "id": TICKETED}, good)[0], 200)
        self.assertNotEqual(self.states()[TICKETED], "superseded")


class ActionsOff(ManagementTest):
    actions = False
    sessions_cmd = None

    def test_writes_are_refused_exactly_as_before_and_no_token_is_issued(self) -> None:
        session = self.call("GET", "/api/session")[1]
        self.assertEqual((session["actions"], session["token"], session["sessions"]), (False, None, False))
        before = self.ledger()
        for path in ("/api/decision", "/api/work/action"):
            status, body = self.call("POST", path, {"id": PROPOSED, "decision": "approve"},
                                     {"Content-Type": "application/json", "Origin": self.origin,
                                      "X-Shipyard-Token": self.running.server.management.token})
            self.assertEqual((status, body["error"]["code"]), (405, "method_not_allowed"))
        self.assertEqual(self.ledger(), before)
        self.assertFalse(self.call("GET", "/api/work")[1]["actions"])
        self.assertEqual(self.call("GET", "/api/sessions")[1], {"configured": False, "available": False, "sessions": []})


class NoWorkRoot(unittest.TestCase):
    def test_actions_without_a_work_root_stay_off(self) -> None:
        from dashboard.management import Management
        manager = Management(None, actions=True)
        self.assertFalse(manager.actions)
        self.assertEqual(manager.work()["configured"], False)


del ManagementTest

if __name__ == "__main__":
    unittest.main()
