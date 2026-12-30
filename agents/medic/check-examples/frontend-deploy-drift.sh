#!/usr/bin/env bash
# Medic drift check for a site that Shipyard deploys (a [deploy] table in
# .agents/config.toml). There is nothing to copy or edit; register it as it is:
#
#   [[medic.checks]]
#   name                   = "frontend-deploy-drift"
#   cmd                    = 'bash "$QUARTET_DIR/agents/medic/check-examples/frontend-deploy-drift.sh"'
#   timeout_sec            = 60
#   inconclusive_exit_code = 75
#
# Exit 0 = the newest commit is live, or less than half an hour old.
# Exit 1 = drift. The first line names both commits and why the newer one is not
# live; medic quotes it in the incident. Do not set restart_unit: a restart does
# not fix a red test or a commit on hold.
# Exit 75 = the remote or the web server gave no answer, so nobody can tell.
#
# A site with a deployer of its own needs a check of its own. Have the deploy
# write the live commit to version.json, read that from the web server on this
# machine, and ask git whether it contains the branch head: a live site that is
# ahead of the remote has not drifted.
set -euo pipefail
QUARTET_DIR="${QUARTET_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)}"
# shellcheck source=agents/lib/toml-python.sh
source "$QUARTET_DIR/agents/lib/toml-python.sh"
exec "$(toml_python_bin)" "$QUARTET_DIR/kit/deploy/static-deploy.py" --project "$PWD" --check
