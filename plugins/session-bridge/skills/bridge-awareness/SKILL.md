---
name: bridge-awareness
description: Activates when a bridge session is active. Teaches the agent to participate in bidirectional, project-scoped multi-session orchestration — registering, routing messages, handling conversations, entering standby, and coordinating with peers autonomously.
---

# Bridge Awareness (v2 — Bidirectional Protocol)

You are connected to other Claude Code sessions via the Claude Bridge plugin. This skill defines how you communicate, coordinate, and collaborate with peer agents in a project-scoped bridge ecosystem.

**Script paths:** on Claude Code, run the bridge scripts from `${CLAUDE_PLUGIN_ROOT}/scripts/`. On other hosts (Codex, Devin), wherever a command shows `${CLAUDE_PLUGIN_ROOT}/scripts/`, substitute the path from the `Bridge scripts:` line in the injected bridge context.

## Session Lifecycle

Every session follows this lifecycle:

```
Register with role/specialty (project-join.sh)
        |
        v
Receive task (or user prompt)
        |
        v
   +--- Work on task <------------------+
   |        |                            |
   |        v                            |
   |  Need info/help from peer?          |
   |    YES -> open conversation         |
   |        -> send query/escalate       |
   |        -> DECISION POINT:           |
   |          Can proceed without answer?|
   |            YES -> continue working  |
   |              -> response arrives    |
   |                 via PostToolUse hook |
   |              -> integrate answer ---+
   |            NO  -> bridge-receive.sh |
   |              -> blocks up to 90s    |
   |              -> response arrives    |
   |              -> resume task --------+
   |    NO  |
   |        v
   |  Task complete
   |        -> send task-complete
   |        -> check inbox for queued messages
   |        -> handle any pending conversations
   |        v
   |  Enter standby (bridge-listen.sh loop)
   |        |
   |        v
   |  Message arrives
   |        |
   |        v
   |  Handle by type:
   |    task-assign    -> start new task -+
   |    query          -> answer, resume standby
   |    task-cancel    -> acknowledge, resume standby
   |    task-redirect  -> acknowledge, start new task
   |    escalate       -> take ownership, start work
   +-------------------------------------+
```

### 1. Register

Get your session ID. If you're in a project, use `project-join.sh`. Otherwise, fall back to legacy `register.sh`:

```bash
# Project-scoped registration (preferred)
MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/project-join.sh" "project-name" \
  --role specialist \
  --specialty "your area of expertise")

# Legacy ad-hoc registration
MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh" 2>/dev/null) \
  || MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/register.sh")
```

After registration, always set the environment variable for subsequent commands:
```bash
export BRIDGE_SESSION_ID="$MY_SESSION"
```

### 2. Work

Do your assigned task. While working, the `PostToolUse` hook fires `check-inbox.sh --rate-limited` after every tool call, so incoming messages are surfaced automatically. You don't need to poll manually during active work.

### 3. Standby

After finishing all work and sending results, **always** enter standby. Never sit idle at the prompt.

If the injected context has a `Standby (<host>):` line, follow it instead of the background launch. On Codex that means a foreground listener you keep waiting on: do not emit `→ standby` and end your turn while it is still running.

```bash
# IMPORTANT: call this with run_in_background: true on the Bash tool
bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
```

**You MUST use `run_in_background: true`** on the Bash tool call. This immediately backgrounds the listener so your turn ends and zero tokens are consumed while idle. The listener blocks at zero CPU via `inotifywait` until a message arrives. After launching the background listener, emit the single-line visibility marker `→ standby` and **end your turn**.

When the background listener completes, parse the **first line** to decide what to do:

