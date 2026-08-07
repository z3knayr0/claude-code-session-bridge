#!/usr/bin/env bash
# tests/test-cleanup-fallback.sh — Cleanup must never tear down a session it cannot
# positively identify as its own.
#
# The rest of the suite always leaves the per-session pointer in place, so cleanup's
# later fallbacks are never exercised. These scenarios delete or rotate the pointer to
# drive cleanup into them, with two sessions sharing one project dir.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTER="$PLUGIN_DIR/scripts/register.sh"
CLEANUP="$PLUGIN_DIR/scripts/cleanup.sh"

TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "$TEST_TMPDIR"' EXIT

# Real liveness facts rather than guessed PID numbers. This script's own PID is
# alive by definition; a child that has exited and been reaped is gone by
# definition. Neither leaves a background job holding the suite's output pipe —
# test.sh captures each test with $(...), which would block until it closed.
LIVE_PID=$$
: & DEAD_PID=$!
wait "$DEAD_PID" 2>/dev/null || true

exists() { [ -e "$1" ] && echo true || echo false; }

# write_manifest <session-dir> <session-id> <project-path> <heartbeat> [session-key]
write_manifest() {
  local dir="$1" sid="$2" ppath="$3" hb="$4" skey="${5:-}"
  mkdir -p "$dir/inbox" "$dir/outbox"
  jq -n --arg sid "$sid" --arg ppath "$ppath" --arg hb "$hb" --arg skey "$skey" \
    '{
       sessionId: $sid,
       projectName: "proj",
       projectPath: $ppath,
       label: "",
       startedAt: $hb,
       lastHeartbeat: $hb,
       status: "active",
       capabilities: ["query"]
     }
     | if $skey == "" then . else .sessionKey = $skey end' > "$dir/manifest.json"
}

STALE_HB="2020-01-01T00:00:00Z"
FRESH_HB=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

echo "=== test-cleanup-fallback.sh ==="

# --- Scenario 1: the collateral delete ---------------------------------------
# Two agents in one repo, and agent A is genuinely unidentifiable: its pointer is
# gone AND its manifest predates sessionKey (an install upgraded mid-flight). The
# old code fell back to "some session whose projectPath matches" and deleted a peer.
echo ""
echo "Scenario 1: unidentifiable session must not delete a same-repo peer"

BRIDGE_1="$TEST_TMPDIR/bridge-1"
PROJECT_1="$TEST_TMPDIR/project-1"
mkdir -p "$PROJECT_1"

S1A=$(BRIDGE_DIR="$BRIDGE_1" BRIDGE_SESSION_KEY=agent-a PROJECT_DIR="$PROJECT_1" bash "$REGISTER")
S1B=$(BRIDGE_DIR="$BRIDGE_1" BRIDGE_SESSION_KEY=agent-b PROJECT_DIR="$PROJECT_1" bash "$REGISTER")
rm -f "$PROJECT_1/.claude/bridge-sessions/agent-a"
STRIPPED=$(jq 'del(.sessionKey)' "$BRIDGE_1/sessions/$S1A/manifest.json")
echo "$STRIPPED" > "$BRIDGE_1/sessions/$S1A/manifest.json"

# A third peer whose ID sorts ahead of any generated one. A projectPath scan walks
# sessions in glob order and takes the first match, so this peer — which the exiting
# agent has no relationship to at all — is deterministically the one it would destroy.
# Without it the victim depends on which random 6-char ID happens to sort first.
write_manifest "$BRIDGE_1/sessions/000000" "000000" "$PROJECT_1" "$FRESH_HB" "agent-zero"
mkdir -p "$PROJECT_1/.claude/bridge-sessions"
echo -n "000000" > "$PROJECT_1/.claude/bridge-sessions/agent-zero"

BRIDGE_DIR="$BRIDGE_1" BRIDGE_SESSION_KEY=agent-a PROJECT_DIR="$PROJECT_1" bash "$CLEANUP"

