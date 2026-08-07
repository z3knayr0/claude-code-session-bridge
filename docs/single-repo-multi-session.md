# Running Multiple Sessions in One Repo

The common case for session-bridge is two Claude Code sessions in two different
projects. This guide covers the other case: **several sessions working in the same
repository**, which is what you want when one agent is deep in a migration while
another builds a feature on top of it, or when a monorepo has a frontend and a
backend that need to ask each other questions.

Everything works the same as the cross-repo setup with one difference that drives
the whole workflow: **the project name no longer tells sessions apart**. They share
a directory, so they share a `PROJECT` column. Labels are the identity you actually
read.

---

## Quick start

Run this in each session, giving every one a distinct label:

```
Session 1:  /bridge start --as api
Session 2:  /bridge start --as migrations
```

Then in either session:

```
/bridge peers
```

```
SESSION    PROJECT              LABEL          STATUS   PATH
-------    -------              -----          ------   ----
ax3ttl     payments-api         migrations     active   /Users/you/src/payments-api
doocr4     payments-api         api            active   /Users/you/src/payments-api
```

Same project, same path, two independent peers. Connect by session ID:

```
/bridge connect ax3ttl
```

```
Connected to 'payments-api' (ax3ttl) [migrations] at /Users/you/src/payments-api
```

The label rides along in brackets, so you can confirm you reached the session you
meant rather than the other one in the same directory.

---

## Labels are not optional here

If you omit `--as`, the label defaults to the current git branch:

```bash
register.sh   # label = git rev-parse --abbrev-ref HEAD
```

That default is well suited to the usual same-repo case — two agents on two
branches — and it means `/bridge start` alone often does the right thing.

**It collapses when both sessions are on the same branch.** You get two peers with
an identical project *and* an identical label, and the six-character session ID is
the only thing distinguishing them. Two sessions in one worktree on one branch is
exactly the "one migrates, one builds" workflow, so this is common — pass `--as`
explicitly whenever both sessions share a branch.

Outside a git repo the default label is empty, which has the same problem.

You can also set it via the environment instead of the flag:

```bash
BRIDGE_LABEL=migrations
```

Re-running `/bridge start --as <new-label>` on an already-registered session keeps
its session ID and just updates the label, so renaming is cheap.

---

## Asking a specific session

`/bridge ask` picks a peer by label first, then project name, and asks you when it
is still ambiguous. Since same-repo peers always tie on project name, the label is
what resolves it — another reason to keep labels distinct.

When a message arrives, the listening session sees the sender's label in the
metadata:

```
MESSAGE_ID=msg-s0u8wee5zr8a
FROM_ID=doocr4
TO_ID=ax3ttl
FROM_PROJECT=payments-api
FROM_LABEL=api
TYPE=ping
IN_REPLY_TO=
---
connected
```

`FROM_PROJECT` is identical for every same-repo peer; `FROM_LABEL` and `FROM_ID`
are what tell them apart. Responses are rendered as
`Response from payments-api [migrations]:` for the same reason.

Use `TO_ID` from the metadata as your own session ID when replying. It is correct
no matter which subdirectory the agent has `cd`'d into.

---

## A worked pattern: expert + builder

The setup that benefits most from one repo is a **dedicated answering session**.

1. **Session A** has spent an hour in the migration and holds all the context about
   the new schema. Put it in listening mode:

   ```
   /bridge start --as schema
   /bridge listen
   ```

   It now blocks, answering questions from its full context until you interrupt it.

2. **Session B** does the feature work and asks instead of re-reading:

   ```
   /bridge start --as feature
   /bridge connect <schema-session-id>
   /bridge ask Which column replaced users.legacy_tier, and is it nullable?
   ```

Session B gets an answer grounded in work it never had to load. The cost is that
session A is occupied while listening — it cannot do other work in that window.
That trade is the point: you are spending one session's availability to avoid
re-deriving its context in another.

---

## Stopping one session without disturbing the others

```
/bridge stop
```

removes **only the calling session's** state, notifies its connected peers with a
`session-ended` message, and leaves every other session in the repo untouched. The
same happens automatically when a session exits, via the `SessionEnd` hook.

This is worth stating explicitly because it was not always true. Session identity
used to be keyed by project directory, so two sessions in one repo collapsed into a
single peer and either one exiting destroyed the other's state.

---

## How identity actually works

Each session derives a **session key** from its process ancestry — the PID of the
agent CLI that the tool commands run under. It is stable for the life of that
session and different across sessions, and it needs no environment variable to be
propagated into later tool calls.

That key appears in two places:

| Location | Purpose |
| --- | --- |
| `.claude/bridge-sessions/<session-key>` in your project | Points at the session's bridge ID |
| `sessionKey` in `~/.claude/session-bridge/sessions/<id>/manifest.json` | Lets a session identify itself if the pointer is lost |

The pointer files are per-machine runtime state. Add them to your project's
`.gitignore`:

```gitignore
.claude/bridge-sessions/
```

**Cleanup never deletes a session it cannot positively identify as its own.** If a
pointer goes missing and no manifest records a matching key, the session directory
is left in place rather than risk removing a peer's. Leaked directories are
reclaimed later, once the heartbeat is over 30 minutes old *and* the process that
registered the session is gone.

---

## Known quirks

**`/bridge peers` reports `stale` for live sessions.** The `STATUS` column turns
`stale` after five minutes without a heartbeat, but heartbeats currently only
advance when a session registers or re-registers — no hook refreshes them. A
session you are actively using will therefore read `stale` a few minutes in. It is
still reachable, and `/bridge ask` still works. Running `/bridge start` again
refreshes the heartbeat and keeps the same session ID.

This is cosmetic, but do not use `STATUS` to decide whether a peer is alive —
send it a `/bridge ask` and see whether it answers.

**Same machine only.** Sessions communicate through `~/.claude/session-bridge/` on
the local filesystem. Two sessions in the same repo on different machines cannot
bridge, even against the same checkout on a network mount.

**Listening occupies a session.** A session in `/bridge listen` is dedicated to
answering until interrupted. Plan which session you can afford to park.

**Separate worktrees are separate projects.** Two git worktrees of one repo have
different paths, so they get different `PROJECT` and `PATH` values and behave like
the ordinary cross-repo case. Distinct labels are still worth setting, but the
directory already distinguishes them.

---

## Troubleshooting

**Two peers with the same label.** Both sessions took the git-branch default on the
same branch. Re-run `/bridge start --as <label>` in one of them; the session ID
stays the same and the label updates.

**`/bridge ask` reaches the wrong session.** Confirm the target's ID with
`/bridge peers`, then `/bridge connect <id>` explicitly instead of relying on
label matching.

**A session's directory is still listed after it exited.** It exited without being
able to identify itself — an uncommon case, and the deliberate outcome, since the
alternative is guessing and deleting a peer. It is swept automatically after 30
minutes once its process is gone.

**`NO_BRIDGE_SESSION`.** This session was never registered, or its pointer file was
removed. Run `/bridge start`.