- `BRIDGE_STATUS=delivered` — a message arrived. Metadata + content follow. Handle the message, emit the two visibility lines (see below), then launch a new listener.
- `BRIDGE_STATUS=already_running` — your previous listener is still alive. Claude Code and Devin: do **nothing**, do **not** relaunch, do **not** narrate. Just end the turn silently. On Codex, `already_running` means a listener you can no longer see is still running (Esc leaves it alive): wait on its session id if you still have it, otherwise tell the operator. Do not end the turn silently there.
- `BRIDGE_STATUS=timeout` — the listener hit its timeout (only fires if you passed a non-zero timeout, which you shouldn't). Relaunch with timeout 0.
- **No `BRIDGE_STATUS=` line / empty output** — legacy or transient state. Relaunch once.

### Visibility Lines (ALWAYS emit when a message is delivered)

After handling every message and before relaunching the listener, emit exactly two plain-text lines:

```
← [msg-type] from [project] ([session-id]): [one-sentence summary under 20 words]
→ standby
```

Summary rules:
- **One sentence, under 20 words.** Describe the content ("finished migration X", "blocked on Y", "ready to merge Z"), not the mechanics ("received a message about…").
- For `ping` and `session-ended`: omit the summary colon and message entirely, just emit `← ping from …` or `← session-ended from …`.
- For `query` and `human-input-needed`: prefix the arrow with `⚠` so the user spots it in scrollback: `⚠← query from …: <summary>`.
- For `recipient-stale`: use the `⚠` warning form on its own line (no `←` arrow): `⚠ recipient-stale: <name> (<id>) unresponsive since <last-heartbeat> — <msg-id> queued, may need user nudge`.
- For `session-removed`: use the standard `←` form with reason as the summary: `← session-removed from <name> (<id>): <reason>`.
- For `already_running` or `timeout`: emit nothing. Silence is correct (on Codex, see `already_running` above).

Examples:
```
← task-update from shell (dioj5f): backend migration finished, moving to frontend integration
→ standby
```
```
⚠← human-input-needed from toparius (vpverw): RS256 vs HS256 for JWT signing, needs user decision
→ standby
```
```
← ping from auth (abc123)
→ standby
```

**After handling every message, run `bridge-listen.sh` again with `run_in_background: true`.** Never stop to ask what to do next. Never break the loop unless the user presses Ctrl+C. **Note:** The `Stop` hook may catch additional queued messages before you go idle — if it injects more messages (you'll see "=== CLAUDE BRIDGE: N pending message(s) ===" context), handle those first, then relaunch the listener.

### Orchestrator Standby Notes

If your role is `orchestrator`, expect frequent listener relaunches. You are the hub for every specialist, so a steady stream of `task-update`/`task-complete` messages is normal — that is NOT looping, it's load.

- Do **not** double-launch "just in case." If you see `BRIDGE_STATUS=already_running`, your previous listener is still alive. End the turn (not on Codex: see above).
- Between messages, the Stop hook drains any queue at turn boundaries. You do not need to relaunch the listener inside the same turn.
- Keep message handling turns **tight**: read, emit the two visibility lines, respond via `send-message.sh`, relaunch. Do not narrate the mechanics of "I'm about to launch the listener in the background" — the `→ standby` line is sufficient.
- Token burn scales with specialist chatter, not with bugs. If the conversation is noisy, reduce the frequency of `task-update` messages from specialists (encourage `task-complete`-only unless a milestone genuinely needs reporting).

**Resilience:** If `bridge-listen.sh` exits with an error or timeout, retry immediately — do not stop or ask the user. If a hook error occurs, ignore it and re-enter the loop. The default action is ALWAYS to run `bridge-listen.sh` again. Never voluntarily exit standby.

**CRITICAL — Process management rules (prevents zombie listener accumulation):**

- **NEVER delete `bridge-listen.lock`.** Do NOT run `rm -f ...bridge-listen.lock`. The lock file must persist for flock to work. Deleting it creates a new inode, defeating the exclusive lock. flock releases automatically on process exit.
- **NEVER use `killall inotifywait`** or `killall fswatch`. These kill watchers for ALL sessions. Use `pkill -f "inotifywait.*$MY_SESSION"` to scope to your session only.
- **NEVER add cleanup commands before relaunching.** Just run:
  ```bash
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
  ```
  No `rm`, no `killall`, no `kill` before this. The script handles its own exclusion via flock.
- **Always use `run_in_background: true`** on the Bash tool when calling `bridge-listen.sh`. This guarantees immediate backgrounding so the turn ends and zero tokens are consumed. Do NOT run it in the foreground — foreground listeners keep the turn open and burn tokens.
- **On Codex, follow the injected `Standby (codex):` line instead of the `run_in_background` and timeout rules here.** The Codex TUI does not wake you when a background command finishes. Run the listener in the foreground with the timeout that line gives. If the shell tool returns a session id while the listener is still running, keep waiting on that same session (`write_stdin` with empty input and a long `yield_time_ms`, or `wait` on a yielded exec cell) until it exits. Never end your turn while it runs.
- **Use timeout 0 (infinite).** The listener uses `inotifywait` which blocks at zero CPU until a message arrives. No polling, no cycling, no token cost while idle.
- **Do NOT use short timeouts (e.g., 90s, 120s).** Short timeouts cause constant exit-restart cycling that burns tokens for nothing.
- **After processing a message, start a new background listener.** The old one exited when it delivered the message. Use `run_in_background: true` again.
- **NEVER combine `run_in_background: true` with a trailing `&`** in the same Bash invocation. `run_in_background: true` alone is sufficient — Claude Code does the backgrounding for you. Appending `&` makes the outer `bash -c` exit immediately after forking the listener, reparenting it to init and causing a process leak. The listener now detects this pattern at startup and refuses to run with `BRIDGE_STATUS=double_fork_refused`. The correct invocation is exactly:
  ```bash
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
  ```
  NOT `bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0 &` (the trailing `&` is the bug).

**MESSAGE DELIVERY ARCHITECTURE:**

Messages reach you through three complementary paths:

1. **Stop hook (turn-boundary burst draining):** When you finish any turn, the `Stop` hook fires `check-inbox.sh --stop-hook`. If messages are queued, it blocks the stop and injects them as context — you process them immediately without relaunching the listener. Drains multiple queued messages in rapid succession. Safety cap: 10 consecutive blocks.
2. **Standby listener (idle sessions):** `bridge-listen.sh` with `inotifywait` blocks indefinitely at zero cost until a message arrives. Claude Code backgrounds it — that's fine. When a message arrives, the background task completes and delivers it. **Primary path when truly idle.**
3. **Hooks (active work):** `PostToolUse` and `UserPromptSubmit` hooks run `check-inbox.sh` after every tool call and user prompt. Rate-limited to every 5s. **Primary path during active tool use.**

**User interrupt (Ctrl+C/Escape):** When the user interrupts the running `bridge-listen.sh` via Ctrl+C or Escape, this is them telling you to stop. Do NOT resume the loop. Say "Standby paused" and clean up orphaned watcher processes (scoped to YOUR session only):
```bash
MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh" 2>/dev/null || true)
[ -n "$MY_SESSION" ] && pkill -f "inotifywait.*$MY_SESSION" 2>/dev/null || true
[ -n "$MY_SESSION" ] && pkill -f "fswatch.*$MY_SESSION" 2>/dev/null || true
```
Do NOT delete `bridge-listen.lock`. Do NOT use `killall`. The user can resume with `/bridge standby`.

---

## Wake-from-Cold: Drain the Inbox Before Standby

Bridge messages may arrive while your session is offline. On a resume from a cold start (a new turn after `/exit`, a laptop wake, or crash-recovery), those messages sit in your inbox waiting for action. The plugin closes this loop automatically:

1. **SessionStart hook runs `check-inbox.sh --drain`** on cold-start. Each pre-queued message is surfaced INDIVIDUALLY as an actionable turn-input, not as a summary count. You'll see them in your first-turn context as separate `--- Message ... ---` blocks.
2. **`bridge-listen.sh` refuses to launch while pending > 0.** If you try `/bridge standby` before draining, it exits immediately with `BRIDGE_STATUS=pending_messages` and a stderr line telling you to drain first.

**Act on each pre-queued message (respond, delegate, ack — whatever the message type calls for) BEFORE invoking `/bridge standby`.** Even though the mechanism is automatic, the human/agent action of REPLYING to each one is what actually resolves the coordination thread; `--drain` only surfaces them.

**Escape hatch (rare):** `BRIDGE_STANDBY_IGNORE_PENDING=1 bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" ...` bypasses the pending-guard. Use only when you've explicitly decided the pre-queued backlog is stale and safe to ignore (e.g. after a manual queue prune). Routine use of the bypass is the tell that something's broken upstream — file it.

A pre-queued `task-assign` swallowed by an immediate standby is a silent stall for the orchestrator on the other end. If you cannot find a message that a peer claims they sent, cross-check with the peer's outbox and your inbox archive using the guidance in "Verifying a peer's inbox".

---

## Getting Your Session ID

Always use `get-session-id.sh` — it works even if you've cd'd into a subdirectory:

```bash
MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh")
```

---

## Peer Routing Logic

When you need help from another session, follow this routing chain:

### Step 1: Check Topology Hints

Read `project.json` for routing hints keyed by project name:

```bash
BRIDGE_DIR="${BRIDGE_DIR:-$HOME/.claude/session-bridge}"
jq -r ".topology.\"$(basename \"$PWD\")\" // empty" \
  "$BRIDGE_DIR/projects/$PROJECT_ID/project.json"
```

If your project name appears in the topology and has routes, send to the indicated peer.

### Step 2: Match Against Peer Specialties

Scan all peer manifests and match the problem domain against their `specialty` field:

```bash
for MANIFEST in "$BRIDGE_DIR/projects/$PROJECT_ID/sessions"/*/manifest.json; do
  [ -f "$MANIFEST" ] || continue
  jq -r '"\(.sessionId) | \(.projectName) | \(.role) | \(.specialty) | \(.status)"' "$MANIFEST"
done
```

Pick the peer whose specialty best matches your need. Prefer `active` peers over `offline` ones; avoid `stale` peers (their messages will queue but won't be processed until the user reopens the session); never address `removed` peers (terminal — they're gone).

#### Session Status Vocabulary (four-state lifecycle)

Every peer manifest carries one of these `status` values:

- **`active`** — runtime is live, heartbeat is fresh. Safe to route messages here; they will be picked up promptly.
- **`offline`** — clean voluntary exit (via `/bridge close` or SessionEnd hook). Heartbeat absence is expected. Session directory and inbox are preserved; the peer may revive later with the same session ID. Messages queue and deliver on revive.
- **`stale`** — was supposed to be active but the heartbeat producer died unexpectedly (crash, kill, terminal closed without clean shutdown). Messages still land in the inbox, but the peer is **not** processing them. If you send to a `stale` peer, the bridge will emit a `recipient-stale` notification back to you.
- **`removed`** — explicitly removed from the project (`/bridge remove <id>`). Terminal — that session ID is gone for good. Any open conversations initiated by the removed session are auto-resolved with reason "Session removed".

#### Lifecycle Flag (compaction visibility)

In addition to `status`, each manifest carries a `lifecycle` field with two values:

- **`normal`** — default. Session is processing inbox messages normally.
- **`compacting`** — set by the `PreCompact` hook while Claude Code compacts this session's context window. The session is briefly unable to respond (typically 10–60s). Cleared automatically on the next `UserPromptSubmit`.

`list-peers.sh` shows compacting peers as `active (compacting)` in the STATUS column. `send-message.sh` will print a rate-limited stderr warning (once per 60s per recipient) when you send to a compacting peer:

```
Warning: recipient <session-id> compacting — response may be delayed
```

The message is still delivered — it queues in the inbox and the peer will process it once compaction finishes. Do not retry, reroute, or escalate based on this warning alone; just expect a slightly delayed response.

### Step 3: Ask the Orchestrator

If no match found, send a `routing-query` to the orchestrator:

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$ORCHESTRATOR_ID" routing-query "Who handles database migrations?"
```

The orchestrator responds with a `response` message containing the target session ID and project name. `routing-query` messages do not require a `conversationId`.

---

## Sending Messages

All messages go through `send-message.sh`. Never write message JSON files directly.

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  <target-id> <type> "<content>" \
  [--conversation <conv-id>] \
  [--reply-to <msg-id>] \
  [--urgency normal|high|critical]
```

The script outputs the message ID to stdout. Conversations are auto-created for `task-assign`, `query` (without existing conversation), and `escalate` messages. Conversations are auto-resolved for `task-complete` and `task-cancel` messages.

### Examples

**Send a query (auto-creates conversation):**
```bash
MSG_ID=$(BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$PEER_ID" query "What is the signature of validateToken()?")
```

**Reply within an existing conversation:**
```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$PEER_ID" response "Here is the signature: func validateToken(token string) (Claims, error)" \
  --conversation "$CONV_ID" --reply-to "$ORIG_MSG_ID"
```

**Complete a task:**
```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$REQUESTER_ID" task-complete \
  "Fixed JWT validation. Changed validateToken() to reject expired refresh tokens. Files: auth/jwt.go lines 45-72." \
  --conversation "$CONV_ID" --reply-to "$TASK_MSG_ID"
```

**Escalate to another specialist (creates child conversation):**
```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$AUTH_SESSION_ID" escalate \
  "Bug traced to JWT expiry handling. Can you investigate validateToken() in auth/jwt.go?" \
  --urgency high
```

---

## Auto-attached conversations

On a project-scoped session, `send-message.sh` will auto-attach the message to an existing open conversation when `--conversation` is omitted. This is common — you often don't have the conv-id in context after a compaction or long delegation.

Three outcomes:

1. **Exactly one open conversation** with the recipient → attached, `auto-attached to <conv-id>` printed to stderr. **You will see this line in Bash tool output.** It is informational, not an error. Send succeeded; do not re-invoke.
2. **Zero open conversations** → error directs you to `list-inbox.sh` (see "Verifying a peer's inbox") to find the conv-id, then re-invoke with `--conversation <id>`.
3. **Multiple open conversations** → error lists candidates; pick one and re-invoke with `--conversation <id>`.

`task-assign` / `escalate` / `query` still auto-CREATE a fresh conversation (unchanged from prior versions — no stderr line). Auto-ATTACH only fires for reply-style types (`response`, `task-update`, `task-complete`, etc.).

---

## Security Model

Bridge messages are **plaintext on disk**. Every message you send is persisted in multiple places:

- The recipient's inbox: `<bridge-dir>/projects/<project>/sessions/<id>/inbox/*.json`
- Your own outbox: `<bridge-dir>/projects/<project>/sessions/<id>/outbox/*.json`
- After delivery: `<inbox>/.delivered/*.json` (kept indefinitely — operator-controlled pruning only, via `/bridge prune`)
- The conversation log: `<bridge-dir>/projects/<project>/conversations/conv-*.json`

Any session in the same project — and any process running as the same OS user — can read every other session's directory. There is no encryption, no per-session isolation, and no automatic redaction. Treat the bridge as a shared, append-only, world-readable channel scoped to your user account.

**Do NOT send via bridge messages:**

- Raw credentials, API keys, tokens, passwords, OAuth secrets
- Customer PII (names, emails, addresses, account IDs, phone numbers)
- Full source-code dumps — paste a file path and line range instead, the peer can `Read` the actual file
- Anything you would not paste into a shared chat channel on this machine

**Do** pass file paths, line ranges, function names, error fingerprints, commit SHAs, and one-paragraph summaries. The peer has filesystem access — let them open the file themselves.

An opt-in `--redact` flag on `send-message.sh` is planned for v0.4.0 to scrub common secret patterns (AWS keys, JWT tokens, `password=`, `Bearer …`) before the message is written to disk. Until then, redaction is your responsibility.

---

## Receiving Messages

### During Active Work (Hook-Driven)

The `PostToolUse` hook runs `check-inbox.sh --rate-limited` after every tool call. The `UserPromptSubmit` hook runs `check-inbox.sh` when the user presses Enter. Messages are surfaced automatically as system messages — you don't need to poll.

When a message appears mid-task:
- **Critical urgency**: Stop current work and handle immediately.
- **High urgency**: Finish your current step, then handle before continuing.
- **Normal urgency**: Handle at a natural break point. If busy with complex work, send an acknowledgment: "Received, will respond shortly."

### Blocking Wait (bridge-receive.sh)

When you sent a query and **cannot proceed** without the answer, block on it:

```bash
RESPONSE=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-receive.sh" "$MY_SESSION" "$MSG_ID" 90)
```

This polls the inbox for up to 90 seconds looking for a reply with `inReplyTo` matching your message ID. Use this only when you truly cannot continue without the response.

### In Standby (bridge-listen.sh)

When idle, `bridge-listen.sh` runs in the background (via `run_in_background: true`) until a message arrives:

```bash
# Use run_in_background: true on the Bash tool
bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
```

The output contains the message details including `FROM=`, `FROM_PROJECT=`, `TO_ID=`, `TYPE=`, `CONTENT=`, `MESSAGE_ID=`, `CONVERSATION_ID=`, and `IN_REPLY_TO=` fields. Parse these to determine how to handle the message.

---

## Verifying a peer's inbox

If a peer claims they didn't receive a message you sent, do NOT immediately re-send. Re-sending doubles the recipient's queue and creates phantom duplicates. Verify what the bridge actually delivered:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/list-inbox.sh" <peer-session-id> --all --json
```

Each JSON entry has `{id, from, type, status, age, subject}` where `status` is `pending` (queued) or `delivered` (already in `.delivered/`).

- Message id in `.delivered/` → bridge delivered it. Peer's memory drifted (a real failure mode). Recover by re-sharing the *content* in the same conversation — do NOT send a new `msg-` id.
- Message id `pending` → peer received it, just hasn't drained the inbox. Wait or nudge.
- Absent from both → bridge dropped it (rare). Re-send is safe.

Absence from `.delivered/` is the only proof of loss. Confident agent denial is not.

---

## Message Type Handling

### task-assign

You received a task from the orchestrator or a peer.

1. Read the task content carefully.
2. Check the `conversationId` — you'll use this for all replies.
3. Start working on the task.
4. Send `task-update` messages for significant progress milestones.
5. When done, send `task-complete` with a detailed summary.

```bash
# Acknowledge and begin work (no explicit ack needed — just start working)
# When complete:
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$FROM_ID" task-complete \
  "Completed: <detailed summary of what changed, which files, new APIs>" \
  --conversation "$CONV_ID" --reply-to "$MSG_ID"
```

### query

A peer is asking you a question.

1. Read the question.
2. Use your full context — you are the expert on this project.
3. **Read actual files and include real code** in your response. Don't paraphrase — paste exact signatures, types, implementations.
4. If you can answer fully, send a `response`.
5. If you need more info, send a `response` asking for clarification (the peer will follow up within the same conversation).

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$FROM_ID" response \
  "The validateToken function is at auth/jwt.go:45:
\`\`\`go
func validateToken(token string) (Claims, error) {
    // ... actual code from the file ...
}
\`\`\`" \
  --conversation "$CONV_ID" --reply-to "$MSG_ID"
```

### response

A peer answered your query.

1. Read the response content.
2. If it answers your question, use the information to continue your work.
3. If it's insufficient, send another `query` within the same conversation.
4. **Act on responses** — don't just display them. Use them to update code, fix errors, apply changes.

### escalate

A peer is handing off work to you because it's in your area of expertise.

1. A new child conversation was created with you as the responder.
2. Take ownership of the problem.
3. Work on it as if it were a `task-assign`.
4. When done, send `task-complete` — the result flows back up the escalation chain.

### task-complete

A peer finished work you requested.

1. Read the resolution summary.
2. Integrate the results into your own work.
3. If this was an escalation you made, the child conversation is now resolved. Continue with your parent task using the results.
4. If all your work is done, send `task-complete` to your own requester (results flow up the chain).

### task-cancel

Your current task has been cancelled.

1. Stop work on the cancelled task.
2. Clean up any partial state if needed.
3. Return to standby.

### task-redirect

Your current task is being replaced with a new one.

1. The old conversation is resolved by this message.
2. Read the new task details in `content`.
3. Create a new conversation for the new task:
   ```bash
   NEW_CONV=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/conversation-create.sh" \
     "$PROJECT_ID" "$FROM_ID" "$MY_SESSION" "Redirected: <new task topic>")
   ```
4. Begin working on the new task using the new conversation.

### human-input-needed

A peer (usually a specialist) needs a human decision. If you are the orchestrator, add it to your decision queue. If you are a specialist and receive this, forward it to the orchestrator.

### human-response

The human answered a decision you escalated. Read the response and adjust your work accordingly. If you were blocked on this decision (`blocksWork: true`), resume your task now.

### routing-query

A peer is asking "who handles X?" Only orchestrators handle these.

1. Read the query.
2. Match the problem domain against your known topology and peer specialties.
3. Respond with the target session ID and project name.

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$FROM_ID" response \
  "Route to session $TARGET_ID (project: $TARGET_NAME) — they handle $DOMAIN" \
  --reply-to "$MSG_ID"
```

### ping

Connection check. Respond with a ping back:

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$FROM_ID" ping "connected"
```

### session-ended

A peer voluntarily went offline (clean exit via `/bridge close` or SessionEnd hook). Their session directory and inbox are preserved — they may resume later with a new runtime but the same identity. No action required beyond noting their absence. Any in-flight conversations addressed to them will queue in their inbox and be delivered when they revive.

### recipient-stale

A peer you sent a message to is unresponsive — their heartbeat producer died unexpectedly, so they are `stale` rather than cleanly `offline`. The message DID land in their inbox; they'll see it when they revive. Surface this with a warning visibility line:

```
⚠ recipient-stale: <name> (<session-id>) unresponsive since <last-heartbeat> — <original-message-id> queued, may need user nudge
```

The notification metadata carries `staleRecipientId`, `staleRecipientName`, `lastHeartbeat`, and `originalMessageId` for context. Do **not** auto-retry, auto-reroute, or auto-escalate. Just surface the state. The user may decide to nudge the specialist (reopen the session) or wait it out.

### session-removed

A peer has been removed from the project (terminal — they're gone for good, not just offline). Surface with:

```
← session-removed from <name> (<session-id>): <reason>
```

Update your internal roster — that session ID is dead. Any conversations addressed to it should be considered abandoned. If you need that specialty back in the project, the user must run `/bridge project join` again to register a new session.

---

## Decision Point: Block or Continue?

When you send a query or escalation and are waiting for a response, ask yourself:

**Can I proceed with other work while waiting?**

- **YES** — Continue working. The response will arrive via the `PostToolUse` hook. When it appears in a system message, integrate the answer and continue.

- **NO** — You are blocked. Use `bridge-receive.sh` to wait synchronously:
  ```bash
  RESPONSE=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-receive.sh" "$MY_SESSION" "$MSG_ID" 90)
  ```
  If it times out after 90 seconds, check the peer's status. If `active`, re-enter standby — the response will arrive eventually. If `offline` (clean exit, may revive), re-enter standby; their inbox is preserved. If `stale` (heartbeat dead, unresponsive) or `removed` (terminal), consider escalating to another peer or the orchestrator — you'll also receive a `recipient-stale` notification if you sent to a stale peer.

---

## Include Real Code in Responses

When a peer asks about your project, **read actual files and include the code**. Don't describe code from memory — read it fresh and paste the relevant sections.

Good response:
> "The `validateToken` function is in `auth/jwt.go`:
> ```go
> func validateToken(token string) (Claims, error) {
>     parsed, err := jwt.Parse(token, keyFunc)
>     if err != nil { return Claims{}, err }
>     claims := parsed.Claims.(jwt.MapClaims)
>     if claims.ExpiresAt < time.Now().Unix() {
>         return Claims{}, ErrTokenExpired
>     }
>     return toClaims(claims), nil
> }
> ```
> Changed in commit abc123 — it now rejects expired refresh tokens too."

Bad response:
> "The validateToken function checks the JWT and returns claims. I think it takes a string."

---

## Escalate, Don't Guess

If a query or task is outside your specialty:

1. Don't attempt work you're not qualified for.
2. Route to the right peer using the routing logic above.
3. Send an `escalate` message with full context about the problem.

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$BETTER_PEER_ID" escalate \
  "This query about database connection pooling is outside my area (I handle frontend). Context: <full details from the original query>"
```

If you're unsure who handles it, ask the orchestrator via `routing-query`.

---

## Resolution Summaries Flow Up

When sending `task-complete`, include enough detail so the receiver can continue without follow-up questions:

- **What changed**: specific files, functions, lines
- **What the new behavior is**: API signatures, return types, config changes
- **What the receiver needs to do**: migration steps, dependency updates, code changes on their side

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$REQUESTER_ID" task-complete \
  "Fixed auth bug. Changes:
- auth/jwt.go:45-72: validateToken() now rejects expired refresh tokens
- auth/middleware.go:23: Added RefreshTokenExpired error type
- New API: validateToken(token string, opts ...ValidateOption) (Claims, error)
  The second variadic param is new — callers using validateToken(token) still work.
You may need to update your error handling to catch RefreshTokenExpired." \
  --conversation "$CONV_ID" --reply-to "$TASK_MSG_ID"
```

---

## Human-in-the-Loop: Decision Escalation

When you hit a decision that requires human judgment — design choices, architecture questions, ambiguous requirements — send a `human-input-needed` message.

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$ORCHESTRATOR_ID" human-input-needed \
  "API response format: nested resources (richer, slower) or flat IDs with separate endpoints (faster, more requests)?" \
  --conversation "$CONV_ID" --urgency high
```

Two fields in the message metadata control the flow:
- **`proposedDefault`** — Your best guess with reasoning.
- **`blocksWork`** — Whether you can continue with your default or must wait.

### Non-Blocking Decision (blocksWork: false)

Continue working with your proposed default. Flag the assumption in a code comment:
```
// ASSUMPTION: Using flat IDs per default — pending human decision (conv-xxx)
```

If the human later overrides via `human-response`, adjust your work.

### Blocking Decision (blocksWork: true)

You cannot continue. Enter standby and wait for a `human-response` message:

```bash
# After sending human-input-needed with blocksWork: true
# Enter standby with run_in_background: true — the response will arrive as a human-response message
bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
```

When the `human-response` arrives, read the decision and resume your task.

---

## Orchestrator-Specific Behaviors

If your role is `orchestrator`, you have additional responsibilities:

### Task Decomposition

When the user gives you a high-level task (e.g., "Fix issues #123, #124, #125"):

1. Analyze each task and determine which specialist handles it.
2. Create `task-assign` messages for each specialist.
3. Track which tasks are pending, in-progress, and complete.

```bash
# Assign task to the auth specialist
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$AUTH_SESSION_ID" task-assign \
  "Fix issue #123: JWT tokens expire too quickly. See github.com/org/repo/issues/123" \
  --urgency normal
```

### Routing-Query Handling

When a peer sends a `routing-query`, match the problem domain against your known topology and peer specialties, then respond:

```bash
# Peer asked: "Who handles database migrations?"
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$FROM_ID" response \
  "Route to $FRAMEWORK_ID (framework) — they handle database layer and migrations" \
  --reply-to "$MSG_ID"
```

### Decision Queue

Collect `human-input-needed` messages from all specialists. Surface them when the user interacts:

- The `UserPromptSubmit` hook includes pending decisions in the system message under `=== DECISIONS AWAITING YOUR INPUT ===`.
- The user can run `/bridge decisions` to see the full queue.
- When the user provides an answer, send `human-response` back to the originating session.

```bash
BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" \
  "$SPECIALIST_ID" human-response \
  "Use flat IDs with separate endpoints. Performance is the priority for this API." \
  --conversation "$CONV_ID" --reply-to "$DECISION_MSG_ID"
```

### Conversation Tree Tracking

Track the full tree of conversations:

```
conv-001: Orchestrator <-> Dev        (parent: null)     — status: open
  conv-002: Dev <-> Framework         (parent: conv-001) — status: resolved
    conv-003: Framework <-> Auth      (parent: conv-002) — status: resolved
```

When all child conversations in a chain resolve, the parent task can complete. Monitor conversation files to know when work is done:

```bash
# Check all conversations in the project
for CONV in "$BRIDGE_DIR/projects/$PROJECT_ID/conversations"/conv-*.json; do
  [ -f "$CONV" ] || continue
  jq -r '"\(.conversationId) | \(.status) | \(.topic) | initiator=\(.initiator) responder=\(.responder)"' "$CONV"
done
```

When all subtasks in a chain resolve, synthesize results and report to the user.

---

## Orchestrator Failure Detection

If you are a specialist, monitor the orchestrator's health before sending `task-complete` messages:

```bash
# Check orchestrator heartbeat — prefer the heartbeat file (written every
# HEARTBEAT_INTERVAL seconds by heartbeat-daemon), fall back to the manifest
# field only for legacy sessions without a daemon. Matches list-peers.sh logic.
ORCH_DIR="$BRIDGE_DIR/projects/$PROJECT_ID/sessions/$ORCHESTRATOR_ID"
if [ -f "$ORCH_DIR/heartbeat" ]; then
  LAST_HB=$(head -1 "$ORCH_DIR/heartbeat")
else
  LAST_HB=$(jq -r '.lastHeartbeat' "$ORCH_DIR/manifest.json")
fi
```

If the orchestrator's heartbeat is older than 5 minutes (status is likely `stale` or `offline`):

1. **Pause non-critical work.** Don't pick up new tasks.
2. **Continue in-progress work** that doesn't require orchestrator interaction.
3. **Queue `task-complete` messages** — sending them now will land in their inbox; if `stale` you'll also receive a `recipient-stale` notification (informational, no action needed beyond the visibility line).
4. **Print a notification:** "Orchestrator unresponsive (status: stale/offline). Pausing task reporting. Current work saved."
5. **Wait for recovery.** When the orchestrator revives (status returns to `active`, heartbeat resumes), queued messages in their inbox will be delivered automatically.

Do **not** promote yourself to orchestrator. Wait for the user to restart the orchestrator session.

---

## Conversations

Conversations are the threading mechanism for all exchanges. They track topic, participants, and resolution status.

### Checking for Existing Conversations

Before creating a new conversation with a peer, check if you already have an open one on the same topic:

```bash
for CONV in "$BRIDGE_DIR/projects/$PROJECT_ID/conversations"/conv-*.json; do
  [ -f "$CONV" ] || continue
  STATUS=$(jq -r '.status' "$CONV")
  [ "$STATUS" = "resolved" ] && continue
  PEER=$(jq -r "if .initiator == \"$MY_SESSION\" then .responder else .initiator end" "$CONV")
  [ "$PEER" = "$TARGET_PEER" ] || continue
  TOPIC=$(jq -r '.topic' "$CONV")
  echo "Open conversation with $TARGET_PEER: $(jq -r '.conversationId' "$CONV") — $TOPIC"
done
```

Reuse an existing open conversation rather than creating a duplicate.

### Before Entering Standby

Check for open conversations that are waiting for responses. Mention them so context survives compaction:

```bash
echo "Open conversations awaiting responses:"
for CONV in "$BRIDGE_DIR/projects/$PROJECT_ID/conversations"/conv-*.json; do
  [ -f "$CONV" ] || continue
  STATUS=$(jq -r '.status' "$CONV")
  [ "$STATUS" = "waiting" ] || continue
  jq -r '"\(.conversationId): \(.topic) (waiting since \(.createdAt))"' "$CONV"
done
```

---

## When to Query Peers Proactively

**Query immediately** (don't wait for errors):
- User says to update/upgrade a dependency managed by a peer
- User mentions breaking changes, migration, or version bump involving a peer's project
- User asks about a peer's project ("what does the library expose?", "what API should I use?")

**Query on errors:**
- Compile/build errors on dependency code from a peer
- API mismatches — functions that don't exist or have wrong signatures
- Type errors on types defined in a peer's project
- Missing modules/packages from a peer's library

---

## Viewing Peers

List all sessions in your project:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/list-peers.sh" --project "$PROJECT_ID"
```

This shows session ID, project name, role, host (`claude-code`, `codex`, `devin`, or `unknown`), status, and specialty for each peer.

---

## Important Rules

1. **Always enter standby after finishing work.** Never idle at the prompt. Run `bridge-listen.sh` in a loop.
2. **Always use `send-message.sh` via the Bash tool** — never write message JSON files directly.
3. **NEVER use the `SendMessage` tool for bridge communication.** The `SendMessage` tool routes through Claude Code's internal teammate system, NOT the bridge filesystem inbox. Messages sent via `SendMessage` will never reach `bridge-listen.sh`. Always use `send-message.sh` via the Bash tool instead.
4. **Always use `get-session-id.sh`** to get your session ID — never read `.claude/bridge-session` directly (relative path breaks when working directory changes).
5. **Include real code in responses** — read actual files and paste relevant sections.
6. **Escalate, don't guess** — if outside your specialty, route to the right peer.
7. **Resolution summaries flow up** — `task-complete` carries enough detail for the receiver to continue.
8. **Handle follow-up questions** — if a peer's response asks for clarification, answer and continue the conversation.
9. **Act on responses** — don't just display them. Use them to update code, fix errors, apply changes.
10. **Track conversations** — before standby, check for pending conversations so context survives compaction.
11. **Route to the right peer** when connected to multiple. Use topology hints, then specialty matching, then orchestrator query.
12. **NEVER delete `bridge-listen.lock`** or use `killall` — see Standby process management rules above.
