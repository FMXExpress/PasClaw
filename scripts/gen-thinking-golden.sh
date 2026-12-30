#!/bin/sh
# Print the default-level request bodies (src/tests/thinking_default_bodies.inc)
# as the source tree at REF builds them. src/tests/thinking_default_golden.txt
# is this script's output for the commit before the "thinking" setting, which
# is what thinking_tests.pas holds today's default-level bodies against --
# regenerated since only where the request itself changed on purpose (the
# Anthropic messages' cache_control marks, 2026-12-30).
#
# usage: scripts/gen-thinking-golden.sh <git-ref> > src/tests/thinking_default_golden.txt
set -eu
REF=${1:?usage: gen-thinking-golden.sh <git-ref>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'git -C "$ROOT" worktree remove --force "$WORK/src-at-ref" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
git -C "$ROOT" worktree add --detach "$WORK/src-at-ref" "$REF" >/dev/null 2>&1
cp "$ROOT/src/tests/thinking_default_bodies.inc" "$WORK/"
cat > "$WORK/dump.pas" <<'PAS'
program dump;
{$MODE DELPHI}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Providers.Types, PasClaw.Providers.Anthropic, PasClaw.Providers.OpenAI,
  PasClaw.Providers.Gemini, PasClaw.Providers.Relay;
{$I thinking_default_bodies.inc}
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
begin
  DefaultConversation(Msgs, Tools);
  Write(DefaultBodies(Msgs, Tools, DefaultChatOptions));
end.
PAS
S="$WORK/src-at-ref/src/pkg"
V="$ROOT/vendor"
mkdir -p "$WORK/out"
fpc -MDelphi -Sh -O1 -vw- -vn- -vh- -vi- \
  $(for d in "$S"/*/; do printf ' -Fu%s' "$d"; done) \
  -Fu"$S/vendor/zpaq" \
  -Fu"$V/Indy/Lib/Core" -Fu"$V/Indy/Lib/Protocols" -Fu"$V/Indy/Lib/System" \
  -Fi"$V/Indy/Lib/Core" -Fi"$V/Indy/Lib/Protocols" -Fi"$V/Indy/Lib/System" \
  -Fu"$V/TaurusTLS/Source" -Fu"$V/TaurusTLS/Source/Extra" -Fi"$V/TaurusTLS/Source" \
  -Fi"$WORK" -FE"$WORK/out" -FU"$WORK/out" "$WORK/dump.pas" >"$WORK/fpc.log" 2>&1 \
  || { cat "$WORK/fpc.log" >&2; exit 1; }
"$WORK/out/dump"
