#!/usr/bin/env python3
"""eval-result.py check FILE: does an LLM eval's result file count as a pass?

Only a finished and recent pass exits 0, with every run of every case the file
lists. Every other state has its own exit code, so an eval that was skipped or
broke can never look like success:

  0 pass   1 fail   2 bad call   3 skipped   4 missing   5 expired
  6 malformed   7 error (the eval did not finish)

skills/llm-eval/SKILL.md describes the file.
"""

import argparse
import json
import re
import sys
from datetime import date, datetime, timedelta, timezone


def days(value):
    if not re.fullmatch("[0-9]{1,4}", value):
        raise argparse.ArgumentTypeError("must be a whole number of days, such as 7")
    return int(value)


def need(ok, problem):
    if not ok:
        raise ValueError(problem)


def text(entry, field):
    value = entry.get(field)
    need(isinstance(value, str) and value.strip(), f"{field} is missing or is not text")
    return " ".join(value.split())[:300].rstrip(".")


def when(result, field, parse, example):
    try:
        return parse(text(result, field).replace("Z", "+00:00"))
    except ValueError:
        raise ValueError(f"{field} must look like {example}") from None


def short_cases(cases, runs):
    """Check every case and describe the ones that passed too few runs."""
    need(isinstance(cases, list) and cases, "cases is empty, so nothing was tested")
    seen, short = set(), []
    for case in cases:
        need(isinstance(case, dict), "every case must be an object")
        name, graded, needed = text(case, "id"), case.get("runs"), case.get("needed")
        need(name not in seen, f"case {name} is listed twice")
        seen.add(name)
        need(
            isinstance(graded, list) and len(graded) == runs and all(type(run) is bool for run in graded),
            f"case {name} must have {runs} runs, each true or false",
        )
        need(type(needed) is int and 1 <= needed <= runs, f"case {name}: needed must be from 1 to {runs}")
        if sum(graded) < needed:
            short.append(f"{name} ({sum(graded)} of {runs} runs passed, needs {needed})")
    return short


def check(path, max_age_days):
    """Return the exit code and one message for a result file."""
    now = datetime.now(timezone.utc)
    try:
        with open(path, encoding="utf-8") as handle:
            result = json.load(handle)
    except FileNotFoundError:
        return 4, (
            f"MISSING: there is no result at {path}, so the eval did not run or wrote its result"
            " somewhere else. Next: run it, then check again."
        )
    except (OSError, ValueError) as error:
        raise ValueError(f"it cannot be read as JSON ({error})") from None
    need(isinstance(result, dict), "it must be one JSON object")
    status = result.get("status")
    need(status in ("pass", "fail", "skipped", "error"), "status must be pass, fail, skipped or error")

    if status == "error":
        return 7, f"ERROR: the eval did not finish: {text(result, 'reason')}. Next: fix that, then run it again."
    if status == "skipped":
        reason = text(result, "reason")
        last_day = when(result, "expires", date.fromisoformat, "2026-01-31")
        if now.date() > last_day:
            return 5, (
                f"EXPIRED: the agreed skip ended on {last_day} ({reason})."
                " Next: run the eval, or have a person agree a new date."
            )
        return 3, f"SKIPPED until {last_day}: {reason}. Nothing was tested. Next: run the eval by that date."

    model, commit = text(result, "model"), text(result, "commit")
    need(re.fullmatch("[0-9a-f]{7,64}", commit), "commit must be the id of the commit that was tested")
    cost = result.get("cost_usd", "missing")
    need(
        cost is None or (type(cost) in (int, float) and 0 <= cost < float("inf")),
        "cost_usd must be an amount, or null when it is not known",
    )
    finished = when(result, "finished_at", datetime.fromisoformat, "2026-01-31T07:00:00Z")
    need(finished.tzinfo, "finished_at must end in Z or a time zone")
    need(finished <= now + timedelta(hours=1), "finished_at is in the future")
    runs = result.get("runs_per_case")
    need(type(runs) is int and runs > 0, "runs_per_case must be a whole number above 0")
    short = short_cases(result.get("cases"), runs)
    facts = (
        f"{len(result['cases'])} cases, {runs} runs each, on {model};"
        f" cost {'unknown' if cost is None else f'${cost:.2f}'}, commit {commit[:10]},"
        f" finished {finished.astimezone(timezone.utc):%Y-%m-%d %H:%M} UTC"
    )

    if status == "fail":
        more = [f"and {len(short) - 5} more"] if len(short) > 5 else []
        why = ", ".join(short[:5] + more) or text(result, "reason")
        return 1, f"FAIL: {why}. {facts}. Next: read those replies, fix the cause and run it again."
    need(not short, f"status is pass, but these cases fell short: {', '.join(short[:5])}")
    if now - finished > timedelta(days=max_age_days):
        return 5, f"EXPIRED: the pass is more than {max_age_days} days old. {facts}. Next: run the eval again."
    return 0, f"PASS: {facts}."


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["check"])
    parser.add_argument("file")
    parser.add_argument("--max-age-days", type=days, default=7, help="how old a pass may be (default 7)")
    args = parser.parse_args()
    sys.stdout.reconfigure(errors="backslashreplace")  # text cut inside an emoji cannot be printed as it is
    try:
        code, message = check(args.file, args.max_age_days)
    except (ValueError, OverflowError, RecursionError) as problem:
        code, message = 6, (
            f"MALFORMED: {args.file}: {problem}. Next: fix the script that writes this file, then run the eval again."
        )
    print(message)
    return code


if __name__ == "__main__":
    sys.exit(main())
