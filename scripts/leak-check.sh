#!/usr/bin/env bash
# leak-check.sh — refuse to commit/publish machine- or owner-specific data.
#
# This repo is public. Everything in it must work on a stranger's machine,
# so hard-coded personal defaults are treated as leaks, not conveniences.
# The rules and the scan are in kit/gates/shipyard-gates.py, the file that
# Shipyard installs into other projects. This runs its "public" profile.
#
# Usage:
#   scripts/leak-check.sh           # scan all tracked files
#   scripts/leak-check.sh --staged  # scan staged changes (pre-commit hook)
#
# Exit 0 clean, 1 leak found, 2 could not run.
#
# A line can opt out with the marker: leak-allow (use sparingly, e.g. for
# documenting the placeholder patterns themselves).

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

SCOPE="--tree"
if [[ "${1:-}" == "--staged" ]]; then SCOPE="--staged"; fi

python3 kit/gates/shipyard-gates.py secrets "$SCOPE" --profile public
case $? in
    0) echo "leak-check: clean" ;;
    1)
        cat >&2 <<'EOF'

Leak check FAILED. This repo is public: no real phone numbers, home paths,
personal emails, tailnet hostnames, or credentials may be committed.
Use placeholders (+1555…, /home/user, user@example.com) or move the value
to ~/.bopbop/env.
EOF
        exit 1
        ;;
    *)
        echo "leak-check: could not run, so nothing was checked" >&2
        exit 2
        ;;
esac
