# PasClaw - Delphi Object Pascal port of picoclaw
# Builds with Free Pascal (FPC 3.2+, mode Delphi) or Delphi/RAD Studio.
#
# Indy is required for HTTP client/server (TIdHTTP, TIdHTTPServer). Under FPC
# we vendor it via `make get-indy` (clones IndySockets/Indy into vendor/Indy).
# Under Delphi, Indy ships with RAD Studio — no vendoring needed.
#
# OS / arch autodetect — picks the default fcl-db / sqlite / iconvenc /
# lazutils unit paths so `make` works on a fresh Debian or Homebrew install
# without the user having to override every dir. Override any of them by
# setting the variable on the make command line, e.g.
#   make FCLDB_DIR=/opt/fpc/units/x86_64-linux/fcl-db
UNAME_S      := $(shell uname -s)
UNAME_M      := $(shell uname -m)
FPC_VERSION  ?= 3.2.2

# Cross-target override. Set CROSS_TARGET to one of:
#
#   aarch64-win64   Windows on ARM64 (Delphi 13 / FPC 3.2+ with the
#                   aarch64-win64 cross-build installed). FPC switches
#                   target via -Twin64 -Paarch64; unit search path
#                   must point at the aarch64-win64 RTL fcl-db /
#                   sqlite / iconvenc ppu files via FPC_UNITS_DIR.
#                   Typical invocation:
#                     make CROSS_TARGET=aarch64-win64 \
#                          FPC_UNITS_DIR=/opt/fpc/units/aarch64-win64 \
#                          FPC='fpc -Twin64 -Paarch64' \
#                          BIN=build/pasclaw-arm64.exe
#
#   x86_64-win64    Windows x64 cross-compile. Set FPC='fpc -Twin64'
#                   and the corresponding unit dir.
#
# When CROSS_TARGET is empty the host-target autodetection below
# (Darwin / Linux × x86_64 / aarch64) wins, same as before.
ifneq ($(CROSS_TARGET),)
  FPC_ARCH ?= $(CROSS_TARGET)
  # Unit directory layout for cross-targets isn't standardised; the
  # caller knows where their cross-build's units live. Require
  # FPC_UNITS_DIR explicitly so the Makefile doesn't blindly hand a
  # wrong path to fpc.
  ifndef FPC_UNITS_DIR
    $(error CROSS_TARGET=$(CROSS_TARGET) requires FPC_UNITS_DIR pointing at the cross-build unit tree)
  endif
  # Lazarus's Masks unit (LAZUTILS_DIR) is platform-portable Pascal,
  # so the host build's lazutils tree works for cross-builds. Empty
  # disables the include.
  LAZUTILS_DIR ?=
else ifeq ($(UNAME_S),Darwin)
  # Homebrew FPC lays units under <prefix>/lib/fpc/<ver>/units/<arch>-darwin/.
  # Prefix is /opt/homebrew on Apple Silicon, /usr/local on Intel.
  ifeq ($(UNAME_M),arm64)
    HOMEBREW_PREFIX ?= /opt/homebrew
    FPC_ARCH        ?= aarch64-darwin
  else
    HOMEBREW_PREFIX ?= /usr/local
    FPC_ARCH        ?= x86_64-darwin
  endif
  FPC_UNITS_DIR ?= $(HOMEBREW_PREFIX)/lib/fpc/$(FPC_VERSION)/units/$(FPC_ARCH)
  LAZUTILS_DIR  ?= $(HOMEBREW_PREFIX)/share/lazarus/components/lazutils
else
  # Debian / Ubuntu default layout (apt: fp-units-db, fp-units-misc, lazarus-src).
  ifeq ($(UNAME_M),aarch64)
    FPC_ARCH ?= aarch64-linux
  else
    FPC_ARCH ?= x86_64-linux
  endif
  FPC_UNITS_DIR ?= /usr/lib/$(UNAME_M)-linux-gnu/fpc/$(FPC_VERSION)/units/$(FPC_ARCH)
  LAZUTILS_DIR  ?= /usr/lib/lazarus/3.0/components/lazutils
endif

FPC      ?= fpc
BUILDDIR ?= build
BIN      ?= $(BUILDDIR)/pasclaw

INDY_DIR     ?= vendor/Indy
INDY_REPO    ?= https://github.com/IndySockets/Indy.git

# TaurusTLS: the Indy TLS handler for OpenSSL 3.x and 4.x (Modified BSD /
# MPL 1.1 dual licence; PasClaw uses it under the BSD terms -- see README's
# License section). The vendored Indy's own handler stops at OpenSSL 1.0.2,
# so a Linux FPC build uses TaurusTLS first when the system has OpenSSL 3
# or 4 (PasClaw.Net.TLS). `make get-taurustls` clones it, pinned, into
# vendor/TaurusTLS. Only native Linux builds compile it, so only they need
# it: Windows, macOS, cross, XP, DOS and FreePascalOS builds never see it.
TAURUS_DIR    ?= vendor/TaurusTLS
TAURUS_REPO   ?= https://github.com/JPeterMugaas/TaurusTLS.git
TAURUS_COMMIT ?= dfbc70aec4c8ca982dee3d7596bf9ac3325b9804
ifeq ($(CROSS_TARGET)$(UNAME_S),Linux)
  TAURUS_NEEDED = $(TAURUS_DIR)
endif

# ZPAQ vendor: Free Pascal port of libzpaq 7.15 (Xelitan), MIT-licensed.
# Vendored permanently under src/pkg/vendor/zpaq/ (only ~180 KB total)
# so a fresh clone Just Builds without a separate fetch step. The port
# is `{$mode objfpc}` so it's FPC-only -- Delphi builds fall back to the
# legacy blob-tree checkpoints backend.
ZPAQ_DIR  ?= src/pkg/vendor/zpaq
# iconvenc lives in fp-units-misc on Debian; FPC's default config picks it up
# on most distros but not always.
ICONVENC_DIR ?= $(FPC_UNITS_DIR)/iconvenc

# fcl-db + sqlite ship with FPC's standard distribution but live outside the
# default search path (Debian package: fp-units-db). PasClaw.Memory.Index
# pulls TSQLite3Connection / TSQLQuery from these. libsqlite3.{so,dylib} must
# be present at runtime — every modern Linux/Mac has it; Windows builds need
# sqlite3.dll on PATH.
FCLDB_DIR    ?= $(FPC_UNITS_DIR)/fcl-db
SQLITE_DIR   ?= $(FPC_UNITS_DIR)/sqlite

# PasClaw.Tools.FS uses the Masks unit (case-insensitive glob matching for
# fs_grep's `include` filter). On Debian, Masks lives in Lazarus's lazutils
# source tree rather than the fpc rtl. On macOS the Homebrew lazarus formula
# drops it under <prefix>/share/lazarus/components/lazutils. Set
# LAZUTILS_DIR= (empty) to skip the include when Masks is already on the
# default search path.

# PasClaw source dirs.
UNIT_DIRS = \
	src/pkg/cliui \
	src/pkg/utils \
	src/pkg/logger \
	src/pkg/config \
	src/pkg/json \
	src/pkg/providers \
	src/pkg/stream \
	src/pkg/tokenizer \
	src/pkg/tools \
	src/pkg/db \
	src/pkg/mcp \
	src/pkg/workflow \
	src/pkg/gateway \
	src/pkg/channels \
	src/pkg/crypto \
	src/pkg/net \
	src/pkg/search \
	src/pkg/cron \
	src/pkg/skills \
	src/pkg/checkpoints \
	src/pkg/condense \
	src/pkg/shell \
	src/pkg/session \
	src/pkg/identity \
	src/pkg/agent \
	src/pkg/memory \
	src/pkg/memory/localvector \
	src/pkg/kb \
	src/pkg/updater \
	src/pkg/membench \
	src/pkg/tui \
	src/pkg/platform \
	src/pkg/hashline \
	src/pkg/component \
	src/pkg/markdown \
	src/pkg/otel \
	src/pkg/projects \
	src/pkg/acp \
	src/pkg/bridge \
	src/cmd

# Indy unit + include dirs (only used when building under FPC).
INDY_UNIT_DIRS = \
	$(INDY_DIR)/Lib/Core \
	$(INDY_DIR)/Lib/Protocols \
	$(INDY_DIR)/Lib/System

INDY_INC_DIRS = $(INDY_UNIT_DIRS)

# TaurusTLS unit + include dirs. On every FPC build's path (a directory
# that is not there is ignored), referenced only from {$IF DEFINED(FPC)
# AND DEFINED(LINUX)} code.
TAURUS_UNIT_DIRS = $(TAURUS_DIR)/Source $(TAURUS_DIR)/Source/Extra

# zpaq vendor unit dir (FPC only; the port is {$mode objfpc} so it won't
# compile under Delphi). PasClaw.Checkpoints.Zpaq wraps it; the wrapper
# gates the `uses ZpaqClasses` import on {$IFDEF FPC} so Delphi builds
# silently fall back to PasClaw.Checkpoints' legacy blob backend.
ZPAQ_UNIT_DIRS = $(ZPAQ_DIR)

# C2W=1 turns on the container2wasm in-browser deployment path: PasClaw's HTTP
# layer routes through the c2w-net-proxy (HTTP_PROXY/HTTPS_PROXY env) and opts
# into Anthropic's browser/CORS mode. Off by default — only set it when
# producing the wasm/browser image. See docs/c2w.md.
C2W ?=
C2W_DEFINE = $(if $(C2W),-dPASCLAW_C2W)

FPCFLAGS = -MDelphi -Sh -O2 -Xs -XX \
	$(C2W_DEFINE) \
	-Fu$(FCLDB_DIR) -Fu$(SQLITE_DIR) \
	$(if $(LAZUTILS_DIR),-Fu$(LAZUTILS_DIR)) \
	$(foreach d,$(UNIT_DIRS),-Fu$(d)) \
	$(foreach d,$(INDY_UNIT_DIRS),-Fu$(d)) \
	$(foreach d,$(INDY_INC_DIRS),-Fi$(d)) \
	$(foreach d,$(TAURUS_UNIT_DIRS),-Fu$(d)) -Fi$(TAURUS_DIR)/Source \
	$(foreach d,$(ZPAQ_UNIT_DIRS),-Fu$(d)) \
	-Fu$(ICONVENC_DIR) \
	-FE$(BUILDDIR) \
	-FU$(BUILDDIR)/lib

VERSION ?= $(shell git describe --tags --always 2>/dev/null || echo dev)

.PHONY: all clean run test test-http11 test-relay-file-worker test-relay-file-worker-e2e test-relay-reconnect-e2e test-readtrack test-readtrack-e2e test-provider-long-calls-e2e test-shell-process-rules test-gateway-process-e2e test-studio-workflow test-local-models test-local-model-relay test-thinking test-thinking-e2e test-webui-thinking-e2e test-client-summon test-all test-studio-text test-studio-turns test-studio-mcp-presets test-studio-mcp-e2e test-atomic-write test-update-gateway-e2e test-webui-update-e2e test-app-frame-token-e2e test-updater-versions test-update-e2e test-update-winxp-e2e test-sha256 test-advisor test-advisor-e2e test-mcp-client test-mcp-client-e2e test-mcp-signin-e2e test-webui-mcp-signin-e2e test-mcp-live-apply-e2e test-mcp-ask-agent-e2e dos dos-host dos-toolchain test-dos test-dos-dosbox xp xp-toolchain test-xp package-retro test-package-retro test-gateway-listen-fail test-gateway-process-e2e test-config-save-env-markers test-provider-models-e2e test-tts test-darian test-darian-wer darian-res test-sounds test-sounds-e2e test-webui-sounds-e2e test-tts-e2e test-config-live-apply-e2e test-webui-speak-e2e test-stt test-sherpa test-wyoming test-voice-engines-e2e test-voice-providers-e2e test-webui-voice-mode-e2e test-webui-voice-engines-e2e test-webui-dictate-e2e test-webui-model-picker-e2e test-verify test-verify-routes test-steering-fastpath test-workspace-listing test-skill-args test-charset-unicode test-instructions test-runfile test-worktree test-permissions test-codemode test-rpc-gate test-tool-client test-tool-client-e2e test-skills-shell-gate test-shell-timeout test-memory-tiers test-backup test-maintain test-maintain-auto-e2e openssl-1.0 test-doctor test-provider-retry smoke lint-pascal-shape lint-version lint-utf8-file-io test-limit-wrapup test-limit-wrapup-e2e test-max-iterations-config test-max-iterations-e2e test-client-gone-e2e test-workspaces test-projects test-tool-schema test-teams test-apps test-project-app test-mail test-desktop-routes test-desktop test-client-attach test-hashline test-toolview test-anthropic-server-tools test-openai-server-tools test-tool-choice test-responses-tool-choice test-image-input test-image-input-e2e test-chat-images-sweep test-println-helper test-utf8-codepage-tag test-json-utf8-roundtrip test-stats-attribution test-sqlite-hint test-sqlite-lib test-memory-search-roundtrip test-shell-cwd-report lint-studio lint-desktop-icons test-read-file-encoding test-db-tools test-session-port test-json-lenient test-rerank test-sentencepiece test-rerank-eval test-model-discovery test-cron-tool test-provider-catalog test-output-cache test-agents test-working-state test-compact test-compact-window test-prune test-ansi-width test-lineedit test-desktop-input-history-e2e test-shell-filters test-learn test-stream-reliability test-kb-index test-kb-pdf test-agents-md test-checkpoints-zpaq test-orient-preamble test-component-config test-autoroute-apply test-fallback-models test-memory-distill test-memory-facts test-memory-static-embed test-browser-tools lint-browser-shape test-memory-autodistill test-checkpoints-redo test-build-roundtrip test-delphi-build delphi-warnings-check test-delphi-warnings print-version get-indy get-taurustls test-tls-chain webui-res browser test-background-view test-background-view-e2e test-shell-detach-e2e test-execute-code-bg-e2e test-bg-send test-webui-bg-send-e2e test-bg-script-tools test-bg-script-tools-e2e test-bg-wait-state test-webui-shell-bg-e2e test-webui-execute-code-bg-e2e test-webui-background-e2e test-tui-bg-e2e test-webui-settings-e2e test-webui-backup-e2e test-webui-workspace-team-e2e test-webui-relay-e2e test-webui-mcp-e2e test-webui-onboard-e2e test-onboard-cli test-webui-cron-e2e test-webui-chat-e2e test-webui-attach-e2e test-chat-uploads lint-chat-attach test-chat-attach lint-tool-view test-tool-view test-webui-files-e2e test-webui-stats-e2e test-webui-vault-e2e test-webui-checkpoints-e2e test-webui-logs-e2e test-webui-skills-e2e test-webui-kb-e2e test-webui-memory-e2e test-webui-workflow-e2e test-webui-workflow-media-e2e test-workflow-export test-webui-chat-column-e2e test-app-link-e2e test-compacted-recall-e2e test-webui-app-builder-e2e test-desktop-style-e2e test-desktop-chat-apps-e2e test-desktop-screen-e2e test-webui-desktop-open-e2e test-app-dirty-e2e test-app-errors-e2e test-workflow-app test-workflow-app-e2e test-webui-workflow-app-e2e test-ask-before-e2e test-execute-code-lang-e2e test-webui-execute-code-lang-e2e test-webui-voice-live-e2e test-workflow-ui test-workflow-ui-e2e test-computer-use test-computer-use-win test-run-limits-win test-client-voice test-computer-use-client-e2e test-webui-composer-e2e test-client-settings-schema lint-studio-settings test-session-pin test-session-pin-race test-webui-sidebar-e2e test-interpreter-gate test-interpreter-gate-e2e test-spawn-brief test-subagent-sessions test-subagent-restart-e2e test-subagent-http-e2e test-webui-think-quick-e2e test-webui-thinking-modes-e2e test-subagent-store-lock test-subagent-lifetime test-subagent-xproc-delete-e2e test-local-engine test-client-asks test-client-asks-e2e test-session-rich-put-e2e test-computer-use-overlay test-cli-help-e2e test-install-sh test-install-server-sh test-guide test-guide-e2e test-bench-guided-harness

all: $(WEBUI_RES) $(BIN)

# Compile the HTML resource into a .res that {$R webui.res} embeds.
WEBUI_RES = src/pkg/gateway/webui.res

webui-res: $(WEBUI_RES)

# The Darian voices (PasClaw.TTS.Darian), embedded with {$R darian.res}.
# The .res is committed, like webui.res; this rebuilds it from the data.
DARIAN_RES = src/pkg/providers/darian.res
DARIAN_DATA = $(addprefix src/pkg/providers/darian/,darian.rc pico.bin nano.bin clear.bin compact.lex english.lex)

darian-res: $(DARIAN_RES)

$(DARIAN_RES): $(DARIAN_DATA)
	cd src/pkg/providers/darian && fpcres -of res -o ../darian.res darian.rc
	@touch src/pkg/providers/PasClaw.TTS.Darian.pas

$(WEBUI_RES): src/pkg/gateway/webui.rc src/pkg/gateway/webui.html src/pkg/gateway/desktop.html
	cd src/pkg/gateway && fpcres -of res -o webui.res webui.rc
	@# {$R webui.res} is baked into PasClaw.Gateway.WebUI's object at unit-
	@# compile time. An incremental build that only regenerates the .res
	@# leaves FPC's cached unit untouched, shipping stale HTML/JS. Touch the
	@# unit so it -- and the embedded resource -- always recompiles.
	@touch src/pkg/gateway/PasClaw.Gateway.WebUI.pas

# Every unit $(BIN) is compiled from. Without this the binary had NO source
# prerequisite at all: edit a .pas, run `make all`, get "Nothing to be done"
# and keep the previous binary. Verifying a change then silently tested the
# old build -- which is exactly how a stale binary reached a benchmark run.
# vendor/Indy is deliberately absent: it only changes when $(INDY_DIR) fetches
# it, it is already an order-only prerequisite, and globbing it would add
# thousands of stats to every make invocation.
PASCLAW_SOURCES := $(shell find src -type f \( -name '*.pas' -o -name '*.dpr' -o -name '*.inc' \) 2>/dev/null)

# FPC's own up-to-date check compares a unit's source time to the second, so
# a source written in the same second its unit was compiled (an edit straight
# after a build, a checkout, a tool that edits and rebuilds at once) is not
# rebuilt and the old code is linked. Once per make run, before any recipe,
# drop the units whose sources changed since the previous run started.
# See scripts/sweep-stale-units.sh; pinned by test-stale-units.
# `make test` runs its tests in a second make, after its own sweep and
# $(BIN): that make names the directory already swept in SWEPT_LIB and does
# not sweep it again -- by then the web UI's unit is newer than the marker
# (building webui.res touches it), and a second sweep would delete the unit
# $(BIN) had just compiled while the tests read it. A make for another
# BUILDDIR (the XP build test-xp starts) still sweeps its own.
STALE_UNIT_SWEEP := $(if $(filter $(BUILDDIR)/lib,$(SWEPT_LIB)),,$(shell PASCLAW_VERSION='$(VERSION)' sh scripts/sweep-stale-units.sh $(BUILDDIR)/lib src))

# Test programs compile at once under `make test`, so none of them may
# write $(BUILDDIR)/lib: two compiles writing one .ppu at a time corrupt it.
# Each reads the units there (listed first, so FPC finds the compiled unit
# before its source; $(BIN) brought them up to date) and writes what it
# compiles itself -- its program, and a unit $(BIN) does not use or that is
# out of date -- to a directory of its own, emptied first.
TEST_FPC = rm -rf $(BUILDDIR)/lib/t/$@ && mkdir -p $(BUILDDIR)/lib/t/$@ && \
	$(FPC) -Fu$(BUILDDIR)/lib $(FPCFLAGS) -FU$(BUILDDIR)/lib/t/$@

# The sweep rewrites .sweep-version only when the version changed, so a
# commit that touched no source (docs only) still relinks with the new
# version string. The empty rule keeps make quiet if the file is missing.
$(BUILDDIR)/lib/.sweep-version: ;

$(BIN): $(WEBUI_RES) $(PASCLAW_SOURCES) $(BUILDDIR)/lib/.sweep-version | $(BUILDDIR) $(INDY_DIR) $(TAURUS_NEEDED)
	@mkdir -p $(BUILDDIR)/lib
	PASCLAW_VERSION='$(VERSION)' $(FPC) $(FPCFLAGS) src/pasclaw/PasClaw.dpr -o$(BIN)

$(INDY_DIR):
	@echo "Indy not found at $(INDY_DIR); run 'make get-indy' to clone it."
	@false

$(TAURUS_DIR):
	@echo "TaurusTLS not found at $(TAURUS_DIR); run 'make get-taurustls' to clone it."
	@false

# Clones TaurusTLS at TAURUS_COMMIT (fetching that one commit, no history).
get-taurustls:
	@if [ ! -d $(TAURUS_DIR) ]; then \
	  mkdir -p $(TAURUS_DIR) && \
	  echo "Cloning TaurusTLS $(TAURUS_COMMIT) into $(TAURUS_DIR)..." && \
	  git -C $(TAURUS_DIR) init -q && \
	  git -C $(TAURUS_DIR) fetch -q --depth 1 $(TAURUS_REPO) $(TAURUS_COMMIT) && \
	  git -C $(TAURUS_DIR) -c advice.detachedHead=false checkout -q FETCH_HEAD \
	  || { rm -rf $(TAURUS_DIR); exit 1; }; \
	else \
	  echo "TaurusTLS already present at $(TAURUS_DIR)"; \
	fi

get-indy:
	@if [ ! -d $(INDY_DIR) ]; then \
	  mkdir -p $(dir $(INDY_DIR)); \
	  echo "Cloning Indy into $(INDY_DIR)..."; \
	  git clone --depth 1 $(INDY_REPO) $(INDY_DIR); \
	else \
	  echo "Indy already present at $(INDY_DIR)"; \
	fi

$(BUILDDIR):
	@mkdir -p $(BUILDDIR)

clean:
	rm -rf $(BUILDDIR)

run: $(BIN)
	@$(BIN)

# One command to produce the static in-browser bundle under browser/site/:
# builds the pasclaw image with C2W=1, converts it with container2wasm
# (c2w --to-js), and assembles the webpack harness + fetch network stack.
# Needs docker + node/npm (the c2w CLI is auto-fetched). See browser/README.md.
browser:
	./browser/build.sh

print-version:
	@echo $(VERSION)

# Quick smoke test that every top-level command at least prints help/status
# without crashing. Useful when adding subcommands.
smoke: $(BIN)
	@PASCLAW_HOME=$$(mktemp -d) ; export PASCLAW_HOME ; \
	echo "smoke: home=$$PASCLAW_HOME" ; \
	NO_COLOR=1 $(BIN) version                  >/dev/null && echo "  version   OK" ; \
	NO_COLOR=1 $(BIN) --help                   >/dev/null && echo "  help      OK" ; \
	NO_COLOR=1 $(BIN) config reset             >/dev/null && echo "  config    OK" ; \
	NO_COLOR=1 $(BIN) status                   >/dev/null && echo "  status    OK" ; \
	NO_COLOR=1 $(BIN) mcp list                 >/dev/null && echo "  mcp       OK" ; \
	NO_COLOR=1 $(BIN) cron list                >/dev/null && echo "  cron      OK" ; \
	NO_COLOR=1 $(BIN) skills list              >/dev/null && echo "  skills    OK" ; \
	NO_COLOR=1 $(BIN) model show               >/dev/null && echo "  model     OK" ; \
	NO_COLOR=1 $(BIN) migrate                  >/dev/null && echo "  migrate   OK" ; \
	NO_COLOR=1 $(BIN) update --check           >/dev/null && echo "  update    OK" ; \
	NO_COLOR=1 $(BIN) membench --records 100   >/dev/null && echo "  membench  OK" ; \
	NO_COLOR=1 $(BIN) learn                    >/dev/null && echo "  learn     OK" ; \
	NO_COLOR=1 $(BIN) kb status                >/dev/null && echo "  kb        OK" ; \
	echo "smoke: all commands OK"

# CompareVersions, which `pasclaw update` decides with: a dev build's
# `git describe` version against the tag it sits on used to loop for ever.
# config.json is saved in one step: a reader never sees a file cut short.
test-atomic-write: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/atomic_write_tests.pas -o$(BUILDDIR)/atomic_write_tests
	@$(BUILDDIR)/atomic_write_tests

# SearchRecDateTime / DateTimeKey / FileTimeKey (PasClaw.Utils): the file
# times that replaced Delphi's deprecated TSearchRec.Time and FileAge(Path).
.PHONY: test-file-times
test-file-times: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/file_times_tests.pas -o$(BUILDDIR)/file_times_tests
	@$(BUILDDIR)/file_times_tests

# The web UI's update: GET/POST /v1/update and POST /v1/update/restart on a
# real gateway against a fake GitHub API, then the same through Chromium.
test-update-gateway-e2e: $(BIN)
	@python3 src/tests/update_gateway_e2e.py $(BIN)
test-webui-update-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_update_e2e.js $(BIN); \
	else echo "  skip: test-webui-update-e2e needs node"; fi

test-updater-versions: | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/updater_version_tests.pas -o$(BUILDDIR)/updater_version_tests
	@$(BUILDDIR)/updater_version_tests

# SHA-256 and HMAC-SHA-256 (PasClaw.Crypto.HMAC) against FIPS 180-4 and
# RFC 4231 vectors.
test-sha256: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sha256_tests.pas -o$(BUILDDIR)/sha256_tests
	@$(BUILDDIR)/sha256_tests

# `pasclaw update` on Linux against a fake GitHub API: a copy of the binary
# is replaced from the release tarball, byte for byte, sha256 checked.
test-update-e2e: $(BIN)
	@python3 src/tests/update_e2e.py $(BIN)

