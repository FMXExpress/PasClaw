#!/bin/sh
# `pasclaw onboard`, answered with Enter at every prompt, on a config.json
# that picks a profile and keeps a key as a ${VAR} marker whose variable is
# set: setup is recorded as done by the CLI ("onboarding": {"done_at",
# "by": "cli"}, which every client reads through GET /v1/onboarding), the
# marker stays a marker (the secret's value never reaches the file), and
# the profile's values are not written into the file as the operator's own.
#
#   onboard_cli_test.sh <pasclaw binary> <scratch dir>
set -u
BIN=$1
WORK=$2
rm -rf "$WORK"; mkdir -p "$WORK"
fail() { echo "FAIL: $*"; echo "---- output (tail) ----"; tail -15 "$WORK/out.txt" 2>/dev/null; exit 1; }
cat > "$WORK/config.json" <<'JSON'
{"providers":[{"name":"ollama","kind":"ollama","api_base":"http://127.0.0.1:9","api_key":"${CLI_SECRET}","model":"m1"}],
 "default_provider":"ollama","default_model":"m1","profile":"low-token"}
JSON
yes '' 2>/dev/null | head -300 | PASCLAW_HOME="$WORK" CLI_SECRET=topsecret-cli-value-7 NO_COLOR=1 \
  timeout 90 "$BIN" onboard > "$WORK/out.txt" 2>&1 || fail "pasclaw onboard exited $?"
grep -q 'wrote ' "$WORK/out.txt" || fail "onboard did not write config.json"
grep -q 'topsecret-cli-value-7' "$WORK/config.json" && fail "the secret's value was written into config.json"
grep -q '${CLI_SECRET}' "$WORK/config.json" || fail "the \${CLI_SECRET} marker was lost"
python3 - "$WORK/config.json" <<'PY' || exit 1
import json, sys
d = json.load(open(sys.argv[1]))
o = d.get("onboarding") or {}
if o.get("by") != "cli" or not o.get("done_at"): print("FAIL: onboarding not recorded by the CLI:", o); sys.exit(1)
if d.get("profile") != "low-token": print("FAIL: the profile was lost:", d.get("profile")); sys.exit(1)
for k in ("tool_output_cap", "condense_reversible"):
    if k in d: print("FAIL: the profile's", k, "was written into config.json"); sys.exit(1)
PY
echo "ok - pasclaw onboard records setup done by the CLI, keeps the \${VAR} marker and leaves the profile's values out"