assert_eq "unrelated peer 000000 survives" "true" "$(exists "$BRIDGE_1/sessions/000000")"
assert_eq "its pointer survives" "true" "$(exists "$PROJECT_1/.claude/bridge-sessions/agent-zero")"
assert_eq "peer B survives A's unidentifiable exit" "true" "$(exists "$BRIDGE_1/sessions/$S1B")"
assert_eq "B's manifest intact" "true" "$(exists "$BRIDGE_1/sessions/$S1B/manifest.json")"
assert_eq "B's pointer untouched" "true" "$(exists "$PROJECT_1/.claude/bridge-sessions/agent-b")"
assert_eq "A leaks rather than guessing" "true" "$(exists "$BRIDGE_1/sessions/$S1A")"

# --- Scenario 2: positive recovery via sessionKey -----------------------------
# The manifest records the key that created it, so a session whose pointer is gone
# can still identify itself — and only itself.
echo ""
echo "Scenario 2: sessionKey in the manifest recovers the right session"

BRIDGE_2="$TEST_TMPDIR/bridge-2"
PROJECT_2="$TEST_TMPDIR/project-2"
mkdir -p "$PROJECT_2"

S2C=$(BRIDGE_DIR="$BRIDGE_2" BRIDGE_SESSION_KEY=agent-c PROJECT_DIR="$PROJECT_2" bash "$REGISTER")
S2D=$(BRIDGE_DIR="$BRIDGE_2" BRIDGE_SESSION_KEY=agent-d PROJECT_DIR="$PROJECT_2" bash "$REGISTER")
assert_eq "register records the session key" "agent-c" \
  "$(jq -r '.sessionKey // ""' "$BRIDGE_2/sessions/$S2C/manifest.json")"

rm -f "$PROJECT_2/.claude/bridge-sessions/agent-c"
BRIDGE_DIR="$BRIDGE_2" BRIDGE_SESSION_KEY=agent-c PROJECT_DIR="$PROJECT_2" bash "$CLEANUP"

assert_eq "C cleaned up via its recorded key" "false" "$(exists "$BRIDGE_2/sessions/$S2C")"
assert_eq "same-repo peer D untouched" "true" "$(exists "$BRIDGE_2/sessions/$S2D")"

# --- Scenario 3: legacy pointer is ambiguous with two same-repo sessions -------
# .claude/bridge-session is shared per project, so it names whichever session wrote
# it last — exactly the identity collapse this whole change exists to prevent.
echo ""
echo "Scenario 3: shared legacy pointer refused when the repo holds two sessions"

BRIDGE_3="$TEST_TMPDIR/bridge-3"
PROJECT_3="$TEST_TMPDIR/project-3"
mkdir -p "$PROJECT_3"

S3E=$(BRIDGE_DIR="$BRIDGE_3" BRIDGE_SESSION_KEY=agent-e PROJECT_DIR="$PROJECT_3" bash "$REGISTER")
S3F=$(BRIDGE_DIR="$BRIDGE_3" BRIDGE_SESSION_KEY=agent-f PROJECT_DIR="$PROJECT_3" bash "$REGISTER")
rm -rf "$PROJECT_3/.claude/bridge-sessions"
echo -n "$S3E" > "$PROJECT_3/.claude/bridge-session"

BRIDGE_DIR="$BRIDGE_3" BRIDGE_SESSION_KEY=agent-zzz PROJECT_DIR="$PROJECT_3" bash "$CLEANUP"

assert_eq "E not deleted on an ambiguous legacy pointer" "true" "$(exists "$BRIDGE_3/sessions/$S3E")"
assert_eq "F not deleted on an ambiguous legacy pointer" "true" "$(exists "$BRIDGE_3/sessions/$S3F")"
assert_eq "ambiguous legacy pointer left in place" "true" "$(exists "$PROJECT_3/.claude/bridge-session")"

# --- Scenario 4: legacy pointer still works when unambiguous ------------------
# Pre-migration installs with a single session must keep cleaning up.
echo ""
echo "Scenario 4: unambiguous legacy pointer still resolves (backwards compat)"

BRIDGE_4="$TEST_TMPDIR/bridge-4"
PROJECT_4="$TEST_TMPDIR/project-4"
mkdir -p "$PROJECT_4"

