#!/usr/bin/env bash
# scripts/get-session-key.sh — Resolve a stable key identifying the CALLING agent
# session (not the project). Two agent sessions in the same repo get different
# keys; repeated calls from the same agent session get the same key.
#
# Priority:
# 1. $BRIDGE_SESSION_KEY env (explicit override — useful for tests and power users)
# 2. The nearest ancestor process that is identifiably the agent CLI.
# 3. First non-shell ancestor PID. Inside an agent CLI (e.g. Claude Code), tool
#    commands run as descendants of the CLI process, so this PID is stable for the
#    lifetime of that session and distinct across sessions.
# 4. Own PID as a last resort (no stable identity available).
#
# Steps 2 and 3 agree whenever the CLI is the direct non-shell parent, which is the
# common case. They diverge when something wraps each tool command in an extra
# process: that wrapper is a fresh PID per call, and treating it as the identity
# would mint a new bridge session on every invocation.
#
# Outputs: session key to stdout (e.g. "pid12345" or the override verbatim)
set -euo pipefail

if [ -n "${BRIDGE_SESSION_KEY:-}" ]; then
  echo -n "$BRIDGE_SESSION_KEY"
  exit 0
fi

# Is this process the agent CLI itself? Matched on the executable only — never on
# the full command line, because a checkout path can contain "claude" (this repo's
# own does) and would match every shell running a script out of it.
is_agent_cli() {
  local pid="$1" name="$2" script
  case "$name" in
    claude|claude-code)
      return 0
      ;;
    node|bun|deno)
      # e.g. `node /usr/local/.../@anthropic-ai/claude-code/cli.js`
      script=$(ps -o args= -p "$pid" 2>/dev/null | awk '{print $2}' || true)
      [ -n "$script" ] || return 1
      case "$(basename "$script")" in
        claude|claude.js) return 0 ;;
      esac
      case "$script" in
        */claude-code/*) return 0 ;;
      esac
      return 1
      ;;
  esac
  return 1
}

FALLBACK_PID=""
PID=$$
HOPS=0

# Bounded: a pathological or cyclic process table must not spin here.
while [ "$HOPS" -lt 20 ]; do
  HOPS=$((HOPS + 1))

  # Tolerate ps failing on a dead or unreadable ancestor. Without the guard,
  # pipefail turns that into a silent abort with no key on stdout, which takes
  # register.sh and cleanup.sh down with it.
  PARENT=$(ps -o ppid= -p "$PID" 2>/dev/null | tr -d ' ' || true)
  case "$PARENT" in
    ''|0|1) break ;;
  esac

  COMM=$(ps -o comm= -p "$PARENT" 2>/dev/null || true)
  NAME=$(basename "${COMM:-unknown}")

  if is_agent_cli "$PARENT" "$NAME"; then
    echo -n "pid$PARENT"
    exit 0
  fi

  case "$NAME" in
    bash|zsh|sh|dash|fish|env) ;;  # skip shells — the agent CLI is above them
    *) [ -n "$FALLBACK_PID" ] || FALLBACK_PID="$PARENT" ;;
  esac

  PID="$PARENT"
done

# No identifiable agent CLI — fall back to the first non-shell ancestor.
if [ -n "$FALLBACK_PID" ]; then
  echo -n "pid$FALLBACK_PID"
  exit 0
fi

echo -n "pid$$"
