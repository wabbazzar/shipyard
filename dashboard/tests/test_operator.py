from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tempfile
import threading
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

from dashboard import operator as operator_module
from dashboard.operator import (
    MAX_ATTENTION,
    MAX_EVIDENCE,
    MAX_GRAPH_EVIDENCE_IDS,
    MAX_RUNTIME_EVENTS_PER_NODE,
    MAX_STORY_BEATS,
    OPERATOR_VIEW_SCHEMA_VERSION,
    InspectionCache,
    OperatorDataError,
    collect_change_metrics,
    compose_operator_document,
    load_presentation_topology,
)


NOW = datetime(2026, 8, 1, 12, 0, 0, tzinfo=timezone.utc)


def inspection_fixture(project_path: str | None = None) -> dict[str, object]:
    fleet = []
    if project_path is not None:
        fleet.append(
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "project_path": project_path,
                "roles": ["build"],
                "state": "no_fault_observed",
            }
        )
    return {
        "schema_version": 1,
        "meta": {
            "rule_version": "shipyard-inspect-v1",
            "core_root": "/private/SECRET_CORE",
            "unit_dir": "/private/SECRET_UNITS",
        },
        "summary": {"fleet_state": "degraded_observed", "attention_count": 1},
        "fleet": fleet,
        "effectiveness": [
            {
                "key": "bugs_caught_and_fixed",
                "benchmark_label": "Trial benchmark",
                "target_operator": "gte",
                "target_value": 1,
                "unit": "bugs",
                "state": "partial",
                "value": None,
                "evidence_ids": ["e-safe"],
                "limitations": ["missing_bug_fix_lineage"],
            },
            {
                "key": "features_shipped_end_to_end",
                "benchmark_label": "Trial benchmark",
                "target_operator": "gte",
                "target_value": 1,
                "unit": "projects",
                "state": "measured",
                "value": 2,
                "evidence_ids": ["e-safe"],
                "limitations": [],
            },
        ],
        "priorities": [
            {
                "id": "priority-safe",
                "rank": 1,
                "category": "instrumentation_gap",
                "scope": "shipyard_core",
                "claim_kind": "derived",
                "title": "Close outcome lineage",
                "evidence_ids": ["e-safe"],
                "limitations": [],
            }
        ],
        "attention": [
            {
                "id": "attention-safe",
                "project_id": "project-safe",
                "kind": "open_proposal",
                "title": "SECRET MODEL RESULT BODY",
                "detected_at": "2026-08-01T10:00:00Z",
                "severity_advisory": "high",
                "evidence_ids": ["e-safe"],
                "limitations": ["approval_action_not_persisted"],
            }
        ],
        "coverage": [
            {
                "project_id": "project-safe",
                "source": "events",
                "state": "partial",
                "reason": "parse_gap",
                "records_total": 4,
                "records_valid": 3,
                "limitations": ["SECRET /private/coverage.jsonl"],
            }
        ],
        "evidence": [
            {
                "id": "e-safe",
                "project_id": "project-safe",
                "source": "events",
                "claim_kind": "fact",
                "kind": "job_result",
                "observed_at": "2026-08-01T10:00:00Z",
                "source_ref": "file:/private/SECRET_FILE.jsonl:pointer:/0",
                "fields": {"filename": "SECRET_FILE.jsonl", "message": "SECRET MESSAGE"},
                "limitations": [],
            }
        ],
    }


def relationships_fixture() -> dict[str, object]:
    return {
        "schema_version": 1,
        "kind": "shipyard.operator.relationships",
        "window": "24h",
        "sources": {
            "claude": {
                "provider": "claude",
                "state": "available",
                "coverage": {"state": "complete", "files_scanned": 1},
                "caller_callee": [
                    {
                        "provider": "claude",
                        "bucket": "2026-08-01T10:00:00Z",
                        "caller_id": "actor-safe",
                        "callee_id": "callee-safe",
                        "first_timestamp": "2026-08-01T10:00:00Z",
                        "last_timestamp": "2026-08-01T10:01:00Z",
                        "count": 2,
                        "completion": "completed",
                    }
                ],
                "skill_invocations": [
                    {
                        "provider": "claude",
                        "bucket": "2026-08-01T10:00:00Z",
                        "actor_id": "actor-safe",
                        "skill_id": "execute-ticket",
                        "first_timestamp": "2026-08-01T10:00:00Z",
                        "last_timestamp": "2026-08-01T10:00:00Z",
                        "count": 1,
                    }
                ],
                "limitations": [],
            },
            "codex": {
                "provider": "codex",
                "state": "partial",
                "coverage": {"state": "partial"},
                "caller_callee": [],
                "skill_invocations": [],
                "limitations": [{"code": "skill_marker_coverage_partial", "state": "partial"}],
            },
            "hermes": {
                "provider": "hermes",
                "state": "unknown",
                "coverage": {"state": "unknown"},
                "caller_callee": None,
                "skill_invocations": None,
                "limitations": [{"code": "unsupported_provider", "state": "unknown"}],
            },
        },
    }


def events_fixture(*, base_sha: str | None = None, head_sha: str | None = None) -> list[dict[str, object]]:
    common = {
        "project_id": "project-safe",
        "project": "demo",
        "role": "build",
        "run_id": "a" * 32,
    }
    rows: list[dict[str, object]] = [
        {**common, "ts": "2026-08-01T10:00:00Z", "event": "job.start"},
        {
            **common,
            "ts": "2026-08-01T10:01:00Z",
            "event": "build.work.outcome",
            "work_id": "work-safe",
            "classification": "ATTEMPT",
            "outcome": "pr_opened",
            "commit_sha": head_sha,
            "base_sha": base_sha,
            "head_sha": head_sha,
            "result_path": "/private/SECRET_RESULT.json",
        },
        {
            **common,
            "ts": "2026-08-01T10:02:00Z",
            "event": "job.end",
            "status": "ok",
            "input_tokens": 100,
            "cache_read_tokens": 20,
            "output_tokens": 10,
        },
        {
            "ts": "2026-08-01T10:03:00Z",
            "event": "release.critique",
            "role": "release",
            "critique_id": "b" * 64,
        },
        {
            "ts": "2026-08-01T10:04:00Z",
            "event": "release.critique.delivery",
            "role": "release",
            "critique_id": "b" * 64,
            "disposition": "deposited",
        },
    ]
    return rows


class OperatorComposerTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repo_root = Path(__file__).resolve().parents[2]
        self.topology = load_presentation_topology(self.repo_root / "docs" / "shipyard-data.json")

    def compose(self, **overrides: object) -> dict[str, object]:
        values: dict[str, object] = {
            "window": "24h",
            "generated_at": NOW,
            "summary": {
                "counts": {"healthy": 1, "running": 0, "stale": 0, "failed": 0, "actionable": 0},
                "latest_timestamp": "2026-08-01T10:04:00Z",
                "services": [{"project": "demo", "role": "build", "state": "healthy", "last_activity": "2026-08-01T10:02:00Z"}],
                "actionables": [],
            },
            "events": events_fixture(),
            "inspection": inspection_fixture(),
            "relationships": relationships_fixture(),
            "topology": self.topology,
            "inspection_state": "fresh",
            "refresh_age_seconds": 12,
        }
        values.update(overrides)
        return compose_operator_document(**values)  # type: ignore[arg-type]

    def test_document_is_versioned_bounded_and_unknown_is_not_green(self) -> None:
        document = self.compose()
        self.assertEqual(document["schema_version"], OPERATOR_VIEW_SCHEMA_VERSION)
        self.assertEqual(document["kind"], "shipyard.operator")
        self.assertEqual(document["metadata"]["inspection_state"], "fresh")
        states = {item["id"]: item["state"] for item in document["promises"]}
        self.assertEqual(states["promise:bugs_caught_and_fixed"], "unverified")
        self.assertEqual(states["promise:features_shipped_end_to_end"], "verified")
        self.assertEqual(len(states), 8)
        self.assertLessEqual(len(document["attention"]), MAX_ATTENTION)
        self.assertLessEqual(len(document["evidence"]), MAX_EVIDENCE)
        self.assertLessEqual(len(document["narrative"]["beats"]), MAX_STORY_BEATS)

    def test_nonverified_states_explain_reason_impact_and_action(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["build"],
                "state": "no_fault_observed",
            }
        ]
        runtime_events = [
            {
                "project": "demo",
                "role": "build",
                "svc": "demo-helldiver",
                "ts": "2026-08-01T10:00:00Z",
                "event": "job.start",
            },
            {
                "project": "demo",
                "role": "build",
                "svc": "demo-helldiver",
                "ts": "2026-08-01T10:01:00Z",
                "event": "job.end",
                "status": "abort",
                "reason": "dirty",
            },
        ]

        document = self.compose(
            summary={
                "counts": {"healthy": 0, "running": 0, "stale": 0, "failed": 0, "actionable": 0},
                "latest_timestamp": "2026-08-01T10:01:00Z",
                "services": [
                    {
                        "project": "demo",
                        "role": "build",
                        "svc": "demo-helldiver",
                        "state": "unknown",
                        "last_activity": "2026-08-01T10:01:00Z",
                        "terminal_status": "abort",
                        "terminal_reason": "dirty",
                    }
                ],
                "actionables": [],
            },
            inspection=inspection,
            runtime_events=runtime_events,
        )

        for promise in document["promises"]:
            if promise["state"] != "verified":
                self.assertRegex(promise["reason_code"], r"^[a-z0-9_]+$")
                self.assertTrue(promise["reason"])
                self.assertTrue(promise["impact"])
                self.assertTrue(promise["action"])
        runtime = next(node for node in document["topology"]["runtime_nodes"] if node["project_id"] == "project-safe")
        self.assertEqual((runtime["terminal_status"], runtime["terminal_reason"]), ("abort", "dirty"))
        self.assertEqual(runtime["reason_code"], "recorded_early_stop")
        self.assertIn("not an outage", runtime["impact"].lower())
        self.assertNotIn("dirty", runtime["reason"].lower())

    def test_project_role_runtime_survives_global_event_cap(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["build"],
                "state": "no_fault_observed",
            },
            {
                "project_id": "project-other",
                "project_name": "other",
                "roles": ["medic"],
                "state": "no_fault_observed",
            },
        ]
        unrelated = [
            {
                "project": "other",
                "role": "medic",
                "svc": "other-suk",
                "ts": f"2026-08-01T11:{index // 60:02d}:{index % 60:02d}Z",
                "event": "medic.scan",
            }
            for index in range(2_000)
        ]
        runtime_events = [
            {
                "project": "demo",
                "role": "build",
                "svc": "demo-helldiver",
                "ts": "2026-08-01T10:00:00Z",
                "event": "job.start",
            },
            {
                "project": "demo",
                "role": "build",
                "svc": "demo-helldiver",
                "ts": "2026-08-01T10:01:00Z",
                "event": "job.end",
                "status": "abort",
                "reason": "dirty",
            },
        ]
        document = self.compose(
            events=unrelated,
            inspection=inspection,
            runtime_events=runtime_events,
            event_stream_truncated=True,
        )

        runtime = next(node for node in document["topology"]["runtime_nodes"] if node["project_id"] == "project-safe")
        self.assertEqual(runtime["observed_count"], 2)
        self.assertEqual(runtime["last_activity"], "2026-08-01T10:01:00Z")
        self.assertEqual((runtime["terminal_status"], runtime["terminal_reason"]), ("abort", "dirty"))
        self.assertEqual(runtime["evidence_count"], 2)
        evidence = {row["id"]: row for row in document["evidence"]}
        self.assertTrue(
            all(evidence[evidence_id]["project_id"] == "project-safe" for evidence_id in runtime["evidence_ids"])
        )
        other = next(node for node in document["topology"]["runtime_nodes"] if node["project_id"] == "project-other")
        self.assertFalse(set(other["evidence_ids"]) & set(runtime["evidence_ids"]))

    def test_scope_separates_fleet_projects_event_coverage_and_unattributed(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["build"],
                "state": "no_fault_observed",
            },
            {
                "project_id": "project-other",
                "project_name": "other",
                "roles": ["medic"],
                "state": "degraded_observed",
            },
        ]
        inspection["coverage"] = [
            {
                "project_id": "project-safe",
                "source": "events",
                "state": "available",
                "reason": "ok",
                "records_total": 4,
                "records_valid": 4,
                "records_invalid": 0,
                "records_out_of_window": 0,
                "limitations": [],
            },
            {
                "project_id": "project-other",
                "source": "events",
                "state": "partial",
                "reason": "malformed",
                "records_total": 7,
                "records_valid": 5,
                "records_invalid": 2,
                "records_out_of_window": 0,
                "limitations": [],
            },
            {
                "project_id": None,
                "source": "events_attribution",
                "state": "available",
                "reason": "ok",
                "records_total": 20,
                "records_valid": 11,
                "records_unattributed": 8,
                "records_ambiguous": 1,
                "records_out_of_window": 0,
                "limitations": [],
            },
        ]

        scope = self.compose(inspection=inspection)["metadata"]["scope"]
        self.assertEqual((scope["kind"], scope["label"]), ("current_user_fleet", "Current-user Shipyard fleet"))
        self.assertEqual(
            [(row["project_id"], row["project_label"]) for row in scope["projects"]],
            [("project-safe", "demo"), ("project-other", "other")],
        )
        by_project = {row["project_id"]: row for row in scope["projects"]}
        self.assertEqual(by_project["project-safe"]["events"]["records_valid"], 4)
        self.assertEqual(by_project["project-other"]["events"]["records_invalid"], 2)
        self.assertEqual(scope["unattributed"]["records_unattributed"], 8)
        self.assertEqual(scope["unattributed"]["records_ambiguous"], 1)
        self.assertNotIn("event_root", json.dumps(scope))

    def test_fleet_role_reduction_uses_only_installed_project_constituents(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-alpha",
                "project_name": "alpha",
                "roles": ["build"],
                "state": "no_fault_observed",
            },
            {
                "project_id": "project-beta",
                "project_name": "beta",
                "roles": ["build"],
                "state": "degraded_observed",
            },
        ]
        summary = {
            "counts": {"healthy": 1, "running": 0, "stale": 1, "failed": 2, "actionable": 0},
            "latest_timestamp": "2026-08-01T11:01:00Z",
            "services": [
                {"project": "alpha", "role": "build", "svc": "alpha-build", "state": "healthy", "last_activity": "2026-08-01T10:01:00Z"},
                {"project": "beta", "role": "build", "svc": "beta-build", "state": "stale", "last_activity": "2026-08-01T10:02:00Z"},
                {"project": "outside", "role": "build", "svc": "outside-build", "state": "failed", "last_activity": "2026-08-01T11:00:00Z"},
                {"project": None, "role": "build", "svc": "unattributed-build", "state": "failed", "last_activity": "2026-08-01T11:01:00Z"},
            ],
            "actionables": [],
        }
        runtime_events = [
            {"project_id": "project-alpha", "project": "alpha", "role": "build", "svc": "alpha-build", "ts": "2026-08-01T10:01:00Z", "event": "job.end", "status": "ok"},
            {"project_id": "project-beta", "project": "beta", "role": "build", "svc": "beta-build", "ts": "2026-08-01T10:02:00Z", "event": "job.start"},
            {"project": "outside", "role": "build", "svc": "outside-build", "ts": "2026-08-01T11:00:00Z", "event": "job.end", "status": "fail"},
            {"role": "build", "svc": "unattributed-build", "ts": "2026-08-01T11:01:00Z", "event": "job.end", "status": "fail"},
        ]

        document = self.compose(inspection=inspection, summary=summary, runtime_events=runtime_events)
        role = next(node for node in document["topology"]["nodes"] if node["id"] == "role:build")
        constituents = [
            node for node in document["topology"]["runtime_nodes"] if node["role_id"] == "build"
        ]
        constituent_ids = [node["project_id"] for node in constituents]
        expected_state = min(
            (node["state"] for node in constituents),
            key={"failed": 0, "stale": 1, "running": 2, "healthy": 3, "unknown": 4}.__getitem__,
        )

        self.assertEqual(constituent_ids, ["project-alpha", "project-beta"])
        self.assertEqual(role["constituent_projects"], constituent_ids)
        self.assertEqual(role["reduction_rule"], "worst_known_state_unknown_if_none")
        self.assertEqual(role["state"], expected_state)
        self.assertEqual(role["observed_count"], sum(node["observed_count"] for node in constituents))
        self.assertEqual(role["last_activity"], "2026-08-01T10:02:00Z")
        self.assertEqual(
            set(role["evidence_ids"]),
            {evidence_id for node in constituents for evidence_id in node["evidence_ids"]},
        )

    def test_failed_runtime_is_not_reclassified_by_newer_abort(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["build"],
                "state": "degraded_observed",
            }
        ]
        summary = {
            "counts": {"healthy": 0, "running": 0, "stale": 0, "failed": 1, "actionable": 1},
            "latest_timestamp": "2026-08-01T10:03:00Z",
            "services": [
                {
                    "project": "demo",
                    "role": "build",
                    "svc": "demo-failed",
                    "state": "failed",
                    "last_activity": "2026-08-01T10:01:00Z",
                    "terminal_status": "fail",
                    "terminal_reason": None,
                },
                {
                    "project": "demo",
                    "role": "build",
                    "svc": "demo-aborted",
                    "state": "unknown",
                    "last_activity": "2026-08-01T10:03:00Z",
                    "terminal_status": "abort",
                    "terminal_reason": "dirty",
                },
            ],
            "actionables": [],
        }
        runtime_events = [
            {"project_id": "project-safe", "project": "demo", "role": "build", "svc": "demo-failed", "ts": "2026-08-01T10:01:00Z", "event": "job.end", "status": "fail"},
            {"project_id": "project-safe", "project": "demo", "role": "build", "svc": "demo-aborted", "ts": "2026-08-01T10:03:00Z", "event": "job.end", "status": "abort", "reason": "dirty"},
        ]

        document = self.compose(inspection=inspection, summary=summary, runtime_events=runtime_events)
        runtime = next(node for node in document["topology"]["runtime_nodes"] if node["project_id"] == "project-safe")

        self.assertEqual(runtime["state"], "failed")
        self.assertEqual(runtime["reason_code"], "runtime_failed")
        self.assertNotEqual(runtime["reason_code"], "recorded_early_stop")
        self.assertNotIn("not an outage", runtime["impact"].lower())
        self.assertEqual(runtime["terminal_status"], "fail")
        self.assertIsNone(runtime["terminal_reason"])

    def test_project_runtime_evidence_is_coherent_with_controlling_service(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["build"],
                "state": "degraded_observed",
            }
        ]
        sibling_events = [
            {
                "project_id": "project-safe",
                "project": "demo",
                "role": "build",
                "svc": "demo-aaa-sibling",
                "ts": f"2026-08-01T10:00:{index:02d}Z",
                "event": "job.start",
            }
            for index in range(MAX_RUNTIME_EVENTS_PER_NODE + 1)
        ]
        controlling_event = {
            "project_id": "project-safe",
            "project": "demo",
            "role": "build",
            "svc": "demo-zzz-controlling",
            "ts": "2026-08-01T10:59:00Z",
            "event": "job.end",
            "status": "fail",
        }
        summary = {
            "counts": {"healthy": 1, "running": 0, "stale": 0, "failed": 1, "actionable": 1},
            "latest_timestamp": controlling_event["ts"],
            "services": [
                {
                    "project": "demo",
                    "role": "build",
                    "svc": "demo-aaa-sibling",
                    "state": "healthy",
                    "last_activity": sibling_events[-1]["ts"],
                    "terminal_status": None,
                    "terminal_reason": None,
                },
                {
                    "project": "demo",
                    "role": "build",
                    "svc": "demo-zzz-controlling",
                    "state": "failed",
                    "last_activity": controlling_event["ts"],
                    "terminal_status": "fail",
                    "terminal_reason": None,
                },
            ],
            "actionables": [],
        }

        document = self.compose(
            inspection=inspection,
            summary=summary,
            runtime_events=[*sibling_events, controlling_event],
        )
        runtime = next(
            node
            for node in document["topology"]["runtime_nodes"]
            if node["project_id"] == "project-safe" and node["role_id"] == "build"
        )
        expected_id = "event:" + hashlib.sha256(
            json.dumps(
                controlling_event,
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        ).hexdigest()[:20]

        self.assertEqual(runtime["state"], "failed")
        self.assertEqual((runtime["terminal_status"], runtime["terminal_reason"]), ("fail", None))
        self.assertEqual(runtime["last_activity"], controlling_event["ts"])
        self.assertEqual(runtime["observed_count"], 1)
        self.assertEqual(runtime["evidence_count"], 1)
        self.assertEqual(runtime["evidence_ids"], [expected_id])
        self.assertEqual(runtime["reason_code"], "runtime_failed")
        linked = {row["id"]: row for row in document["evidence"]}
        self.assertEqual(linked[expected_id]["observed_at"], controlling_event["ts"])
        self.assertEqual(linked[expected_id]["fields"]["status"], "fail")

    def test_duplicate_project_labels_require_explicit_project_id(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-first", "project_name": "duplicate", "roles": ["build"], "state": "no_fault_observed"},
            {"project_id": "project-second", "project_name": "duplicate", "roles": ["build"], "state": "no_fault_observed"},
        ]
        runtime_events = [
            {"project_id": "project-first", "project": "duplicate", "role": "build", "svc": "explicit-build", "ts": "2026-08-01T10:00:00Z", "event": "job.end", "status": "ok"},
            {"project": "duplicate", "role": "build", "svc": "ambiguous-build", "ts": "2026-08-01T10:01:00Z", "event": "job.end", "status": "fail"},
        ]

        document = self.compose(
            inspection=inspection,
            summary={
                "counts": {"healthy": 0, "running": 0, "stale": 0, "failed": 0, "actionable": 0},
                "latest_timestamp": "2026-08-01T10:01:00Z",
                "services": [],
                "actionables": [],
            },
            runtime_events=runtime_events,
        )
        by_project = {
            node["project_id"]: node
            for node in document["topology"]["runtime_nodes"]
            if node["role_id"] == "build"
        }

        self.assertEqual(by_project["project-first"]["observed_count"], 1)
        self.assertEqual(by_project["project-first"]["state"], "healthy")
        self.assertEqual(by_project["project-second"]["observed_count"], 0)
        self.assertEqual(by_project["project-second"]["state"], "unknown")
        self.assertFalse(by_project["project-second"]["evidence_ids"])

    def test_brief_preserves_controlled_action_and_qualified_counts(self) -> None:
        inspection = inspection_fixture()
        evidence_ids = [f"failure-{index}" for index in range(18)]
        inspection["summary"] = {"fleet_state": "degraded_observed", "attention_count": 18}
        inspection["priorities"] = [
            {
                "id": "priority-core-job-failure",
                "rank": 1,
                "category": "confirmed_failure",
                "scope": "shipyard_core",
                "claim_kind": "fact",
                "rule_id": "core_job_failure_v1",
                "title": "Repair observed Shipyard core job failure",
                "project_ids": ["project-safe"],
                "evidence_count": 18,
                "newest_ts": "2026-08-01T10:00:00Z",
                "evidence_ids": evidence_ids,
                "operands": {"failure_records": 18},
                "limitations": [],
            }
        ]
        inspection["attention"] = []
        inspection["evidence"] = [
            {
                "id": evidence_id,
                "project_id": "project-safe",
                "source": "events",
                "kind": "job_result",
                "observed_at": "2026-08-01T10:00:00Z",
                "limitations": [],
            }
            for evidence_id in evidence_ids
        ]

        document = self.compose(inspection=inspection)
        brief = document["brief"]
        self.assertEqual(brief["takeaway"], "Repair observed Shipyard core job failure")
        self.assertEqual(brief["action"], "Repair 18 observed Shipyard job failures")
        attention_signal = next(row for row in brief["signals"] if row["id"] == "attention")
        self.assertEqual(
            (attention_signal["value"], attention_signal["unit"], attention_signal["observed"], attention_signal["total"]),
            (1, "group", 1, 1),
        )
        group = brief["attention_groups"][0]
        self.assertEqual(group["label"], "Repair observed Shipyard core job failure")
        self.assertEqual(group["action"], "Repair 18 observed Shipyard job failures")
        self.assertEqual((group["item_count"], group["evidence_count"], group["project_count"]), (1, 18, 1))

    def test_brief_groups_attention_without_losing_evidence(self) -> None:
        inspection = inspection_fixture()
        evidence_ids = [f"failure-{index}" for index in range(20)]
        inspection["summary"] = {"fleet_state": "degraded_observed", "attention_count": 10}
        inspection["priorities"] = [
            {
                "id": f"priority-core-job-failure-{index}",
                "rank": index + 1,
                "category": "confirmed_failure",
                "scope": "shipyard_core",
                "claim_kind": "fact",
                "rule_id": "core_job_failure_v1",
                "title": "Repair observed Shipyard core job failure",
                "project_ids": ["project-safe"],
                "evidence_count": 2,
                "newest_ts": f"2026-08-01T10:{index:02d}:00Z",
                "evidence_ids": evidence_ids[index * 2 : index * 2 + 2],
                "operands": {"failure_records": 2},
                "limitations": [],
            }
            for index in range(10)
        ]
        inspection["attention"] = []
        inspection["evidence"] = [
            {
                "id": evidence_id,
                "project_id": "project-safe",
                "source": "events",
                "kind": "job_result",
                "observed_at": "2026-08-01T10:00:00Z",
                "limitations": [],
            }
            for evidence_id in evidence_ids
        ]

        document = self.compose(inspection=inspection)
        self.assertEqual(len(document["attention"]), 10)
        self.assertEqual(len(document["brief"]["attention_groups"]), 1)
        group = document["brief"]["attention_groups"][0]
        self.assertEqual((group["item_count"], group["evidence_count"]), (10, 20))
        self.assertEqual(group["evidence_ids"], evidence_ids)
        self.assertTrue(set(group["evidence_ids"]).issubset({row["id"] for row in document["evidence"]}))

    def test_response_redacts_paths_filenames_messages_and_result_prose(self) -> None:
        encoded = json.dumps(self.compose(), sort_keys=True)
        for forbidden in (
            "/private/",
            "SECRET_CORE",
            "SECRET_FILE",
            ".jsonl",
            "SECRET MESSAGE",
            "SECRET MODEL RESULT BODY",
            "SECRET_RESULT",
            "source_ref",
            "project_path",
        ):
            self.assertNotIn(forbidden, encoded)

    def test_topology_preserves_declared_order_and_adds_observed_evidence(self) -> None:
        document = self.compose()
        expected_roles = [item["id"] for item in self.topology["roles"] if item["id"] != "human"]
        actual_roles = [item["id"].removeprefix("role:") for item in document["topology"]["nodes"] if item["kind"] == "role"]
        self.assertEqual(actual_roles, expected_roles)
        human = next(item for item in document["topology"]["nodes"] if item["id"] == "role:human")
        self.assertEqual((human["kind"], human["state"]), ("human", "declared"))
        skill = next(item for item in document["topology"]["nodes"] if item["id"] == "skill:execute-ticket")
        self.assertEqual(skill["observed_count"], 1)
        self.assertTrue(skill["evidence_ids"])
        observed = document["topology"]["observed_edges"]
        self.assertEqual(observed[0]["count"], 2)
        self.assertEqual(observed[0]["completion"], "completed")

    def test_architecture_graph_uses_declared_edges_and_core_ranks(self) -> None:
        document = self.compose()
        architecture = next(
            graph for graph in document["graphs"] if graph["kind"] == "architecture"
        )
        self.assertEqual(
            architecture["scope"],
            {"kind": "current_user_fleet", "project_id": None, "project_label": None},
        )
        self.assertEqual(
            [(edge["from"], edge["to"]) for edge in architecture["edges"]],
            [
                (edge["from"], edge["to"])
                for edge in document["topology"]["declared_edges"]
            ]
            + [("skill:execute-ticket", "outcome:delivered-change")],
        )
        ranked = [node_id for rank in architecture["ranks"] for node_id in rank]
        self.assertEqual(ranked, [node["id"] for node in architecture["nodes"]])
        rank_by_node = {
            node_id: rank_index
            for rank_index, rank in enumerate(architecture["ranks"])
            for node_id in rank
        }
        self.assertTrue(
            all(rank_by_node[edge["from"]] < rank_by_node[edge["to"]] for edge in architecture["edges"])
        )
        css = (self.repo_root / "dashboard" / "static" / "styles.css").read_text(encoding="utf-8")
        self.assertNotRegex(css, r"topology-node(?::not\([^)]*\)|:last-child)?::(?:before|after)")

    def test_project_runtime_graph_preserves_terminal_observation_contract(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "Shredly",
                "roles": ["build"],
                "state": "no_fault_observed",
            }
        ]
        runtime_node = {
            "id": "runtime:project-safe:build",
            "kind": "role_runtime",
            "label": "Helldiver",
            "project_id": "project-safe",
            "role_id": "build",
            "state": "unknown",
            "observed_count": 2,
            "terminal_status": "abort",
            "terminal_reason": "dirty",
            "reason": "The latest recorded run ended early before completion.",
            "impact": "This recorded early stop is not an outage; no completed result was produced.",
            "action": "Review the recorded early stop before treating this role as healthy.",
            "evidence_ids": ["event:job-start", "event:job-end"],
            "limitations": [],
            "last_activity": "2026-08-01T10:01:00Z",
        }

        graphs = operator_module._runtime_graphs(
            {"runtime_nodes": [runtime_node]}, inspection
        )
        graph = next(item for item in graphs if item["scope"].get("project_id") == "project-safe")
        role = next(
            item
            for item in graph["nodes"]
            if item["kind"] == "role" and item.get("role") == "build"
        )

        self.assertEqual(role["role_id"], "build")
        self.assertEqual(role["observed_count"], 2)
        self.assertEqual(role["terminal_status"], "abort")
        self.assertEqual(role["terminal_reason"], "dirty")
        self.assertEqual(role["reason"], runtime_node["reason"])
        self.assertEqual(role["impact"], runtime_node["impact"])
        self.assertEqual(role["action"], runtime_node["action"])
        self.assertIn("not an outage", role["impact"].lower())

    def test_graph_validator_rejects_malformed_runtime_terminal_fields(self) -> None:
        validate = operator_module._validate_and_rank_graph
        valid_role = {
            "id": "runtime:project-safe:build",
            "kind": "role",
            "label": "Helldiver",
            "state": "unknown",
            "project_id": "project-safe",
            "role": "build",
            "reason": "Runtime evidence is bounded and project coherent.",
            "evidence_count": 0,
            "evidence_ids": [],
            "limitations": [],
            "observed_count": None,
            "terminal_status": None,
            "terminal_reason": None,
        }
        base = {
            "id": "graph:runtime:project-safe",
            "kind": "project_runtime",
            "label": "Shredly runtime",
            "scope": {
                "kind": "project",
                "project_id": "project-safe",
                "project_label": "Shredly",
            },
            "state": "unknown",
            "nodes": [valid_role],
            "edges": [],
            "limitations": [],
        }
        accepted = validate(base, max_nodes=8, max_edges=8)
        self.assertIsNone(accepted["nodes"][0]["observed_count"])
        self.assertIsNone(accepted["nodes"][0]["terminal_status"])
        self.assertIsNone(accepted["nodes"][0]["terminal_reason"])

        malformed = {
            "negative_count": {"observed_count": -1},
            "boolean_count": {"observed_count": True},
            "unknown_status": {"terminal_status": "success"},
            "unsafe_status": {"terminal_status": "<script>"},
            "unknown_reason": {"terminal_reason": "manual"},
            "unsafe_reason": {"terminal_reason": "<script>"},
        }
        for name, fields in malformed.items():
            graph = {**base, "nodes": [{**valid_role, **fields}]}
            with self.subTest(name=name), self.assertRaises(
                operator_module.GraphValidationError
            ) as caught:
                validate(graph, max_nodes=8, max_edges=8)
            self.assertEqual(caught.exception.code, "invalid")

    def test_project_delivery_graph_preserves_branch_convergence_and_gaps(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["design", "build", "release"],
                "state": "no_fault_observed",
            }
        ]
        delivery_events = [
            {
                "ts": "2026-08-01T09:00:00Z",
                "event": "design.proposal.opened",
                "project": "demo",
                "role": "design",
                "proposal_id": "proposal-graph",
                "type": "feature",
            },
            {
                "ts": "2026-08-01T09:10:00Z",
                "event": "build.ticket.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "ticket-graph",
                "upstream_work_id": "proposal-graph",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:20:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "work-left",
                "upstream_work_id": "ticket-graph",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:21:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "work-right",
                "upstream_work_id": "ticket-graph",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:30:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "work-converged",
                "upstream_work_id": "work-left",
                "outcome": "pr_opened",
            },
            {
                "ts": "2026-08-01T09:31:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "work-converged",
                "upstream_work_id": "work-right",
                "outcome": "pr_opened",
            },
        ]
        document = self.compose(inspection=inspection, events=delivery_events)
        graph = next(graph for graph in document["graphs"] if graph["kind"] == "delivery")
        self.assertEqual(graph["scope"]["project_label"], "demo")
        edges = {(edge["from"], edge["to"]) for edge in graph["edges"]}
        self.assertEqual(
            {target for source, target in edges if source == "delivery:work:ticket-graph"},
            {"delivery:work:work-left", "delivery:work:work-right"},
        )
        self.assertEqual(
            {source for source, target in edges if target == "delivery:work:work-converged"},
            {"delivery:work:work-left", "delivery:work:work-right"},
        )
        self.assertTrue(any(node["kind"] == "missing_stage" for node in graph["nodes"]))
        self.assertNotIn(("delivery:work:work-left", "delivery:work:work-right"), edges)

    def test_separate_delivery_page_recovers_graph_without_changing_global_semantics(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {
                "project_id": "project-safe",
                "project_name": "demo",
                "roles": ["design", "build", "release"],
                "state": "no_fault_observed",
            }
        ]
        global_events = [
            {
                "ts": f"2026-08-01T11:{index // 60:02d}:{index % 60:02d}Z",
                "event": "medic.scan",
                "project": "demo",
                "role": "medic",
                "svc": "demo-medic",
            }
            for index in range(2_000)
        ]
        delivery_events = [
            {
                "ts": "2026-08-01T09:00:00Z",
                "event": "design.proposal.opened",
                "project": "demo",
                "role": "design",
                "proposal_id": "proposal-buried",
            },
            {
                "ts": "2026-08-01T09:10:00Z",
                "event": "build.ticket.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "ticket-buried",
                "upstream_work_id": "proposal-buried",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:20:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "branch-left",
                "upstream_work_id": "ticket-buried",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:21:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "branch-right",
                "upstream_work_id": "ticket-buried",
                "outcome": "ok",
            },
            {
                "ts": "2026-08-01T09:30:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "branch-joined",
                "upstream_work_id": "branch-left",
                "outcome": "pr_opened",
            },
            {
                "ts": "2026-08-01T09:31:00Z",
                "event": "build.work.outcome",
                "project": "demo",
                "role": "build",
                "work_id": "branch-joined",
                "upstream_work_id": "branch-right",
                "outcome": "pr_opened",
            },
        ]
        baseline = self.compose(
            inspection=inspection,
            events=global_events,
            event_stream_truncated=True,
            delivery_events=[],
            delivery_limitations=[],
        )
        document = self.compose(
            inspection=inspection,
            events=global_events,
            event_stream_truncated=True,
            delivery_events=delivery_events,
            delivery_limitations=["delivery_scan_truncated", "delivery_lifecycle_truncated"],
        )

        for key in ("brief", "outcomes", "attention"):
            self.assertEqual(document[key], baseline[key], f"delivery page changed global {key}")
        baseline_global = next(row for row in baseline["coverage"] if row["source"] == "operator_events")
        recovered_global = next(row for row in document["coverage"] if row["source"] == "operator_events")
        self.assertEqual(recovered_global, baseline_global)

        graph = next(item for item in document["graphs"] if item["kind"] == "delivery")
        self.assertEqual(graph["scope"]["project_label"], "demo")
        node_ids = {node["id"] for node in graph["nodes"]}
        self.assertTrue(all(edge["from"] in node_ids and edge["to"] in node_ids for edge in graph["edges"]))
        edges = {(edge["from"], edge["to"]) for edge in graph["edges"]}
        self.assertEqual(
            {target for source, target in edges if source == "delivery:work:ticket-buried"},
            {"delivery:work:branch-left", "delivery:work:branch-right"},
        )
        self.assertEqual(
            {source for source, target in edges if target == "delivery:work:branch-joined"},
            {"delivery:work:branch-left", "delivery:work:branch-right"},
        )
        self.assertTrue(any(node["kind"] == "missing_stage" for node in graph["nodes"]))
        graph_evidence = {
            evidence_id
            for item in graph["nodes"] + graph["edges"]
            for evidence_id in item["evidence_ids"]
        }
        self.assertTrue(graph_evidence)
        self.assertTrue(graph_evidence.issubset({row["id"] for row in document["evidence"]}))
        self.assertLessEqual(len(document["evidence"]), MAX_EVIDENCE)
        self.assertIn("delivery_scan_truncated", document["metadata"]["limitations"])
        delivery_coverage = next(
            row for row in document["coverage"] if row["source"] == "delivery_lifecycle"
        )
        self.assertEqual(delivery_coverage["state"], "partial")
        self.assertEqual(delivery_coverage["reason"], "bounded_at_maximum")
        self.assertEqual(delivery_coverage["records_total"], len(delivery_events))
        self.assertEqual(
            delivery_coverage["limitations"],
            ["delivery_lifecycle_truncated", "delivery_scan_truncated"],
        )

    def test_delivery_graphs_require_installed_scope_and_quarantine_unknown_events(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-safe", "project_name": "demo", "roles": ["build"], "state": "no_fault_observed"},
            {"project_id": "project-other", "project_name": "duplicate", "roles": ["build"], "state": "no_fault_observed"},
            {"project_id": "project-third", "project_name": "duplicate", "roles": ["build"], "state": "no_fault_observed"},
        ]
        events = [
            {"ts": "2026-08-01T08:59:00Z", "event": "job.start", "project_id": "project-safe", "project": "demo", "run_id": "known-run"},
            {"ts": "2026-08-01T09:00:00Z", "event": "build.work.outcome", "project_id": "project-safe", "project": "EVENT-LABEL-MUST-NOT-WIN", "work_id": "known-work", "outcome": "pr_opened"},
            {"ts": "2026-08-01T09:01:00Z", "event": "build.work.outcome", "project_id": "project-invented", "project": "demo", "run_id": "known-run", "work_id": "invented-id-work", "outcome": "pr_opened"},
            {"ts": "2026-08-01T09:02:00Z", "event": "build.work.outcome", "project": "not-installed", "work_id": "invented-label-work", "outcome": "pr_opened"},
            {"ts": "2026-08-01T09:03:00Z", "event": "build.work.outcome", "project": "duplicate", "work_id": "ambiguous-label-work", "outcome": "pr_opened"},
            {"ts": "2026-08-01T09:04:00Z", "event": "build.work.outcome", "project": "not installed with spaces", "run_id": "known-run", "work_id": "invalid-label-work", "outcome": "pr_opened"},
        ]
        document = self.compose(inspection=inspection, events=events)
        delivery = [graph for graph in document["graphs"] if graph["kind"] == "delivery"]
        self.assertEqual(
            [(graph["scope"]["project_id"], graph["scope"]["project_label"]) for graph in delivery],
            [("project-safe", "demo")],
        )
        encoded_delivery = json.dumps(delivery, sort_keys=True)
        for forbidden in ("project-invented", "invented-id-work", "invented-label-work", "ambiguous-label-work", "invalid-label-work", "EVENT-LABEL-MUST-NOT-WIN"):
            self.assertNotIn(forbidden, encoded_delivery)
        unattributed = next(graph for graph in document["graphs"] if graph["scope"]["kind"] == "unattributed")
        bucket = next(node for node in unattributed["nodes"] if node["kind"] == "evidence_bucket")
        self.assertEqual(bucket["evidence_count"], 4)
        self.assertEqual(len(bucket["evidence_ids"]), 4)

    def test_architecture_ignores_telemetry_only_skills(self) -> None:
        baseline = next(graph for graph in self.compose()["graphs"] if graph["kind"] == "architecture")
        relationships = json.loads(json.dumps(relationships_fixture()))
        invocations = relationships["sources"]["claude"]["skill_invocations"]
        for index in range(40):
            invocations.append(
                {
                    "provider": "claude",
                    "bucket": "2026-08-01T10:00:00Z",
                    "actor_id": "actor-safe",
                    "skill_id": f"telemetry-only-{index}",
                    "first_timestamp": "2026-08-01T10:00:00Z",
                    "last_timestamp": "2026-08-01T10:00:00Z",
                    "count": 1,
                }
            )
        noisy = next(
            graph for graph in self.compose(relationships=relationships)["graphs"]
            if graph["kind"] == "architecture"
        )
        self.assertEqual(noisy, baseline)
        self.assertFalse(any("telemetry-only" in node["id"] for node in noisy["nodes"]))

    def test_duplicate_delivery_edges_aggregate_bounded_evidence(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-safe", "project_name": "demo", "roles": ["build"], "state": "no_fault_observed"}
        ]
        events = [
            {
                "ts": f"2026-08-01T09:{index:02d}:00Z",
                "event": "build.work.outcome",
                "project_id": "project-safe",
                "project": "demo",
                "work_id": "child-work",
                "upstream_work_id": "parent-work",
                "outcome": "tests_failed",
            }
            for index in range(25)
        ]
        graph = next(graph for graph in self.compose(inspection=inspection, events=events)["graphs"] if graph["kind"] == "delivery")
        edge = next(
            edge for edge in graph["edges"]
            if edge["from"] == "delivery:work:parent-work" and edge["to"] == "delivery:work:child-work"
        )
        self.assertEqual(edge["evidence_count"], 25)
        self.assertEqual(
            edge["evidence_ids"],
            [operator_module._event_evidence_id(event) for event in events[:20]],
        )

    def test_real_build_emitter_upstream_lineage_reaches_composer(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-safe", "project_name": "demo", "roles": ["build"], "state": "no_fault_observed"}
        ]
        with tempfile.TemporaryDirectory() as temporary:
            temporary_path = Path(temporary)
            events_dir = temporary_path / "events"
            events_dir.mkdir()
            result_file = temporary_path / "result.json"
            result_file.write_text(
                json.dumps(
                    {
                        "pass": True,
                        "items": [
                            {
                                "id": "emitted-work",
                                "classification": "ATTEMPT",
                                "outcome": "pr_opened",
                                "upstream_work_id": "proposal:emitted",
                                "reason": "PRIVATE RESULT PROSE",
                                "files_planned": ["PRIVATE_FILE.py"],
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            emitter = self.repo_root / "agents" / "lib" / "outcome-lineage.sh"
            logger = self.repo_root / "agents" / "lib" / "log_event.sh"
            script = r'''
source "$1"
export QUARTET_OUTCOME_LINEAGE=true QUARTET_RUN_ID=0123456789abcdef0123456789abcdef QUARTET_ROLE=build
"$2" demo-build job.start project=demo
outcome_lineage_emit_build_items "$2" demo-build "$3"
'''
            result = subprocess.run(
                ["bash", "-c", script, "_", str(emitter), str(logger), str(result_file)],
                env={**os.environ, "QUARTET_EVENTS_DIR": str(events_dir)},
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            emitted = [
                json.loads(line)
                for path in sorted(events_dir.glob("*.jsonl"))
                for line in path.read_text(encoding="utf-8").splitlines()
            ]
        work = next(event for event in emitted if event["event"] == "build.work.outcome")
        self.assertEqual(work["upstream_work_id"], "proposal:emitted")
        self.assertFalse({"reason", "files_planned", "filename", "message", "result"} & set(work))
        document = self.compose(inspection=inspection, events=emitted)
        graph = next(graph for graph in document["graphs"] if graph["kind"] == "delivery")
        self.assertIn(
            ("delivery:work:proposal:emitted", "delivery:work:emitted-work"),
            {(edge["from"], edge["to"]) for edge in graph["edges"]},
        )

    def test_delivery_graph_rejection_limitations_are_precise(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-safe", "project_name": "demo", "roles": ["build"], "state": "no_fault_observed"}
        ]
        cycle_events = [
            {"ts": "2026-08-01T09:00:00Z", "event": "build.work.outcome", "project_id": "project-safe", "work_id": "cycle-a", "upstream_work_id": "cycle-b", "outcome": "tests_failed"},
            {"ts": "2026-08-01T09:01:00Z", "event": "build.work.outcome", "project_id": "project-safe", "work_id": "cycle-b", "upstream_work_id": "cycle-a", "outcome": "tests_failed"},
        ]
        cycle = self.compose(inspection=inspection, events=cycle_events)
        self.assertIn("delivery_graph_cycle", cycle["metadata"]["limitations"])
        self.assertNotIn("delivery_graph_over_bound", cycle["metadata"]["limitations"])

        bound_events = [
            {"ts": f"2026-08-01T09:{index:02d}:00Z", "event": "build.work.outcome", "project_id": "project-safe", "work_id": f"wide-{index}", "upstream_work_id": "wide-root", "outcome": "tests_failed"}
            for index in range(12)
        ]
        bounded = self.compose(inspection=inspection, events=bound_events)
        self.assertIn("delivery_graph_bound", bounded["metadata"]["limitations"])
        self.assertNotIn("delivery_graph_cycle", bounded["metadata"]["limitations"])

    def test_composed_document_maps_every_delivery_rejection_class_without_detail(self) -> None:
        inspection = inspection_fixture()
        inspection["fleet"] = [
            {"project_id": "project-safe", "project_name": "demo", "roles": ["build"], "state": "no_fault_observed"}
        ]
        events = [
            {"ts": "2026-08-01T09:00:00Z", "event": "build.work.outcome", "project_id": "project-safe", "work_id": "safe-work", "outcome": "tests_failed"}
        ]
        original = operator_module._validate_and_rank_graph
        for code in ("cycle", "dangling_endpoint", "duplicate_id", "project_isolation", "bound"):
            def validate(graph: dict[str, object], *, max_nodes: int, max_edges: int, rejection: str = code) -> dict[str, object]:
                if graph.get("kind") == "delivery":
                    raise operator_module.GraphValidationError(rejection)
                return original(graph, max_nodes=max_nodes, max_edges=max_edges)

            with self.subTest(code=code), mock.patch(
                "dashboard.operator._validate_and_rank_graph", side_effect=validate
            ):
                document = self.compose(inspection=inspection, events=events)
            self.assertIn(f"delivery_graph_{code}", document["metadata"]["limitations"])
            self.assertNotIn("safe-work", json.dumps(document["metadata"]["limitations"]))

    def test_graph_rejects_cycle_dangling_duplicate_cross_project_and_over_bound(self) -> None:
        validate = getattr(operator_module, "_validate_and_rank_graph", None)
        self.assertIsNotNone(validate)
        base = {
            "id": "graph:test",
            "kind": "delivery",
            "label": "Test delivery",
            "scope": {"kind": "project", "project_id": "project-safe", "project_label": "demo"},
            "state": "observed",
            "nodes": [
                {"id": "node:a", "kind": "work", "label": "A", "state": "observed", "project_id": "project-safe", "evidence_count": 0, "evidence_ids": [], "limitations": []},
                {"id": "node:b", "kind": "work", "label": "B", "state": "observed", "project_id": "project-safe", "evidence_count": 0, "evidence_ids": [], "limitations": []},
            ],
            "edges": [
                {"id": "edge:a:b", "kind": "dependency", "from": "node:a", "to": "node:b", "state": "observed", "evidence_count": 0, "evidence_ids": [], "limitations": []}
            ],
            "limitations": [],
        }
        invalid = {
            "duplicate": {**base, "nodes": [base["nodes"][0], dict(base["nodes"][0])]},
            "dangling": {**base, "edges": [{**base["edges"][0], "to": "node:missing"}]},
            "cycle": {**base, "edges": [base["edges"][0], {**base["edges"][0], "id": "edge:b:a", "from": "node:b", "to": "node:a"}]},
            "cross_project": {**base, "nodes": [base["nodes"][0], {**base["nodes"][1], "project_id": "project-other"}]},
            "over_bound": {**base, "nodes": [{**base["nodes"][0], "id": f"node:{index}"} for index in range(13)], "edges": []},
        }
        expected_codes = {
            "duplicate": "duplicate_id",
            "dangling": "dangling_endpoint",
            "cycle": "cycle",
            "cross_project": "project_isolation",
            "over_bound": "bound",
        }
        graph_error = getattr(operator_module, "GraphValidationError", None)
        self.assertIsNotNone(graph_error)
        for name, graph in invalid.items():
            with self.subTest(name=name), self.assertRaises(graph_error) as caught:
                validate(graph, max_nodes=12, max_edges=16)
            self.assertEqual(caught.exception.code, expected_codes[name])

    def test_run_outcomes_tokens_and_shoulder_delivery_use_explicit_ids(self) -> None:
        outcomes = self.compose()["outcomes"]
        self.assertEqual(outcomes["reliability"]["completed"], 1)
        self.assertEqual(outcomes["reliability"]["successful"], 1)
        self.assertEqual(outcomes["efficiency"]["input_tokens"], 100)
        self.assertEqual(outcomes["efficiency"]["output_tokens"], 10)
        self.assertEqual(outcomes["shoulder"]["deposited"], 1)
        self.assertEqual(outcomes["chains"][0]["run_id"], "a" * 32)
        self.assertEqual(outcomes["chains"][0]["state"], "complete")

    def test_feature_lineage_crosses_runs_only_through_explicit_upstream_id(self) -> None:
        events = events_fixture()
        events.extend(
            [
                {
                    "ts": "2026-08-01T09:00:00Z",
                    "event": "design.proposal",
                    "role": "design",
                    "proposal_id": "proposal-safe",
                    "type": "feature",
                },
                {
                    "ts": "2026-08-01T11:00:00Z",
                    "event": "build.ticket.outcome",
                    "role": "build",
                    "work_id": "ticket-safe",
                    "upstream_work_id": "proposal-safe",
                    "outcome": "ok",
                },
            ]
        )
        lineages = self.compose(events=events)["outcomes"]["lineages"]
        feature = next(item for item in lineages if "proposal-safe" in item["identifiers"])
        self.assertEqual((feature["kind"], feature["state"]), ("feature", "complete"))
        self.assertEqual(feature["identifiers"], ["proposal-safe", "ticket-safe"])

    def test_composer_is_pure_and_does_not_execute_git(self) -> None:
        with mock.patch("dashboard.operator.subprocess.run", side_effect=AssertionError("I/O in composer")):
            first = self.compose()
            second = self.compose()
        self.assertEqual(first, second)

    def test_explicit_valid_git_range_returns_aggregates_without_names(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            repo = Path(temporary)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
            (repo / "app.txt").write_text("one\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "app.txt"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "base"], check=True)
            base = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            (repo / "app.txt").write_text("one\ntwo\n", encoding="utf-8")
            (repo / "tests").mkdir()
            (repo / "tests" / "test_app.txt").write_text("ok\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "app.txt", "tests/test_app.txt"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "head"], check=True)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            inspection = inspection_fixture(str(repo))
            events = events_fixture(base_sha=base, head_sha=head)
            changes, limitations = collect_change_metrics(events, inspection)
            document = self.compose(
                inspection=inspection,
                events=events,
                changes=changes,
                change_limitations=limitations,
            )
            self.assertEqual(document["changes"][0]["additions"], 2)
            self.assertEqual(document["changes"][0]["deletions"], 0)
            self.assertEqual(document["changes"][0]["files_touched"], 2)
            self.assertEqual(document["changes"][0]["commits"], 1)
            self.assertEqual(document["changes"][0]["buckets"], {"product": 1, "test": 1, "docs": 0})
            encoded = json.dumps(document["changes"])
            self.assertNotIn("app.txt", encoded)
            self.assertNotIn(str(repo), encoded)

    def test_missing_or_reversed_git_range_is_limited_not_guessed(self) -> None:
        missing = self.compose()
        self.assertEqual(missing["changes"], [])
        self.assertIn("explicit_git_range_unavailable", missing["metadata"]["limitations"])

    def test_git_timeout_is_an_invalid_range_limitation(self) -> None:
        inspection = inspection_fixture(str(self.repo_root))
        events = events_fixture(base_sha="1" * 40, head_sha="2" * 40)
        with mock.patch(
            "dashboard.operator._git",
            side_effect=subprocess.TimeoutExpired(["git"], 5),
        ):
            changes, limitations = collect_change_metrics(events, inspection)
        self.assertEqual(changes, [])
        self.assertEqual(limitations, ["invalid_git_range"])

    def test_unavailable_inspection_retains_declared_topology_and_unknowns(self) -> None:
        document = self.compose(
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )
        self.assertEqual(len(document["promises"]), 8)
        self.assertTrue(all(item["state"] == "unverified" for item in document["promises"]))
        self.assertTrue(document["topology"]["nodes"])
        self.assertTrue(all(item["state"] in {"unknown", "healthy"} for item in document["topology"]["nodes"] if item["kind"] == "role"))
        self.assertIn("inspection_unavailable", document["metadata"]["limitations"])

    def test_unavailable_inspection_never_becomes_no_action_or_zero_attention(self) -> None:
        document = self.compose(
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )

        self.assertEqual(document["brief"]["state"], "unknown")
        self.assertEqual(document["brief"]["takeaway"], "Fleet assessment is unavailable")
        self.assertEqual(
            document["brief"]["action"],
            "Restore inspection coverage and reassess the fleet",
        )
        attention = next(
            item for item in document["brief"]["signals"] if item["id"] == "attention"
        )
        self.assertEqual(
            (attention["value"], attention["observed"], attention["total"]),
            (None, None, None),
        )
        self.assertEqual(attention["state"], "unknown")
        self.assertIn("inspection_unavailable", attention["limitations"])

    def test_measured_reliability_alarm_precedes_unavailable_inspection(self) -> None:
        events = events_fixture()
        events.extend(
            [
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "release",
                    "run_id": "c" * 32,
                    "ts": "2026-08-01T10:05:00Z",
                    "event": "job.start",
                },
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "release",
                    "run_id": "c" * 32,
                    "ts": "2026-08-01T10:06:00Z",
                    "event": "job.end",
                    "status": "fail",
                },
            ]
        )
        document = self.compose(
            events=events,
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )

        self.assertEqual(document["outcomes"]["reliability"]["state"], "measured")
        self.assertEqual(document["brief"]["state"], "alarm")
        self.assertEqual(document["brief"]["takeaway"], "1 completed run needs review")
        self.assertEqual(
            document["brief"]["action"],
            "Review the linked terminal evidence",
        )
        successful = next(
            item
            for item in document["brief"]["signals"]
            if item["id"] == "successful_runs"
        )
        self.assertEqual(
            (successful["value"], successful["observed"], successful["total"], successful["state"]),
            (1, 1, 2, "alarm"),
        )

    def test_controlled_abort_qualifies_rate_without_actionable_alarm(self) -> None:
        events = events_fixture()
        events.extend(
            [
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "build",
                    "run_id": "c" * 32,
                    "ts": "2026-08-01T10:05:00Z",
                    "event": "job.start",
                },
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "build",
                    "run_id": "c" * 32,
                    "ts": "2026-08-01T10:06:00Z",
                    "event": "job.end",
                    "status": "abort",
                    "reason": "not_trunk",
                    "reason_code": "recorded_early_stop",
                },
            ]
        )
        document = self.compose(
            events=events,
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )

        reliability = document["outcomes"]["reliability"]
        self.assertEqual((reliability["successful"], reliability["completed"]), (1, 2))
        self.assertEqual(reliability["controlled_aborts"]["count"], 1)
        self.assertEqual(reliability["actionable_outcomes"]["count"], 0)
        controlled_id = reliability["controlled_aborts"]["evidence_ids"][0]
        controlled = next(row for row in document["evidence"] if row["id"] == controlled_id)
        self.assertEqual(
            controlled["fields"],
            {
                "event": "job.end",
                "role": "build",
                "status": "abort",
                "reason": "not_trunk",
                "reason_code": "recorded_early_stop",
                "run_id": "c" * 32,
            },
        )
        successful = next(
            item for item in document["brief"]["signals"] if item["id"] == "successful_runs"
        )
        self.assertNotEqual(successful["state"], "alarm")
        self.assertEqual((successful["controlled"], successful["actionable"]), (1, 0))
        story = next(
            item for item in document["narrative"]["beats"] if item["id"] == "story:reliability"
        )
        self.assertEqual(story["state"], "waiting")
        self.assertIn("1 controlled abort", story["body"])
        self.assertEqual(document["brief"]["state"], "unknown")
        self.assertEqual(document["brief"]["takeaway"], "Fleet assessment is unavailable")

    def test_unexpected_terminal_is_actionable_without_invented_remediation(self) -> None:
        events = events_fixture()
        events.extend(
            [
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "build",
                    "run_id": "c" * 32,
                    "ts": "2026-08-01T10:05:00Z",
                    "event": "job.end",
                    "status": "abort",
                    "reason": "not_trunk",
                },
                {
                    "project_id": "project-safe",
                    "project": "demo",
                    "role": "build",
                    "run_id": "d" * 32,
                    "ts": "2026-08-01T10:06:00Z",
                    "event": "job.end",
                    "status": "fail",
                    "reason": "push_failed",
                },
            ]
        )
        document = self.compose(
            events=events,
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )

        reliability = document["outcomes"]["reliability"]
        self.assertEqual(reliability["controlled_aborts"]["count"], 1)
        self.assertEqual(reliability["actionable_outcomes"]["count"], 1)
        actionable_id = reliability["actionable_outcomes"]["evidence_ids"][0]
        actionable = next(row for row in document["evidence"] if row["id"] == actionable_id)
        self.assertEqual(actionable["fields"]["reason"], "push_failed")
        story = next(
            item for item in document["narrative"]["beats"] if item["id"] == "story:reliability"
        )
        self.assertEqual(story["state"], "alarm")
        self.assertIn("1 outcome needs review", story["body"])
        self.assertEqual(document["brief"]["state"], "alarm")
        self.assertEqual(document["brief"]["takeaway"], "1 completed run needs review")
        self.assertEqual(document["brief"]["action"], "Review the linked terminal evidence")

    def test_job_end_evidence_omits_unsafe_free_form_terminal_reasons(self) -> None:
        events = [
            {
                "ts": "2026-08-01T10:00:00Z",
                "event": "job.end",
                "role": "build",
                "status": "fail",
                "reason": "PRIVATE prose with spaces",
                "reason_code": "unsafe code",
                "run_id": "unsafe-reason",
            }
        ]
        document = self.compose(events=events)
        evidence = next(
            row
            for row in document["evidence"]
            if row.get("fields", {}).get("event") == "job.end"
        )

        self.assertNotIn("reason", evidence["fields"])
        self.assertNotIn("reason_code", evidence["fields"])

    def test_job_end_evidence_ids_include_safe_terminal_reason_codes(self) -> None:
        common = {
            "ts": "2026-08-01T10:00:00Z",
            "event": "job.end",
            "role": "build",
            "status": "abort",
            "run_id": "same-terminal",
        }
        document = self.compose(
            events=[
                {
                    **common,
                    "reason": "not_trunk",
                    "reason_code": "recorded_early_stop",
                },
                {
                    **common,
                    "reason": "push_failed",
                    "reason_code": "unexpected_terminal",
                },
            ]
        )
        reliability = document["outcomes"]["reliability"]
        evidence = {
            evidence_id: next(
                row for row in document["evidence"] if row["id"] == evidence_id
            )
            for evidence_id in reliability["evidence_ids"]
        }

        self.assertEqual(len(evidence), 2)
        self.assertEqual(
            {
                (row["fields"]["reason"], row["fields"]["reason_code"])
                for row in evidence.values()
            },
            {
                ("not_trunk", "recorded_early_stop"),
                ("push_failed", "unexpected_terminal"),
            },
        )

    def test_missing_inspection_and_relationship_snapshots_are_explicit_coverage(self) -> None:
        document = self.compose(
            inspection=None,
            relationships=None,
            inspection_state="unavailable",
            refresh_age_seconds=None,
        )
        coverage = {item["source"]: item for item in document["coverage"]}

        self.assertEqual(
            coverage["fleet_inspection"],
            {
                "source": "fleet_inspection",
                "state": "unavailable",
                "reason": "snapshot_missing",
                "limitations": ["inspection_snapshot_missing", "inspection_unavailable"],
            },
        )
        self.assertEqual(
            coverage["operator_relationships"],
            {
                "source": "operator_relationships",
                "state": "unavailable",
                "reason": "snapshot_missing",
                "limitations": ["relationship_snapshot_missing"],
            },
        )

    def test_reliability_and_role_contract_evidence_is_bounded_and_closed(self) -> None:
        document = self.compose()
        evidence = {item["id"]: item for item in document["evidence"]}
        reliability = document["outcomes"]["reliability"]
        build = next(
            item for item in document["outcomes"]["role_contracts"] if item["role"] == "build"
        )

        self.assertEqual(len(reliability["evidence_ids"]), 1)
        self.assertLessEqual(len(reliability["evidence_ids"]), MAX_GRAPH_EVIDENCE_IDS)
        self.assertEqual(
            [evidence[item]["fields"]["event"] for item in reliability["evidence_ids"]],
            ["job.end"],
        )
        self.assertEqual(
            [evidence[item]["fields"]["event"] for item in build["evidence_ids"]],
            ["job.start", "job.end"],
        )
        emitted = [
            evidence_id
            for aggregate in [reliability, *document["outcomes"]["role_contracts"]]
            for evidence_id in aggregate["evidence_ids"]
        ]
        self.assertTrue(emitted)
        self.assertTrue(all(evidence_id in evidence for evidence_id in emitted))
        self.assertTrue(
            all(
                sum(row["id"] == evidence_id for row in document["evidence"]) == 1
                for evidence_id in emitted
            )
        )

        terminal_events = [
            {
                "ts": f"2026-08-01T10:{index:02d}:00Z",
                "event": "job.end",
                "role": "build",
                "status": "ok",
                "run_id": f"bounded-{index}",
            }
            for index in range(MAX_GRAPH_EVIDENCE_IDS + 5)
        ]
        bounded = self.compose(events=terminal_events)
        bounded_reliability = bounded["outcomes"]["reliability"]
        bounded_role = bounded["outcomes"]["role_contracts"][0]
        known_evidence = {item["id"] for item in bounded["evidence"]}
        self.assertEqual(len(bounded_reliability["evidence_ids"]), MAX_GRAPH_EVIDENCE_IDS)
        self.assertEqual(len(bounded_role["evidence_ids"]), MAX_GRAPH_EVIDENCE_IDS)
        self.assertIn("evidence_truncated", bounded_reliability["limitations"])
        self.assertIn("evidence_truncated", bounded_role["limitations"])
        self.assertTrue(set(bounded_reliability["evidence_ids"]).issubset(known_evidence))
        self.assertTrue(set(bounded_role["evidence_ids"]).issubset(known_evidence))

    def test_truncated_event_window_marks_every_denominator_partial(self) -> None:
        document = self.compose(event_stream_truncated=True)
        self.assertEqual(document["outcomes"]["reliability"]["state"], "partial")
        self.assertEqual(document["outcomes"]["role_contracts"][0]["state"], "partial")
        self.assertEqual(document["outcomes"]["efficiency"]["state"], "partial")
        self.assertEqual(document["outcomes"]["shoulder"]["state"], "partial")
        self.assertIn("event_window_truncated", document["metadata"]["limitations"])
        event_coverage = next(item for item in document["coverage"] if item["source"] == "operator_events")
        self.assertEqual(event_coverage["state"], "partial")

    def test_attention_evidence_and_story_bounds_have_no_dangling_links(self) -> None:
        inspection = inspection_fixture()
        inspection["priorities"] = [
            {
                "id": f"priority-{index}",
                "rank": index + 1,
                "category": "instrumentation_gap",
                "scope": "shipyard_core",
                "claim_kind": "derived",
                "rule_id": "cross_project_coverage_gap_v1",
                "evidence_ids": [f"evidence-{index}"],
                "limitations": [],
            }
            for index in range(MAX_ATTENTION + 10)
        ]
        inspection["evidence"] = [
            {
                "id": f"evidence-{index}",
                "source": "events",
                "kind": "counter",
                "observed_at": "2026-08-01T10:00:00Z",
                "limitations": [],
            }
            for index in range(MAX_EVIDENCE + 100)
        ]
        document = self.compose(inspection=inspection)
        self.assertEqual(len(document["attention"]), MAX_ATTENTION)
        self.assertEqual(len(document["evidence"]), MAX_EVIDENCE)
        self.assertLessEqual(len(document["narrative"]["beats"]), MAX_STORY_BEATS)
        evidence_ids = {item["id"] for item in document["evidence"]}

        def assert_links(value: object) -> None:
            if isinstance(value, dict):
                if "evidence_ids" in value:
                    self.assertTrue(set(value["evidence_ids"]).issubset(evidence_ids))
                for child in value.values():
                    assert_links(child)
            elif isinstance(value, list):
                for child in value:
                    assert_links(child)

        assert_links(document)
        bounds = next(item for item in document["coverage"] if item["source"] == "operator_bounds")
        self.assertEqual(bounds["state"], "partial")


class OperatorFixtureContractTest(unittest.TestCase):
    EXPECTED_PROMISE_IDS = [
        "promise:bugs_caught_and_fixed",
        "promise:usage_assessed_projects",
        "promise:features_shipped_end_to_end",
        "promise:consequential_decisions_surfaced",
        "promise:critique_actionability",
        "promise:execute_ticket_delegation_claude",
        "promise:execute_ticket_delegation_codex",
        "promise:execute_ticket_delegation_hermes",
    ]

    def setUp(self) -> None:
        fixture = Path(__file__).with_name("fixtures") / "operator-v1.json"
        self.document = json.loads(fixture.read_text(encoding="utf-8"))

    def test_fixture_exposes_the_additive_schema_v1_adapter_surface(self) -> None:
        required = {
            "schema_version",
            "kind",
            "metadata",
            "brief",
            "narrative",
            "promises",
            "outcomes",
            "topology",
            "changes",
            "attention",
            "coverage",
            "evidence",
        }
        self.assertTrue(required.issubset(self.document))
        self.assertEqual(self.document["schema_version"], 1)
        self.assertEqual(self.document["kind"], "shipyard.operator")
        self.assertEqual(self.document["metadata"]["schema_version"], 1)
        self.assertRegex(self.document["metadata"]["source_revision"], r"^[0-9a-f]{40}$")
        self.assertIn(self.document["metadata"]["source_state"], {"clean", "modified", "unknown"})
        self.assertRegex(self.document["metadata"]["source_digest"], r"^[0-9a-f]{64}$")
        scope = self.document["metadata"]["scope"]
        self.assertEqual(scope["kind"], "current_user_fleet")
        self.assertTrue(scope["projects"])
        self.assertIn("unattributed", scope)
        self.assertIn(self.document["metadata"]["window"], {"24h", "7d", "30d"})
        self.assertEqual(
            self.document["metadata"]["limits"],
            {"attention": MAX_ATTENTION, "evidence": MAX_EVIDENCE, "story_beats": MAX_STORY_BEATS},
        )
        self.assertLessEqual(len(self.document["attention"]), MAX_ATTENTION)
        self.assertLessEqual(len(self.document["evidence"]), MAX_EVIDENCE)
        self.assertLessEqual(len(self.document["narrative"]["beats"]), MAX_STORY_BEATS)

    def test_fixture_has_stable_promises_and_only_public_state_enums(self) -> None:
        self.assertEqual(
            [row["id"] for row in self.document["promises"]],
            self.EXPECTED_PROMISE_IDS,
        )
        self.assertTrue(
            {row["state"] for row in self.document["promises"]}
            <= {"verified", "violated", "unverified", "not_applicable"}
        )
        states = {row["id"]: row["state"] for row in self.document["promises"]}
        self.assertEqual(states["promise:bugs_caught_and_fixed"], "unverified")
        self.assertEqual(states["promise:usage_assessed_projects"], "violated")
        self.assertEqual(states["promise:features_shipped_end_to_end"], "verified")
        self.assertEqual(states["promise:consequential_decisions_surfaced"], "verified")
        for row in self.document["promises"]:
            self.assertTrue(all(row[key] for key in ("reason_code", "reason", "impact", "action")))
        self.assertIn(
            self.document["metadata"]["inspection_state"],
            {"fresh", "stale", "unavailable"},
        )
        self.assertTrue(
            {row["state"] for row in self.document["narrative"]["beats"]}
            <= {"clear", "waiting", "alarm", "signal", "unknown"}
        )
        self.assertTrue(
            {row["state"] for row in self.document["attention"]}
            <= {"clear", "waiting", "alarm", "signal", "unknown"}
        )
        self.assertTrue(
            {row["state"] for row in self.document["coverage"]}
            <= {"available", "partial", "unavailable", "unknown"}
        )
        outcomes = self.document["outcomes"]
        self.assertTrue(
            {
                outcomes["reliability"]["state"],
                outcomes["operator_load"]["state"],
                outcomes["efficiency"]["state"],
                outcomes["shoulder"]["state"],
                *(row["state"] for row in outcomes["role_contracts"]),
            }
            <= {"measured", "partial", "unknown"}
        )
        self.assertTrue(
            {row["state"] for row in outcomes["chains"]}
            <= {"complete", "incomplete"}
        )
        self.assertTrue(
            {row["state"] for row in outcomes["lineages"]}
            <= {"complete", "unverified"}
        )

    def test_fixture_evidence_links_and_topology_endpoints_are_closed(self) -> None:
        evidence_ids = [row["id"] for row in self.document["evidence"]]
        self.assertEqual(len(evidence_ids), len(set(evidence_ids)))
        known_evidence = set(evidence_ids)

        def assert_evidence_links(value: object) -> None:
            if isinstance(value, dict):
                if "evidence_ids" in value:
                    self.assertTrue(set(value["evidence_ids"]).issubset(known_evidence))
                for child in value.values():
                    assert_evidence_links(child)
            elif isinstance(value, list):
                for child in value:
                    assert_evidence_links(child)

        assert_evidence_links(self.document)
        nodes = self.document["topology"]["nodes"]
        node_ids = {node["id"] for node in nodes}
        self.assertEqual(len(node_ids), len(nodes))
        for edge in (
            self.document["topology"]["declared_edges"]
            + self.document["topology"]["observed_edges"]
        ):
            self.assertIn(edge["from"], node_ids)
            self.assertIn(edge["to"], node_ids)
        edge_ids = [
            edge["id"]
            for edge in (
                self.document["topology"]["declared_edges"]
                + self.document["topology"]["observed_edges"]
            )
        ]
        self.assertEqual(len(edge_ids), len(set(edge_ids)))
        self.assertTrue(
            {edge["state"] for edge in self.document["topology"]["declared_edges"]}
            <= {"declared"}
        )
        self.assertTrue(
            {edge["state"] for edge in self.document["topology"]["observed_edges"]}
            <= {"observed"}
        )
        self.assertTrue(
            {node["state"] for node in nodes}
            <= {"declared", "healthy", "running", "stale", "failed", "unknown", "observed"}
        )
        runtime_nodes = self.document["topology"]["runtime_nodes"]
        self.assertTrue(runtime_nodes)
        self.assertTrue(all(node["scope"]["kind"] == "project" for node in runtime_nodes))
        self.assertTrue(
            all(all(node[key] for key in ("reason_code", "reason", "impact", "action")) for node in runtime_nodes)
        )
        self.assertTrue(
            {row["durability"] for row in self.document["changes"]} <= {"unknown"}
        )

    def test_fixture_recursively_excludes_private_content_and_raw_history(self) -> None:
        brief = self.document["brief"]
        self.assertLessEqual(len(brief["signals"]), 4)
        self.assertLessEqual(len(brief["attention_groups"]), 8)
        self.assertEqual(
            set(brief),
            {"state", "takeaway", "action", "signals", "attention_groups", "limitations"},
        )
        forbidden_keys = {
            "path",
            "paths",
            "file_path",
            "project_path",
            "source_ref",
            "filename",
            "filenames",
            "prompt",
            "prompts",
            "message",
            "messages",
            "diff",
            "diffs",
            "result",
            "results",
            "result_body",
            "critique_body",
            "critique_text",
            "critique_prose",
            "transcript_path",
            "raw_jsonl",
        }
        forbidden_fragments = (
            "/home/",
            "/users/",
            "/private/",
            ".jsonl",
            "diff --git",
            "result body",
            "critique prose",
            "begin private key",
        )

        def assert_safe(value: object) -> None:
            if isinstance(value, dict):
                self.assertFalse(forbidden_keys & set(value))
                for child in value.values():
                    assert_safe(child)
            elif isinstance(value, list):
                for child in value:
                    assert_safe(child)
            elif isinstance(value, str):
                lowered = value.lower()
                self.assertFalse(any(fragment in lowered for fragment in forbidden_fragments))
                self.assertFalse(value.startswith(("/", "~", "\\")))
                self.assertIsNone(re.match(r"^[A-Za-z]:[\\/]", value))
                self.assertFalse(
                    lowered.endswith((".py", ".js", ".md", ".json", ".jsonl", ".toml", ".sh"))
                )

        assert_safe(self.document)

    def test_fixture_graphs_are_bounded_acyclic_and_content_safe(self) -> None:
        graphs = self.document["graphs"]
        self.assertEqual(graphs[0]["kind"], "architecture")
        self.assertTrue(any(graph["kind"] == "project_runtime" for graph in graphs))
        self.assertTrue(any(graph["kind"] == "delivery" for graph in graphs))
        kind_bounds = {
            "architecture": (32, 64),
            "project_runtime": (8, 8),
            "delivery": (12, 16),
        }
        for graph in graphs:
            max_nodes, max_edges = kind_bounds[graph["kind"]]
            self.assertLessEqual(len(graph["nodes"]), max_nodes)
            self.assertLessEqual(len(graph["edges"]), max_edges)
            node_ids = [node["id"] for node in graph["nodes"]]
            self.assertEqual(len(node_ids), len(set(node_ids)))
            edge_ids = [edge["id"] for edge in graph["edges"]]
            self.assertEqual(len(edge_ids), len(set(edge_ids)))
            self.assertEqual(
                [node_id for rank in graph["ranks"] for node_id in rank],
                node_ids,
            )
            rank_by_node = {
                node_id: rank_index
                for rank_index, rank in enumerate(graph["ranks"])
                for node_id in rank
            }
            for edge in graph["edges"]:
                self.assertIn(edge["from"], rank_by_node)
                self.assertIn(edge["to"], rank_by_node)
                self.assertLess(rank_by_node[edge["from"]], rank_by_node[edge["to"]])
            if graph["scope"]["kind"] != "current_user_fleet":
                self.assertTrue(graph["scope"]["project_id"])
                self.assertTrue(graph["scope"]["project_label"])
                self.assertTrue(
                    all(
                        node.get("project_id") == graph["scope"]["project_id"]
                        for node in graph["nodes"]
                    )
                )
        runtime_graph = next(graph for graph in graphs if graph["kind"] == "project_runtime")
        runtime_role = next(
            node
            for node in runtime_graph["nodes"]
            if node["kind"] == "role" and node.get("role") == "build"
        )
        self.assertEqual(runtime_role["role_id"], "build")
        self.assertEqual(runtime_role["observed_count"], 2)
        self.assertEqual(runtime_role["terminal_status"], "ok")
        self.assertIsNone(runtime_role["terminal_reason"])


class InspectionCacheTest(unittest.TestCase):
    def test_cold_refresh_is_background_single_flight_then_fresh(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        calls: list[str] = []

        def loader(window: str) -> dict[str, object]:
            calls.append(window)
            entered.set()
            self.assertTrue(release.wait(2))
            return {"inspection": {"ok": True}, "relationships": {"ok": True}}

        cache = InspectionCache(loader, ttl_seconds=300)
        first = cache.get("24h")
        self.assertEqual(first.state, "unavailable")
        self.assertTrue(entered.wait(1))
        second = cache.get("24h")
        self.assertEqual(second.state, "unavailable")
        self.assertEqual(calls, ["24h"])
        release.set()
        for _ in range(100):
            result = cache.get("24h")
            if result.state == "fresh":
                break
            time.sleep(0.01)
        self.assertEqual(result.state, "fresh")
        self.assertEqual(calls, ["24h"])

    def test_healthy_loader_refreshes_ahead_and_never_reports_stale(self) -> None:
        now = [0.0]
        calls: list[float] = []
        loaded = threading.Event()

        def loader(_window: str) -> dict[str, object]:
            calls.append(now[0])
            loaded.set()
            return {"inspection": {"version": len(calls)}, "relationships": None}

        def settle(expected_calls: int) -> None:
            for _ in range(200):
                with cache._lock:
                    if len(calls) == expected_calls and cache._in_flight is None:
                        return
                time.sleep(0.005)
            self.fail(f"loader did not settle at {expected_calls} call(s): {calls}")

        cache = InspectionCache(loader, ttl_seconds=300, monotonic=lambda: now[0])
        cache.get("24h")
        settle(1)

        states = []
        for second in range(10, 1500, 10):  # a client polling every 10s for 25 minutes
            now[0] = float(second)
            result = cache.get("24h")
            states.append(result.state)
            self.assertLess(result.age_seconds, 300)
            time.sleep(0.002)
        settle(len(calls))
        self.assertEqual(set(states), {"fresh"})
        # First half of the TTL: no reload. Then one reload per half TTL, not per request.
        self.assertEqual(calls[1], 150.0)
        self.assertLessEqual(len(calls), 1 + 1500 // 150)

    def test_every_window_stays_fresh_through_many_ttls_with_no_requests(self) -> None:
        now = [0.0]
        calls: list[tuple[str, float]] = []

        def loader(window: str) -> dict[str, object]:
            calls.append((window, now[0]))
            now[0] += 50.0  # a load takes most of a minute
            return {"inspection": {"n": len(calls)}, "relationships": None}

        cache = InspectionCache(loader, ttl_seconds=300, monotonic=lambda: now[0])
        worst = {window: 0.0 for window in ("24h", "7d", "30d")}
        end = 300.0 * 8
        while now[0] < end:  # the keeper's loop, with the clock under test control
            worker = cache.tick()
            if worker is not None:
                worker.join(2)
                self.assertFalse(worker.is_alive())
            else:
                now[0] += 1.0
            with cache._lock:
                for window, entry in cache._entries.items():
                    worst[window] = max(worst[window], now[0] - entry.loaded_at)
        # No get() was made at all: nothing here depended on request traffic.
        self.assertEqual({window for window, _ in calls}, {"24h", "7d", "30d"})
        for window in ("24h", "7d", "30d"):
            loads = [at for name, at in calls if name == window]
            self.assertGreaterEqual(len(loads), 8, f"{window} stopped reloading: {loads}")
            self.assertLess(worst[window], 300, f"{window} aged past the TTL")
            result = cache.get(window)
            self.assertEqual(result.state, "fresh", window)

    def test_keeper_retries_a_failing_window_once_per_ttl_and_keeps_the_others_fresh(self) -> None:
        now = [0.0]
        calls: list[str] = []

        def loader(window: str) -> dict[str, object]:
            calls.append(window)
            if window == "7d":
                raise RuntimeError("loader failed")
            return {"inspection": {}, "relationships": None}

        cache = InspectionCache(loader, ttl_seconds=300, monotonic=lambda: now[0])
        while now[0] < 1500.0:
            worker = cache.tick()
            if worker is not None:
                worker.join(2)
            now[0] += 1.0
        self.assertLessEqual(calls.count("7d"), 6)
        self.assertGreaterEqual(calls.count("7d"), 4)
        self.assertEqual(cache.get("24h").state, "fresh")
        self.assertEqual(cache.get("30d").state, "fresh")
        self.assertEqual(cache.get("7d").state, "unavailable")

    def test_keep_warm_thread_loads_every_window_and_stops(self) -> None:
        loaded: list[str] = []

        def loader(window: str) -> dict[str, object]:
            loaded.append(window)
            return {"inspection": {}, "relationships": None}

        stop = threading.Event()
        cache = InspectionCache(loader, ttl_seconds=300)
        keeper = cache.keep_warm(stop, poll_seconds=0.005)
        for _ in range(400):
            if len(loaded) >= 3:
                break
            time.sleep(0.005)
        stop.set()
        keeper.join(2)
        self.assertFalse(keeper.is_alive())
        self.assertEqual(sorted(loaded), ["24h", "30d", "7d"])

    def test_expired_last_good_is_stale_while_failed_refresh_preserves_it(self) -> None:
        now = [0.0]
        release = threading.Event()
        calls = 0

        def loader(_window: str) -> dict[str, object]:
            nonlocal calls
            calls += 1
            if calls == 1:
                return {"inspection": {"version": 1}, "relationships": None}
            self.assertTrue(release.wait(2))
            raise RuntimeError("SECRET loader path /private/failure")

        cache = InspectionCache(loader, ttl_seconds=5, monotonic=lambda: now[0])
        cache.get("7d")
        for _ in range(100):
            fresh = cache.get("7d")
            if fresh.state == "fresh":
                break
            time.sleep(0.01)
        self.assertEqual(fresh.data["inspection"]["version"], 1)
        now[0] = 6.0
        stale = cache.get("7d")
        self.assertEqual(stale.state, "stale")
        release.set()
        for _ in range(100):
            stale = cache.get("7d")
            if stale.limitation == "inspection_refresh_failed":
                break
            time.sleep(0.01)
        self.assertEqual(stale.state, "stale")
        self.assertEqual(stale.data["inspection"]["version"], 1)
        self.assertNotIn("SECRET", stale.limitation)

    def test_different_windows_share_one_global_expensive_flight(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        calls: list[str] = []

        def loader(window: str) -> dict[str, object]:
            calls.append(window)
            entered.set()
            self.assertTrue(release.wait(2))
            return {"inspection": None, "relationships": None}

        cache = InspectionCache(loader)
        self.assertEqual(cache.get("24h").state, "unavailable")
        self.assertTrue(entered.wait(1))
        self.assertEqual(cache.get("7d").state, "unavailable")
        self.assertEqual(calls, ["24h"])
        release.set()
        for _ in range(100):
            if cache.get("24h").state == "fresh":
                break
            time.sleep(0.01)
        second = cache.get("7d")
        self.assertEqual(second.state, "unavailable")
        for _ in range(100):
            if calls == ["24h", "7d"]:
                break
            time.sleep(0.01)
        self.assertEqual(calls, ["24h", "7d"])


if __name__ == "__main__":
    unittest.main()
