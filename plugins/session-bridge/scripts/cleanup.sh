#!/usr/bin/env bash
# scripts/cleanup.sh — Clean up session on exit. Notify connected peers.
#
# Multi-session aware: resolves THIS agent session's bridge session ID only
# (never a same-repo peer's), notifies its connected peers, removes only its
# own session dir and pointer files, then sweeps stale sessions and pointers.
#
# Nothing is torn down without positive identification. When this session cannot
# be identified — no pointer, no recorded key — cleanup leaks its directory rather
# than guessing at a same-repo peer; the sweeps below reclaim it later.
set -euo pipefail

BRIDGE_DIR="${BRIDGE_DIR:-$HOME/.claude/session-bridge}"
PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
LEGACY_POINTER="$PROJECT_DIR/.claude/bridge-session"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

SESSION_KEY=$(bash "$SCRIPT_DIR/get-session-key.sh")
POINTER_FILE="$PROJECT_DIR/.claude/bridge-sessions/$SESSION_KEY"

# Is the process that owns a session still running? Session keys of the form
# pid<N> name the agent CLI process the session was registered from, so a live PID
# means the session is live no matter how old its heartbeat is. Any other key form
# (a BRIDGE_SESSION_KEY override) or a missing key is "unknown", never "gone".
owner_alive() {
  local key="$1"
  case "$key" in
    pid[0-9]*) kill -0 "${key#pid}" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

manifest_key() {
  jq -r '.sessionKey // ""' "$1" 2>/dev/null || echo ""
}

