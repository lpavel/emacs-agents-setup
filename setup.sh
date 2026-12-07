#!/bin/sh
set -eu
cd "$(dirname "$0")"
profile=$(pwd -P)
emacs -Q --batch -l "$profile/setup-packages.el"
npm install --global --prefix "$profile/agent-tools" --no-audit --no-fund \
  @agentclientprotocol/claude-agent-acp@0.115.0 @agentclientprotocol/codex-acp@2.13.0
adapter="$profile/agent-tools/lib/node_modules/@agentclientprotocol/claude-agent-acp"
cd "$adapter"
# Applied in order; claude-effort-sync.patch builds on claude-resume.patch.
for name in claude-resume claude-effort-sync; do
  p="$profile/patches/$name.patch"
  if ! patch --dry-run -R -f -p1 < "$p" >/dev/null 2>&1; then
    patch --dry-run -f -p1 < "$p" >/dev/null
    patch -f -p1 < "$p"
  fi
done