S4G=$(BRIDGE_DIR="$BRIDGE_4" BRIDGE_SESSION_KEY=agent-g PROJECT_DIR="$PROJECT_4" bash "$REGISTER")
rm -rf "$PROJECT_4/.claude/bridge-sessions"
echo -n "$S4G" > "$PROJECT_4/.claude/bridge-session"

BRIDGE_DIR="$BRIDGE_4" BRIDGE_SESSION_KEY=agent-zzz PROJECT_DIR="$PROJECT_4" bash "$CLEANUP"

assert_eq "sole session cleaned via legacy pointer" "false" "$(exists "$BRIDGE_4/sessions/$S4G")"
assert_eq "legacy pointer removed with it" "false" "$(exists "$PROJECT_4/.claude/bridge-session")"

# --- Scenario 5: sweeps run even when the caller cannot identify itself --------
# Reaping is what stops directories leaking once the destructive guess is gone, so
# it must not sit behind the identity check.
echo ""
echo "Scenario 5: stale sweep still runs when own identity is unresolvable"

BRIDGE_5="$TEST_TMPDIR/bridge-5"
PROJECT_5="$TEST_TMPDIR/project-5"
mkdir -p "$PROJECT_5"
write_manifest "$BRIDGE_5/sessions/oldses" "oldses" "/tmp/somewhere-else" "$STALE_HB"

BRIDGE_DIR="$BRIDGE_5" BRIDGE_SESSION_KEY=agent-zzz PROJECT_DIR="$PROJECT_5" bash "$CLEANUP"

assert_eq "stale session reaped despite unresolvable caller" "false" "$(exists "$BRIDGE_5/sessions/oldses")"

# --- Scenario 6: the stale sweep must prove the owner is gone ------------------
# heartbeat.sh is wired to no hook, so lastHeartbeat only advances on re-register.
# A quiet-but-live session must not be deleted by an unrelated session's exit.
echo ""
echo "Scenario 6: stale sweep respects a live owning process"

BRIDGE_6="$TEST_TMPDIR/bridge-6"
PROJECT_6="$TEST_TMPDIR/project-6"
mkdir -p "$PROJECT_6"
write_manifest "$BRIDGE_6/sessions/liveone" "liveone" "/tmp/live" "$STALE_HB" "pid$LIVE_PID"
write_manifest "$BRIDGE_6/sessions/deadone" "deadone" "/tmp/dead" "$STALE_HB" "pid$DEAD_PID"
write_manifest "$BRIDGE_6/sessions/nokeyone" "nokeyone" "/tmp/nokey" "$STALE_HB"
write_manifest "$BRIDGE_6/sessions/freshone" "freshone" "/tmp/fresh" "$FRESH_HB" "pid$DEAD_PID"

BRIDGE_DIR="$BRIDGE_6" BRIDGE_SESSION_KEY=agent-zzz PROJECT_DIR="$PROJECT_6" bash "$CLEANUP"

assert_eq "quiet session with a live owner survives" "true" "$(exists "$BRIDGE_6/sessions/liveone")"
assert_eq "stale session with a dead owner reaped" "false" "$(exists "$BRIDGE_6/sessions/deadone")"
assert_eq "stale session with no recorded key reaped" "false" "$(exists "$BRIDGE_6/sessions/nokeyone")"
assert_eq "fresh heartbeat survives regardless of owner" "true" "$(exists "$BRIDGE_6/sessions/freshone")"

# --- Scenario 7: pointer files must not accumulate ----------------------------
echo ""
echo "Scenario 7: dangling and dead-owner pointers are swept"

BRIDGE_7="$TEST_TMPDIR/bridge-7"
PROJECT_7="$TEST_TMPDIR/project-7"
POINTERS_7="$PROJECT_7/.claude/bridge-sessions"
mkdir -p "$POINTERS_7"

write_manifest "$BRIDGE_7/sessions/keepme" "keepme" "$PROJECT_7" "$FRESH_HB" "pid$LIVE_PID"
write_manifest "$BRIDGE_7/sessions/keeptoo" "keeptoo" "$PROJECT_7" "$FRESH_HB" "agent-named"
write_manifest "$BRIDGE_7/sessions/dropme" "dropme" "$PROJECT_7" "$FRESH_HB" "pid$DEAD_PID"