# How many registered sessions claim PROJECT_DIR as their project root?
sessions_in_project() {
  local count=0
  for M in "$BRIDGE_DIR"/sessions/*/manifest.json; do
    [ -f "$M" ] || continue
    [ "$(jq -r '.projectPath // ""' "$M" 2>/dev/null)" = "$PROJECT_DIR" ] && count=$((count + 1))
  done
  echo "$count"
}

# Find THIS agent session's bridge session ID only — never a same-repo peer's.
# Every accepted path identifies the session positively:
#   (a) explicit BRIDGE_SESSION_ID env override
#   (b) our own per-session pointer (walk up from PROJECT_DIR)
#   (c) the legacy shared pointer, but only when this project has exactly one
#       session — it is per-project, so with two it names an arbitrary peer
#   (d) the one manifest recording our own sessionKey *for this project*
#       (pointer lost, .claude/ wiped)
# Neither half of (d) identifies a session on its own: the directory cannot
# distinguish two agents in one repo, and the key cannot distinguish one agent's
# sessions across two projects. The caller goes on to rm -rf whatever this
# resolves, so both must agree, and an ambiguous result is refused outright.
SESSION_ID=""
RESOLVED_VIA=""
if [ -n "${BRIDGE_SESSION_ID:-}" ] && [ -f "$BRIDGE_DIR/sessions/$BRIDGE_SESSION_ID/manifest.json" ]; then
  SESSION_ID="$BRIDGE_SESSION_ID"
  RESOLVED_VIA="env"
else
  DIR="$PROJECT_DIR"
  while true; do
    POINTER="$DIR/.claude/bridge-sessions/$SESSION_KEY"
    if [ -f "$POINTER" ]; then
      SID=$(cat "$POINTER")
      if [ -f "$BRIDGE_DIR/sessions/$SID/manifest.json" ]; then
        SESSION_ID="$SID"
        POINTER_FILE="$POINTER"
        RESOLVED_VIA="pointer"
        break
      fi
    fi
    [ "$DIR" = "/" ] && break
    DIR=$(dirname "$DIR")
  done
  if [ -z "$SESSION_ID" ] && [ -f "$LEGACY_POINTER" ] && [ "$(sessions_in_project)" = "1" ]; then
    SID=$(cat "$LEGACY_POINTER")
    if [ -f "$BRIDGE_DIR/sessions/$SID/manifest.json" ]; then
      SESSION_ID="$SID"
      RESOLVED_VIA="legacy"
    fi
  fi
  if [ -z "$SESSION_ID" ]; then
    # The key alone is not enough: one agent session can register in several
    # projects (it changes directory and registers again, or a power user reuses
    # an explicit BRIDGE_SESSION_KEY), leaving several manifests carrying it. The
    # session being cleaned up is the one whose project we are actually in, so
    # require that too — and refuse if more than one candidate qualifies.
    KEY_MATCH_ID=""
    KEY_MATCH_COUNT=0
    for MANIFEST_FILE in "$BRIDGE_DIR"/sessions/*/manifest.json; do
      [ -f "$MANIFEST_FILE" ] || continue
      [ "$(manifest_key "$MANIFEST_FILE")" = "$SESSION_KEY" ] || continue
      MANIFEST_PATH=$(jq -r '.projectPath // ""' "$MANIFEST_FILE" 2>/dev/null)
      [ -n "$MANIFEST_PATH" ] || continue
      # Equal, or we are somewhere beneath it — the agent may have cd'd into a
      # subdirectory, which is why the pointer lookup above walks upward.
      case "$PROJECT_DIR" in
        "$MANIFEST_PATH"|"$MANIFEST_PATH"/*)
          KEY_MATCH_ID=$(jq -r '.sessionId' "$MANIFEST_FILE")
          KEY_MATCH_COUNT=$((KEY_MATCH_COUNT + 1))
          ;;
      esac
    done
    if [ "$KEY_MATCH_COUNT" = "1" ]; then
      SESSION_ID="$KEY_MATCH_ID"
      RESOLVED_VIA="sessionKey"
    fi
  fi
fi

# A pointer under our key naming a session whose manifest claims a different owner
# is stale, not ours — refuse rather than tear down someone else's session.
if [ "$RESOLVED_VIA" = "pointer" ]; then
  OWNER_KEY=$(manifest_key "$BRIDGE_DIR/sessions/$SESSION_ID/manifest.json")
  if [ -n "$OWNER_KEY" ] && [ "$OWNER_KEY" != "$SESSION_KEY" ]; then
    SESSION_ID=""
  fi
fi

# No positive identification means no teardown. The sweeps at the bottom still run:
# reaping by heartbeat age and owner liveness is what stops session directories
# leaking, and it must not sit behind the identity check.
if [ -n "$SESSION_ID" ]; then
  SESSION_DIR="$BRIDGE_DIR/sessions/$SESSION_ID"

  # Find connected peers from inbox (senders) and outbox (recipients)
  PEER_IDS=""
  if [ -d "$SESSION_DIR/inbox" ]; then
    INBOX_PEERS=$(find "$SESSION_DIR/inbox" -name "*.json" \
      -exec jq -r '.from // empty' {} \; 2>/dev/null || true)
    PEER_IDS="${PEER_IDS} ${INBOX_PEERS}"
  fi
  if [ -d "$SESSION_DIR/outbox" ]; then
    OUTBOX_PEERS=$(find "$SESSION_DIR/outbox" -name "*.json" \
      -exec jq -r '.to // empty' {} \; 2>/dev/null || true)
    PEER_IDS="${PEER_IDS} ${OUTBOX_PEERS}"
  fi
  PEER_IDS=$(echo "$PEER_IDS" | tr ' ' '\n' | sort -u | grep -v '^$' || true)

  # Notify each peer
  for PEER_ID in $PEER_IDS; do
    if [ -d "$BRIDGE_DIR/sessions/$PEER_ID/inbox" ]; then
      BRIDGE_DIR="$BRIDGE_DIR" BRIDGE_SESSION_ID="$SESSION_ID" \
        bash "$SCRIPT_DIR/send-message.sh" "$PEER_ID" session-ended "Session ended" > /dev/null 2>&1 || true
    fi
  done

  # Remove only the caller's own session directory
  rm -rf "$SESSION_DIR"

  # Remove only the caller's own per-session pointer (a same-repo peer has its
  # own pointer file under bridge-sessions/ — leave those alone)
  if [ -f "$POINTER_FILE" ] && [ "$(cat "$POINTER_FILE")" = "$SESSION_ID" ]; then
    rm -f "$POINTER_FILE"
  fi

  # Remove the legacy pointer only if it points at OUR session (a same-repo
  # peer may have written its own ID there before migrating)
  if [ -f "$LEGACY_POINTER" ] && [ "$(cat "$LEGACY_POINTER")" = "$SESSION_ID" ]; then
    rm -f "$LEGACY_POINTER"
  fi
fi

# Clean up stale sessions: heartbeat older than 30 minutes AND no evidence the
# owning process is still running. heartbeat.sh is wired to no hook, so
# lastHeartbeat only advances when a session re-registers — age alone would let
# any session's exit delete a quiet but perfectly live peer, anywhere on the box.
STALE_CUTOFF=$(date -u -v-30M +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -d "30 minutes ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "")
if [ -n "$STALE_CUTOFF" ]; then
  for STALE_MANIFEST in "$BRIDGE_DIR"/sessions/*/manifest.json; do
    [ -f "$STALE_MANIFEST" ] || continue
    STALE_DIR=$(dirname "$STALE_MANIFEST")
    STALE_HB=$(jq -r '.lastHeartbeat // ""' "$STALE_MANIFEST" 2>/dev/null || echo "")
    if [ -n "$STALE_HB" ] && [[ "$STALE_HB" < "$STALE_CUTOFF" ]]; then
      if ! owner_alive "$(manifest_key "$STALE_MANIFEST")"; then
        rm -rf "$STALE_DIR"
      fi
    fi
  done
fi

# Sweep pointer files whose session is provably finished, so .claude/bridge-sessions/
# does not accumulate one file per agent that ever ran here. Runs after the stale
# sweep so pointers orphaned by it are collected in the same pass.
if [ -d "$PROJECT_DIR/.claude/bridge-sessions" ]; then
  for PTR in "$PROJECT_DIR"/.claude/bridge-sessions/*; do
    [ -f "$PTR" ] || continue
    PTR_KEY=$(basename "$PTR")
    if [ ! -f "$BRIDGE_DIR/sessions/$(cat "$PTR")/manifest.json" ]; then
      # Dangling: the session it names no longer exists.
      rm -f "$PTR"
      continue
    fi
    # Only pid<N> keys carry liveness information. A BRIDGE_SESSION_KEY override
    # names no process, so its pointer is never swept on these grounds.
    case "$PTR_KEY" in
      pid[0-9]*)
        if ! owner_alive "$PTR_KEY"; then
          rm -f "$PTR"
        fi
        ;;
    esac
  done
fi
