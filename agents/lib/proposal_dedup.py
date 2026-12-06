#!/usr/bin/env python3
"""Decide whether a new design proposal restates one already on file.

The design model words each proposal freshly, so an exact-title match misses
the same idea raised twice ("Auto-restart shredly server on detected code
drift ..." / "Auto-restart the shredly sync server on detected code drift
..."). Deterministic, no model call:

  * same source signal: both proposals cite one of the same `signal_ids`;
  * same title in other words: the titles share at least `threshold` of their
    meaningful words (Jaccard over stemmed, stop-word-free tokens);
  * same subject, different framing: the shorter title's words are mostly
    contained in the longer one AND the two proposals cite at least three of
    the same concrete identifiers (file names, unit names, config keys, ...).

Sharing identifiers alone is never enough: two different ideas about one file
are two proposals. threshold <= 0 turns everything but the exact title off.

Import `find_duplicate`, or run as a filter for tests:
  proposal_dedup.py <threshold> <existing.json> <candidate.json>  -> matched id
"""

from __future__ import annotations

import json
import re
import sys
from typing import Any, Iterable, Mapping, Optional

DEFAULT_THRESHOLD = 0.5
CONTAINMENT_FLOOR = 0.5
SHARED_IDENTIFIERS = 3
MIN_TITLE_WORDS = 3

_STOP = frozenset(
    """a an the and or of to in on for with by from at is are be was were as it
    its this that these those into via per not no only still when after before
    so than then if up out over under more most add adds adding make makes use
    using fix fixes fixed fixing new now can should must will would does do did
    has have had each every any all one two same instead rather their there
    them they which while without within across between about just""".split()
)
_SUFFIXES = ("ations", "ation", "ings", "ing", "ies", "ied", "ers", "er", "ed", "es", "s")


def _stem(word: str) -> str:
    for suffix in _SUFFIXES:
        if word.endswith(suffix) and len(word) - len(suffix) >= 4:
            return word[: -len(suffix)]
    return word


def title_words(text: str) -> frozenset[str]:
    found = re.findall(r"[a-z0-9][a-z0-9_.\-/]*[a-z0-9]|[a-z0-9]", text.lower())
    return frozenset(_stem(word) for word in found if word not in _STOP and len(word) > 1)


def identifiers(text: str) -> frozenset[str]:
    """Concrete names: paths, dotted/underscored/hyphen-digit tokens, camelCase."""
    out = set()
    for word in re.findall(r"[A-Za-z0-9_@][A-Za-z0-9_.\-/:@]*[A-Za-z0-9_]", text):
        if re.fullmatch(r"[\d.:\-/]+", word):
            continue
        if len(word) >= 4 and re.search(r"[/_.]|\d", word):
            out.add(word.lower())
        elif re.search(r"[a-z][A-Z]", word):
            out.add(word.lower())
    return frozenset(out)


def _body(proposal: Mapping[str, Any]) -> str:
    return " ".join(
        str(proposal.get(field) or "") for field in ("title", "evidence", "suggested_scope")
    )


def _signals(proposal: Mapping[str, Any]) -> frozenset[str]:
    raw = proposal.get("signal_ids") or []
    if not isinstance(raw, list):
        return frozenset()
    return frozenset(str(item).strip() for item in raw if str(item).strip())


def match_reason(
    candidate: Mapping[str, Any], existing: Mapping[str, Any], threshold: float = DEFAULT_THRESHOLD
) -> Optional[str]:
    """Why `candidate` restates `existing`, or None when it does not."""
    new_title = str(candidate.get("title") or "").strip()
    old_title = str(existing.get("title") or "").strip()
    if new_title and new_title == old_title:
        return "same_title"
    if threshold <= 0:
        return None
    if _signals(candidate) & _signals(existing):
        return "same_signal"
    new_words, old_words = title_words(new_title), title_words(old_title)
    if min(len(new_words), len(old_words)) < MIN_TITLE_WORDS:
        return None
    shared = len(new_words & old_words)
    if shared / len(new_words | old_words) >= threshold:
        return "similar_title"
    if (
        shared / min(len(new_words), len(old_words)) >= CONTAINMENT_FLOOR
        and len(identifiers(_body(candidate)) & identifiers(_body(existing))) >= SHARED_IDENTIFIERS
    ):
        return "same_subject"
    return None


def find_duplicate(
    candidate: Mapping[str, Any],
    existing: Iterable[Mapping[str, Any]],
    threshold: float = DEFAULT_THRESHOLD,
) -> Optional[tuple[str, str]]:
    """(id of the proposal already on file, reason), or None."""
    for other in existing:
        if not isinstance(other, Mapping) or other.get("type") == "incident-repair":
            continue
        reason = match_reason(candidate, other, threshold)
        if reason:
            return str(other.get("id") or ""), reason
    return None


if __name__ == "__main__":
    limit = float(sys.argv[1])
    with open(sys.argv[2]) as handle:
        on_file = json.load(handle)
    with open(sys.argv[3]) as handle:
        new = json.load(handle)
    hit = find_duplicate(new, on_file.get("proposals", on_file) if isinstance(on_file, dict) else on_file, limit)
    if hit:
        print("%s\t%s" % hit)
        sys.exit(0)
    sys.exit(1)