# The Windows XP build's update (its own -winxp-x86.zip, pasclaw.exe
# replaced in place, the old one kept and put back on failure), run here
# through a driver against a fake release server.
test-update-winxp-e2e: | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/updater_winxp_driver.pas -o$(BUILDDIR)/updater_winxp_driver
	@python3 -I src/tests/update_winxp_e2e.py $(BUILDDIR)/updater_winxp_driver

test-hashline: $(WEBUI_RES) | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/hashline_patch_tests.pas -o$(BUILDDIR)/hashline_patch_tests
	@$(BUILDDIR)/hashline_patch_tests

# Pure tool-activity formatter tests. No Indy/webui resource needed — the
# ToolView unit only depends on PasClaw.JSON and PasClaw.Hashline.
test-toolview: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/toolview_tests.pas -o$(BUILDDIR)/toolview_tests
	@$(BUILDDIR)/toolview_tests

# Anthropic provider — server-side web_search / web_fetch wire shape.
test-anthropic-server-tools: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/anthropic_server_tools_tests.pas -o$(BUILDDIR)/anthropic_server_tools_tests
	@$(BUILDDIR)/anthropic_server_tools_tests

# OpenAI provider — server-side web_search_options wire shape.
test-openai-server-tools: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/openai_server_tools_tests.pas -o$(BUILDDIR)/openai_server_tools_tests
	@$(BUILDDIR)/openai_server_tools_tests

# tool_choice keyword + force-a-specific-tool forms (OpenAI + Anthropic).
test-tool-choice: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/tool_choice_tests.pas -o$(BUILDDIR)/tool_choice_tests
	@$(BUILDDIR)/tool_choice_tests

# Pictures on the OpenAI routes: image_url / input_image parts of both
# shapes, the caps and refusals (type, bytes, malformed data URL, size,
# count, http / private https URLs, file_id), the saved file and the checks
# on reading it back, each provider's request body (Anthropic image block,
# OpenAI image_url, Gemini inlineData; the relay refuses), and a session
# keeping a reference rather than the bytes.
test-image-input: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/image_input_tests.pas -o$(BUILDDIR)/image_input_tests
	@rm -rf $(BUILDDIR)/image-input-test-home
	@PASCLAW_HOME=$(BUILDDIR)/image-input-test-home $(BUILDDIR)/image_input_tests

# The same end to end: the real gateway and a stand-in model server for
# each provider kind; a picture posted to /v1/chat/completions and
# /v1/responses reaches the upstream request, the relay's is a 400, and
# the saved session holds a reference, not base64.
test-image-input-e2e: $(BIN)
	@python3 -I src/tests/image_input_e2e.py $(BIN)

# /v1/responses tool_choice parse (flat top-level name + nested function.name).
test-responses-tool-choice: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/responses_tool_choice_tests.pas -o$(BUILDDIR)/responses_tool_choice_tests
	@$(BUILDDIR)/responses_tool_choice_tests

# PasClaw.CliUI Print/PrintLn helpers — link + UTF-8 byte round-trip.
test-println-helper: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/println_helper_tests.pas -o$(BUILDDIR)/println_helper_tests
	@$(BUILDDIR)/println_helper_tests

# PasClaw.Utils.TagUTF8 — codepage retag at byte-stream boundaries.
test-utf8-codepage-tag: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/utf8_codepage_tag_tests.pas -o$(BUILDDIR)/utf8_codepage_tag_tests
	@$(BUILDDIR)/utf8_codepage_tag_tests

# Gemini provider — JSON Schema scrub for additionalProperties etc.
test-gemini-schema-strip: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/gemini_schema_strip_tests.pas -o$(BUILDDIR)/gemini_schema_strip_tests
	@$(BUILDDIR)/gemini_schema_strip_tests

# Markdown -> ANSI terminal renderer.
test-markdown-render: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/markdown_render_tests.pas -o$(BUILDDIR)/markdown_render_tests
	@$(BUILDDIR)/markdown_render_tests

# PasClaw.JSON — UTF-8 byte preservation through Parse + GetStr/ItemStr.
test-skills-provenance: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/skills_provenance_tests.pas -o$(BUILDDIR)/skills_provenance_tests
	@$(BUILDDIR)/skills_provenance_tests

test-ssrf-guard: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/ssrf_guard_tests.pas -o$(BUILDDIR)/ssrf_guard_tests
	@$(BUILDDIR)/ssrf_guard_tests
test-shell-denylist-bypass: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_denylist_bypass_tests.pas -o$(BUILDDIR)/shell_denylist_bypass_tests
	@$(BUILDDIR)/shell_denylist_bypass_tests
# chmod in the workspace, kill of the agent's own processes and $'...'
# quoting: what the shell denylist now lets through, and what it still
# refuses around each (src/tests/shell_process_rules_tests.pas).
test-shell-process-rules: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_process_rules_tests.pas -o$(BUILDDIR)/shell_process_rules_tests
	@$(BUILDDIR)/shell_process_rules_tests
test-shell-cwd-report: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_cwd_report_tests.pas -o$(BUILDDIR)/shell_cwd_report_tests
	@$(BUILDDIR)/shell_cwd_report_tests

test-relay-servertools: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/relay_servertools_tests.pas -o$(BUILDDIR)/relay_servertools_tests
	@$(BUILDDIR)/relay_servertools_tests

# `pasclaw relay --dir`: the resp-N.json / resp-N.txt parser and validator,
# the req-N.delta.md builder, and the worker's numbering, refusal and
# redelivery handling on a scratch directory. No gateway.
test-relay-file-worker: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/relay_file_worker_tests.pas -o$(BUILDDIR)/relay_file_worker_tests
	@$(BUILDDIR)/relay_file_worker_tests

# $(BIN) because it starts the real gateway with the relay provider and a
# real `pasclaw relay --dir` worker; the script plays the outside agent by
# writing response files: a tool-call round, a bad answer then a fixed one,
# and the final reply.
test-relay-file-worker-e2e: $(BIN)
	@python3 -I src/tests/relay_file_worker_e2e.py $(BIN)

# $(BIN): the real gateway with the relay provider; the script is the worker,
# speaking HTTP directly: an idle poll stream gets a `: ping` heartbeat, a
# worker that reconnects under its id keeps its registration and its
# request, and an answer POSTed after its stream dropped still reaches the
# waiting chat.
test-relay-reconnect-e2e: $(BIN)
	@python3 -I src/tests/relay_reconnect_e2e.py $(BIN)

# `pasclaw <cmd> --help` prints help and runs nothing (gateway --help used to
# start a real gateway, onboard --help ran the wizard).
test-cli-help-e2e: $(BIN)
	@python3 -I src/tests/cli_help_e2e.py $(BIN)

# install.sh against a stand-in GitHub on 127.0.0.1: user and custom
# folders, upgrade and downgrade, the sha256 check (mismatch refused, an
# asset with no digest of its own), one-line JSON, the API refused (rate
# limit) with the /releases/latest redirect, architectures, PATH lines.
test-install-sh:
	@sh -n install.sh
	@if command -v shellcheck >/dev/null 2>&1; then shellcheck -s sh install.sh; fi
	@python3 -I src/tests/install_sh_e2e.py

# install-server.sh with stand-in docker, curl and caddy (runs as root with no
# systemd, skips otherwise): domain, self-signed and local-only installs,
# reruns keeping token and settings, the open-gateway guard, argument errors,
# the Caddyfile backup, piped hints, uninstall and purge.
test-install-server-sh:
	@bash -n install-server.sh
	@if command -v shellcheck >/dev/null 2>&1; then shellcheck -S warning -s bash install-server.sh; fi
	@python3 -I src/tests/install_server_sh_e2e.py

# /v1/stats by_model must credit the model that actually spent the tokens.
# Buckets keyed by endpoint alone attributed a whole cumulative total to
# whichever model ran last (150,015 tokens credited to one that used 15).
test-stats-attribution: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/stats_attribution_repro.pas -o$(BUILDDIR)/stats_attribution_repro
	@PASCLAW_HOME=$$(mktemp -d) ; export PASCLAW_HOME ; \
	$(BUILDDIR)/stats_attribution_repro ; rc=$$? ; \
	rm -rf "$$PASCLAW_HOME" ; exit $$rc

test-json-utf8-roundtrip: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/json_utf8_roundtrip_tests.pas -o$(BUILDDIR)/json_utf8_roundtrip_tests
	@$(BUILDDIR)/json_utf8_roundtrip_tests

# The "index unavailable" text must name the SQLite binding this build
# actually uses, and must stay safe to concatenate into the gateway's
# hand-built JSON error bodies.
test-sqlite-hint: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sqlite_hint_tests.pas -o$(BUILDDIR)/sqlite_hint_tests
	@$(BUILDDIR)/sqlite_hint_tests
	@# Structural guard. SqliteBackendHint is the FALLBACK; call sites must
	@# go through SqliteOpenFailureReason(Idx.LastError) so the driver's own
	@# reason wins. Two kb tool sites shipped on the bare hint because a
	@# bulk edit converted the string but not the call (Codex P2 on PR #582)
	@# -- this makes that failure loud instead of silent.
	@echo "sqlite hint: checking no call site uses the bare hint"
	@bad=$$(grep -rln 'SqliteBackendHint' --include=*.pas src/ \
	         | grep -v 'src/pkg/utils/PasClaw.Utils.pas' \
	         | grep -v '^src/tests/' \
	         | xargs -r grep -l "SqliteBackendHint" \
	         | xargs -r grep -Ln "SqliteBackendHint rather than" || true) ; \
	if [ -n "$$bad" ]; then \
	  echo "  FAIL these call SqliteBackendHint directly; use SqliteOpenFailureReason(Idx.LastError):" ; \
	  echo "$$bad" | sed 's/^/    /' ; exit 1 ; \
	fi ; \
	echo "  ok   only PasClaw.Utils defines/uses it directly"

# The SQLite library the FPC build loads (issue #702): sqldb asks for
# libsqlite3.so, which only the -dev package installs; PasClaw.SqliteLib
# picks libsqlite3.so.0 (the runtime package) when that is all there is.
# Run three ways: as is; with PASCLAW_SQLITE_LIB naming the library; and,
# where a mount namespace can be made (root, unshare, overlayfs), on a
# copy of the library directory with libsqlite3.so taken out -- a machine
# with only the runtime package. pasclaw itself is run there too when
# built: `kb status` must open its index.
# the runtime library's own name on this platform, for the env run
ifeq ($(UNAME_S),Darwin)
SQLITE_RUNTIME_LIB := libsqlite3.dylib
else
SQLITE_RUNTIME_LIB := libsqlite3.so.0
endif
test-sqlite-lib: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sqlite_lib_tests.pas -o$(BUILDDIR)/sqlite_lib_tests
	@$(BUILDDIR)/sqlite_lib_tests
	@PASCLAW_SQLITE_LIB=$(SQLITE_RUNTIME_LIB) $(BUILDDIR)/sqlite_lib_tests env
	@sh scripts/sqlite-runtime-only.sh $(BUILDDIR)/sqlite_lib_tests runtime-only; rc=$$?; \
	if [ $$rc -eq 77 ]; then echo "  skip runtime-only run (see above)"; exit 0; fi; \
	[ $$rc -eq 0 ] || exit $$rc; \
	if [ -x $(BIN) ]; then \
	  h=$$(mktemp -d); mkdir -p $$h/docs; echo "the runtime library alone" > $$h/docs/a.md; \
	  echo '{"providers":[{"name":"x","kind":"openai","api_base":"http://127.0.0.1:9/v1","api_key":"k","model":"m"}],"default_provider":"x","default_model":"m"}' > $$h/config.json; \
	  out=$$(cd $$h && PASCLAW_HOME=$$h NO_COLOR=1 sh $(CURDIR)/scripts/sqlite-runtime-only.sh sh -c \
	        '"$$0" kb add "$$1/docs" && "$$0" kb search library' $(abspath $(BIN)) $$h 2>&1); \
	  rm -rf $$h; echo "$$out" | grep -v '[█╗╔╝║═]' | grep . | sed 's/^/    /' | head -8; \
	  if echo "$$out" | grep -q 'runtime «library» alone'; then \
	    echo "  ok   pasclaw kb add and kb search work with only libsqlite3.so.0"; \
	  else echo "  FAIL pasclaw could not use SQLite with only libsqlite3.so.0"; exit 1; fi; \
	else echo "  skip pasclaw with only libsqlite3.so.0: $(BIN) not built"; fi

# End-to-end happy path for memory_search through the real tool registry:
# notes on disk -> FTS5 index -> ranked hits. Guards the success path that
# the LastError interface change could have broken invisibly.
test-memory-search-roundtrip: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_search_roundtrip_tests.pas -o$(BUILDDIR)/memory_search_roundtrip_tests
	@PASCLAW_HOME=$$(mktemp -d) ; export PASCLAW_HOME ; \
	$(BUILDDIR)/memory_search_roundtrip_tests ; rc=$$? ; \
	rm -rf "$$PASCLAW_HOME" ; exit $$rc

# read_file must not raise on a non-UTF-8 file: valid UTF-8 passes through,
# a legacy 8-bit source is reinterpreted as Latin-1 (never EEncodingError).
test-read-file-encoding: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/read_file_encoding_tests.pas -o$(BUILDDIR)/read_file_encoding_tests
	@$(BUILDDIR)/read_file_encoding_tests

# Structural lint for the Delphi-only studio sources. FPC cannot compile
# studio/ (it needs FMX), so nothing else in this repo checks that file --
# this catches the declaration-shape and comment errors that have actually
# broken the dcc64 build, without resolving identifiers.
# Every studio unit, not just MasterDetail. FPC cannot compile FMX, so this
# linter is the ONLY automated gate studio/ has -- and it was pinned to one
# filename, which meant a new unit was born unchecked and `make lint-studio`
# reported green on a file it never opened.
# Fetch the OpenSSL 1.0.2 pair a native Linux build needs for TLS.
#
# The vendored Indy targets OpenSSL 1.0.x and refuses 1.1.0+ outright; every
# current distribution ships 3.x only, so a freshly built pasclaw cannot make
# an HTTPS request -- no web_fetch, and no provider API call either. The
# Dockerfile has solved this since it was written (see its openssl-1.0
# stage), but that fix reached the image and nothing else: a developer
# running `make all` got a TLS error whose advice was to install the very
# version being rejected.
#
# Same source as the Dockerfile: the last 1.0.2u package from
# snapshot.debian.org's frozen debian-archive, which is immutable and will
# not rot when Debian retires the codename. Lands in $(BUILDDIR) because
# ProbeOpenSSL defaults its search to the binary's own directory, so a build
# that has run this needs no PASCLAW_OPENSSL_DIR and no other setup.
OPENSSL_SNAPSHOT    ?= 20240331T102506Z
OPENSSL_DEB_VERSION ?= 1.0.2u-1~deb9u7
OPENSSL_ARCH        ?= $(shell dpkg --print-architecture 2>/dev/null || echo amd64)
OPENSSL_DEB_URL      = https://snapshot.debian.org/archive/debian-archive/$(OPENSSL_SNAPSHOT)/debian-security/pool/updates/main/o/openssl1.0/libssl1.0.2_$(OPENSSL_DEB_VERSION)_$(OPENSSL_ARCH).deb

openssl-1.0: | $(BUILDDIR)
	@echo "fetching $(OPENSSL_DEB_URL)"
	@rm -rf $(BUILDDIR)/.ossl && mkdir -p $(BUILDDIR)/.ossl
	@curl -fsSL --retry 3 --max-time 90 "$(OPENSSL_DEB_URL)" -o $(BUILDDIR)/.ossl/libssl.deb
	@dpkg-deb -x $(BUILDDIR)/.ossl/libssl.deb $(BUILDDIR)/.ossl/x
	@cp $(BUILDDIR)/.ossl/x/usr/lib/*-linux-*/libssl.so.1.0.2    $(BUILDDIR)/
	@cp $(BUILDDIR)/.ossl/x/usr/lib/*-linux-*/libcrypto.so.1.0.2 $(BUILDDIR)/
	@# Indy dlopens the plain names; the versioned files are what the deb ships.
	@ln -sf libssl.so.1.0.2    $(BUILDDIR)/libssl.so
	@ln -sf libcrypto.so.1.0.2 $(BUILDDIR)/libcrypto.so
	@rm -rf $(BUILDDIR)/.ossl
	@echo "OpenSSL 1.0.2 ready in $(BUILDDIR) -- TLS will work from this build"

