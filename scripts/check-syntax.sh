#!/usr/bin/env bash
# check-syntax.sh — every tracked shell and Python file parses. CI and people run
# this one command, so a new folder is covered without editing a list.
# Exit 0 all parse, 1 at least one does not.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

bad=0 shell=0
while IFS= read -r file; do
  case "$file" in
    *.sh) ;;
    *) head -n 1 "$file" | grep -qE '^#!.*\b(ba)?sh\b' || continue ;;
  esac
  shell=$((shell + 1))
  bash -n "$file" || bad=1
done < <(git -c core.quotePath=false ls-files --cached --others --exclude-standard -- '*.sh' .githooks agents kit scripts skills | sort -u | grep -v '\.\(py\|md\|json\|mjs\|toml\|yml\)$')

git -c core.quotePath=false ls-files --cached --others --exclude-standard -- '*.py' | python3 -c '
import ast, sys
bad = 0
for path in sys.stdin.read().split("\n"):
    if not path: continue
    try: ast.parse(open(path, encoding="utf-8").read(), path)
    except (SyntaxError, OSError) as error: print(error, file=sys.stderr); bad = 1
sys.exit(bad)' || bad=1

[ "$bad" = "0" ] && echo "syntax: $shell shell files and every Python file parse"
exit "$bad"