echo -n "keepme"  > "$POINTERS_7/pid$LIVE_PID"
echo -n "keeptoo" > "$POINTERS_7/agent-named"
echo -n "dropme"  > "$POINTERS_7/pid$DEAD_PID"
echo -n "gonesess" > "$POINTERS_7/pid999999"

BRIDGE_DIR="$BRIDGE_7" BRIDGE_SESSION_KEY=agent-zzz PROJECT_DIR="$PROJECT_7" bash "$CLEANUP"

assert_eq "pointer for a live owner kept" "true" "$(exists "$POINTERS_7/pid$LIVE_PID")"
assert_eq "named-key pointer never swept by PID rule" "true" "$(exists "$POINTERS_7/agent-named")"
assert_eq "pointer for a dead owner swept" "false" "$(exists "$POINTERS_7/pid$DEAD_PID")"
assert_eq "dangling pointer swept" "false" "$(exists "$POINTERS_7/pid999999")"
assert_eq "live owner's session dir untouched by pointer sweep" "true" "$(exists "$BRIDGE_7/sessions/keepme")"

# --- Scenario 8: one agent key, several projects -------------------------------
# An agent that changes project and registers again — or a power user reusing an
# explicit BRIDGE_SESSION_KEY — leaves the same key on manifests in more than one
# project. Matching the key alone would pick whichever sorts first and delete
# another project's session. IDs are fixed here so glob order is deterministic.
echo ""
echo "Scenario 8: a key shared across projects resolves to this project's session"

BRIDGE_8="$TEST_TMPDIR/bridge-8"
PROJECT_8A="$TEST_TMPDIR/project-8a"
PROJECT_8B="$TEST_TMPDIR/project-8b"
mkdir -p "$PROJECT_8A" "$PROJECT_8B/src/deep"

write_manifest "$BRIDGE_8/sessions/000000" "000000" "$PROJECT_8A" "$FRESH_HB" "shared-key"
write_manifest "$BRIDGE_8/sessions/zzzzzz" "zzzzzz" "$PROJECT_8B" "$FRESH_HB" "shared-key"

BRIDGE_DIR="$BRIDGE_8" BRIDGE_SESSION_KEY=shared-key PROJECT_DIR="$PROJECT_8B" bash "$CLEANUP"

assert_eq "the other project's session is untouched" "true" "$(exists "$BRIDGE_8/sessions/000000")"
assert_eq "this project's session is the one removed" "false" "$(exists "$BRIDGE_8/sessions/zzzzzz")"

# Resolution from a subdirectory must still work — the agent may have cd'd deeper.
write_manifest "$BRIDGE_8/sessions/yyyyyy" "yyyyyy" "$PROJECT_8B" "$FRESH_HB" "shared-key"
BRIDGE_DIR="$BRIDGE_8" BRIDGE_SESSION_KEY=shared-key PROJECT_DIR="$PROJECT_8B/src/deep" bash "$CLEANUP"

assert_eq "resolves from a subdirectory of its project" "false" "$(exists "$BRIDGE_8/sessions/yyyyyy")"
assert_eq "other project still untouched from a subdirectory" "true" "$(exists "$BRIDGE_8/sessions/000000")"

# Nested registrations under one key are genuinely ambiguous — refuse both.
write_manifest "$BRIDGE_8/sessions/outer1" "outer1" "$PROJECT_8B" "$FRESH_HB" "shared-key"
write_manifest "$BRIDGE_8/sessions/inner1" "inner1" "$PROJECT_8B/src" "$FRESH_HB" "shared-key"
BRIDGE_DIR="$BRIDGE_8" BRIDGE_SESSION_KEY=shared-key PROJECT_DIR="$PROJECT_8B/src/deep" bash "$CLEANUP"

assert_eq "ambiguous nested match deletes nothing (outer)" "true" "$(exists "$BRIDGE_8/sessions/outer1")"
assert_eq "ambiguous nested match deletes nothing (inner)" "true" "$(exists "$BRIDGE_8/sessions/inner1")"

print_results