lint-studio:
	@for f in studio/*.pas; do python3 scripts/lint-studio.py "$$f" || exit 1; done
	@python3 scripts/gen-studio-icons.py --check
	@python3 scripts/retone-light.py --check
	@python3 scripts/round-studio-buttons.py --check

# The web desktop's project icons are generated from the FMX desktop's
# drawings (desktop/uDesktopGlyphs.pas) into desktop.html. A drawing changed
# in Pascal without a re-run, or a hand edit inside the generated block,
# would show a project one way on one desktop and another way on the other.
lint-desktop-icons:
	@python3 scripts/gen-desktop-icons.py --check

# Database tools (Phase 1): engine-agnostic seam + agent tools against a
# throwaway SQLite file -- SQL classification, mode gating, param binding,
# row cap, identifier validation, redaction.
test-db-tools: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/db_tools_tests.pas -o$(BUILDDIR)/db_tools_tests
	@$(BUILDDIR)/db_tools_tests

# Lenient parse: bare control chars inside strings (unescaped LLM JSON) are
# repaired instead of crashing; valid JSON untouched; bad JSON still errors.
test-json-lenient: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/json_lenient_tests.pas -o$(BUILDDIR)/json_lenient_tests
	@$(BUILDDIR)/json_lenient_tests

# Reranker (cross-encoder) core: model registry + EncodePair pair-packing +
# token_type_ids segmentation + truncation (ONNX-independent; live scoring needs ORT).
test-rerank: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/rerank_tests.pas -o$(BUILDDIR)/rerank_tests
	@$(BUILDDIR)/rerank_tests

# XLM-R SentencePiece Unigram tokenizer (bge-reranker). Tiny synthetic vocab,
# no model download -- the byte-exact-vs-HuggingFace proof runs out-of-band on
# the provisioned tokenizer.json (see the branch's scratch validator).
test-sentencepiece: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sentencepiece_tests.pas -o$(BUILDDIR)/sentencepiece_tests
	@$(BUILDDIR)/sentencepiece_tests

# Retrieval reranking eval (MRR / recall@5, bi-encoder vs cross-encoder).
# Operator tool: prints a SKIP + exits 0 unless the embedding AND reranker
# models are provisioned on an ONNX-Runtime host, so it stays green in CI and
# earns continuous compile coverage. Point PASCLAW_HOME at a provisioned home
# for real numbers.
test-rerank-eval: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/rerank_eval.pas -o$(BUILDDIR)/rerank_eval
	@$(BUILDDIR)/rerank_eval

# PasClaw.Providers.Models — /v1/models cache schema round-trip + helpers.
test-model-discovery: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/model_discovery_tests.pas -o$(BUILDDIR)/model_discovery_tests
	@$(BUILDDIR)/model_discovery_tests

# Model-callable cron tool: config.json crons[] add/list/remove + validation.
test-cron-tool: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/cron_tool_tests.pas -o$(BUILDDIR)/cron_tool_tests
	@PASCLAW_HOME=$(BUILDDIR)/cron-tool-test-home $(BUILDDIR)/cron_tool_tests

# Desktop stack. Each runs against its own throwaway PASCLAW_HOME so the
# workspace directories they create never touch the developer's ~/.pasclaw.
test-workspaces: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/workspaces-test-home
	$(TEST_FPC) src/tests/workspaces_tests.pas -o$(BUILDDIR)/workspaces_tests
	@PASCLAW_HOME=$(BUILDDIR)/workspaces-test-home $(BUILDDIR)/workspaces_tests
	@# Second pass against the home the first built: PASCLAW_WORKSPACE must
	@# outrank the active_workspace the first pass persisted.
	@PASCLAW_HOME=$(BUILDDIR)/workspaces-test-home PASCLAW_WORKSPACE=workspace3 \
		$(BUILDDIR)/workspaces_tests

test-projects: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/projects-test-home
	$(TEST_FPC) src/tests/projects_tests.pas -o$(BUILDDIR)/projects_tests
	@PASCLAW_HOME=$(BUILDDIR)/projects-test-home $(BUILDDIR)/projects_tests

test-teams: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/teams-test-home
	$(TEST_FPC) src/tests/teams_tests.pas -o$(BUILDDIR)/teams_tests
	@PASCLAW_HOME=$(BUILDDIR)/teams-test-home $(BUILDDIR)/teams_tests

# docs/team-board-plan.md Phase 1: submit / verdict / frozen criteria /
# receipts, the scenario gate, the board-records guard, and the caller
# identity through the real tool loop.
test-team-review: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/team-review-test-home
	$(TEST_FPC) src/tests/team_review_tests.pas -o$(BUILDDIR)/team_review_tests
	@PASCLAW_HOME=$(BUILDDIR)/team-review-test-home $(BUILDDIR)/team_review_tests

# docs/team-board-plan.md Phases 2-5: waits_on / next / leases, Needs
# you, proven rules, lanes.
test-team-board: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/team-board-test-home
	$(TEST_FPC) src/tests/team_board_tests.pas -o$(BUILDDIR)/team_board_tests
	@PASCLAW_HOME=$(BUILDDIR)/team-board-test-home $(BUILDDIR)/team_board_tests

test-tool-schema: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/tool-schema-test-home
	$(TEST_FPC) src/tests/tool_schema_tests.pas -o$(BUILDDIR)/tool_schema_tests
	@PASCLAW_HOME=$(BUILDDIR)/tool-schema-test-home $(BUILDDIR)/tool_schema_tests

test-apps: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/apps-test-home
	$(TEST_FPC) src/tests/apps_tests.pas -o$(BUILDDIR)/apps_tests
	@PASCLAW_HOME=$(BUILDDIR)/apps-test-home $(BUILDDIR)/apps_tests

# The `project` tool's action="app": files + a merged app.json, the path
# refusals (.., absolute, a link out of the folder), kinds and entry, the
# answer GET /v1/apps/<p> gives, and the conversation <-> project link it
# and the file tools make, with its session-project / app-updated events.
test-project-app: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/project-app-test-home
	$(TEST_FPC) src/tests/project_app_tests.pas -o$(BUILDDIR)/project_app_tests
	@PASCLAW_HOME=$(BUILDDIR)/project-app-test-home $(BUILDDIR)/project_app_tests

# A shape check for the units no CI here can compile -- chiefly the
# FireMonkey client, which needs Delphi. It catches a method implemented but
# never declared, which is the mistake that survives review and dies at the
# compiler. Runs over the whole tree so it stays calibrated against files
# that DO compile.
# TStrings.SaveToFile / LoadFromFile without an encoding write and read the
# system ANSI codepage on Delphi, mangling every non-ASCII character. FPC
# passes bytes through, so no compiled test here can catch it -- this pins
# the source shape instead. Vendor trees excluded except the localvector
# tokenizer loader, which PasClaw patches.
lint-utf8-file-io:
	@python3 scripts/check-utf8-file-io.py \
	  $$(find src/pkg src/cmd -name '*.pas' -not -path 'src/pkg/vendor/*') \
	  src/pkg/memory/localvector/LocalVector.SentencePiece.pas

# The product version lives in four places a release has to touch, and the
# Delphi build ships VersionFallback verbatim (no PASCLAW_VERSION env-var
# equivalent), so a stale value goes out on every Windows binary. Fails when
# the source is BEHIND the newest tag, or when the four disagree; skips the
# tag half cleanly when no tags are reachable. The Windows version info of
# the two native clients (studio/PasclawStudio.dproj and
# desktop/PasclawDesktop.dproj) has to agree with it too.
lint-version:
	@python3 scripts/check-version-sync.py

lint-pascal-shape:
	@python3 -I scripts/test-check-pascal-shape.py
	@python3 scripts/check-pascal-shape.py $$(find src desktop -name '*.pas' -o -name '*.dpr')
	@echo "pascal shape: OK"

# The IMAP -> Mail bridge, minus the socket: triage rules and the merge that
# has to stay idempotent across every poll.
test-mail: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/mail-test-home
	$(TEST_FPC) src/tests/mail_tests.pas -o$(BUILDDIR)/mail_tests
	@PASCLAW_HOME=$(BUILDDIR)/mail-test-home $(BUILDDIR)/mail_tests

# The wall: business A in workspace 1 and business B in workspace 2 must not
# know each other. Includes the no-op half -- single-workspace paths must be
# byte-identical to the pre-refactor strings.
test-workspace-isolation: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/isolation-test-home
	$(TEST_FPC) src/tests/workspace_isolation_tests.pas -o$(BUILDDIR)/workspace_isolation_tests
	@PASCLAW_HOME=$(BUILDDIR)/isolation-test-home $(BUILDDIR)/workspace_isolation_tests

test-desktop-routes: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/desktop-routes-test-home
	$(TEST_FPC) src/tests/desktop_routes_tests.pas -o$(BUILDDIR)/desktop_routes_tests
	@PASCLAW_HOME=$(BUILDDIR)/desktop-routes-test-home $(BUILDDIR)/desktop_routes_tests

# The shared native-client library (studio/ + desktop/ drive the gateway
# through it). Needs a LIVE gateway; skips itself when PASCLAW_TEST_GATEWAY
# is unset so `make test` stays green without one.
# The library the FMX client is built on. Its live half needs a gateway, and
# skipping it by default meant the half that matters most for the native
# client -- files, pages, promote, desktop state, the run surface -- was
# never exercised. So this target STARTS one, on a port unlikely to clash,
# against a throwaway home, and stops it again.
test-client-markdown: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_markdown_tests.pas -o$(BUILDDIR)/client_markdown_tests
	@$(BUILDDIR)/client_markdown_tests

# How the FMX desktop writes an attached file into a chat message and reads
# it back (PasClaw.Client.Attach): compose, parse, and the inline-or-upload
# choice for real files. Then the same cases through chat-attach.js in node,
# compared byte for byte -- the web pages read what the desktop writes, and
# the other way round. The node half skips without node.
# The desktop's half of the screen tools that needs no FireMonkey: reading a
# screen_request, the control list as the model reads it, find-by-name; the
# numbered list and stale numbers; whether a click changed anything; when the
# person has taken over, and for how long.
test-client-screen: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_screen_tests.pas -o$(BUILDDIR)/client_screen_tests
	@$(BUILDDIR)/client_screen_tests

# What the FMX desktop's "Ask PasClaw" runs at once, with no model call
# (PasClaw.Client.LocalCommands): the sentences that are commands, and --
# the half that matters -- the ones that are not and go to the model.
test-client-local-commands: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_local_commands_tests.pas -o$(BUILDDIR)/client_local_commands_tests
	@$(BUILDDIR)/client_local_commands_tests

# The FMX apps' global hotkey and tray icon (PasClaw.Client.Summon): the
# chord parser both apps put a typed chord through, and the not-supported
# answers off Windows. The Win32 half needs Windows and is not run here.
test-client-summon: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_summon_tests.pas -o$(BUILDDIR)/client_summon_tests
	@$(BUILDDIR)/client_summon_tests

# The FMX desktop's logic that is not FMX (PasClaw.Client.Desk): tool lines
# in a chat (live, settled and reopened: the gateway's short line, never a
# call's JSON), where a remembered window goes on the desktop there is
# now, and Esc pressed twice.
.PHONY: test-client-desk
test-client-desk: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_desk_tests.pas -o$(BUILDDIR)/client_desk_tests
	@$(BUILDDIR)/client_desk_tests

# The FMX clients' voice controls (PasClaw.Client.Voice): the voice
# conversation's ear (speech, the pause that ends it, a click), the WAV a
# recording is sent as, the file source that stands in for a microphone,
# what a reply said last, the text read aloud on this device, and the
# question cards in a chat stream. The Windows microphone is not run here.
# The questions a tool call puts to the person before it runs, as Studio
# keeps and draws them (PasClaw.Client.Asks): the stream's and the feed's
# shapes, a turn's and a job's question, answers, resync, the card's words.
test-client-asks: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_asks_tests.pas -o$(BUILDDIR)/client_asks_tests
	@$(BUILDDIR)/client_asks_tests
# The same against the real gateway, the way Studio does it: a stand-in
# model calls a tool that asks first, the question comes in the turn's own
# stream (X-PasClaw-Asks: inline) and is answered with POST
# /v1/permissions/<id>; a background job's question comes on Studio's one
# event-feed connection (passive, PasClaw.Client.Computer with the
# computer off), caught up on connecting, and goes once answered.
test-client-asks-e2e: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_asks_e2e_client.pas -o$(BUILDDIR)/client_asks_e2e_client
	@python3 -I src/tests/client_asks_e2e.py $(BIN) $(BUILDDIR)/client_asks_e2e_client

test-client-voice: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_voice_tests.pas -o$(BUILDDIR)/client_voice_tests
	@$(BUILDDIR)/client_voice_tests

# Studio's live voice conversation without the UI (PasClaw.Client.VoiceLive,
# PasClaw.Client.VoiceLiveWire): SHA-1 and the WebSocket handshake, frames
# both ways, POST /v1/voice/live's answer, the Live API's messages, the
# audio, the conversation's state, and the WebSocket link against a
# stand-in Live API server in the test's own process. Google is not called.
.PHONY: test-client-voice-live
test-client-voice-live: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_voice_live_tests.pas -o$(BUILDDIR)/client_voice_live_tests
	@$(BUILDDIR)/client_voice_live_tests

# Studio's Settings without the UI (PasClaw.Client.SettingsSchema): the
# table generated from the web's SET_SECTIONS, reading config.json by dotted
# path, the editor text a field shows and the JSON it turns back into, the
# merge a Save sends (only what changed), the line a save's answer comes to,
# and the search.
test-client-settings-schema: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_settings_schema_tests.pas -o$(BUILDDIR)/client_settings_schema_tests
	@$(BUILDDIR)/client_settings_schema_tests

# Studio's Settings parity with the web's. Studio draws its settings from
# PasClaw.Client.SettingsSchema.inc, generated from webui.html's SET_SECTIONS
# by scripts/gen-studio-settings.py. This fails when a web field has not
# reached that table, when a type has no way to show it in Studio, or when a
# field marked as covered by one of Studio's own cards points at a card that
# is gone. Fix: python3 scripts/gen-studio-settings.py, and commit the .inc.
lint-studio-settings:
	@python3 scripts/gen-studio-settings.py --check

# ui_tree / ui_click / ui_type end to end: the real gateway, a scripted model
# and a fake desktop on the event feed -- offered only while a desktop offers
# its screen, the round trip, ask-first for clicks, the auto switch; what an
# older desktop cannot do (point, number, pause, check) is said, not asked of
# it; ui_point, "numbered", "number" and the turn's name reach one that can.
test-screen-tools-e2e: $(BIN)
	@python3 src/tests/screen_tools_e2e.py $(BIN)

# An app frame on a gateway with a token and one port: the keyed URL is
# served without the bearer, sandboxed by CSP; nothing else is.
test-app-frame-token-e2e: $(BIN)
	@python3 src/tests/app_frame_token_e2e.py $(BIN)

test-tts: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/tts_tests.pas -o$(BUILDDIR)/tts_tests
	@$(BUILDDIR)/tts_tests

# The Darian voice (PasClaw.TTS.Darian): the weights read into the shapes
# Darian counts, the dictionary, the text, the same speech for a seed, a
# sane WAV, and how fast each voice is.
test-darian: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/darian_tests.pas -o$(BUILDDIR)/darian_tests
	@$(BUILDDIR)/darian_tests

# Opt-in: PasClaw's own Whisper listens to ten Harvard sentences from the
# pico and clear voices and the word error rate must stay low. Needs a
# Whisper model under PASCLAW_HOME (DARIAN_WER_MODEL, default tiny.en;
# DARIAN_WER_DOWNLOAD=1 fetches it); skips without one.
test-darian-wer: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/darian_wer_tests.pas -o$(BUILDDIR)/darian_wer_tests
	@$(BUILDDIR)/darian_wer_tests

# Reply sounds (PasClaw.Sounds): the earcons and chatter render, and what
# a reply is classified as.
test-sounds: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sounds_tests.pas -o$(BUILDDIR)/sounds_tests
	@$(BUILDDIR)/sounds_tests

test-sounds-e2e: $(BIN)
	@python3 src/tests/sounds_e2e.py $(BIN)

test-webui-sounds-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_sounds_e2e.js $(BIN); \
	else echo "  skip: test-webui-sounds-e2e needs node"; fi

test-stt: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/stt_tests.pas -o$(BUILDDIR)/stt_tests
	@$(BUILDDIR)/stt_tests

# The engines that need no cloud key (sherpa-onnx's, a Wyoming server)
# through a real gateway, with stand-ins for the downloads, sherpa-onnx's
# programs and the server.
test-voice-engines-e2e: $(BIN)
	@python3 src/tests/voice_engines_e2e.py $(BIN)

# The chat composer's bar: nothing past the box at any width (side
# columns shut and open), Dictate and Voice as icons left of Send, and the
# reply-audio menu (Off / Tones / Droid / Read aloud) by keyboard and click.
test-webui-composer-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_composer_e2e.js $(BIN); \
	else echo "  skip: test-webui-composer-e2e needs node"; fi

test-webui-voice-mode-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_voice_mode_e2e.js $(BIN); \
	else echo "  skip: test-webui-voice-mode-e2e needs node"; fi

# Live voice conversation (Gemini's Live API) against a stand-in for Google.
test-webui-voice-live-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_voice_live_e2e.js $(BIN); \
	else echo "  skip: test-webui-voice-live-e2e needs node"; fi

test-voice-providers-e2e: $(BIN)
	@python3 src/tests/voice_providers_e2e.py $(BIN)

test-webui-voice-engines-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_voice_engines_e2e.js $(BIN); \
	else echo "  skip: test-webui-voice-engines-e2e needs node"; fi

test-sherpa: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/sherpa_tests.pas -o$(BUILDDIR)/sherpa_tests
	@$(BUILDDIR)/sherpa_tests

# The Wyoming client (PasClaw.Wyoming) against a fake server in the test's
# own process, on a loopback port the system picks.
test-wyoming: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/wyoming_tests.pas -o$(BUILDDIR)/wyoming_tests
	@$(BUILDDIR)/wyoming_tests

test-webui-dictate-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_dictate_e2e.js $(BIN); \
	else echo "  skip: test-webui-dictate-e2e needs node"; fi

test-shell-detach-e2e: $(BIN)
	@python3 src/tests/shell_detach_e2e.py $(BIN)

# execute_code sent to the background against the real gateway: listed
# while it runs, detach ends the call with its output so far, the job
# finishes and reaches the next turn, `tool` calls after are refused, and
# cancel kills its process tree.
test-execute-code-bg-e2e: $(BIN)
	@python3 -I src/tests/execute_code_bg_e2e.py $(BIN)

test-webui-shell-bg-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_shell_bg_e2e.js $(BIN); \
	else echo "  skip: test-webui-shell-bg-e2e needs node"; fi

test-webui-execute-code-bg-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_execute_code_bg_e2e.js $(BIN); \
	else echo "  skip: test-webui-execute-code-bg-e2e needs node"; fi

test-tts-e2e: $(BIN)
	@python3 src/tests/tts_e2e.py $(BIN)

# PUT /v1/config's applied_now / after_restart / note against a real
# gateway: a voice engine (beeps -> darian), dictation off, sounds and
# ask-before apply now and the next /v1/tts speaks the new engine;
# gateway.log_level waits for a restart; a failed provider swap still
# applies the voice. No network, no downloads.
test-config-live-apply-e2e: $(BIN)
	@python3 src/tests/config_live_apply_e2e.py $(BIN)

test-webui-speak-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_speak_e2e.js $(BIN); \
	else echo "  skip: test-webui-speak-e2e needs node"; fi

test-client-attach: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_attach_tests.pas -o$(BUILDDIR)/client_attach_tests
	@$(BUILDDIR)/client_attach_tests
	@if command -v node >/dev/null 2>&1; then node src/tests/client_attach_parity.js $(BUILDDIR)/client_attach_tests; \
	else echo "  skip: the chat-attach.js half of test-client-attach needs node"; fi

test-client-api: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/client_api_tests.pas -o$(BUILDDIR)/client_api_tests
	@rm -rf $(BUILDDIR)/client-api-home
	@PASCLAW_HOME=$(BUILDDIR)/client-api-home $(BIN) project seed >/dev/null 2>&1 || true
	@# two open decisions for Needs you: one with choices, one free text
	@mkdir -p $(BUILDDIR)/client-api-home/workspace/decisions
	@printf '%s' '{"id":"D0001","kind":"question","asked_by":"lead","question":"Ship it?","choices":["yes","no"],"status":"open","created":"2026-01-01T00:00:00Z"}' \
		> $(BUILDDIR)/client-api-home/workspace/decisions/D0001.json
	@printf '%s' '{"id":"D0002","kind":"question","asked_by":"lead","question":"What should the app be called?","choices":[],"status":"open","created":"2026-01-01T00:00:01Z"}' \
		> $(BUILDDIR)/client-api-home/workspace/decisions/D0002.json
	@PASCLAW_HOME=$(BUILDDIR)/client-api-home $(BIN) gateway --port 8791 \
		>$(BUILDDIR)/client-api-gateway.log 2>&1 & echo $$! > $(BUILDDIR)/client-api.pid
	@# a second gateway, with a token: what an app window meets there
	@rm -rf $(BUILDDIR)/client-api-home-token
	@PASCLAW_HOME=$(BUILDDIR)/client-api-home-token PASCLAW_GATEWAY_TOKEN=client-api-token \
		$(BIN) gateway --port 8792 >$(BUILDDIR)/client-api-gateway-token.log 2>&1 & \
		echo $$! > $(BUILDDIR)/client-api-token.pid
	@# a third, with a fake model and an "ask" rule on list_dir: real turns,
	@# a tool call held for an answer, and a steer that lands mid-turn
	@rm -rf $(BUILDDIR)/client-api-home-chat $(BUILDDIR)/client-api-model.log
	@mkdir -p $(BUILDDIR)/client-api-home-chat
	@printf '%s' '{"providers":[{"name":"fake","kind":"openai","api_base":"http://127.0.0.1:8794/v1","api_key":"sk-test","model":"m"}],"default_provider":"fake","default_model":"m","permissions":[{"tool":"list_dir","effect":"ask"}],"permissions_ask_timeout_sec":30}' \
		> $(BUILDDIR)/client-api-home-chat/config.json
	@python3 -I src/tests/client_api_fake_model.py 8794 $(BUILDDIR)/client-api-model.log \
		>/dev/null 2>&1 & echo $$! > $(BUILDDIR)/client-api-model.pid
	@PASCLAW_HOME=$(BUILDDIR)/client-api-home-chat $(BIN) gateway --port 8793 --no-mcp \
		>$(BUILDDIR)/client-api-gateway-chat.log 2>&1 & echo $$! > $(BUILDDIR)/client-api-chat.pid
	@i=0; until curl -sf -o /dev/null http://127.0.0.1:8791/v1/health || [ $$i -ge 40 ]; do \
		i=$$((i+1)); sleep 0.25; done
	@i=0; until curl -sf -o /dev/null http://127.0.0.1:8792/v1/health || [ $$i -ge 40 ]; do \
		i=$$((i+1)); sleep 0.25; done
	@i=0; until curl -sf -o /dev/null http://127.0.0.1:8793/v1/health || [ $$i -ge 40 ]; do \
		i=$$((i+1)); sleep 0.25; done
	@PASCLAW_TEST_GATEWAY=http://127.0.0.1:8791 PASCLAW_TEST_TOKEN_GATEWAY=http://127.0.0.1:8792 \
		PASCLAW_TEST_TOKEN=client-api-token PASCLAW_TEST_CHAT_GATEWAY=http://127.0.0.1:8793 \
		PASCLAW_TEST_MODEL_LOG=$(BUILDDIR)/client-api-model.log $(BUILDDIR)/client_api_tests; \
		rc=$$?; kill `cat $(BUILDDIR)/client-api.pid` `cat $(BUILDDIR)/client-api-token.pid` \
			`cat $(BUILDDIR)/client-api-chat.pid` `cat $(BUILDDIR)/client-api-model.pid` 2>/dev/null || true; \
		rm -f $(BUILDDIR)/client-api.pid $(BUILDDIR)/client-api-token.pid \
			$(BUILDDIR)/client-api-chat.pid $(BUILDDIR)/client-api-model.pid; exit $$rc

# The llama.cpp engine of the Local models tab without llama.cpp: Gemma 4's
# conversation written out, thinking switched off and cut, a character split
# over tokens, stop words, the wrong-build check against libraries that do
# not exist, and the engine itself over a library made of Pascal functions
# (format choice, an answer, a second turn that reads only what is new,
# cancel, the token limit). local_model_win_tests.dpr has the real DLLs.
test-local-engine: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/local_engine_tests.pas -o$(BUILDDIR)/local_engine_tests
	@$(BUILDDIR)/local_engine_tests

# Studio's composer files and its New app / Projects (studio/
# PasclawChatFiles.pas, studio/PasclawProjects.pas): the tray's rules, the
# project turn's body, and end to end against a gateway with a token -- the
# upload Studio makes (POST /v1/uploads with the bearer, off the calling
# thread, with progress), refused without the token, a non-ASCII name, a
# cancel; New app's project and the list that shows it.
.PHONY: test-studio-chat-files
test-studio-chat-files: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_chat_files_tests.pas -o$(BUILDDIR)/studio_chat_files_tests
	@rm -rf $(BUILDDIR)/studio-files-home && mkdir -p $(BUILDDIR)/studio-files-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/studio-files-home PASCLAW_GATEWAY_TOKEN=studio-files-token \
		$(BIN) gateway --port 8961 --no-mcp >$(BUILDDIR)/studio-files-gateway.log 2>&1 & \
		echo $$! > $(BUILDDIR)/studio-files.pid
	@i=0; until curl -sf -o /dev/null http://127.0.0.1:8961/v1/health || [ $$i -ge 40 ]; do \
		i=$$((i+1)); sleep 0.25; done
	@STUDIO_FILES_GW=http://127.0.0.1:8961 STUDIO_FILES_TOKEN=studio-files-token \
		$(BUILDDIR)/studio_chat_files_tests; \
		rc=$$?; kill `cat $(BUILDDIR)/studio-files.pid` 2>/dev/null || true; \
		rm -f $(BUILDDIR)/studio-files.pid; exit $$rc

# Local models (docs/local-models.md): the catalog, chat formats, Hugging
# Face URLs and shards, the DLL folder check, memory, the window cut, the
# relay envelope, the config switch, SHA-256, the host with the echo engine,
# the models folder -- and downloads (resume, hash, shards) from a fake hub.
test-local-models: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/local_models_tests.pas -o$(BUILDDIR)/local_models_tests
	@python3 -I src/tests/local_models_fake_hub.py 8847 >/dev/null 2>&1 & \
		echo $$! > $(BUILDDIR)/local-models-hub.pid
	@i=0; until curl -sf -o /dev/null http://127.0.0.1:8847/api/models/test/models || [ $$i -ge 40 ]; do \
		i=$$((i+1)); sleep 0.25; done
	@PASCLAW_TEST_HUB=http://127.0.0.1:8847 $(BUILDDIR)/local_models_tests; rc=$$?; \
		kill `cat $(BUILDDIR)/local-models-hub.pid` 2>/dev/null || true; \
		rm -f $(BUILDDIR)/local-models-hub.pid; exit $$rc

# The local model served to a real gateway as a relay worker, with the echo
# engine: one-click config, a chat turn answered, an engine failure, the
# gateway restarted under the worker, stop mid-generation. The test starts
# and stops the gateway itself, in a home it empties first.
test-local-model-relay: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/local-model-relay-home
	$(TEST_FPC) src/tests/local_model_relay_tests.pas -o$(BUILDDIR)/local_model_relay_tests
	@PASCLAW_TEST_BIN=$(BIN) PASCLAW_TEST_HOME=$(CURDIR)/$(BUILDDIR)/local-model-relay-home \
		PASCLAW_TEST_PORT=8848 $(BUILDDIR)/local_model_relay_tests

# Everything the desktop client depends on, in dependency order.
test-desktop: lint-pascal-shape lint-desktop-icons test-workspaces test-projects test-tool-schema test-teams test-team-review test-team-board test-apps test-project-app test-mail test-workspace-isolation test-desktop-routes test-client-markdown test-client-attach test-client-api

# Provider catalog rows + ChatPath override (Perplexity uses /chat/completions).
test-provider-catalog: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/provider_catalog_tests.pas -o$(BUILDDIR)/provider_catalog_tests
	@$(BUILDDIR)/provider_catalog_tests

# PasClaw.Tools.OutputCache — truncation thresholds + handle round-trip.
test-output-cache: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/output_cache_tests.pas -o$(BUILDDIR)/output_cache_tests
	@$(BUILDDIR)/output_cache_tests

# Half a character never reaches a model: tool_output_get slices and the
# truncation notice cut on character boundaries, and every provider's
# request body replaces ill-formed UTF-8 with U+FFFD (one cut `≤` once
# made Anthropic answer 400 and the turn stop).
.PHONY: test-utf8-slice
test-utf8-slice: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/utf8_slice_tests.pas -o$(BUILDDIR)/utf8_slice_tests
	@$(BUILDDIR)/utf8_slice_tests

# $(BIN) because it runs the real `pasclaw agent --session` and gateway
# against a fake provider: meta.stats shows a turn's tokens while the turn
# is still running, and the end of the turn counts every token once.
.PHONY: test-running-stats-e2e
test-running-stats-e2e: $(BIN)
	@python3 -I src/tests/running_stats_e2e.py $(BIN)

# A relay worker that sends no usage still leaves estimated tokens in the
# session, and a second turn sends message 0 (with its turn clock) byte for
# byte as the first did: the history is append-only across turns.

.PHONY: test-relay-usage-history-e2e
test-relay-usage-history-e2e: $(BIN)
	@python3 -I src/tests/relay_usage_history_e2e.py $(BIN)

# A mid-task reply that only announces its next step ("Now the phase-1
# HTTP test.") and calls no tool gets one nudge instead of ending the turn.
.PHONY: test-announced-step
test-announced-step: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/announced_step_tests.pas -o$(BUILDDIR)/announced_step_tests
	@$(BUILDDIR)/announced_step_tests

# Session stats while a turn runs: the tool loop hands its counters on
# after every model call, they land in meta.stats on disk, and the end of
# the turn adds only the rest -- every token counted once.
.PHONY: test-running-stats
test-running-stats: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/running_stats_tests.pas -o$(BUILDDIR)/running_stats_tests
	@rm -rf $(BUILDDIR)/running-stats-test-home
	@PASCLAW_HOME=$(BUILDDIR)/running-stats-test-home $(BUILDDIR)/running_stats_tests

# PasClaw.Session.Store — working-state extraction + format + round-trip.
test-agents: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/agents-test-home
	$(TEST_FPC) src/tests/agents_tests.pas -o$(BUILDDIR)/agents_tests
	@PASCLAW_HOME=$(BUILDDIR)/agents-test-home $(BUILDDIR)/agents_tests

test-working-state: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/working_state_tests.pas -o$(BUILDDIR)/working_state_tests
	@$(BUILDDIR)/working_state_tests

# Conversation-history compaction: the rolling summary block, the
# tool-boundary cut, the retention budget + floor, the overflow
# classifier, and the config defaults staying equal to the code's.
test-compact: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/compact_tests.pas -o$(BUILDDIR)/compact_tests
	@$(BUILDDIR)/compact_tests

# The tool loop compacts by the model's window: a listed 200K window is
# not compacted at 100K, the config's window beats the list, 80K with
# none known, and an overflow's stated limit is learned and used.
test-compact-window: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/compact-window-home
	$(TEST_FPC) src/tests/compact_window_tests.pas -o$(BUILDDIR)/compact_window_tests
	@PASCLAW_HOME=$(BUILDDIR)/compact-window-home $(BUILDDIR)/compact_window_tests

# LLM-guided pruning: the guarantees the pruner model is NOT trusted to
# honour -- omitted-means-kept, atomic tool groups, protected system and
# recent turns, verbatim survivors.
test-prune: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/prune_tests.pas -o$(BUILDDIR)/prune_tests
	@# A fresh home: the archive assertions write real session files, and
	@# they have no business landing in the operator's own sessions dir.
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/prune_tests

# PasClaw.Utils — ANSI-aware width helpers (VisibleLength / PadVisibleRight /
# TruncateVisible). The TUI chat pane relies on these to render markdown
# without breaking the wrap math.
test-ansi-width: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/ansi_width_tests.pas -o$(BUILDDIR)/ansi_width_tests
	@$(BUILDDIR)/ansi_width_tests

# PasClaw.LineEdit -- the agent / tui REPLs' line editor and input history,
# driven as a state machine (no terminal): editing keys, Up/Down history,
# the key decoder, the ghost-suggestion hook, $PASCLAW_HOME/input_history.
test-lineedit: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/lineedit_tests.pas -o$(BUILDDIR)/lineedit_tests
	@$(BUILDDIR)/lineedit_tests

# The web desktop's composers (a project's chat, Ask PasClaw) have the web
# UI's Up-arrow input history: walk back and forward, the draft put back,
# multi-line entries, after a reload. Ports 18750-18751.
test-desktop-input-history-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/desktop_input_history_e2e.js $(BIN); \
	else echo "  skip: test-desktop-input-history-e2e needs node"; fi

# PasClaw.Tools.Shell.Filters — per-command output condensers with tee-on-failure.
test-shell-filters: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_filters_tests.pas -o$(BUILDDIR)/shell_filters_tests
	@$(BUILDDIR)/shell_filters_tests

# PasClaw.Learn — session-failure normaliser, LooksLikeFailure pre-filter, misuse notes
# (checked against grep_files' own output), tool attribution, SCARS.md writes.
test-learn: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/learn_tests.pas -o$(BUILDDIR)/learn_tests
	@$(BUILDDIR)/learn_tests

# PasClaw.Cmd.Export — canonical body + format-specific framing for AGENTS.md /
# CLAUDE.md / Cursor / Gemini / Zed adapter exports. PASCLAW_HOME is pointed at
# a build-dir scratchspace so the test fixtures don't pollute the operator's
# real ~/.pasclaw — see export_tests.pas FixtureHome for the contract.
test-export: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/export_tests.pas -o$(BUILDDIR)/export_tests
	@PASCLAW_HOME=$(BUILDDIR)/export-test-home $(BUILDDIR)/export_tests

# PasClaw.Tools.ExecuteCode — bash / PowerShell script runner. End-to-end run
# spawns bash on this Linux host; the BuildArgv tests pin the PowerShell shape
# without needing pwsh installed.
test-execute-code: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/execute_code_tests.pas -o$(BUILDDIR)/execute_code_tests
	@PASCLAW_HOME=$(BUILDDIR)/execute-code-test-home $(BUILDDIR)/execute_code_tests

# Auto-router heuristic + RouteProvider gating contract.
test-auto-router: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/auto_router_tests.pas -o$(BUILDDIR)/auto_router_tests
	@$(BUILDDIR)/auto_router_tests

# Per-endpoint stats buckets the gateway writes for stateless requests.
# PASCLAW_HOME isolated so the synthetic bucket files don't pollute the
# operator's real ~/.pasclaw.
test-gateway-stats-buckets: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/gateway_stats_buckets_tests.pas -o$(BUILDDIR)/gateway_stats_buckets_tests
	@PASCLAW_HOME=$(BUILDDIR)/gateway-stats-buckets-test-home $(BUILDDIR)/gateway_stats_buckets_tests

# Per-session stats schema + accumulator + config flag round-trip.
# PASCLAW_HOME isolated so test sessions don't pollute the operator's
# real ~/.pasclaw/workspace/sessions/.
# `pasclaw doctor` -- both output modes plus the exit-code contract.
# Drives the real binary against synthetic PASCLAW_HOMEs, so it needs $(BIN).
test-doctor: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/doctor_tests.pas -o$(BUILDDIR)/doctor_tests
	@$(BUILDDIR)/doctor_tests

# A free-tier Gemini key has no Google Search, and its rate limits say how
# long to wait: which refusals mean "no grounding", RetryInfo.retryDelay,
# and the Retry-After header helper every provider uses.
test-gemini-free-key: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/gemini_free_key_tests.pas -o$(BUILDDIR)/gemini_free_key_tests
	@$(BUILDDIR)/gemini_free_key_tests

# Studio's FMX-free text helpers (studio/PasclawText.pas): the Memory
# tab's note order, fact details and Markdown-as-text. Studio itself builds
# only with Delphi; this is the part FPC can check.
test-studio-text: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_text_tests.pas -o$(BUILDDIR)/studio_text_tests
	@$(BUILDDIR)/studio_text_tests

# A reply's inline Markdown in Studio (studio/PasclawInline.pas): code,
# links, citations, bare URLs, emphasis, the image gate, hostile input.
.PHONY: test-studio-inline
test-studio-inline: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_inline_tests.pas -o$(BUILDDIR)/studio_inline_tests
	@$(BUILDDIR)/studio_inline_tests

# Studio's Workflow tab, Sessions search and Updates logic that needs no FMX
# (studio/PasclawWorkflowEdit.pas, studio/PasclawSearchUpdate.pas): the web
# editor's spec <-> editor fields, derived INPUT/OUTPUT wires, drag
# templates, loop lines, import/export/make-app answers, message search
# hits and the update route's answers, against fixtures the web editor
# wrote. Then, with node and Playwright, the round trip through the real
# gateway: a workflow the web editor saved, saved again by Studio's logic,
# opens in the web editor exactly as before.
test-studio-workflow: $(BIN)
	$(TEST_FPC) -Fustudio src/tests/studio_workflow_tests.pas -o$(BUILDDIR)/studio_workflow_tests
	@$(BUILDDIR)/studio_workflow_tests
	$(FPC) -Fu$(BUILDDIR)/lib $(FPCFLAGS) -FU$(BUILDDIR)/lib/t/$@ -Fustudio src/tests/studio_workflow_rt.pas -o$(BUILDDIR)/studio_workflow_rt
	@if command -v node >/dev/null 2>&1; then node src/tests/studio_workflow_roundtrip_e2e.js $(BIN) $(BUILDDIR)/studio_workflow_rt; \
	else echo "  skip: studio_workflow_roundtrip_e2e needs node"; fi

# Studio's MCP tab and prompt presets without FMX (studio/PasclawMcpForm.pas,
# studio/PasclawPresets.pas): a tool's schema as a form (nested objects,
# arrays, enums, oneOf/anyOf, $ref, allOf), the form's checks and its JSON
# both ways, a tools/call answer as content blocks, the sign-in words, and
# presets saved, renamed and deleted in the ini, a long one in parts.
test-studio-mcp-presets: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_mcp_presets_tests.pas -o$(BUILDDIR)/studio_mcp_presets_tests
	@$(BUILDDIR)/studio_mcp_presets_tests

# The same code against the real gateway and a stand-in stdio MCP server
# (src/tests/fake_mcp_blocks.py): the Tool page's form from GET
# /v1/mcp/tools, Invoke through POST /v1/mcp/rpc, the server's answer
# with a block of every kind drawn as cards, isError, a refused call, and
# Refresh's POST /v1/mcp/apply.
test-studio-mcp-e2e: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_mcp_view.pas -o$(BUILDDIR)/studio_mcp_view
	@python3 -I src/tests/studio_mcp_e2e.py $(BIN) $(BUILDDIR)/studio_mcp_view

# Studio's turns, one per chat (studio/PasclawTurns.pas): two chats running
# at once and finishing in either order, switching chats mid-turn, steering
# only the open chat's turn, a turn ending after its chat was deleted.
test-studio-turns: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fustudio src/tests/studio_turns_tests.pas -o$(BUILDDIR)/studio_turns_tests
	@$(BUILDDIR)/studio_turns_tests

# The same against the real binary and a fake Gemini: a key that refuses
# grounding gets its answer and then sends without it; a per-minute limit's
# wait is honoured; a daily cap's is not retried.
test-gemini-free-key-e2e: $(BIN)
	@python3 -I src/tests/gemini_free_key_e2e.py $(BIN)

test-provider-retry: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/provider_retry_tests.pas -o$(BUILDDIR)/provider_retry_tests
	@$(BUILDDIR)/provider_retry_tests

test-session-stats: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_stats_tests.pas -o$(BUILDDIR)/session_stats_tests
	@PASCLAW_HOME=$(BUILDDIR)/session-stats-test-home $(BUILDDIR)/session_stats_tests

# ListSessions bucket-filter contract -- default call hides gateway
# stats buckets; /v1/stats opts back in via ListSessions(True).
test-session-list-filter: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_list_filter_tests.pas -o$(BUILDDIR)/session_list_filter_tests
	@PASCLAW_HOME=$(BUILDDIR)/session-list-filter-test-home $(BUILDDIR)/session_list_filter_tests

# Editable /v1/config secret-preservation merge (web UI Settings). Client
# can set secrets but never views them: masked fields are restored from the
# current config on write.
test-config-secret-merge: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/config_secret_merge_tests.pas -o$(BUILDDIR)/config_secret_merge_tests
	@$(BUILDDIR)/config_secret_merge_tests

# Durable /v1/sessions data layer -- ChatBodyToMessages parse + the
# POST/PUT/GET/DELETE round-trip via TSession. PASCLAW_HOME isolated so
# the fixtures don't touch the operator's real session store.
test-session-endpoints: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_endpoint_tests.pas -o$(BUILDDIR)/session_endpoint_tests
	@PASCLAW_HOME=$(BUILDDIR)/session-endpoints-test-home $(BUILDDIR)/session_endpoint_tests

# Skill install target classification + safe-name guard (web UI manage).
test-skills-install: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/skills_install_tests.pas -o$(BUILDDIR)/skills_install_tests
	@$(BUILDDIR)/skills_install_tests

# Self-improving skills: skill_manage staging/guard + pending approval flow.
test-self-improving-skills: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/self_improving_skills_tests.pas -o$(BUILDDIR)/self_improving_skills_tests
	@$(BUILDDIR)/self_improving_skills_tests

# Loop-shaping defaults + JSON round-trip (PR #289).
test-loop-shaping-defaults: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/loop_shaping_defaults_tests.pas -o$(BUILDDIR)/loop_shaping_defaults_tests
	@$(BUILDDIR)/loop_shaping_defaults_tests

# The prompt's parallel-batching rule vs the registry categories it asserts:
# the rule names tools as parallel-safe, but PasClaw.Tools.FS owns whether
# they actually are, so the two can drift into a silent lie.
# The per-turn clock: it must reach the model AND stay out of the cached
# prefix (the system block carries the cache_control breakpoint).
test-turn-clock: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/turn_clock_tests.pas -o$(BUILDDIR)/turn_clock_tests
	@$(BUILDDIR)/turn_clock_tests

# The context breakdown (/v1/context, the web UI's Context panel): the
# prompt split into sections, the report's sums, CompactMeasure.
test-context-usage: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/context_usage_tests.pas -o$(BUILDDIR)/context_usage_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/context_usage_tests

# The next-prompt guess (PasClaw.Agent.Suggest, POST /v1/suggest) with no
# provider: the recent and session requests, cleaning the answer, the auto
# choice, the in-memory counts.
test-suggest: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/suggest_tests.pas -o$(BUILDDIR)/suggest_tests
	@$(BUILDDIR)/suggest_tests

# The guess in the native clients and the terminal, no network: the Studio /
# FMX desktop composer's rules (PasClaw.Client.Suggest), the terminal's local
# "recent" request against a fake provider (PasClaw.Agent.SuggestLocal) and
# its bounded wait, nothing asked of the relay or without a terminal, the
# line editor's Tab / Right. stdin from /dev/null: never a terminal here.
test-suggest-clients: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/suggest_clients_tests.pas -o$(BUILDDIR)/suggest_clients_tests
	@$(BUILDDIR)/suggest_clients_tests </dev/null

# $(BIN) in a pseudo-terminal against a fake provider: `pasclaw agent` (and
# `pasclaw tui`'s line mode) shows the guess dim after a turn, Tab / Right
# take it, an empty Enter keeps it; piped runs never ask; `--attach` gets it
# from the gateway's /v1/suggest and the take is counted; off, nothing.
# Ports 18772-18773.
test-suggest-terminal-e2e: $(BIN)
	@python3 -I src/tests/suggest_terminal_e2e.py $(BIN)

# $(BIN): the real gateway against a fake OpenAI-style provider, then a relay
# gateway with no worker: the route's answers, what each context sends, a
# new turn superseding a guess, feedback in /v1/stats, the 20 s relay cap.
test-suggest-e2e: $(BIN)
	@python3 -I src/tests/suggest_e2e.py $(BIN)

# The web UI's grey guess in the empty composer: shown after a turn, Tab
# takes it, Enter on an empty box sends nothing, typing hides it, Up still
# recalls history. Needs node + Playwright.
test-webui-suggest-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_suggest_e2e.js $(BIN); \
	else echo "  skip: test-webui-suggest-e2e needs node"; fi

# The web desktop's grey guess (composerSuggest): a project's chat, Ask
# PasClaw and an agent's chat show it after a reply; Tab / Right take it,
# Enter on an empty box sends nothing, typing or a new turn hides it, Up
# still recalls history. Ports 18770-18771. Needs node + Playwright.
test-desktop-suggest-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/desktop_suggest_e2e.js $(BIN); \
	else echo "  skip: test-desktop-suggest-e2e needs node"; fi

# $(BIN) because it starts the real gateway with the relay provider and a
# stub MCP server: /v1/context is checked against the request the model
# actually receives for the same body.
test-context-usage-e2e: $(BIN)
	@python3 -I src/tests/context_usage_e2e.py $(BIN)

# $(BIN): the real gateway against a fake provider whose model list gives
# windows, with a stale cache that gives none -- fetched again, once.
test-context-window-refresh-e2e: $(BIN)
	@python3 -I src/tests/context_window_refresh_e2e.py $(BIN)

# $(BIN) because it starts the real gateway against a fake provider that
# refuses: the refusal must reach the client as an error and never be saved
# or replayed as the assistant's reply.
test-provider-error-e2e: $(BIN)
	@python3 -I src/tests/provider_error_e2e.py $(BIN)

# $(BIN) because it starts the real gateway (`serve --max-iter 3`) against a
# scripted model that never stops asking for tools: at the step limit the
# model gets one tools-off call and its summary is the reply, streamed or
# not, saved, and carried into a "continue" turn; a model that calls a tool
# anyway, or max_iterations_wrapup false, leaves the old notice.
test-limit-wrapup-e2e: $(BIN)
	@python3 -I src/tests/limit_wrapup_e2e.py $(BIN)

# A provider's reply carries only the token counts the provider sent: a
# failed call, or a reply with no cache figures, once came back with
# leftover memory as its counts, and /v1/stats summed it into the billions.
test-provider-usage: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/provider_usage_tests.pas -o$(BUILDDIR)/provider_usage_tests
	@$(BUILDDIR)/provider_usage_tests

# $(BIN) because it starts the real gateway, once per provider kind, against
# a fake provider: after every turn the stored totals must equal what the
# fake reported -- good, refused, garbled, with and without cache figures,
# plain and streamed, through /v1/chat/completions and /v1/responses.
test-usage-stats-e2e: $(BIN)
	@python3 -I src/tests/usage_stats_e2e.py $(BIN)

# $(BIN) because it starts the real gateway: POST /v1/stats/reset (the Stats
# tab's Reset button) zeroes every saved counter, drops the cached answer,
# keeps the conversations as they were and skips one with a turn running.
test-stats-reset-e2e: $(BIN)
	@python3 -I src/tests/stats_reset_e2e.py $(BIN)

# $(BIN) because it runs the real `pasclaw agent -m ... --session ID` against
# a fake provider: a one-shot turn on a session sends the conversation so
# far, saves its reply and tool history onto it, and never replaces it.
test-oneshot-session-e2e: $(BIN)
	@python3 -I src/tests/oneshot_session_e2e.py $(BIN)

# $(BIN) because it starts the real gateway, launched outside its workspace:
# /v1/fs/read, /download and /peek read a relative path as the file tools
# wrote it (the web UI's Files menu passes the tool's own argument), and
# still refuse anything outside the workspace.
test-fs-relative-path-e2e: $(BIN)
	@python3 -I src/tests/fs_relative_path_e2e.py $(BIN)

# A conversation that builds an app is linked to its project: a turn whose
# fake model calls `project app` (or write_file into the app folder) links
# its session, GET /v1/sessions/<id> and the list report "project", and the
# desktop feed carries session-project and app-updated -- read here by a
# passive subscriber, which is not counted as a desktop.
test-app-link-e2e: $(BIN)
	@python3 -I src/tests/app_link_e2e.py $(BIN)

# A fact from a turn compaction summarised away is found afterwards: the
# session index and session_read read the transcript log message by
# message, the summary points at the record, the two tools are loaded,
# and a server-held conversation carries the summary into later turns
# (and across a gateway restart). Real gateway, scripted model.
test-compacted-recall-e2e: $(BIN)
	@python3 -I src/tests/compacted_recall_e2e.py $(BIN)

# $(BIN) with fake decision model vendors (Google, systemone) and a fake
# chat provider: `decision-model test / status / bench rerank`, the gate
# opening on a passing run and shutting on a losing one, /v1/rerank on
# each side of it, a vendor outage falling back, key masking.
test-decision-models-e2e: $(BIN)
	@python3 -I src/tests/decision_models_e2e.py $(BIN)

# $(BIN) and a running gateway: a saved workflow is the MCP tool wf_<id>
# with no restart; a deny rule stops its steps; an agent's workflow_save is
# staged until approved (HTTP with sha256, or the CLI from another process).
test-workflows-e2e: $(BIN)
	@python3 -I src/tests/workflows_e2e.py $(BIN)

# $(BIN) and a running gateway on free ports, with a fake provider: the
# ask-before level (permissions_ask_before). important asks only what a
# rule asks; always holds every call to a tool that is not read-only and
# shows the exact action; never skips an ask rule but not a deny; changed
# live through PUT /v1/config; and an ask nobody answers, declines or
# hangs up on is a refusal -- the tool does not run.
test-ask-before-e2e: $(BIN)
	@python3 -I src/tests/ask_before_e2e.py $(BIN)

# A turn its client stopped (Stop, Esc twice: the chat stream closes) asks
# nobody anything, against the real gateway with a desktop on the feed: a
# stop that lands between a tool call's announcement and its question
# withdraws the question, as does one while the question is up, and the
# tool never runs.
.PHONY: test-stop-before-ask-e2e
test-stop-before-ask-e2e: $(BIN)
	@python3 -I src/tests/stop_before_ask_e2e.py $(BIN)

# Local backend with restrict_to_workspace on, against the real gateway:
# Automatic is the shell, a Python script and a shell command that starts
# python3 ask in the chat (allowed runs, declined does not, nobody refuses),
# and the langs route, the description and the system prompt agree.
test-interpreter-gate-e2e: $(BIN)
	@python3 -I src/tests/interpreter_gate_e2e.py $(BIN)

# execute_code.default_lang against the real gateway: Python with no lang runs
# under a python default (and calls tools back), PUT /v1/config changes the
# next turn's tool description, doctor says which. Skips without python3.
test-execute-code-lang-e2e: $(BIN)
	@python3 -I src/tests/execute_code_lang_e2e.py $(BIN)

# Settings › Tools & sandbox › Code language for execute_code, in Chromium.
test-webui-execute-code-lang-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_execute_code_lang_e2e.js $(BIN); \
	else echo "  skip: test-webui-execute-code-lang-e2e needs node"; fi

# ---- DOS client (src/dos, docs/dos.md) ----
# PCLAW.EXE runs the agent on an MS-DOS PC and reaches the model through
# `pasclaw bridge` over a serial line. `make dos-toolchain` builds the
# i386-go32v2 cross compiler once (scripts/setup-dos-toolchain.sh);
# `make dos` then builds build/dos/PCLAW.EXE + CWSDPMI.EXE. `make dos-host`
# builds the same client for this machine (TCP to the bridge) for tests.
DOS_TOOLCHAIN ?= $(HOME)/.cache/pasclaw/dos-toolchain
PPC386 ?= $(DOS_TOOLCHAIN)/ppc386
DOS_UNITS ?= $(DOS_TOOLCHAIN)/units/go32v2
DOSDIR = $(BUILDDIR)/dos
DOS_SRC = $(wildcard src/dos/*.pas) src/dos/pclaw.dpr \
	src/pkg/bridge/PasClaw.Bridge.Wire.pas src/pkg/json/PasClaw.JSON.pas
DOS_UNIT_FLAGS = -Fusrc/dos -Fusrc/pkg/bridge -Fusrc/pkg/json

dos-toolchain:
	@sh scripts/setup-dos-toolchain.sh

dos: $(DOSDIR)/PCLAW.EXE

$(DOSDIR)/PCLAW.EXE: $(DOS_SRC)
	@test -x $(PPC386) || { echo "no DOS compiler at $(PPC386): run 'make dos-toolchain' first"; exit 1; }
	@mkdir -p $(DOSDIR)/lib
	$(PPC386) -n -Tgo32v2 -MDelphi -Sh -O2 -Xs $(foreach d,$(wildcard $(DOS_UNITS)/*),-Fu$(d)) \
		$(DOS_UNIT_FLAGS) -FE$(DOSDIR) -FU$(DOSDIR)/lib -o$(DOSDIR)/PCLAW.EXE src/dos/pclaw.dpr
	@cp -f $(DOS_TOOLCHAIN)/CWSDPMI.EXE $(DOSDIR)/CWSDPMI.EXE
	@echo "built $(DOSDIR)/PCLAW.EXE -- copy it and CWSDPMI.EXE to the DOS PC"

dos-host: $(BUILDDIR)/dos-host/pclaw

$(BUILDDIR)/dos-host/pclaw: $(DOS_SRC) src/pkg/bridge/PasClaw.Bridge.Serial.pas
	@mkdir -p $(BUILDDIR)/dos-host/lib
	$(FPC) -MDelphi -Sh -O2 $(DOS_UNIT_FLAGS) -FE$(BUILDDIR)/dos-host -FU$(BUILDDIR)/dos-host/lib src/dos/pclaw.dpr

# The wire format, the bridge (gateway stubbed), the client's text, tools
# and history; then the bridge and the host-built client end to end
# against a real gateway and a scripted model.
test-dos: $(BIN) $(BUILDDIR)/dos-host/pclaw | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fusrc/dos src/tests/bridge_wire_tests.pas -o$(BUILDDIR)/bridge_wire_tests
	@$(BUILDDIR)/bridge_wire_tests
	@python3 -I src/tests/dos_bridge_e2e.py $(BIN) $(BUILDDIR)/dos-host/pclaw

# ---- Windows XP (docs/windows-xp.md) ----
# The full pasclaw.exe for 32-bit Windows, XP and later, cross-built with
# the same ppc386 and the FPC win32 units (`make xp-toolchain`, once).
# -Sc: Lazarus's lazfileutils uses C-style `+=` in its Windows branch.
WIN32_UNITS ?= $(DOS_TOOLCHAIN)/units/i386-win32
XP_LAZUTILS_DIR ?= /usr/lib/lazarus/3.0/components/lazutils
XPDIR = $(BUILDDIR)/xp

xp-toolchain:
	@sh scripts/setup-dos-toolchain.sh --win32

xp:
	@test -x $(PPC386) && test -f $(WIN32_UNITS)/rtl/system.ppu || \
		{ echo "no win32 toolchain at $(DOS_TOOLCHAIN): run 'make xp-toolchain' first"; exit 1; }
	@$(MAKE) --no-print-directory CROSS_TARGET=i386-win32 FPC_UNITS_DIR=$(WIN32_UNITS) \
		FPC="$(PPC386) -n -Twin32 -Sc $(foreach d,$(wildcard $(WIN32_UNITS)/*),-Fu$(d))" \
		BUILDDIR=$(XPDIR) BIN=$(XPDIR)/pasclaw.exe LAZUTILS_DIR=$(XP_LAZUTILS_DIR) $(XPDIR)/pasclaw.exe
	@echo "built $(XPDIR)/pasclaw.exe -- docs/windows-xp.md lists the DLLs to put beside it"

# Builds pasclaw.exe for win32 and checks it would load on XP: the PE
# header asks for no newer Windows, and nothing XP lacks is imported.
# Skips without the win32 toolchain.
test-xp:
	@if [ ! -x $(PPC386) ] || [ ! -f $(WIN32_UNITS)/rtl/system.ppu ]; then \
		echo "  skip: test-xp needs the win32 toolchain (make xp-toolchain)"; \
	else $(MAKE) --no-print-directory xp && python3 -I scripts/check-xp-imports.py $(XPDIR)/pasclaw.exe; fi

# The two as release zips, the way release-artifacts.yml ships them
# (scripts/package-retro.sh): $(RETRO_OUT)/pasclaw-<ver>-dos.zip and
# pasclaw-<ver>-winxp-x86.zip. RETRO="dos" or RETRO="xp" makes one.
# The version is VERSION without a leading v.
RETRO ?= dos xp
RETRO_VERSION ?= $(patsubst v%,%,$(VERSION))
RETRO_OUT ?= $(BUILDDIR)/retro
RETRO_IN = $(BUILDDIR)/retro-in

package-retro:
	@rm -rf $(RETRO_IN) && mkdir -p $(RETRO_IN)
	@for t in $(RETRO); do case $$t in \
		dos) $(MAKE) --no-print-directory dos && cp $(DOSDIR)/PCLAW.EXE $(DOSDIR)/CWSDPMI.EXE $(RETRO_IN)/ || exit 1 ;; \
		xp) $(MAKE) --no-print-directory xp && cp $(XPDIR)/pasclaw.exe $(RETRO_IN)/ || exit 1 ;; \
		*) echo "RETRO: '$$t' is neither dos nor xp"; exit 1 ;; \
	esac; done
	@DOS_TOOLCHAIN=$(DOS_TOOLCHAIN) INDY_DIR=$(INDY_DIR) bash scripts/package-retro.sh $(RETRO_VERSION) $(RETRO_IN) $(RETRO_OUT)

# Packages PCLAW.EXE and the XP pasclaw.exe and checks the zips: names,
# contents, line endings, 8.3 names, licences, no DLLs, the same bytes
# twice, and the inputs the script must refuse. Skips without the two
# toolchains or zip. The XP exe is test-xp's (which runs first, so the two
# never build build/xp at once under `make test`); PCLAW.EXE is built into
# a directory of this test's own, away from test-dos-dosbox's `make dos`.
RETRO_TEST_DOSDIR = $(BUILDDIR)/retro-test/dos

test-package-retro: | test-xp
	@if [ ! -x $(PPC386) ] || [ ! -f $(WIN32_UNITS)/rtl/system.ppu ] || [ ! -f $(DOS_UNITS)/rtl/system.ppu ]; then \
		echo "  skip: test-package-retro needs the DOS and win32 toolchains (make xp-toolchain)"; \
	elif [ ! -f $(DOS_TOOLCHAIN)/licenses/CWSDPMI.DOC ]; then \
		echo "  skip: test-package-retro needs the toolchain's licence texts (run make dos-toolchain again)"; \
	elif ! command -v zip >/dev/null 2>&1; then echo "  skip: test-package-retro needs zip"; \
	else $(MAKE) --no-print-directory dos DOSDIR=$(RETRO_TEST_DOSDIR) && \
		DOS_TOOLCHAIN=$(DOS_TOOLCHAIN) python3 -I src/tests/package_retro_test.py $(RETRO_TEST_DOSDIR) $(XPDIR) $(INDY_DIR); fi

# ---- FreePascalOS (docs/freepascalos.md) ----
# pasclaw for FreePascalOS (x86-64 UEFI, https://github.com/xeons/FreePascalOS),
# built with that system's own compiler target (-Tfreepascalos) from a
# checkout of it in FPOS_DIR, where `make userland` (or at least
# libsystem and libhttp) has been built. The binary links the system's
# libraries (libsystem, libhttp, libtls, ...), which are GPLv3: see
# docs/freepascalos.md before handing one to anybody.
# Two compiles, then ld:
#   1. src/fpos/fpospackages.pas: the FPC package units PasClaw uses,
#      from FPC's package sources (FPOS_FPC_SOURCE, the 3.2.2 tree the
#      system's compiler was built from; fcl-process from the system's
#      port of it), with the packages' own settings, into $(FPOSDIR)/pkg
#      -- what an FPC install ships precompiled on the other targets;
#   2. PasClaw itself, -MDelphi -Sh as everywhere, into $(FPOSDIR)/lib,
#      src/fpos (the FreePascalOS-only units) on its path, and Indy with
#      src/fpos/indy ahead of $(INDY_DIR): the Indy units with a
#      FreePascalOS branch, and its socket stack (IdStackFreePascalOS);
#   3. ld, as FreePascalOS links its own programs (userland/userland.mk),
#      with the web UI's resource object.
# Always a clean build: the compiler leaves objects only (-Cn) and ld
# takes every one of them, so none may be left from an earlier build.
FPOS_DIR        ?= /home/user/xeons/freepascalos
FPOS_ARCH       ?= amd64
FPOS_PPC        ?= $(FPOS_DIR)/build/toolchain/ppcx64
FPOS_BUILD       = $(FPOS_DIR)/build/$(FPOS_ARCH)
FPOS_RTL         = $(FPOS_BUILD)/rtl-user
FPOS_USER        = $(FPOS_BUILD)/user
FPOS_FPC_SOURCE ?= $(firstword $(wildcard /usr/share/fpcsrc/$(FPC_VERSION) /usr/lib/fpc/src /usr/lib/fpc/$(FPC_VERSION)/source))
FPOSDIR          = $(BUILDDIR)/fpos
# The system libraries pasclaw links, most dependent first.
FPOS_LIBS        = http tls compression coreutils cryptography system
FPOS_LIB_UNITS   = system cryptography coreutils compression tls http
FPOS_PACKAGES    = fcl-json/src fcl-base/src fcl-db/src/base fcl-db/src/sqldb fcl-db/src/sqldb/sqlite fcl-db/src/dbase \
	sqlite/src hash/src paszlib/src regexpr/src rtl-generics/src rtl-generics/src/inc rtl-objpas/src/inc
FPOS_PROCESS     = $(FPOS_DIR)/toolchain/fpc/packages/fcl-process/src
FPOS_COMMON      = -n -O2 -OoNOSTACKFRAME -Tfreepascalos -Cg -Cn -ve -Fi$(FPOS_DIR)/shared \
	-Fu$(FPOS_RTL) $(foreach l,$(FPOS_LIB_UNITS),-Fu$(FPOS_USER)/$(l))
FPOS_PKGFLAGS    = $(FPOS_COMMON) -S2h -Fusrc/fpos \
	-Fi$(FPOS_PROCESS)/freepascalos -Fu$(FPOS_FPC_SOURCE)/packages/fcl-process/src \
	-Fi$(FPOS_FPC_SOURCE)/packages/fcl-process/src \
	$(foreach p,$(FPOS_PACKAGES),-Fu$(FPOS_FPC_SOURCE)/packages/$(p) -Fi$(FPOS_FPC_SOURCE)/packages/$(p)) \
	-FU$(FPOSDIR)/pkg
FPOS_FPCFLAGS    = $(FPOS_COMMON) -MDelphi -Sh -Fu$(FPOSDIR)/pkg -Fusrc/fpos -Fusrc/fpos/indy \
	$(foreach d,$(UNIT_DIRS),-Fu$(d)) $(foreach d,$(ZPAQ_UNIT_DIRS),-Fu$(d)) \
	$(foreach d,$(INDY_UNIT_DIRS),-Fu$(d)) $(foreach d,$(INDY_INC_DIRS),-Fi$(d)) \
	-FU$(FPOSDIR)/lib -FE$(FPOSDIR)
FPOS_LDFLAGS     = -pie --no-dynamic-linker --hash-style=sysv -z max-page-size=4096 -z noexecstack -e _start

# True when everything `make fpos` needs is there.
FPOS_READY = test -x $(FPOS_PPC) && test -f $(FPOS_RTL)/si_prc.o && \
	test -f $(FPOS_USER)/lib/libhttp.so && test -d "$(FPOS_FPC_SOURCE)/packages/fcl-json"

.PHONY: fpos test-fpos-build test-fpos-qemu

fpos: $(WEBUI_RES)
	@$(FPOS_READY) || { echo "no FreePascalOS toolchain at $(FPOS_DIR): build its compiler and userland there"; \
		echo "  (make; make build/$(FPOS_ARCH)/user/lib/libhttp.so), or set FPOS_DIR -- see docs/freepascalos.md"; exit 1; }
	@rm -rf $(FPOSDIR) && mkdir -p $(FPOSDIR)/lib $(FPOSDIR)/pkg
	$(FPOS_PPC) $(FPOS_PKGFLAGS) src/fpos/fpospackages.pas
	@# uuchar: the RTL unit {$mode delphiunicode} loads (the PDF reader).
	$(FPOS_PPC) $(FPOS_PKGFLAGS) $(FPOS_FPC_SOURCE)/rtl/inc/uuchar.pp
	PASCLAW_VERSION='$(VERSION)' $(FPOS_PPC) $(FPOS_FPCFLAGS) src/pasclaw/PasClaw.dpr
	@# *.or: the resources ({$$R webui.res}), which the compiler puts in an
	@# object of their own (fpcres) when it collects them for the program.
	ld $(FPOS_LDFLAGS) -o $(FPOSDIR)/pasclaw $(FPOSDIR)/pkg/*.o $(FPOSDIR)/lib/*.o \
		$$(find $(FPOSDIR)/lib -name '*.or') $(FPOS_RTL)/si_prc.o \
		-L$(FPOS_USER)/lib $(foreach l,$(FPOS_LIBS),-l$(l))
	@echo "built $(FPOSDIR)/pasclaw for FreePascalOS -- it links GPLv3 libraries, see docs/freepascalos.md"

# Builds pasclaw for FreePascalOS (in a build folder of its own) and
# checks the result is a position independent x86-64 ELF program that
# needs the system's libraries, carries Indy's FreePascalOS stack and the
# web UI, and nothing of OpenSSL's: the guard that keeps the FreePascalOS
# build building. Skips without the FreePascalOS toolchain.
FPOS_TEST_BIN = $(BUILDDIR)/fpos-test/fpos/pasclaw
test-fpos-build:
	@if ! { $(FPOS_READY); } 2>/dev/null; then \
		rm -rf $(BUILDDIR)/fpos-test; \
		echo "  skip: test-fpos-build needs the FreePascalOS toolchain in FPOS_DIR (docs/freepascalos.md)"; \
	else mkdir -p $(BUILDDIR) && \
		if $(MAKE) --no-print-directory BUILDDIR=$(BUILDDIR)/fpos-test fpos > $(BUILDDIR)/fpos-test.log 2>&1; then \
			python3 -I scripts/check-fpos-binary.py $(FPOS_TEST_BIN); \
		else grep -E 'Error|Fatal|error:' $(BUILDDIR)/fpos-test.log | head -30; \
			echo "FAIL: test-fpos-build: make fpos failed (log: $(BUILDDIR)/fpos-test.log)"; exit 1; fi; fi

# That pasclaw inside FreePascalOS, in QEMU (scripts/test-fpos-qemu.py):
# version, a turn against a fake model on this machine over HTTP and
# HTTPS, the file and shell tools, a saved session, `pasclaw acp`
# streaming, and `pasclaw gateway` asked from this machine through a
# forwarded port (its API, SSE, the web UI -- in Chromium when node has
# Playwright -- and `agent --attach` inside), and `pasclaw serve` through
# a second one (/v1/chat/completions, MCP on /mcp). Needs QEMU, OVMF,
# e2fsprogs/fdisk and `make esp` in FPOS_DIR; skips without them.
test-fpos-qemu: test-fpos-build
	@if [ ! -f $(FPOS_TEST_BIN) ]; then \
		echo "  skip: test-fpos-qemu needs the FreePascalOS build (test-fpos-build)"; \
	else python3 -I scripts/test-fpos-qemu.py $(FPOS_DIR) $(FPOS_TEST_BIN) $(BUILDDIR)/fpos-qemu; fi

# PCLAW.EXE itself, in DOSBox-X, its COM1 wired to the bridge. Skips
# without dosbox-x or the DOS toolchain.
test-dos-dosbox: $(BIN)
	@if ! command -v dosbox-x >/dev/null 2>&1; then echo "  skip: test-dos-dosbox needs dosbox-x"; \
	elif [ ! -x $(PPC386) ]; then echo "  skip: test-dos-dosbox needs the DOS toolchain (make dos-toolchain)"; \
	else $(MAKE) --no-print-directory dos && python3 -I src/tests/dos_dosbox_e2e.py $(BIN) $(DOSDIR); fi

# $(BIN) plus headless Chromium: in the web UI a chat can be left, and
# another one asked, while a turn runs; each turn's reply lands in its own
# chat; the Files menu downloads what the agent wrote. Needs node with
# Playwright; skips without them.
test-webui-sessions-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_sessions_e2e.js $(BIN); \
	else echo "  skip: test-webui-sessions-e2e needs node"; fi

# The chat list on the left of the web UI's Chat tab, against $(BIN) in
# headless Chromium: PUT /v1/sessions/<id>/pin and what keeps the pin (a
# rename, export and import), GET /v1/sessions/search; pinned rows under
# Pinned, newest pin first, kept over a reload; the search box (titles as
# you type, words said in a chat, the count, the empty state, Esc, / and
# Ctrl+K); the Plugins / Scheduled jobs / Projects shortcuts; wide, short,
# narrow-column and phone layouts. Needs node with Playwright; skips
# without them. SIDEBAR_SHOTS=<dir> also writes screenshots there.
test-webui-sidebar-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_sidebar_e2e.js $(BIN); \
	else echo "  skip: test-webui-sidebar-e2e needs node"; fi

# The web UI's Background tab against $(BIN) in headless Chromium: the
# running count on the tab, list, transcript, Stop, follow-up, the 2 s
# refresh paused while hidden, light theme, phone width. Needs node with
# Playwright; skips without them.
test-webui-background-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_background_e2e.js $(BIN); \
	else echo "  skip: test-webui-background-e2e needs node"; fi

# `pasclaw tui` (the FPC line REPL) in a pty against a fake model: /bg
# sends the subagent a turn waits on to the background, the turn carries
# on, and the REPL carries on by itself with the result. POSIX only (pty).
test-tui-bg-e2e: $(BIN)
	@python3 src/tests/tui_bg_e2e.py $(BIN)

# The web UI's Settings tab against $(BIN) in headless Chromium: sections
# and search, a switch / select / list edit and the PUT body it makes,
# unknown keys kept, an untouched secret sent back as the mask and a replaced
# one sent, Discard, the unsaved count, inline validation, edit as JSON,
# the leave confirmation, light theme, phone width. Needs node with
# Playwright; skips without them.
test-webui-settings-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_settings_e2e.js $(BIN); \
	else echo "  skip: test-webui-settings-e2e needs node"; fi

# Settings › Diagnostics "Check this install" (GET /v1/doctor) and Settings ›
# Backup & transfer "Archives" (/v1/backups) against $(BIN) in headless
# Chromium: every check with its badge and reason; back up now, the archive
# on disk and in the list, download, restore after a change (confirm first),
# upload, delete (confirm first), the routes' 404 / 409 / 400 refusals, light
# theme, phone width. Needs node with Playwright; skips without them.
test-webui-backup-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_backup_doctor_e2e.js $(BIN); \
	else echo "  skip: test-webui-backup-e2e needs node"; fi

# The web UI's workspace switcher (header menu, Settings > Workspaces) and
# Teams tab against $(BIN) in headless Chromium, with a stand-in provider
# that can hold a turn: make, switch (confirm first) and switch back with
# the chat list following; no switch while a turn runs (the page's own
# check and the gateway's 409); a Settings save after a switch keeps it;
# start a team on a goal, see it working, Remove refused mid-turn, Park,
# Resume, Pause all, Remove; the route refusals; light theme, phone width.
# Needs node with Playwright; skips without them.
test-webui-workspace-team-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_workspace_team_e2e.js $(BIN); \
	else echo "  skip: test-webui-workspace-team-e2e needs node"; fi

# The web UI's Relay tab against $(BIN) in headless Chromium, with fake
# workers holding /v1/relay/poll open: the provider line (and its Settings
# link when no relay provider exists), the queue strip, worker rows with
# model chips, online / stale and "seen 12 s ago", the empty state, HTML from
# workers drawn as text, the snippets (URL override, token placeholder,
# Reveal, Copy), the in-browser worker without WebGPU, light theme, phone
# width. Needs node with Playwright; skips without them.
test-webui-relay-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_relay_e2e.js $(BIN); \
	else echo "  skip: test-webui-relay-e2e needs node"; fi

# The web UI's MCP tab against $(BIN) in headless Chromium, with the fake MCP
# server ready, one still connecting, a command that fails and one turned
# off: a row per server with the route's state, the ready one's protocol,
# server and tool names, the failed one's error drawn as text, and the empty
# state (and its Settings button) with none. Then add, edit and remove from
# the tab: inline checks, the catalog filling the form, the fake server added
# with an env secret (on disk, never in the page) and connected live to
# Ready, an edit waiting for a restart, HTML in a name drawn as text, Remove
# asking first. SHOTS=<dir> saves screenshots. Needs node with Playwright and
# python3; skips without node or Playwright.
# The web UI's setup wizard against a real gateway, a fake model server and
# a fake MCP directory: opens with no usable provider; each step saves its
# part of config.json (provider, model and router, profile and the values
# it clears, MCP servers, memory without the profile's values or a secret's
# value, a document, safety); Skip saves nothing; Customize; a profile
# keeping a setting is reported. Needs node with Playwright and a Chromium.
# `pasclaw onboard` answered with Enter throughout: setup recorded as done
# by the CLI, a ${VAR} key kept as written, the profile's values left out.
test-onboard-cli: $(BIN) | $(BUILDDIR)
	@sh src/tests/onboard_cli_test.sh $(BIN) $(BUILDDIR)/onboard-cli
test-webui-onboard-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_onboard_e2e.js $(BIN); \
	else echo "  skip: test-webui-onboard-e2e needs node"; fi
test-webui-mcp-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_mcp_e2e.js $(BIN); \
	else echo "  skip: test-webui-mcp-e2e needs node"; fi
# The web UI's Cron tab against a real gateway: rows match GET /v1/cron,
# simple schedules read in plain words, HTML in a job is text, the empty
# state. Needs node with Playwright and a Chromium; skips without them.
test-webui-cron-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_cron_e2e.js $(BIN); \
	else echo "  skip: test-webui-cron-e2e needs node"; fi
# The web UI's Checkpoints tab against a real gateway and a fake provider
# whose chat turns write files: rows match GET /v1/checkpoints, newest
# first; Undo, Redo and a confirmed Restore change the file on disk; HTML in
# a file name is text; the empty state; no sideways scroll at phone width.
# Needs node with Playwright and a Chromium; skips without them.
test-webui-checkpoints-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_checkpoints_e2e.js $(BIN); \
	else echo "  skip: test-webui-checkpoints-e2e needs node"; fi
# The web UI's Logs tab against a real gateway: the buffer then live lines,
# level chips and the text filter, Pause and Resume, HTML in a line as text,
# the 2000-line cap, a reconnect after a restart, the error state, phone
# width. Needs node with Playwright and a Chromium; skips without them.
test-webui-logs-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_logs_e2e.js $(BIN); \
	else echo "  skip: test-webui-logs-e2e needs node"; fi
# The web UI's Skills tab against a real gateway: rows match GET /v1/skills
# (kind, provenance and integrity pills), HTML in a skill is text, approve,
# reject and remove (each destructive step confirmed in the row), install
# and catalog posts, the empty state, no sideways scroll on a phone. Needs
# node with Playwright and a Chromium; skips without them.
test-webui-skills-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_skills_e2e.js $(BIN); \
	else echo "  skip: test-webui-skills-e2e needs node"; fi
# The web UI's Chat page against $(BIN) in headless Chromium, with a fake
# provider: the empty-chat welcome, markdown tables (cells drawn as text),
# a code block's Copy, a failed tool card, a distinct Stop, a streaming
# reply that leaves a reader who scrolled up where they are (with a Latest
# button to come back), and the status line a turn in flight shows under
# its reply. Needs node with Playwright; skips without them.
# The chat's Thinking blocks against $(BIN) in headless Chromium, with a fake
# model that reasons before a tool call and before its answer: a block ahead
# of the tool card, live while it streams, collapsed, opened by a click,
# back after a reload, hidden by the toolbar button; never in Copy, Speak
# or the history; the Parameters and Settings selects.
test-webui-thinking-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_thinking_e2e.js $(BIN); \
	else echo "  skip: test-webui-thinking-e2e needs node"; fi

# The thinking level beside the chat's model picker: one value with
# Parameters' select, sent as the request's "thinking", kept across a
# reload, dimmed for a model GET /v1/models says takes no level.
# The thinking display's three states (hidden / collapsed / expanded), the
# old key's migration, the live block in each state, hand-toggled blocks,
# and thinking drawn as sanitised markdown. SHOTS=<dir> writes screenshots.
test-webui-thinking-modes-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_thinking_modes_e2e.js $(BIN); \
	else echo "  skip: test-webui-thinking-modes-e2e needs node"; fi

test-webui-think-quick-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_think_quick_e2e.js $(BIN); \
	else echo "  skip: test-webui-think-quick-e2e test-webui-thinking-modes-e2e needs node"; fi
test-webui-chat-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_chat_e2e.js $(BIN); \
	else echo "  skip: test-webui-chat-e2e needs node"; fi
# File attachments in the chat composers -- the web UI's chat, and the
# desktop's project chat and Ask PasClaw shell -- against $(BIN) in headless
# Chromium, with a fake provider: a text file and a binary file (a fake .mp4)
# attached by the button, by a drop and by a paste make chips (an image gets
# a thumbnail, a video an icon, never a <video>); the provider gets the text
# file inline and only a workspace path for the binary, which POST
# /v1/uploads put at uploads/<chat>/ byte for byte; the transcript shows
# cards, not the file's body, live and after a reload; a failed upload keeps
# the message back. Needs node with Playwright; skips without them.
# ATTACH_SHOTS=<dir> also writes screenshots there.
test-webui-attach-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_attach_e2e.js $(BIN); \
	else echo "  skip: test-webui-attach-e2e needs node"; fi
# The Chat tab's right column against $(BIN) in headless Chromium, with a
# fake provider: it opens, closes and is remembered; Parameters edits reach
# the next request; the Context pane matches /v1/context; the Background
# pane lists this chat's jobs only, live; a Desktop project chat shows its
# app in a sandboxed frame from /apps/<project>/ and a plain chat does not;
# 1280 / 1024 / phone layouts. Needs node with Playwright; skips without
# them. RC_SHOTS=<dir> also writes screenshots there.
test-webui-chat-column-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_chat_column_e2e.js $(BIN); \
	else echo "  skip: test-webui-chat-column-e2e needs node"; fi
# The App pane's "Open in a window" against $(BIN) in headless Chromium:
# the link is /desktop?open=<project>, and the desktop it opens opens that
# project's app window (a process app's Run window), then takes ?open= off
# the address; a project that is not in this workspace, or has no app, is
# said so in a note. Needs node with Playwright; skips without them.
test-webui-desktop-open-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_desktop_open_e2e.js $(BIN); \
	else echo "  skip: test-webui-desktop-open-e2e needs node"; fi
# Unsaved work in an app that is not in a frame -- as the FMX desktop shows
# apps -- against $(BIN) in headless Chromium: typing into the app sends an
# app-dirty event through the gateway, saving through pasclaw.set sends the
# clean one, and a fresh page sends nothing. Needs node with Playwright;
# skips without them.
test-app-dirty-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/app_dirty_e2e.js $(BIN); \
	else echo "  skip: test-app-dirty-e2e needs node"; fi
# What a running html app throws reaches the agent building it
# (PasClaw.Apps.Errors), against $(BIN) in headless Chromium: the SDK added
# to a page without it; an uncaught error, batched repeats, console.error and
# a rejection reported with file and line from a standalone app (the FMX
# desktop's window) and from one framed in the web desktop (through the
# page); a new load clearing the old one's; a project chat's system prompt
# carrying them and an ordinary chat's not.
test-app-errors-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/app_errors_e2e.js $(BIN); \
	else echo "  skip: test-app-errors-e2e needs node"; fi
# Making apps from the web UI against $(BIN) in headless Chromium, with a
# fake model that builds through the `project` tool: New app (an inline
# form) makes the project, opens desktop-<slug> and sends the idea; the App
# pane says Building... then frames the app live from the feed's
# app-updated; an ordinary chat that builds an app gets the pane; tool cards
# (a project chat's, an ordinary chat's) survive a reload; Projects
# opens a project's conversation; a process app's Run shows the exact
# command from the 409 and its permissions in the pane, runs, and frames
# the page it serves; an app written as ES modules (a module pasclaw.js, an
# import of its own file, a fetch of its own data) runs in the pane and in a
# PasClaw Desktop window; Start automatically off shows Start, not the frame,
# and a "starting" record an earlier page left does too, until it settles. Needs node with Playwright; skips without them.
test-webui-app-builder-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_app_builder_e2e.js $(BIN); \
	else echo "  skip: test-webui-app-builder-e2e needs node"; fi
# The desktop's PasClaw style (/desktop) against $(BIN) in headless
# Chromium: it is the default on a fresh profile, a saved pick still wins
# (the old key's auto-saved Synthwave does not count as one), its surfaces
# carry the web UI's own token colours -- read from the web UI page -- in
# dark and light, and light or dark follows pasclaw.theme.v1 over the OS
# setting, live, shared both ways with an open web UI. Needs node with
# Playwright; skips without them. DESKTOP_STYLE_SHOTS=<dir> also saves
# screenshots.
test-desktop-style-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/desktop_style_e2e.js $(BIN); \
	else echo "  skip: test-desktop-style-e2e needs node"; fi
# The web desktop's chats and apps against $(BIN) in headless Chromium, with
# a fake model: a markdown table in a reply is a table (a project's chat,
# Ask PasClaw, reopened from the record; the web UI's own HTML for it; HTML
# in a cell stays text), the app a turn builds with the `project` tool opens
# in its window with the conversation beside it (and does not take the
# keyboard from someone typing elsewhere), and the Notes app lists the notes
# in memory/notes whatever their files are called.
test-desktop-chat-apps-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/desktop_chat_apps_e2e.js $(BIN); \
	else echo "  skip: test-desktop-chat-apps-e2e needs node"; fi
# The screen tools on the browser desktop, against $(BIN) with a scripted
# model and /desktop in headless Chromium: ui_tree lists a window; ui_point
# rings one control and clicks nothing; a numbered ui_tree's numbers are the
# badges on the desktop, a click by number clicks that control, and a number
# whose control was replaced or renamed is refused; a click says whether it
# changed anything; a real (trusted) click while a turn works the screen
# refuses its next clicks until the person has been quiet; answering in
# Needs you is not taking over; the person's own row and answers are refused.
# Needs node with Playwright; skips without them.
test-desktop-screen-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/desktop_screen_e2e.js $(BIN); \
	else echo "  skip: test-desktop-screen-e2e needs node"; fi
# The web UI's Files tab against $(BIN) in headless Chromium: the listing is
# GET /v1/fs's (folders first, then by name, with size and modified time,
# config.json hidden), the breadcrumb and keyboard move between folders, a
# text file opens with line numbers and Copy, Markdown renders, an HTML name
# and content are drawn as text, a file over the 256 KB cap and a binary file
# say so, a folder that cannot be listed shows why, phone width stacks. Needs
# node with Playwright; skips without them.
test-webui-files-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_files_e2e.js $(BIN); \
	else echo "  skip: test-webui-files-e2e needs node"; fi
# The web UI's KB tab against $(BIN) in headless Chromium: the empty state,
# then a file uploaded through the tab, one through POST /v1/kb/upload and a
# folder from `pasclaw kb add`: the strip, document and source rows are
# GET /v1/kb's, a search lists GET /v1/kb/search's hits in order with chunk,
# score and the matches marked, an HTML name and snippet are drawn as text,
# replacing an upload asks first, phone width has no sideways scroll.
# KB_SHOTS=<dir> saves screenshots. Needs node with Playwright; skips without.
test-webui-kb-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_kb_e2e.js $(BIN); \
	else echo "  skip: test-webui-kb-e2e needs node"; fi
# The web UI's Memory tab against $(BIN) in headless Chromium: Notes lists
# GET /v1/memory's files newest first with size and age, a note renders and
# its Source and Copy are the route's text, search marks its matches and
# Clear restores the list, Facts match GET /v1/memory/facts and Remember,
# Forget and Export work, Search setup loads, HTML in a name, note or fact is
# drawn as text, an unreadable note shows why, both empty states show, phone
# width stacks. MEMORY_SHOTS=<dir> saves screenshots. Needs node with
# Playwright; skips without them.
test-webui-memory-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_memory_e2e.js $(BIN); \
	else echo "  skip: test-webui-memory-e2e needs node"; fi
# The web UI's Workflow tab against $(BIN) and a fake provider for llm steps:
# the list matches GET /v1/workflows, a staged workflow shows its steps and
# Approve saves it, opening one draws its steps, an edit marks it unsaved and
# Save reaches the route, a run shows its steps running then each result (a
# failed one names the step), Delete asks first, HTML in a name or step id is
# text, the empty state, no sideways scroll at phone width. WF_SHOTS=<dir>
# saves screenshots. Then (webui_workflow_share_e2e.js) the editor's Export menu
# downloads wf_<id>.py / the workflow file, and Import stages a file for
# approval (a clash offers Rename / Replace). Needs node with Playwright and a
# Chromium; skips without.
test-webui-workflow-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_workflow_e2e.js $(BIN) && \
	  node src/tests/webui_workflow_share_e2e.js $(BIN); \
	else echo "  skip: test-webui-workflow-e2e needs node"; fi
# The Workflow tab's argument form and a run's media, against $(BIN) with
# fake_media_mcp.js as an MCP server and the test serving a PNG, an MP4 and
# a WAV: one form field per schema property, form <-> JSON both ways (a
# template in a number field saved as typed, invalid JSON shows its error),
# thumbnails on the step cards and the Outputs box, <img>/<video>/<audio>
# in the results, the lightbox, the Outputs panel, javascript: URLs never
# media or links. WF_SHOTS=<dir> saves screenshots. Needs node with
# Playwright and a Chromium; skips without.
test-webui-workflow-media-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_workflow_media_e2e.js $(BIN); \
	else echo "  skip: test-webui-workflow-media-e2e needs node"; fi
# The web UI's Stats tab against $(BIN) in headless Chromium, with saved
# conversations seeded: the strip and tables match /v1/stats, names holding
# HTML drawn as text, the empty state, the counters-off banner, Reset's
# confirm (Cancel keeps, confirm empties), phone width. Needs node with
# Playwright; skips without them.
test-webui-stats-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_stats_e2e.js $(BIN); \
	else echo "  skip: test-webui-stats-e2e needs node"; fi
# The web UI's Vault tab (the pasclaw.dev Code Vault) against $(BIN) in
# headless Chromium, with /v1/vault answered from fixtures: rows match the
# route, HTML in an entry is text and a javascript: URL is no link, an
# entry's facts, Copy and Build with this, flagged and blocked entries, the
# empty, no-match and error states, and no secret (gateway token, provider
# key) anywhere in the page's HTML, inputs or console; phone width. Needs
# node with Playwright; skips without them. VAULT_SHOTS=<dir> saves shots.
test-webui-vault-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_vault_e2e.js $(BIN); \
	else echo "  skip: test-webui-vault-e2e needs node"; fi

# The web pages' markdown renderer (webui.html, desktop.html) must finish on
# any text: CRLF once froze the browser tab. Needs node; skips without it.
test-webui-markdown:
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_markdown_test.js; \
	else echo "  skip: test-webui-markdown needs node"; fi

test-prompt-batching: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/prompt_batching_tests.pas -o$(BUILDDIR)/prompt_batching_tests
	@$(BUILDDIR)/prompt_batching_tests

# Max-iteration cutoff notice (FormatMaxIterNotice) surfaced in CLI/TUI/gateway.
test-max-iter-notice: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/max_iter_notice_tests.pas -o$(BUILDDIR)/max_iter_notice_tests
	@$(BUILDDIR)/max_iter_notice_tests

# Step-limit wrap-up: the one tools-off call a capped turn gets to say
# where it got to, and the old behaviour whenever that is off or fails.
test-limit-wrapup: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/limit_wrapup_tests.pas -o$(BUILDDIR)/limit_wrapup_tests
	@$(BUILDDIR)/limit_wrapup_tests

# max_iterations (and provider_timeout_seconds): the config key round-trips
# and clamps, a save validates it, precedence is flag > key > default, and a change is applied now.
test-max-iterations-config: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/max_iterations_config_tests.pas -o$(BUILDDIR)/max_iterations_config_tests
	@$(BUILDDIR)/max_iterations_config_tests

# $(BIN) because it starts the real `pasclaw gateway` against a scripted
# model that never stops asking for tools: max_iterations from config sets
# the step limit, a PUT /v1/config changes it for the next turn with no
# restart and says so, a bad value is a 400, and --max-iter wins.
test-max-iterations-e2e: $(BIN)
	@python3 -I src/tests/max_iterations_e2e.py $(BIN)

# A streamed turn whose client went away, against $(BIN) with a fake
# provider: the log says the client disconnected and does not name the step
# limit (it said "tool loop hit MaxIterations=25" for a turn two steps in);
# a turn that really runs out of steps is logged and answered as before.
test-client-gone-e2e: $(BIN)
	@python3 -I src/tests/client_gone_e2e.py $(BIN)

# A PUT of a chat with tool turns keeps the turns a client added (a Gemini
# Live turn) with the stored transcript, instead of dropping them.
test-session-rich-put-e2e: $(BIN)
	@python3 -I src/tests/session_rich_put_e2e.py $(BIN)

# Interfaces must not lean on FPC-only RTL types (dcc64 is not in CI).
test-delphi-iface-types: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/delphi_iface_types_tests.pas -o$(BUILDDIR)/delphi_iface_types_tests
	@$(BUILDDIR)/delphi_iface_types_tests

# Cooperative cancellation: the operator's pause actually stopping a turn.
test-tool-cancel: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/tool_cancel_tests.pas -o$(BUILDDIR)/tool_cancel_tests
	@$(BUILDDIR)/tool_cancel_tests

# Plan / Build mode plumbing + dispatch gate (PR #290).
test-plan-build-mode: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/plan_build_mode_tests.pas -o$(BUILDDIR)/plan_build_mode_tests
	@PASCLAW_HOME=$$(mktemp -d) ; export PASCLAW_HOME ; \
	$(BUILDDIR)/plan_build_mode_tests ; rc=$$? ; \
	rm -rf "$$PASCLAW_HOME" ; exit $$rc
	@# Structural guard (Codex P1 on PR #595): plan_write must register
	@# UNCONDITIONALLY -- the SPACE gate names it as the unlock, and the
	@# gateway's registry is built at boot while modes arrive per-request,
	@# so any conditional here bricks SPACE sessions into read-only.
	@# NewBuiltinRegistry is implementation-only, so the test binary
	@# cannot pin this; the lint pins the source instead.
	@if grep -nE "if .*RegisterPlanWriteTool" src/cmd/PasClaw.Cmd.Agent.pas ; then \
	  echo "  FAIL plan_write registration is conditional again"; exit 1 ; \
	fi
	@grep -q "^  RegisterPlanWriteTool(Result);" src/cmd/PasClaw.Cmd.Agent.pas \
	  || { echo "  FAIL unconditional RegisterPlanWriteTool call missing"; exit 1 ; }
	@echo "  ok   plan_write registers unconditionally" 

# Configuration profiles -- builtins, _inherits, user shadow, LoadConfig merge (PR #291).
# Uses PASCLAW_HOME pointing at a temp dir so it never touches the user's real config.
test-config-profile: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/config_profile_tests.pas -o$(BUILDDIR)/config_profile_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/config_profile_tests

# Active Plan section -- pins BuildActivePlanSection's gating cases
# (NoPlan / pmPlan / missing) and the happy-path PLAN.md injection.
# Skill-authoring primer in the system prompt: the "## Skills" section must
# teach the SKILL.md format even when zero skills are installed (so "build me
# a skill" works), and keep teaching it when a catalog is present.
test-skills-prompt: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/skills_prompt_tests.pas -o$(BUILDDIR)/skills_prompt_tests
	@rm -rf $(BUILDDIR)/skills-prompt-home
	@PASCLAW_HOME=$(BUILDDIR)/skills-prompt-home $(BUILDDIR)/skills_prompt_tests

# $(BIN) because it starts the real gateway, with the relay provider and a
# held-out scenario: a failed check must reach /v1/chat/completions and
# /v1/responses, streamed or not, not only /v1/chat.
test-verify-routes: $(BIN)
	@python3 -I src/tests/verify_routes_e2e.py $(BIN)

test-verify: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/verify_tests.pas -o$(BUILDDIR)/verify_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/verify_tests

# PasClaw.DecisionModels + .Gate: wire formats, a live Gemini Decision 1
# response, the bench gate, config. No network.
test-decision-models: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/decision_models_tests.pas -o$(BUILDDIR)/decision_models_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/decision_models_tests

# The advisor (PasClaw.Agent.Advisor): config, specs and flags, the tool's
# presence, the transcript, the tool loop's turn accessor, the per-turn cap.
# No network beyond one refused connect to 127.0.0.1:1.
test-advisor: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/advisor_tests.pas -o$(BUILDDIR)/advisor_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/advisor_tests

# $(BIN) against two fake providers (the agent's model and the advisor's):
# the advisor's request, the advice as the tool result, the cap, --advisor /
# --no-advisor, /advisor in the REPL and the TUI, and the gateway.
test-advisor-e2e: $(BIN)
	@python3 -I src/tests/advisor_e2e.py $(BIN)

test-steering-fastpath: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/steering_fastpath_tests.pas -o$(BUILDDIR)/steering_fastpath_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/steering_fastpath_tests

test-workspace-listing: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/workspace_listing_tests.pas -o$(BUILDDIR)/workspace_listing_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/workspace_listing_tests

test-maintain-auto-e2e: $(BIN)
	@python3 -I src/tests/maintain_auto_e2e.py $(BIN)

test-maintain: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/maintain_tests.pas -o$(BUILDDIR)/maintain_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/maintain_tests

# The maintenance pass's cleanup of saved chat pictures: a picture any saved
# conversation names (live file, .log.jsonl, .orig.json, subagent, another
# workspace; however old) is kept, an unreferenced one goes after
# maintenance.chat_images_days, foreign names and links are untouched, and a
# conversation file that cannot be read or parsed stops the cleanup. Each run
# works in a new directory of its own under the scratch home.
test-chat-images-sweep: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/chat-images-sweep-home
	$(TEST_FPC) src/tests/chat_images_sweep_tests.pas -o$(BUILDDIR)/chat_images_sweep_tests
	@PASCLAW_HOME=$(BUILDDIR)/chat-images-sweep-home $(BUILDDIR)/chat_images_sweep_tests

test-backup: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/backup_tests.pas -o$(BUILDDIR)/backup_tests
	@$(BUILDDIR)/backup_tests

test-memory-tiers: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_tiers_tests.pas -o$(BUILDDIR)/memory_tiers_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/memory_tiers_tests

test-active-plan-section: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/active_plan_section_tests.pas -o$(BUILDDIR)/active_plan_section_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/active_plan_section_tests

# Relay queue + provider envelope tests. Hermetic -- in-process
# synchronisation only; no HTTP, no real workers.
test-relay-queue: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/relay_queue_tests.pas -o$(BUILDDIR)/relay_queue_tests
	@$(BUILDDIR)/relay_queue_tests

# PasClaw.MCP.Disclosure -- Hermes-style progressive disclosure + Claude
# Code-style tool_search for MCP tools. Hermetic: synthetic TTool records
# only, no actual MCP server started.
# $(BIN) because it starts the real gateway: a desktop subscribing to
# /v1/desktop/events must reveal the deferred `desktop` tool.
test-desktop-reveal: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/desktop_reveal_tests.pas -o$(BUILDDIR)/desktop_reveal_tests
	@$(BUILDDIR)/desktop_reveal_tests

test-mcp-disclosure: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_disclosure_tests.pas -o$(BUILDDIR)/mcp_disclosure_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/mcp_disclosure_tests

# Tool-RPC server: the in-process callback the execute_code script uses
# to reach back into the parent's tool registry. PASCLAW_HOME isolated so
# the info file lands in a scratch dir.
# Non-ASCII lookalikes are not ASCII in character-set tests (CharInSet).
test-charset-unicode: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/charset_unicode_tests.pas -o$(BUILDDIR)/charset_unicode_tests
	@$(BUILDDIR)/charset_unicode_tests

test-skill-args: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/skill_args_tests.pas -o$(BUILDDIR)/skill_args_tests
	@$(BUILDDIR)/skill_args_tests

test-instructions: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/instructions_tests.pas -o$(BUILDDIR)/instructions_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/instructions_tests

# $(BIN) because one case runs `pasclaw agent --attach` for real against a
# fake gateway -- the bug it guards was in what that command sent.
test-runfile: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/runfile_tests.pas -o$(BUILDDIR)/runfile_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/runfile_tests

test-worktree: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/worktree_tests.pas -o$(BUILDDIR)/worktree_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/worktree_tests

test-permissions: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/permissions_tests.pas -o$(BUILDDIR)/permissions_tests
	@PASCLAW_HOME=$$(mktemp -d) ; \
	  trap "rm -rf $$PASCLAW_HOME" EXIT ; \
	  PASCLAW_HOME=$$PASCLAW_HOME $(BUILDDIR)/permissions_tests

# execute_code's Automatic language by where scripts run, and the question
# a script the shell rules do not read asks under restrict_to_workspace
# (docs/security.md "What the shell rules read").
test-interpreter-gate: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/interpreter-gate-test-home
	$(TEST_FPC) src/tests/interpreter_gate_tests.pas -o$(BUILDDIR)/interpreter_gate_tests
	@PASCLAW_HOME=$(BUILDDIR)/interpreter-gate-test-home $(BUILDDIR)/interpreter_gate_tests

# $(BIN) because one case runs `pasclaw mcp add` for real -- the bug it
# guards was in what that command wrote to config.json.
test-codemode: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/codemode_tests.pas -o$(BUILDDIR)/codemode_tests
	@PASCLAW_HOME=$(BUILDDIR)/tool-rpc-test-home $(BUILDDIR)/codemode_tests

test-rpc-gate: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/rpc_gate_tests.pas -o$(BUILDDIR)/rpc_gate_tests
	@PASCLAW_HOME=$(BUILDDIR)/tool-rpc-test-home $(BUILDDIR)/rpc_gate_tests

# execute_code's `tool` where the pasclaw executable cannot run (a Linux
# container under a Windows or macOS host): the script's own client for the
# tool RPC, in every language, run for real against a TToolRPCServer, plus a
# fake container backend. No pasclaw on PATH and a PASCLAW_BIN that names a
# Windows path, as in the report. No Docker daemon is needed (or used).
test-tool-client: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/tool-client-test-home
	$(TEST_FPC) src/tests/tool_client_tests.pas -o$(BUILDDIR)/tool_client_tests
	@cd $(BUILDDIR) && env PASCLAW_BIN='C:/nowhere/PasClaw.exe' PASCLAW_TOOL_ROUTE= \
		PASCLAW_HOME=$(abspath $(BUILDDIR))/tool-client-test-home ./tool_client_tests

# The same against the real gateway: a stand-in code-mode MCP server and a
# stand-in model, the route forced to the client, a minimal environment.
test-tool-client-e2e: $(BIN)
	@python3 -I src/tests/tool_client_e2e.py $(BIN)

test-skills-shell-gate: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/skills_shell_gate_tests.pas -o$(BUILDDIR)/skills_shell_gate_tests
	@$(BUILDDIR)/skills_shell_gate_tests

test-shell-timeout: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_timeout_tests.pas -o$(BUILDDIR)/shell_timeout_tests
	@$(BUILDDIR)/shell_timeout_tests

# $(BIN) because one case runs the real `pasclaw __tool` as a child
# process -- the only way to exercise the client's env-var discovery,
# since FPC snapshots envp at process start.
test-tool-rpc: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/tool_rpc_tests.pas -o$(BUILDDIR)/tool_rpc_tests
	@PASCLAW_HOME=$(BUILDDIR)/tool-rpc-test-home $(BUILDDIR)/tool_rpc_tests

# session_search FTS5 index over saved transcripts. PASCLAW_HOME isolated so
# the synthetic sessions + .search.db don't touch the operator's real store.
# Needs libsqlite3 at runtime (same as the memory_search tests).
# Background subagents: coordinator + four tool handlers + drain hook.
# Uses a fake echo provider so the test doesn't need a real model.
test-subagent-bg: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_bg_tests.pas -o$(BUILDDIR)/subagent_bg_tests
	@# A home of its own: a subagent of a chat is saved to the sessions dir.
	@rm -rf $(BUILDDIR)/subagent-bg-test-home && mkdir -p $(BUILDDIR)/subagent-bg-test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/subagent-bg-test-home $(BUILDDIR)/subagent_bg_tests

# spawn / spawn_background / spawn_send: the brief coaching in the tool
# descriptions (and their size), the report instruction, context hand-off,
# follow-ups and child modes. A scripted provider; no model.
test-spawn-brief: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/spawn_brief_tests.pas -o$(BUILDDIR)/spawn_brief_tests
	@rm -rf $(BUILDDIR)/spawn-brief-test-home && mkdir -p $(BUILDDIR)/spawn-brief-test-home
	@cd $(BUILDDIR) && PASCLAW_HOME=$(abspath $(BUILDDIR))/spawn-brief-test-home ./spawn_brief_tests

# Subagent conversations kept on disk (PasClaw.Session.Subagents): saved
# and found again after a "restart" by the old handle, read by session_read
# and session_search for the owning chat only, listed by spawn_list; a
# message queued for a running subagent; retention; and `persona` (a
# subagent that starts as a team member). A scripted provider; no model.
test-subagent-sessions: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_sessions_tests.pas -o$(BUILDDIR)/subagent_sessions_tests
	@rm -rf $(BUILDDIR)/subagent-sessions-test-home && mkdir -p $(BUILDDIR)/subagent-sessions-test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/subagent-sessions-test-home $(BUILDDIR)/subagent_sessions_tests

# The same across a real restart: a gateway with a stand-in model runs a
# subagent, is stopped and started again, and the old handle is continued
# (spawn_send) and read (session_read); another chat is refused; the
# session lists show no subagent.
test-subagent-restart-e2e: $(BIN)
	@python3 -I src/tests/subagent_restart_e2e.py $(BIN)

# A subagent's session id on the gateway's HTTP session routes and as a
# caller's session: refused everywhere, its files untouched.
test-subagent-http-e2e: $(BIN)
	@python3 -I src/tests/subagent_http_e2e.py $(BIN)

# The subagent store between two processes (a gateway and the CLI): a
# chat's delete or the retention sweep in another process, started inside
# a run's end, waits for it and leaves nothing; a run's end that starts
# inside a delete waits and writes nothing; a killed lock holder does not
# hold the lock; the deletion marker. The test program is both processes.
# How long a saved subagent lives: as long as its chat (no count, no age);
# the sweep removes only what has no chat to come back to, per kind of
# owner; and sessions.cleanup_days, off by default, with what it never
# removes.
test-subagent-lifetime: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_lifetime_tests.pas -o$(BUILDDIR)/subagent_lifetime_tests
	@rm -rf $(BUILDDIR)/subagent-lifetime-test-home && mkdir -p $(BUILDDIR)/subagent-lifetime-test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/subagent-lifetime-test-home $(BUILDDIR)/subagent_lifetime_tests

test-subagent-store-lock: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_store_lock_tests.pas -o$(BUILDDIR)/subagent_store_lock_tests
	@rm -rf $(BUILDDIR)/subagent-store-lock-test-home && mkdir -p $(BUILDDIR)/subagent-store-lock-test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/subagent-store-lock-test-home $(BUILDDIR)/subagent_store_lock_tests

# A chat deleted by another process while its subagents are held: a real
# gateway with a stand-in model, the chat deleted by `pasclaw session
# delete`; the running subagent stops at its next step, a same-id chat
# cannot reach what the gateway holds, nothing is written back; and the
# other way round (the gateway deletes, a `pasclaw agent` process holds).
test-subagent-xproc-delete-e2e: $(BIN)
	@python3 -I src/tests/subagent_xproc_delete_e2e.py $(BIN)

# execute_code run as a job its call waits on: a short script answers as
# before; a long one is listed, sent to the background (the call returns at
# once with its output so far, the job finishes and is drained), and Stop
# kills its process tree.
test-execute-code-bg: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/execute_code_bg_tests.pas -o$(BUILDDIR)/execute_code_bg_tests
	@rm -rf $(BUILDDIR)/execute-code-bg-home && mkdir -p $(BUILDDIR)/execute-code-bg-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/execute-code-bg-home $(BUILDDIR)/execute_code_bg_tests

# "Send to background" is offered when the gateway can do it: a command or
# an execute_code script in a container (a stand-in shell backend) is a job
# its call waits on, a call still starting goes when it has started, a
# second press and a finished one get a plain sentence and a reason, and
# the event feed says when a chat's turn starts and stops waiting.
test-bg-send: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/bg_send_tests.pas -o$(BUILDDIR)/bg_send_tests
	@rm -rf $(BUILDDIR)/bg-send-home && mkdir -p $(BUILDDIR)/bg-send-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/bg-send-home $(BUILDDIR)/bg_send_tests
# What a chat's turn waits on, kept right from the event feed and the job
# list, which race (TBgWaitState, shared by the desktop; the web UI's copy
# of the rules is in test-webui-bg-send-e2e).
test-bg-wait-state: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/bg_wait_state_tests.pas -o$(BUILDDIR)/bg_wait_state_tests
	@$(BUILDDIR)/bg_wait_state_tests
# An execute_code script sent to the background keeps calling tools: the
# job's dispatcher (rules, mode, asking, stop, hooks, the record) and a real
# script on both routes and in a stand-in container (the channel's life).
test-bg-script-tools: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/bg_script_tools_tests.pas -o$(BUILDDIR)/bg_script_tools_tests
	@rm -rf $(BUILDDIR)/bg-script-tools-home && mkdir -p $(BUILDDIR)/bg-script-tools-home
	@env PASCLAW_TOOL_ROUTE= PASCLAW_HOME=$(abspath $(BUILDDIR))/bg-script-tools-home \
		$(BUILDDIR)/bg_script_tools_tests $(abspath $(BIN))
# The same through the real gateway: a stand-in model, a stand-in code-mode
# MCP server, a stand-in docker CLI. (The web UI's question card for a
# background script is in test-webui-bg-send-e2e.)
test-bg-script-tools-e2e: $(BIN)
	@python3 -I src/tests/bg_script_tools_e2e.py $(BIN)
# The same through the real gateway and the web UI (headless Chromium, a
# stand-in model, a stand-in docker CLI): the icon button, when it shows,
# what a press does, the quiet notes, keyboard and accessible name.
test-webui-bg-send-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_bg_send_e2e.js $(BIN); \
	else echo "  skip: test-webui-bg-send-e2e needs node"; fi

# The background-work view: listing JSON, history cap, follow-up messages
# (SubagentBg + Gateway.Background, no server). Then the /v1/background
# routes against the real gateway with a scripted model.
test-background-view: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/background_view_tests.pas -o$(BUILDDIR)/background_view_tests
	@rm -rf $(BUILDDIR)/background-view-test-home && mkdir -p $(BUILDDIR)/background-view-test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/background-view-test-home $(BUILDDIR)/background_view_tests
test-background-view-e2e: $(BIN)
	@python3 -I src/tests/background_view_e2e.py $(BIN)

# Subagents on by default: built-in general-purpose agent + '*' tool inheritance.
test-subagent-default: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_default_tests.pas -o$(BUILDDIR)/subagent_default_tests
	@$(BUILDDIR)/subagent_default_tests

# Per-call `model` override on spawn: arg > spec.Model > parent DefaultModel.
test-subagent-model-arg: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/subagent_model_arg_tests.pas -o$(BUILDDIR)/subagent_model_arg_tests
	@$(BUILDDIR)/subagent_model_arg_tests

# PackDirToZip: empty dir -> valid (openable) empty zip, not a 0-byte file;
# non-empty dir round-trips. Pins the cog workspace-handshake artifact fix.
test-zip-pack: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/zip_pack_tests.pas -o$(BUILDDIR)/zip_pack_tests
	@$(BUILDDIR)/zip_pack_tests

# Env-proxy decision: HTTP(S)_PROXY honoured in normal builds; NO_PROXY +
# loopback bypass (ExtractURLHost / HostBypassesProxy).
test-http-proxy: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/http_proxy_tests.pas -o$(BUILDDIR)/http_proxy_tests
	@$(BUILDDIR)/http_proxy_tests

# PasClaw's own HTTP client speaks HTTP/1.1: POST, PUT and GET with Host
# and Content-Length against a local server that answers 426 to HTTP/1.0
# (as api.anthropic.com does), a chunked answer read whole, as a string and
# as a stream.
test-http11: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/http11_client.pas -o$(BUILDDIR)/http11_client
	@python3 -I src/tests/http11_tests.py $(BUILDDIR)/http11_client

# The TLS backends of a Linux FPC build (PasClaw.Net.TLS): openssl3
# (TaurusTLS), openssl10 (Indy's handler on the 1.0.2 pair `make
# openssl-1.0` fetches; skipped without it) and curl, each against a local
# HTTPS server with a CA made for the run -- GET, a streamed POST, a
# redirect, refused without the CA; the default order and the fall-through;
# Indy's own connections through NewTLSClientIOHandler; and memory
# provision's downloads (a whole file saved, a 200 cut off fails and
# leaves no file). Linux only; needs the openssl command.
test-tls-chain: | $(BUILDDIR)
	@if [ "$(UNAME_S)" != Linux ] || [ -n "$(CROSS_TARGET)" ]; then \
		echo "  skip: test-tls-chain is for native Linux builds"; \
	else mkdir -p $(BUILDDIR)/lib && \
		$(TEST_FPC) src/tests/tls_chain_client.pas -o$(BUILDDIR)/tls_chain_client && \
		python3 -I src/tests/tls_chain_tests.py $(BUILDDIR)/tls_chain_client $(BUILDDIR); fi

# Stream reliability: empty-turn retry, idle-timeout, tool-call repair.
# Uses a scripted fake provider; one test sleeps a few seconds to verify
# the idle-timeout watcher.
test-stream-reliability: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/stream_reliability_tests.pas -o$(BUILDDIR)/stream_reliability_tests
	@$(BUILDDIR)/stream_reliability_tests

# MCP server core: JSON-RPC dispatch over a synthetic TToolRegistry.
# Covers tools/list filtering, tools/call dispatch, allowlist, error shapes.
test-mcp-server: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_server_tests.pas -o$(BUILDDIR)/mcp_server_tests
	@$(BUILDDIR)/mcp_server_tests

# ask_agent on the gateway's /mcp, against $(BIN) and a scripted model: on by
# default (gateway, serve, the --mcp-port listener), off with
# --no-mcp-ask-agent or gateway.mcp_ask_agent=false, behind the bearer when
# there is a token; listed with its schema, answered from a full turn (AGENTS.md,
# MEMORY.md, the tool registry), a session saved and continued, an "ask" rule
# nobody can answer refused at once, a turn whose timeout ran out stopped,
# and a standing agent asked by name.
test-mcp-ask-agent-e2e: $(BIN)
	@python3 -I src/tests/mcp_ask_agent_e2e.py $(BIN)

# MCP tools/call result parser: structuredContent + non-text blocks survive
# as ResultJSON so a workflow can chain one tool's output into the next.
test-mcp-result: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_result_tests.pas -o$(BUILDDIR)/mcp_result_tests
	@$(BUILDDIR)/mcp_result_tests

# Tabular re-encoding of MCP tool results: pins the conversions, the escaping
# and -- more importantly -- the refusals, since a half-reshaped result is
# worse than an unconverted one.
# Round-trip of the MCP behaviour flags. Both are written only when turned
# OFF, so a missing key in ToJSON silently re-enables the behaviour on the
# next SaveConfig -- a load-side test cannot see it.
test-config-mcp-flags: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/config_mcp_flags_tests.pas -o$(BUILDDIR)/config_mcp_flags_tests
	@$(BUILDDIR)/config_mcp_flags_tests

test-mcp-compact: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_compact_tests.pas -o$(BUILDDIR)/mcp_compact_tests
	@$(BUILDDIR)/mcp_compact_tests

# The MCP client against MCP 2026-07-28 and the revisions before it: version
# negotiation and legacy fallback, multi round-trip elicitation, the tasks
# extension, legacy elicitation/create, Streamable HTTP headers, the OAuth
# checks. The real clients run against a scripted fake server
# (src/tests/fake_mcp_server.py) and against `pasclaw mcp stdio`.
# Signing in to an OAuth MCP server without a terminal: a fake shaped like a
# Supabase-hosted server (Pulado) wants a token; the gateway lists it as
# needing a sign-in (GET /v1/mcp, /v1/needs-you), the chat's system text names
# it and mcp_sign_in hands out the link, a browser following it signs in and
# the server connects with its tools -- no restart; POST /v1/mcp/auth and a
# pasted redirect address do the same for the web UI.
test-mcp-signin-e2e: $(BIN)
	@python3 -I src/tests/mcp_signin_e2e.py $(BIN)

# The same from the web UI's MCP tab (Add server opens the login page in a
# tab; Sign in on a waiting server) and the web desktop's Needs you, in
# Chromium. Needs node with Playwright; skips without them.
test-webui-mcp-signin-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_mcp_signin_e2e.js $(BIN); \
	else echo "  skip: test-webui-mcp-signin-e2e needs node"; fi

# An MCP server added, changed, turned off or removed while the gateway
# runs -- by PUT /v1/config and by `pasclaw mcp add/remove` writing
# config.json -- takes effect with no restart; a call running across an
# edit finishes on the old connection (an HTTP and a stdio server).
test-mcp-live-apply-e2e: $(BIN)
	@python3 src/tests/mcp_live_apply_e2e.py $(BIN)

test-mcp-client: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_client_tests.pas -o$(BUILDDIR)/mcp_client_tests
	@D=$$(mktemp -d) ; trap "rm -rf $$D" EXIT ; mkdir -p $$D/home ; \
	  PASCLAW_HOME=$$D/home NO_COLOR=1 FAKE_MCP=src/tests/fake_mcp_server.py \
	  MCP_TEST_DIR=$$D PASCLAW_BIN=$(BIN) $(BUILDDIR)/mcp_client_tests

# The same, where people see it: `mcp test`, the gateway's /v1/mcp, interop
# with the gateway's own /mcp, the REPL answering a form at the keyboard and
# a one-shot run declining with the URL handed to the model; then
# `pasclaw mcp auth` against a fake authorization server (RFC 9207 iss,
# native DCR, issuer-bound client reuse, Client ID Metadata Documents).
test-mcp-client-e2e: $(BIN)
	@python3 -I src/tests/mcp_client_e2e.py $(BIN)
	@python3 -I src/tests/mcp_oauth_e2e.py $(BIN)

# The gateway's /v1/mcp/rpc (and /mcp) passes another MCP server's tools/call
# result on whole -- every block kind, structuredContent, isError -- with a
# 5 MB image left out and a note; without --mcp-allow-write its refusal says
# why (error.data.reason). Then the web UI MCP tab's Try draws those results
# the way a chat's tool card does, and shows the refusal as what to do.
.PHONY: test-mcp-rpc-blocks-e2e test-webui-mcp-try-e2e
.PHONY: test-suggest test-suggest-clients test-suggest-terminal-e2e test-suggest-e2e test-webui-suggest-e2e test-desktop-suggest-e2e
test-mcp-rpc-blocks-e2e: $(BIN)
	@python3 -I src/tests/mcp_rpc_blocks_e2e.py $(BIN)
test-webui-mcp-try-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_mcp_try_e2e.js $(BIN); \
	else echo "  skip: test-webui-mcp-try-e2e needs node"; fi

# Workflow engine: schema parse/validate + topo execution with an injectable
# tool caller (no live MCP needed) + dotted/[i] selector evaluation.
test-workflow: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/workflow_tests.pas -o$(BUILDDIR)/workflow_tests
	@rm -rf $(BUILDDIR)/workflow-test-home
	@PASCLAW_HOME=$(BUILDDIR)/workflow-test-home $(BUILDDIR)/workflow_tests
	@# Gates, wf_<name> tools (registry + MCP tools/list, no restart), approval.
	$(TEST_FPC) src/tests/workflow_gate_tests.pas -o$(BUILDDIR)/workflow_gate_tests
	@rm -rf $(BUILDDIR)/workflow-gate-home
	@PASCLAW_HOME=$(BUILDDIR)/workflow-gate-home $(BUILDDIR)/workflow_gate_tests

# UI steps in workflows: the wait_for / expect sugar against a caller that
# plays the desktop (appears, times out, gone; expect passes and fails with
# its message; one workflow replayed with two sets of inputs), and the typed
# args ui_click / ui_type forward. Then the same through the real gateway
# and a fake desktop on the event feed.
test-workflow-ui: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/workflow_ui_steps_tests.pas -o$(BUILDDIR)/workflow_ui_steps_tests
	@$(BUILDDIR)/workflow_ui_steps_tests

test-workflow-ui-e2e: $(BIN)
	@python3 -I src/tests/workflow_ui_steps_e2e.py $(BIN)

# Workflow export: the Python / Object Pascal generators (escaping, every node
# kind, a loop, inputs, no secrets) and the portable workflow file's import;
# then, against $(BIN), the exports RUN (python3 + the mcp SDK in a venv, fpc
# against this build's units) and a workflow file travels to a fresh gateway.
test-workflow-export: $(BIN)
	@python3 scripts/gen-workflow-export-inc.py --check
	$(TEST_FPC) src/tests/workflow_export_tests.pas -o$(BUILDDIR)/workflow_export_tests
	@rm -rf $(BUILDDIR)/workflow-export-home
	@PASCLAW_HOME=$(BUILDDIR)/workflow-export-home $(BUILDDIR)/workflow_export_tests
	@python3 -I src/tests/workflow_export_e2e.py $(BIN)

# A workflow made into an app (pasclaw workflow app), offline: what each kind
# writes (html: one field per input, calling the app action `workflow`;
# python: workflow.py + main.py, whose permissions name the hosts and the
# key NAMES; fpc / delphi: the Pascal export, inputs.json, build scripts
# naming PASCLAW_SRC), no secret in any file, a free project name when the
# name is taken, the app action's refusals and its bounded run. The python
# app's files are compiled with python3 -m py_compile.
test-workflow-app: $(BIN)
	@python3 scripts/gen-workflow-export-inc.py --check
	$(TEST_FPC) src/tests/workflow_app_tests.pas -o$(BUILDDIR)/workflow_app_tests
	@rm -rf $(BUILDDIR)/workflow-app-test-home
	@PASCLAW_HOME=$(BUILDDIR)/workflow-app-test-home $(BUILDDIR)/workflow_app_tests
	@python3 -m py_compile $(BUILDDIR)/workflow-app-test-home/pyapp/main.py \
	  $(BUILDDIR)/workflow-app-test-home/pyapp/workflow.py && echo "  ok: main.py and workflow.py compile"
	@python3 -m py_compile src/pkg/workflow/workflow_app_main.py

# A workflow made into an app, live, against $(BIN) and a fake
# OpenAI-compatible provider: POST /v1/workflows/<id>/app (a free name,
# its refusals, the desktop's project events); the html app's `workflow`
# action runs the app's own workflow -- never one the body names -- and an
# edit to the workflow changes the app with no re-export; a python app made
# by `pasclaw workflow app`, started by the gateway with its key from .env,
# serves the form and runs the workflow over HTTP; an fpc app builds
# against this tree and runs with its inputs.json (skipped without fpc).
test-workflow-app-e2e: $(BIN)
	@python3 -I src/tests/workflow_app_e2e.py $(BIN)

# The same in headless Chromium: the Workflow tab's Make app makes the html
# app and links to the desktop, which opens it; its form runs the workflow
# through the desktop's broker and shows the output. Needs node with
# Playwright; skips without them.
test-webui-workflow-app-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_workflow_app_e2e.js $(BIN); \
	else echo "  skip: test-webui-workflow-app-e2e needs node"; fi

# Checkpoints + /undo: file-edit rollback hooked into fs_write /
# fs_edit_hashline. Pure on-disk snapshots; no model, no agent loop.
test-checkpoints: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/checkpoints_tests.pas -o$(BUILDDIR)/checkpoints_tests
	@$(BUILDDIR)/checkpoints_tests

# Distilled-memory Phase 1: transcript -> normalised TFact[] via a
# scripted provider (no model, no DB). Pins the parse/normalise/dedup
# contract of PasClaw.Memory.Distill.
test-memory-distill: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_distill_tests.pas -o$(BUILDDIR)/memory_distill_tests
	@$(BUILDDIR)/memory_distill_tests

# Distilled-memory Phase 2: SQLite fact store. Real temp DB; pins the
# add / active-excludes-expired / supersede / delete / durability contract
# of PasClaw.Memory.Facts.
# The dependency-free embedding tier, plus the embedder-identity contract
# that keeps two embedding spaces from being compared as if they were one.
# The PasClaw Browser's FPC-compilable layer: the bridge contract, the six
# page tools against a fake bridge, the page-context and confirm hooks, and
# the per-tab session round-trip. The FMX form itself needs Delphi; this is
# everything under it. -Fubrowser: the units live beside the form, not in
# src/pkg, because they are the browser app's and nothing else uses them.
# browser-desktop/, not browser/: browser/ is the container2wasm build.
test-browser-tools: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) -Fubrowser-desktop src/tests/browser_tools_tests.pas -o$(BUILDDIR)/browser_tools_tests
	@$(BUILDDIR)/browser_tools_tests

# TWebBrowser.WindowsEngine must be assigned before Parent -- the engine is
# chosen when Parent creates the handle. Both orders compile; only one runs
# on Edge. This is the desktop's own scar, applied to the browser's units.
lint-browser-shape:
	@python3 scripts/check-browser-shape.py browser-desktop/*.pas

test-memory-static-embed: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_static_embed_tests.pas -o$(BUILDDIR)/memory_static_embed_tests
	@$(BUILDDIR)/memory_static_embed_tests

test-memory-facts: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_facts_tests.pas -o$(BUILDDIR)/memory_facts_tests
	@$(BUILDDIR)/memory_facts_tests

# Distilled-memory Phase 3: per-turn auto-distill windowing
# (BuildRecentTranscript). Pure logic; the thread/store glue is covered
# by the distill + facts suites.
test-memory-autodistill: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/memory_autodistill_tests.pas -o$(BUILDDIR)/memory_autodistill_tests
	@$(BUILDDIR)/memory_autodistill_tests

# JSON-aware condenser: pure string-in / string-out, no model. Pins
# the collapse-arrays / ellipsize-strings contract that
# PasClaw.Condense.JSON applies to tool output before it reaches the
# byte-budget truncate stage.
test-condense-json: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/condense_json_tests.pas -o$(BUILDDIR)/condense_json_tests
	@$(BUILDDIR)/condense_json_tests

# Promptware defense: injection-pattern scan at the three indirect-
# input chokepoints (tool output / recalled memory / skill
# descriptions). Pure string scan, no model.
test-promptware: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/promptware_tests.pas -o$(BUILDDIR)/promptware_tests
	@$(BUILDDIR)/promptware_tests

# Task-aware orientation: MEMORY.md section slicing/scoring against a
# task hint (PasClaw.Agent.Orient). Pure string functions, no model.
test-orient: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/orient_tests.pas -o$(BUILDDIR)/orient_tests
	@$(BUILDDIR)/orient_tests

# Code-driven component config surface (TPasClawAgent.Config / LoadConfigFromDisk).
# Compiles into its own clean unit dir: TPasClawAgent pulls in the
# PasClaw.Agent <-> PasClaw.Agent.Subagent circular-interface pair, which only
# resolves from scratch -- mixing with the main binary's cached .ppu in
# build/lib makes FPC half-recompile and hit the cycle.
test-component-config: $(BIN) | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) \
	  src/tests/component_config_tests.pas -o$(BUILDDIR)/component_config_tests
	@$(BUILDDIR)/component_config_tests

# Auto-router application helper (centralised across CLI/TUI/gateway/component).
test-autoroute-apply: $(BIN) | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) \
	  src/tests/autoroute_apply_tests.pas -o$(BUILDDIR)/autoroute_apply_tests
	@$(BUILDDIR)/autoroute_apply_tests

# Per-fallback model override (config round-trip + lockstep ResolveFallbacks).
test-fallback-models: $(BIN) | $(BUILDDIR) $(INDY_DIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) \
	  src/tests/fallback_models_tests.pas -o$(BUILDDIR)/fallback_models_tests
	@$(BUILDDIR)/fallback_models_tests

# Orient launch-preamble section (opt-in "announce a plan before tools").
test-orient-preamble: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/orient_preamble_tests.pas -o$(BUILDDIR)/orient_preamble_tests
	@$(BUILDDIR)/orient_preamble_tests

# Reversible condensation (CCR): when JSON/shell condensers shrink output,
# stash the original under a tool_output_get handle. PasClaw.Tools.OutputCache.
test-condense-reversible: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/condense_reversible_tests.pas -o$(BUILDDIR)/condense_reversible_tests
	@$(BUILDDIR)/condense_reversible_tests

# Heartbeat daemon: proactive periodic wake-up. Scripted provider fakes the model.
test-heartbeat: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/heartbeat_tests.pas -o$(BUILDDIR)/heartbeat_tests
	@$(BUILDDIR)/heartbeat_tests

# Shell backend abstraction (PasClaw.Shell.Backend + local impl + recording mock).
# Docker is exercised by a separate harness that requires Docker on the box.
test-shell-backend: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_backend_tests.pas -o$(BUILDDIR)/shell_backend_tests
	@PASCLAW_HOME=$(BUILDDIR)/shell-backend-test-home $(BUILDDIR)/shell_backend_tests

# Env-var injection into spawned children (RunOneShotWithEnv / Spawn ExtraEnv).
test-env-inject: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/env_inject_tests.pas -o$(BUILDDIR)/env_inject_tests
	@$(BUILDDIR)/env_inject_tests

# RunArgvCapture TimeoutMs cap -- proves a wedged child (e.g. a hung
# `docker info`) is killed at the deadline instead of hanging the caller.
test-run-timeout: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/run_timeout_tests.pas -o$(BUILDDIR)/run_timeout_tests
	@$(BUILDDIR)/run_timeout_tests

test-delphi-build: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/delphi_build_tests.pas -o$(BUILDDIR)/delphi_build_tests
	@$(BUILDDIR)/delphi_build_tests

# Delphi warning gate. Save relay results (the result zip, its build.log,
# or the get_job JSON as job.json) under DELPHI_RESULTS, then check them
# against delphi-warnings-baseline.txt: exit 1 on any new warning or a
# higher count. The relay can't run in CI, so this is run by hand by
# whoever builds with Delphi; see docs/contributing.md.
DELPHI_RESULTS ?= build/delphi-results
delphi-warnings-check:
	@python3 -I scripts/delphi-warnings.py --check delphi-warnings-baseline.txt $(DELPHI_RESULTS)

# Parser + gate logic of scripts/delphi-warnings.py, on saved sample logs.
test-delphi-warnings:
	@python3 -I src/tests/delphi_warnings_test.py

# Shell output decode (PasClaw.Platform.DecodeShellOutputBytes) -- the OEM
# codepage fix for cmd.exe stdout. Exercises the explicit-codepage path so
# tests pin Windows behaviour without needing Windows itself.
test-shell-output-decode: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/shell_output_decode_tests.pas -o$(BUILDDIR)/shell_output_decode_tests
	@$(BUILDDIR)/shell_output_decode_tests

# Goals runner: the auto-continue Ralph loop. Scripted fake provider
# returns MET / CONTINUE / FAILED verdicts; pins parser + budget +
# abort + judge-outage semantics. No real model.
test-goals-runner: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/goals_runner_tests.pas -o$(BUILDDIR)/goals_runner_tests
	@$(BUILDDIR)/goals_runner_tests

# MCP hub projection: transport routing for pasclaw.dev catalog entries
# (http / sse / streamable-http / stdio). Pure JSON-in / record-out;
# no network. Pins the regression that "10 entries skipped -- non-HTTP
# transports not supported yet" actually meant "SSE-tagged HTTP
# endpoints our client already speaks were being dropped".
test-mcp-hub-projection: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/mcp_hub_projection_tests.pas -o$(BUILDDIR)/mcp_hub_projection_tests
	@$(BUILDDIR)/mcp_hub_projection_tests

test-session-search: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_search_tests.pas -o$(BUILDDIR)/session_search_tests
	@PASCLAW_HOME=$(BUILDDIR)/session-search-test-home $(BUILDDIR)/session_search_tests

# The pin on a chat session ("<id>.pin" beside the session file): set, kept
# on a second pin, cleared; the list order untouched; a stale handle's save
# (rename, compaction) does not undo it; pinning never writes the session
# file; an older file's meta.pinned_at is moved over; the stats reset,
# export and import keep it; maintenance removes no session.
test-session-pin: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_pin_tests.pas -o$(BUILDDIR)/session_pin_tests
	@rm -rf $(BUILDDIR)/session-pin-test-home
	@PASCLAW_HOME=$(BUILDDIR)/session-pin-test-home $(BUILDDIR)/session_pin_tests

# The pin under load: one writer appending and saving, against pins and
# unpins from two threads and a second process. No message may be lost and
# the last pin call decides.
test-session-pin-race: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_pin_race_tests.pas -o$(BUILDDIR)/session_pin_race_tests
	@rm -rf $(BUILDDIR)/session-pin-race-test-home
	@PASCLAW_HOME=$(BUILDDIR)/session-pin-race-test-home $(BUILDDIR)/session_pin_race_tests

# Session import/export: ChatGPT conversations.json (mapping-tree walk),
# Claude Code .jsonl, native round-trip, Markdown export.
test-session-port: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/session_port_tests.pas -o$(BUILDDIR)/session_port_tests
	@PASCLAW_HOME=$(BUILDDIR)/session-port-test-home $(BUILDDIR)/session_port_tests

# Knowledgebase — pure helpers (chunker, extension filter, binary sniff,
# HTML strip). The SQLite paths are covered by `kb status` in smoke.
test-kb-index: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/kb_index_tests.pas -o$(BUILDDIR)/kb_index_tests
	@$(BUILDDIR)/kb_index_tests

# PDF text extraction: builds a minimal uncompressed PDF in a temp file,
# runs it through PasClaw.KB.PDF.ExtractPDFText, and asserts the Tj
# content + Err strings on missing-file / non-PDF / empty-text cases.
# The Flate / /ToUnicode paths are covered by real-world PDFs in smoke.
test-kb-pdf: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/kb_pdf_extract_tests.pas -o$(BUILDDIR)/kb_pdf_extract_tests
	@$(BUILDDIR)/kb_pdf_extract_tests

# AGENTS.md project rules ingest: FindProjectAgentsMd walks up to git
# root, BuildProjectRulesSection injects/truncates, plus Cmd.Init's
# digest builder + markdown unfence helpers. Temp-dir fixtures, no
# network.
test-agents-md: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/agents_md_tests.pas -o$(BUILDDIR)/agents_md_tests
	@$(BUILDDIR)/agents_md_tests

# Checkpoints zpaq backend: round-trip Append/List/Extract via the
# vendored Free Pascal libzpaq port. When vendor/zpaq is missing the
# test prints "skipped" and exits 0 -- run `make get-zpaq` first to
# enable the assertions.
test-checkpoints-zpaq: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/checkpoints_zpaq_tests.pas -o$(BUILDDIR)/checkpoints_zpaq_tests
	@$(BUILDDIR)/checkpoints_zpaq_tests

# `pasclaw build` workspace.zip handshake: round-trips PackDirToZip +
# ExtractZipToDir over text + binary + nested + exclusion-denylist
# cases. The agent-loop / provider half of `pasclaw build` is covered
# by the smoke target on a temp PASCLAW_HOME with a real provider.
test-build-roundtrip: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/build_workspace_roundtrip_tests.pas -o$(BUILDDIR)/build_workspace_roundtrip_tests
	@$(BUILDDIR)/build_workspace_roundtrip_tests

# End-to-end undo/redo via the zpaq backend: spins a temp PASCLAW_HOME,
# drives BeginTurn / SnapshotBeforeWrite / UndoTurns / RedoTurns, and
# asserts the file contents and redo-stack semantics across the
# happy path + the "new-write invalidates redo" branch.
test-checkpoints-redo: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/checkpoints_redo_tests.pas -o$(BUILDDIR)/checkpoints_redo_tests
	@$(BUILDDIR)/checkpoints_redo_tests

# fs_grep ripgrep-tier1-4 optimisations: defer ComputeFileHash until first
# match (tier 1), skip blocked dir names like .git/node_modules/target
# (tier 2), skip binary files by NUL-byte sniff in the first kilobyte
# (tier 3), and skip files larger than max_file_bytes (default 10 MiB,
# tier 4). Pure-Pascal: spins temp-dir fixtures, calls Tool_FSGrep
# through the registered handler, asserts on observable output.
test-fs-grep-tier1-4: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/fs_grep_tier1_4_tests.pas -o$(BUILDDIR)/fs_grep_tier1_4_tests
	@$(BUILDDIR)/fs_grep_tier1_4_tests

# Verb_noun file-tool rename + hidden aliases + append_file + edit_file
# string-replacement mode.
test-code-outline: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/code_outline_tests.pas -o$(BUILDDIR)/code_outline_tests
	@$(BUILDDIR)/code_outline_tests

test-fs-tool-naming: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/fs_tool_naming_tests.pas -o$(BUILDDIR)/fs_tool_naming_tests
	@$(BUILDDIR)/fs_tool_naming_tests

# Workspace-relative path resolution: fs tools resolve relative paths against
# the configured workspace, not the launch CWD.
test-workspace-paths: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/workspace_paths_tests.pas -o$(BUILDDIR)/workspace_paths_tests
	@$(BUILDDIR)/workspace_paths_tests

# GuardFall regression: ShellAllowed blocks the Adversa AI bash-obfuscation
# bypass classes (quote removal, $IFS, command substitution, decode-and-run
# pipelines, rm-equivalent flags) without refusing ordinary dev commands.
test-guardfall: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/guardfall_tests.pas -o$(BUILDDIR)/guardfall_tests
	@$(BUILDDIR)/guardfall_tests

# Progress ledger: goal anchor + todo checklist fold, nothing-written nudge,
# max-iter resume summary (A1/A2).
test-progress-ledger: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/progress_ledger_tests.pas -o$(BUILDDIR)/progress_ledger_tests
	@$(BUILDDIR)/progress_ledger_tests

# PasClaw.Tools.ReadTrack + the loop: a repeat read of unchanged lines the
# turn already showed (a read, its own write, an edit's snippet) gets a note;
# the live history keeps reads and written content whole for the turn while
# the saved history stubs and elides them; the read-streak note once per
# turn; sandbox.protected_paths refusing the file tools.
# Guided runs (docs/guided-runs.md): the guide config and its warnings,
# each detector, the finish gate, the verdict parser and the review's diff,
# and the tool loop with the guide on against a scripted fake model (a gate
# nudge, a fresh-context review that fails, one repair; a refuse rule; a
# repeat_failure note; the guide off).
test-guide: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/guide-test-home
	$(TEST_FPC) src/tests/guide_tests.pas -o$(BUILDDIR)/guide_tests
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/guide-test-home $(BUILDDIR)/guide_tests

# $(BIN): the same against the real gateway and `pasclaw agent` with a fake
# OpenAI-compatible provider (ports 18780-18789): a rule fires on a scripted
# failing tool result, the finish gate nudges once when no test ran after
# the edit, the self-review runs as a fresh request and its fail brings one
# repair; /v1/chat and /v1/stats report it all.
test-guide-e2e: $(BIN)
	@python3 -I src/tests/guide_e2e.py $(BIN)

# The bench/guided harness end to end with a fake relay answerer (no
# model): one task, the guided condition, a real gateway + relay file
# worker, the hidden tests and the result JSON. Plumbing, not results.
test-bench-guided-harness: $(BIN)
	@python3 -I bench/guided/selftest.py $(BIN)

test-readtrack: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/readtrack_tests.pas -o$(BUILDDIR)/readtrack_tests
	@$(BUILDDIR)/readtrack_tests

# $(BIN): the same three against the real `pasclaw agent` and a fake
# provider, read from the requests the provider receives.
test-readtrack-e2e: $(BIN)
	@python3 -I src/tests/readtrack_e2e.py $(BIN)

# Computer use (docs/computer-use.md): screen_capture / screen_click / ...
# on the REAL screen. Against a stand-in screen: the tools are absent
# when computer_use.enabled is off, read-only refuses everything that
# acts, each hard floor refuses under an "allow" rule, the pause when the
# person takes over and the resume, the operator's question, coordinates,
# and the screenshot reaching the model as an image. Then the real Linux
# backend: its environment cases, and a round trip (capture, click, type,
# keys, takeover) on an Xvfb the script starts and stops -- skipped, with
# the reason, where Xvfb, xdotool, xterm or import/scrot is not installed.
test-computer-use: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/computer-use-test-home
	$(TEST_FPC) src/tests/computer_use_tests.pas -o$(BUILDDIR)/computer_use_tests
	@PASCLAW_HOME=$(BUILDDIR)/computer-use-test-home $(BUILDDIR)/computer_use_tests 2>/dev/null
	@sh src/tests/computer_use_x11_test.sh $(BUILDDIR)/computer_use_tests $(BUILDDIR)/computer-use-test-home/x11
	@rm -rf $(BUILDDIR)/computer-use-client-test-home
	$(TEST_FPC) src/tests/computer_use_client_tests.pas -o$(BUILDDIR)/computer_use_client_tests
	@PASCLAW_HOME=$(BUILDDIR)/computer-use-client-test-home $(BUILDDIR)/computer_use_client_tests 2>/dev/null

# What the person sees of the agent on the screen it works, as plain rules
# (PasClaw.ComputerUse.Overlay; the Win32 drawing is PasClaw.Client.Overlay):
# screen_point's marks and their expiry, the pointer's glide, the corner
# stop on several monitors, the person's input told from PasClaw's own,
# the quiet time, the note to the model, the pointer's picture, the
# preview of a risky click, and the request on the wire. No screen needed.
# OVERLAY_PNG=<dir> also writes the pointer's looks as a PNG there.
test-computer-use-overlay: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/computer_use_overlay_tests.pas -o$(BUILDDIR)/computer_use_overlay_tests
	@$(BUILDDIR)/computer_use_overlay_tests $(if $(OVERLAY_PNG),--png $(OVERLAY_PNG))

# Computer use on a CLIENT's computer, end to end: the real gateway, a
# scripted model, and PasClaw.Client.Computer -- the unit Studio runs for
# "Let PasClaw use this computer" -- in a stand-in program working an Xvfb
# the script starts (needs Xvfb, xdotool, xterm and ImageMagick's import;
# skips without them). The tools come and go with the client; a screenshot
# of the client's screen reaches the model as an image; a click through it
# lands on the client's pointer; typing reaches an xterm there; the person
# at the client is asked, and a no refuses; a click on a window titled like
# Studio's is refused there; look only offers two tools.
test-computer-use-client-e2e: $(BIN) | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/computer_client_e2e_client.pas -o$(BUILDDIR)/computer_client_e2e_client
	@python3 src/tests/computer_client_e2e.py $(BIN) $(BUILDDIR)/computer_client_e2e_client

# Computer use on the real WINDOWS backend, run under Wine on an Xvfb the
# script starts and stops: capture (size and colours), the window list,
# click, double click, typing read back from an edit control, keys as a
# keyboard sends them (scan codes, the extended flag), the wheel, raise,
# the hard floors (alt+f4, a password box, a PasClaw-titled window) and a
# takeover by another process. The exe is built with Delphi (Win64) from
# src/tests/computer_use_win_tests.dproj; point CU_WIN_EXE at it. Skipped,
# with the reason, without the exe, wine or Xvfb.
CU_WIN_EXE ?= build/delphi/Win64/Release/computer_use_win_tests.exe
test-computer-use-win: | $(BUILDDIR)
	@sh src/tests/computer_use_win_test.sh $(CU_WIN_EXE) $(BUILDDIR)/computer-use-win-test

# The process runner's limits on the real WINDOWS code path (the Delphi
# build's CreateProcessW runner), run under Wine: output over the 1 MiB cap
# (the command finishes with its own exit code, the output is cut and says
# so), output that never ends (stopped, exit 124), and a command that reads
# stdin (end-of-file at once) -- through RunOneShot, RunOneShotWithEnv and
# RunArgvCapture. The exe is built with Delphi (Win64) from
# src/tests/run_limits_win_tests.dproj; point RUN_LIMITS_WIN_EXE at it.
# Skipped, with the reason, without the exe or wine.
RUN_LIMITS_WIN_EXE ?= build/delphi/Win64/Release/run_limits_win_tests.exe
test-run-limits-win: | $(BUILDDIR)
	@sh src/tests/run_limits_win_test.sh $(RUN_LIMITS_WIN_EXE) $(BUILDDIR)/run-limits-win-test

# A recorded team run, replayed through the real gateway (bench/teamboard):
# the duo team's answers from a live run sent the instant each job arrives,
# so the wall clock is the harness's -- handoff waits, calls, request bytes.
# Not part of `make test` (spawns `pasclaw serve` on port 8300); run when
# touching the team tick, the board's notices or the task tool.
bench-teamboard: $(BIN)
	@python3 bench/teamboard/replay.py --bin $(BIN)
	@python3 bench/teamboard/replay.py --bin $(BIN) --answers bench/teamboard/security-notes.json

# Deterministic agent-loop harness bench (bench/agentloop) -- pure FPC, no
# external runtime. Spawns the built binary, plays the scripted model over
# the relay, asserts on what the loop did. Not part of `make test` (binds a
# port + spawns a server); run when touching ToolLoop / Stream.Reliability /
# the gateway loop paths.
bench-codenav: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) bench/codenav/codenav_bench.pas -o$(BUILDDIR)/codenav_bench
	@$(BUILDDIR)/codenav_bench

bench-agentloop: $(BIN)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) bench/agentloop/agentloop_bench.pas -o$(BUILDDIR)/agentloop_bench
	@$(BUILDDIR)/agentloop_bench

# Logger level suppression: pins the contract PasClaw.dpr's
# IsQuietInvocation branch depends on (SetLogLevel(llError) drops
# Debug/Info/Warn while keeping Error). Without this regression
# test, a future Emit refactor that moves the level gate could
# silently re-enable [info] noise under `pasclaw agent --quiet`.
test-logger-level-quiet: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/logger_level_quiet_tests.pas -o$(BUILDDIR)/logger_level_quiet_tests
	@$(BUILDDIR)/logger_level_quiet_tests

# Gateway bearer-token middleware: pins the decision function the
# inbound /v1/* gate calls. No Indy server, no provider stack --
# tests exercise PasClaw.Gateway.Auth's helpers directly, so the
# contract (unauthenticated when empty, exempt routes, header
# beats query, constant-time compare, case-insensitive Bearer)
# is locked in even if OnCommandGet's wiring is refactored.
test-gateway-token: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/gateway_token_tests.pas -o$(BUILDDIR)/gateway_token_tests
	@$(BUILDDIR)/gateway_token_tests
	@PASCLAW_GATEWAY_TOKEN=sk-pasclaw-env-test-aaaaaaaa $(BUILDDIR)/gateway_token_tests --env-mode
	@OPENCLAW_GATEWAY_TOKEN=sk-openclaw-env-test-bbbbbb $(BUILDDIR)/gateway_token_tests --env-mode

# The token-less gateway's browser guard, through live HTTP: a page from
# another site (Origin) and a DNS-rebound name (Host) are refused; local
# clients, IP addresses, iframes and proxies are not; an unset
# ${PASCLAW_GATEWAY_TOKEN} marker is no token; an app frame's own module or
# fetch (Origin null) is let through, with Access-Control-Allow-Origin, under
# the keyed URL GET /v1/apps hands the UI -- on the apps port too -- and
# nowhere else. Starts two gateways on spare ports and stops them.
test-gateway-local-only: $(BIN) | $(BUILDDIR)
	@sh src/tests/gateway_local_only_test.sh $(BIN) $(BUILDDIR)/gateway-local-only

# A listener that cannot be had -- the port in use, or no TCP/IP at all (a
# Windows XP live CD) -- is a one-line error naming address, port and flag,
# and exit code 1: for the main port, --mcp-port and --apps-port.
# A Settings save (PUT /v1/config) keeps ${VAR} markers in config.json --
# a key named by a marker is not written to the file in plain text -- and
# applies the provider change live with the markers resolved.
test-config-save-env-markers: $(BIN)
	@python3 src/tests/config_save_env_markers_e2e.py $(BIN)

# GET /v1/providers/<name>/models: one provider's models for the Settings
# tab's pickers -- live, then cached, ?refresh=1, a saved-not-restarted
# provider, a stale list when a refresh fails, no keys in the answer.
test-provider-models-e2e: $(BIN)
	@python3 src/tests/provider_models_e2e.py $(BIN)

# The Settings tab's model pickers in a browser: each model field lists its
# own provider's models, typing filters, any id can be typed, keyboard,
# Refresh, what Save sends, light theme, phone width.
test-webui-model-picker-e2e: $(BIN)
	@if command -v node >/dev/null 2>&1; then node src/tests/webui_model_picker_e2e.js $(BIN); \
	else echo "  skip: test-webui-model-picker-e2e needs node"; fi

test-gateway-listen-fail: $(BIN)
	@python3 src/tests/gateway_listen_fail_test.py $(BIN)

# The gateway and the processes its turns start (Linux /proc): no socket
# or other descriptor of the gateway's reaches a command (shell_exec,
# shell_background); shell_processes lists and stops the agent's own
# processes, a `(cmd &)` one included, and pkill is refused with a pointer
# to it; SIGTERM, SIGHUP (not under nohup) and a SIGTERM its parent had
# blocked stop the gateway with exit 0, the run file gone and the agent's
# processes stopped; a turn still waiting on its model does not hold the
# stop past the grace; a new gateway listens on the same port at once.
test-gateway-process-e2e: $(BIN)
	@python3 -I src/tests/gateway_process_e2e.py $(BIN)

# The Agent Client Protocol (`pasclaw acp`, PasClaw.ACP). acp_tests pins the
# protocol layer with a scripted host; acp_e2e_test.py drives the real binary
# over stdio against a fake OpenAI-compatible model.
test-acp: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/acp_tests.pas -o$(BUILDDIR)/acp_tests
	@$(BUILDDIR)/acp_tests

# FPC alone keeps a unit whose source was rewritten with its unit's timestamp;
# after scripts/sweep-stale-units.sh the edit is built.
test-stale-units:
	@sh scripts/test-sweep-stale-units.sh $(FPC)

# Token streaming below the editor: the incremental SSE parser, the
# OpenAI-compatible stream put back together, the loop's OnTextDelta.
# The thinking level: every provider's request for the default level
# against what main sent (thinking_default_golden.txt), each level's
# parameters, the thinking blocks handed back, the loop's per-round thinking.
test-thinking: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib $(BUILDDIR)/thinking-test-home
	$(TEST_FPC) -Fisrc/tests src/tests/thinking_tests.pas -o$(BUILDDIR)/thinking_tests
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/thinking-test-home $(BUILDDIR)/thinking_tests src/tests/thinking_default_golden.txt
	@rm -rf $(BUILDDIR)/thinking-test-home

# The same through a real gateway and stand-in models: the stream's
# per-round thinking, the saved conversation, the live config key.
test-thinking-e2e: $(BIN)
	@python3 src/tests/thinking_e2e.py $(BIN)

# Long model calls, the cached prefix and an attached turn's progress,
# against the real binary and a stand-in Anthropic API: `pasclaw agent`
# streams every call over HTTP/1.1 and asks again when a stream is cut off
# (not on a 400); through the gateway, three attached turns keep the system
# prompt, the tools and the history byte-stable with cache_control on the
# last stable blocks and the call note (clock, listing, ledger) after them;
# the attached terminal shows a thinking line per round and the token line.
test-provider-long-calls-e2e: $(BIN)
	@python3 -I src/tests/provider_long_calls_e2e.py $(BIN)

test-streaming: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/streaming_tests.pas -o$(BUILDDIR)/streaming_tests
	@$(BUILDDIR)/streaming_tests

test-acp-e2e: $(BIN) | $(BUILDDIR)
	@python3 src/tests/acp_e2e_test.py $(BIN) $(BUILDDIR)/acp-e2e

# /v1/fs operator-browse secret gate: config.json (and .env / TLS keys)
# must never list or read through HandleFSList/HandleFSRead. PASCLAW_CONFIG
# points at a non-config.json name so the exact-resolved-path branch runs.
test-fs-secret-gate: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/fs_secret_gate_tests.pas -o$(BUILDDIR)/fs_secret_gate_tests
	@PASCLAW_CONFIG=$(BUILDDIR)/fs-gate-test.cfg $(BUILDDIR)/fs_secret_gate_tests

# POST /v1/uploads' saving half (SaveChatUpload, SafeUploadName,
# SafeUploadFolder): a chat attachment that is not text goes into the
# workspace at uploads/<chat>/<name>. Names and chat ids are one plain path
# segment (no separators, no '..', no dotfiles, no device names), the file is
# the body byte for byte, nothing is overwritten (name-2.ext), empty / unnamed
# / over-cap bodies are refused, and on Unix a symlinked uploads/ or a
# dangling link at the target name cannot carry the file out of the workspace.
test-chat-uploads: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	@rm -rf $(BUILDDIR)/chat-uploads-test-home && mkdir -p $(BUILDDIR)/chat-uploads-test-home
	$(TEST_FPC) src/tests/chat_uploads_tests.pas -o$(BUILDDIR)/chat_uploads_tests
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/chat-uploads-test-home $(BUILDDIR)/chat_uploads_tests

# The chat composers' attachment logic lives once, in
# src/pkg/gateway/chat-attach.js, and scripts/gen-chat-attach.py copies it
# into webui.html and desktop.html. A hand edit inside either copy, or an
# edit to chat-attach.js without a re-run, would make the two pages attach
# files differently.
lint-chat-attach:
	@python3 scripts/gen-chat-attach.py --check

# The tool cards' detail viewer lives once, in src/pkg/gateway/tool-view.js,
# and scripts/gen-tool-view.py copies it into the web UI and the web
# desktop: fails when either page's copy differs (a hand edit there, or an
# edit to tool-view.js without a re-run).
lint-tool-view:
	@python3 scripts/gen-tool-view.py --check

# The viewer itself, run in node from the pages' copies.
test-tool-view: lint-tool-view
	@if command -v node >/dev/null 2>&1; then node src/tests/tool_view_test.js; \
	else echo "  skip: test-tool-view needs node"; fi

# The attachment blocks the composers write into a message, read back by
# ChatAttach.parse from each page's copy, in node without a browser: inline
# text files (``` inside, empty, CRLF) and workspace paths round-trip, the
# older bare-fence shape reads, and prose that only looks like a block
# stays text.
test-chat-attach:
	@if command -v node >/dev/null 2>&1; then node src/tests/chat_attach_test.js; \
	else echo "  skip: test-chat-attach needs node"; fi

# ${VAR_NAME} env-substitution in config.json. Pins the pattern
# (uppercase only, [A-Z_][A-Z0-9_]*), the splice + JSON-escape, the
# unset-env "leave the literal in place" diagnostic behaviour, and
# the round-trip through TConfig.FromJSON when a marker is
# unresolved. --env-mode pass inherits fixture vars from this rule
# to exercise the actual splicing path FPC's startup-snapshotted
# envp would otherwise block.
test-config-env-subst: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/config_env_subst_tests.pas -o$(BUILDDIR)/config_env_subst_tests
	@$(BUILDDIR)/config_env_subst_tests
	@PASCLAW_CONFIG_TEST_VAR_A4F9='hello-from-env-aaaaaaaa' \
	 PASCLAW_CONFIG_TRICKY_VAR_A4F9='hello"world\backslash' \
	 $(BUILDDIR)/config_env_subst_tests --env-mode

# OpenTelemetry traces (OTLP/HTTP+JSON). Pins span hierarchy,
# attribute names (gen_ai.* semantic conventions), W3C traceparent
# propagation in/out, sampling toggle, env-var override, JSON
# escaping. Uses the test-export transport seam in PasClaw.Otel --
# no real collector spun up, just captures the POST body and asserts
# on its shape.
test-otel: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/otel_tests.pas -o$(BUILDDIR)/otel_tests
	@$(BUILDDIR)/otel_tests
	@OTEL_EXPORTER_OTLP_ENDPOINT=http://env-host:4318 $(BUILDDIR)/otel_tests --env-mode

# fs_grep ripgrep-tier5-6 optimisations: byte walker replacing the
# TStringList/StringReplace/per-line LowerCase path (tier 5), and
# Boyer-Moore-Horspool substring search replacing Pos() (tier 6).
# Output-equivalent rewrite: tests pin line numbers, CRLF handling,
# no-trailing-newline, multi-match-per-file, case-insensitive,
# overlapping/partial/embedded patterns, m=1 and m>n edge cases.
test-fs-grep-tier5-6: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/fs_grep_tier5_6_tests.pas -o$(BUILDDIR)/fs_grep_tier5_6_tests
	@$(BUILDDIR)/fs_grep_tier5_6_tests

# Every test. `make test` builds $(BIN) first, which brings the shared
# units up to date, then runs the tests TEST_JOBS at a time (one per core),
# each one's output kept together and printed when it ends. They run with a
# PASCLAW_HOME of their own ($(BUILDDIR)/test-home, emptied first), so a test
# that falls back to the default home never writes to ~/.pasclaw.
# `make test TEST_JOBS=1` runs them one at a time; `make test-all` runs
# them with whatever -j you give it, without those steps.
TEST_TARGETS = smoke test-local-models test-local-model-relay test-studio-text test-studio-turns test-studio-mcp-presets test-studio-mcp-e2e test-studio-workflow test-atomic-write test-update-gateway-e2e test-webui-update-e2e test-updater-versions test-update-e2e test-update-winxp-e2e test-sha256 test-advisor test-advisor-e2e test-mcp-client test-mcp-client-e2e test-mcp-signin-e2e test-webui-mcp-signin-e2e test-mcp-live-apply-e2e test-doctor test-provider-retry test-gemini-free-key test-hashline test-toolview test-anthropic-server-tools test-openai-server-tools test-tool-choice test-responses-tool-choice test-image-input test-image-input-e2e test-chat-images-sweep test-println-helper test-utf8-codepage-tag test-gemini-schema-strip test-markdown-render test-json-utf8-roundtrip lint-utf8-file-io test-stats-attribution test-sqlite-hint test-sqlite-lib test-memory-search-roundtrip test-relay-servertools test-relay-file-worker test-relay-file-worker-e2e test-relay-reconnect-e2e test-shell-cwd-report test-shell-denylist-bypass test-shell-process-rules test-skills-provenance test-ssrf-guard test-read-file-encoding test-db-tools test-json-lenient test-rerank test-sentencepiece test-rerank-eval test-model-discovery test-cron-tool test-provider-catalog test-output-cache test-agents test-working-state test-compact test-compact-window test-prune test-ansi-width test-lineedit test-desktop-input-history-e2e test-shell-filters test-learn test-export test-execute-code test-session-stats test-auto-router test-gateway-stats-buckets test-session-list-filter test-session-endpoints test-config-secret-merge test-skills-install test-self-improving-skills test-loop-shaping-defaults test-prompt-batching test-workspace-listing test-steering-fastpath test-verify test-verify-routes test-turn-clock test-max-iter-notice test-limit-wrapup test-max-iterations-config test-max-iterations-e2e test-client-gone-e2e test-tool-cancel test-delphi-iface-types test-plan-build-mode test-config-profile test-tool-rpc test-skill-args test-charset-unicode test-instructions test-runfile test-worktree test-permissions test-codemode test-rpc-gate test-tool-client test-tool-client-e2e test-skills-shell-gate test-shell-timeout test-session-search test-session-port test-subagent-bg test-execute-code-bg test-subagent-default test-subagent-model-arg test-zip-pack test-http-proxy test-tls-chain test-stream-reliability test-mcp-server test-mcp-ask-agent-e2e test-mcp-hub-projection test-checkpoints test-condense-json test-goals-runner test-kb-index test-kb-pdf test-agents-md test-checkpoints-zpaq test-orient-preamble test-component-config test-autoroute-apply test-fallback-models test-memory-distill test-memory-facts test-memory-tiers test-backup test-maintain test-maintain-auto-e2e test-memory-static-embed test-browser-tools lint-browser-shape test-memory-autodistill test-checkpoints-redo test-build-roundtrip test-promptware test-orient test-condense-reversible test-heartbeat test-shell-backend test-env-inject test-run-timeout test-shell-output-decode test-fs-grep-tier1-4 test-fs-grep-tier5-6 test-fs-tool-naming test-code-outline test-workspace-paths test-guardfall test-skills-prompt test-mcp-result test-mcp-compact test-mcp-disclosure test-desktop-reveal test-client-screen test-client-local-commands test-client-summon test-screen-tools-e2e test-app-frame-token-e2e test-config-mcp-flags test-workflow test-progress-ledger test-readtrack test-readtrack-e2e test-otel test-logger-level-quiet test-gateway-token test-gateway-local-only test-gateway-listen-fail test-config-save-env-markers test-provider-models-e2e test-tts test-darian test-sounds test-sounds-e2e test-webui-sounds-e2e test-tts-e2e test-config-live-apply-e2e test-webui-speak-e2e test-stt test-sherpa test-wyoming test-voice-engines-e2e test-voice-providers-e2e test-webui-voice-mode-e2e test-webui-voice-engines-e2e test-webui-dictate-e2e test-webui-model-picker-e2e test-acp test-streaming test-thinking test-thinking-e2e test-stale-units test-context-usage test-context-usage-e2e test-context-window-refresh-e2e test-provider-error-e2e test-limit-wrapup-e2e test-gemini-free-key-e2e test-provider-usage test-usage-stats-e2e test-stats-reset-e2e test-oneshot-session-e2e test-fs-relative-path-e2e test-app-link-e2e test-compacted-recall-e2e test-webui-sessions-e2e test-decision-models test-decision-models-e2e test-workflows-e2e test-dos test-dos-dosbox test-xp test-package-retro test-webui-markdown test-acp-e2e test-fs-secret-gate test-config-env-subst test-delphi-build test-delphi-warnings test-desktop lint-version test-background-view test-background-view-e2e test-shell-detach-e2e test-execute-code-bg-e2e test-bg-send test-webui-bg-send-e2e test-bg-script-tools test-bg-script-tools-e2e test-bg-wait-state test-webui-shell-bg-e2e test-webui-execute-code-bg-e2e test-webui-background-e2e test-tui-bg-e2e test-webui-settings-e2e test-webui-backup-e2e test-webui-workspace-team-e2e test-webui-relay-e2e test-webui-mcp-e2e test-webui-onboard-e2e test-onboard-cli test-webui-cron-e2e test-webui-chat-e2e test-webui-thinking-e2e test-webui-attach-e2e test-chat-uploads lint-chat-attach test-chat-attach lint-tool-view test-tool-view test-webui-files-e2e test-webui-stats-e2e test-webui-vault-e2e test-webui-checkpoints-e2e test-webui-logs-e2e test-webui-skills-e2e test-webui-kb-e2e test-webui-memory-e2e test-webui-workflow-e2e test-webui-workflow-media-e2e test-workflow-export test-webui-chat-column-e2e test-webui-app-builder-e2e test-desktop-style-e2e test-desktop-chat-apps-e2e test-desktop-screen-e2e test-webui-desktop-open-e2e test-app-dirty-e2e test-app-errors-e2e test-workflow-app test-workflow-app-e2e test-webui-workflow-app-e2e test-fpos-build test-fpos-qemu test-ask-before-e2e test-execute-code-lang-e2e test-webui-execute-code-lang-e2e test-webui-voice-live-e2e test-workflow-ui test-workflow-ui-e2e test-computer-use test-computer-use-win test-run-limits-win test-client-voice test-webui-composer-e2e test-client-settings-schema lint-studio-settings test-session-pin test-session-pin-race test-webui-sidebar-e2e test-interpreter-gate test-interpreter-gate-e2e test-spawn-brief test-subagent-sessions test-subagent-restart-e2e test-subagent-http-e2e test-webui-think-quick-e2e test-webui-thinking-modes-e2e test-subagent-store-lock test-subagent-lifetime test-subagent-xproc-delete-e2e test-local-engine test-client-asks test-client-asks-e2e test-session-rich-put-e2e test-computer-use-overlay test-cli-help-e2e
TEST_JOBS ?= $(shell nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)
# --output-sync is GNU make 4's; make 3.81 (macOS) interleaves instead.
TEST_SYNC = $(if $(filter 3.%,$(MAKE_VERSION)),,--output-sync=target)

test: $(BIN)
	@rm -rf $(BUILDDIR)/test-home $(BUILDDIR)/lib/t && mkdir -p $(BUILDDIR)/test-home
	@PASCLAW_HOME=$(abspath $(BUILDDIR))/test-home $(MAKE) --no-print-directory \
		SWEPT_LIB=$(BUILDDIR)/lib -j$(TEST_JOBS) $(TEST_SYNC) test-all

TEST_TARGETS += test-file-times
TEST_TARGETS += test-guide test-guide-e2e test-bench-guided-harness
TEST_TARGETS += test-client-desk test-stop-before-ask-e2e
TEST_TARGETS += test-studio-inline
TEST_TARGETS += test-studio-chat-files
TEST_TARGETS += test-client-voice-live
TEST_TARGETS += test-utf8-slice
TEST_TARGETS += test-running-stats
TEST_TARGETS += test-announced-step
TEST_TARGETS += test-running-stats-e2e
TEST_TARGETS += test-relay-usage-history-e2e
TEST_TARGETS += test-mcp-rpc-blocks-e2e test-webui-mcp-try-e2e
TEST_TARGETS += test-suggest test-suggest-clients test-suggest-terminal-e2e test-suggest-e2e test-webui-suggest-e2e test-desktop-suggest-e2e

test-all: $(TEST_TARGETS)

# Benchmark harness for the /v1/stats aggregation path. Prints timings,
# not pass/fail -- cited by docs/stats-collection-plan.md. Not in `test`.
bench-stats: | $(BUILDDIR)
	@mkdir -p $(BUILDDIR)/lib
	$(TEST_FPC) src/tests/stats_bench.pas -o$(BUILDDIR)/stats_bench
	@for n in 10 100 500 2000 ; do \
	  PASCLAW_HOME=$$(mktemp -d) ; export PASCLAW_HOME ; \
	  $(BUILDDIR)/stats_bench $$n 20 ; \
	  rm -rf "$$PASCLAW_HOME" ; \
	done
