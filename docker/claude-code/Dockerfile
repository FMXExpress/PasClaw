# Claude Code for PasClaw's spawn(type:"claude").
#
#   docker build -t pasclaw/claude-code docker/claude-code
#
# PasClaw runs one container per call:
#   docker run --rm -v <workspace>:<workspace> -v <home>/claude-code:/claude-home
#     -e HOME=/claude-home -e ANTHROPIC_API_KEY ... -u <uid>:<gid> -w <dir>
#     pasclaw/claude-code claude -p "<prompt>" --output-format json
#     --dangerously-skip-permissions
# so the image needs `claude` on PATH and nothing else of PasClaw's. Add the
# toolchains the projects you hand it need (a compiler, make, ...) here.
FROM node:22-bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git python3 ripgrep \
 && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code \
 && npm cache clean --force

# Each run is a fresh container: no self-update, no telemetry prompts.
ENV DISABLE_AUTOUPDATER=1 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

WORKDIR /workspace
CMD ["claude", "--version"]
