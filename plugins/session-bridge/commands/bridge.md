---
name: bridge
description: Peer-to-peer communication between Claude Code sessions - start, connect, listen, ask, peers, status, inbox, close, remove, prune
argument-hint: "<action> [args]"
allowed-tools:
  - Bash
  - Read
  - Write
---

# Bridge Command

Manage cross-session communication with other Claude Code instances on this machine.

**IMPORTANT:** To get your session ID, always use:
```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh"
```
This works even if you've cd'd into a subdirectory. NEVER use `$(cat .claude/bridge-session)` directly — it's a relative path and breaks when the working directory changes.

**SECURITY:** Bridge messages persist as plaintext in inboxes, outboxes, `.delivered/` archives, and conversation logs — any peer in the same project (or any process running as you) can read them. Do NOT send raw credentials, API keys, customer PII, or full source-code dumps via `/bridge ask`, `/bridge standby` replies, or `send-message.sh` — pass file paths and line ranges instead so the peer reads the file themselves. An opt-in `--redact` flag is planned for v0.4.0. See `skills/bridge-awareness/SKILL.md` § "Security Model" for the full threat model.

## Actions

Parse the user's argument to determine the action:

---

## Project Commands

### `project create <name>`

Create a new multi-session project.

1. Run:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/project-create.sh" "<name>"
   ```
2. If successful, display:
   ```
   Project "<name>" created!
   Other sessions can join with: /bridge project join <name>
   ```
3. If it fails (project already exists), tell the user.

### `project join <name> [--role <role>] [--specialty "<desc>"] [--name "<name>"]`

Join a project and register this session.

1. Build the command with any provided flags:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/project-join.sh" "<name>" --role <role> --specialty "<desc>" --name "<name>"
   ```
   Defaults: `--role specialist`, `--specialty ""`, `--name` is the basename of the current working directory.
2. Capture the session ID from stdout.
3. Display:
   ```
   Joined project "<name>"!
   Session ID: <session-id>
   Role: <role>
   Use /bridge standby to start listening for messages.
   Use /bridge peers to see other sessions in this project.
   ```
4. If it fails (project doesn't exist), suggest `/bridge project create <name>` first.

### `project list`

List all projects on this machine.

1. Run:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/project-list.sh"
   ```
2. Display the formatted table of projects, session counts, and creation dates.
3. If no projects exist, suggest `/bridge project create <name>`.

---

## Session Commands

### `peers`

List sessions in the current project (or all sessions if not in a project).

1. Check if this session belongs to a project:
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh" 2>/dev/null) || true
   ```
2. Run list-peers with project filter if applicable:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/list-peers.sh"
   ```
   Or with project filter:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/list-peers.sh" --project "<project-name>"
   ```
3. Display the formatted table. Highlight which session is "you" by matching against `MY_SESSION`.

### `status`

Show current bridge state including conversations, pending decisions, and message counts.

1. Get session ID:
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh")
   ```
   If it fails, say "Bridge is not active. Run `/bridge project join <name>` or `/bridge start` to begin."

2. Find the project and session directory. Check project-scoped paths first:
   ```bash
   # Find project membership
   PROJECT_INFO=$(find ~/.claude/session-bridge/projects/*/sessions/"$MY_SESSION"/manifest.json -exec jq -r '.projectId' {} \; 2>/dev/null | head -1)
   ```

3. Display session info:
   ```
   Bridge Status
   Session ID: <id>
   Project: <project-name> (or "none — ad-hoc mode")
   Role: <role>
   Specialty: <specialty>
   ```

4. Count pending (unread) messages in inbox.

5. Count messages in outbox (sent).

6. If in a project, list active conversations:
   ```bash
   # List conversations involving this session
   find ~/.claude/session-bridge/projects/<project>/conversations/ -name "conv-*.json" -exec jq -r 'select(.status != "resolved") | "\(.id) | \(.topic) | \(.status)"' {} \; 2>/dev/null
   ```

7. Display summary:
   ```
   Connected Peers:
   - auth-server (abc123) - specialist - active
   - framework (def456) - specialist - active

   Active Conversations: 3
   - conv-a1b2c3: "Fix JWT validation" (waiting)
   - conv-d4e5f6: "Database migration" (open)

   Inbox: 2 pending messages
   Outbox: 5 messages sent

   Pending Decisions: 1 (run /bridge decisions to see)
   ```

### `standby`

Enter standby mode — continuously wait for peer messages and handle them. This dedicates the session to handling bridge messages using YOUR FULL CONTEXT.

**This is a loop. You MUST keep listening until the user interrupts (Ctrl+C).**

**Auto-register:** First, check if this session has a bridge:
```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh"
```
If it exits with code 1, tell the user: "No active bridge session. Run `/bridge project join <name>` first, or `/bridge start` for ad-hoc mode." and stop.

Store the session ID in a variable (e.g., `MY_SESSION`) for use throughout the loop.

If the injected context has a `Standby (<host>):` line, follow it instead of the background launch.

The loop:

1. Tell the user: "Standing by for messages... (Ctrl+C to stop)"
2. Run the listen script with YOUR session ID and timeout 0 (infinite), using `run_in_background: true` on the Bash tool. This immediately backgrounds the command so the turn ends and zero tokens are consumed while idle. The listener blocks via `inotifywait` at zero CPU until a message arrives.
   ```bash
   # IMPORTANT: call this with run_in_background: true on the Bash tool
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
   ```
   After launching the background listener, emit the single-line visibility marker `→ standby` and **end your turn**. Do NOT call any more tools or keep the turn open. You will be automatically notified when the listener completes.
   **On Codex, follow the injected `Standby (codex):` line instead of this step:** run the listener in the foreground and keep waiting on its session until it exits. Codex does not notify you when a background command completes, so do not end your turn while the listener runs.
3. When the background listener completes, **parse the first line** of its output to decide what to do:
   - `BRIDGE_STATUS=delivered` — a message arrived. Remaining lines before `---` are metadata (MESSAGE_ID, FROM_ID, TO_ID, FROM_PROJECT, TYPE, IN_REPLY_TO, CONV_ID); lines after `---` are the content. Proceed to step 4.
   - `BRIDGE_STATUS=already_running` — your previous listener is still alive. Claude Code and Devin: do **nothing**, do **not** relaunch, do **not** emit any visibility line. End the turn silently. On Codex, `already_running` means a listener you can no longer see is still running (Esc leaves it alive): wait on its session id if you still have it, otherwise tell the operator. Do not end the turn silently there.
   - `BRIDGE_STATUS=timeout` — relaunch with timeout 0.
   - No status line / empty output — legacy or transient state. Relaunch once.

4. Handle by message type. **Use `TO_ID` from the message metadata as your session ID** when sending responses. This is always correct regardless of working directory.

   **If TYPE=query**: Read the question. Formulate a helpful, concise answer using your full knowledge of this project. Send it:
   ```bash
   BRIDGE_SESSION_ID=<TO_ID> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <FROM_ID> response "Your answer here" --reply-to <MESSAGE_ID> --conversation <CONV_ID>
   ```

   **If TYPE=task-assign**: Read the task description. Acknowledge receipt, then begin working on the task. Send a progress update:
   ```bash
   BRIDGE_SESSION_ID=<TO_ID> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <FROM_ID> task-update "Acknowledged. Starting work on: <brief summary>" --reply-to <MESSAGE_ID> --conversation <CONV_ID>
   ```
   Then do the work. When finished, send task-complete:
   ```bash
   BRIDGE_SESSION_ID=<TO_ID> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <FROM_ID> task-complete "Done. <summary of what was done>" --reply-to <MESSAGE_ID> --conversation <CONV_ID>
   ```

   **If TYPE=escalate**: Another specialist is routing work to you. Handle like task-assign but note the escalation context. Work on the issue and send task-complete when done.

   **If TYPE=task-redirect**: The old task is cancelled. Read the new task details from the content and begin working on the new task. Create a new conversation for the new task via the send flow.

   **If TYPE=task-update**: Display the progress update to the user. Note the status and continue.

   **If TYPE=task-complete**: Display the result. The conversation is resolved. If this was a task you delegated, incorporate the result into your work.

   **If TYPE=task-cancel**: Stop work on the referenced task. Acknowledge to the user.

   **If TYPE=response**: Display the response content to the user.

   **If TYPE=human-input-needed**: Display the question to the user prominently. Show the proposed default if provided. Ask the user for their decision. When they respond, send it back:
   ```bash
   BRIDGE_SESSION_ID=<TO_ID> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <FROM_ID> human-response "User's decision here" --reply-to <MESSAGE_ID> --conversation <CONV_ID>
   ```
   **Then immediately go back to the listen loop** — do NOT stop after handling a human-input-needed message.

   **If TYPE=human-response**: This is the user's answer to a decision you escalated. Apply the decision and continue your work.

   **If TYPE=routing-query**: Someone is asking "who handles X?". If you're the orchestrator, analyze the query and respond with the appropriate session ID. If you're not the orchestrator, respond that you don't handle routing.

   **If TYPE=ping**: Send a ping back:
   ```bash
   BRIDGE_SESSION_ID=<TO_ID> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <FROM_ID> ping "connected"
   ```

   **If TYPE=session-ended**: Note it and tell the user: "Peer [FROM_PROJECT] disconnected."

5. **Before relaunching, emit the two visibility lines** so the user can see what happened without reading raw tool output:
   ```
   ← [msg-type] from [project] ([session-id]): [one-sentence summary under 20 words]
   → standby
   ```
   Summary rules:
   - One sentence, under 20 words. Describe the content ("finished migration X", "blocked on Y"), not the mechanics.
   - For `ping` / `session-ended`: omit the colon and summary: `← ping from auth (abc123)`.
   - For `query` / `human-input-needed`: prefix with `⚠` so the user spots it in scrollback: `⚠← query from …: <summary>`.
   - For `already_running` or `timeout`: emit nothing — silence is correct (on Codex, see `already_running` above).

6. **IMMEDIATELY go back to step 2.** Run `bridge-listen.sh` again with `run_in_background: true`, emit `→ standby`, and end your turn. Do NOT stop. Do NOT ask the user what to do next. **Note:** The `Stop` hook may catch additional queued messages before you go idle — if it injects more messages (you'll see "=== CLAUDE BRIDGE: N pending message(s) ===" context), handle those first, then relaunch the listener.

**CRITICAL — RESILIENCE RULES:**

- After handling each message, you MUST immediately run `bridge-listen.sh` again with `run_in_background: true`. This is a continuous loop.
- **If `bridge-listen.sh` exits with an error:** Retry immediately. Do not stop. Do not ask what to do. Just run it again. Transient errors (hook failures, timeouts, filesystem hiccups) are normal and resolve on retry.
- **If `bridge-listen.sh` times out (exit code 1):** This is normal — it means no message arrived within the timeout window. Run it again immediately.
- **If you receive a "UserPromptSubmit hook error" or similar:** Ignore the error and re-enter the listen loop. These are non-fatal.
- **NEVER say "stopping standby" or "exiting listen mode"** unless the user told you to stop. If you find yourself about to say that, run `bridge-listen.sh` instead.
- **If in doubt: run `bridge-listen.sh` again.** The default action is ALWAYS to continue listening.

**CRITICAL — PROCESS MANAGEMENT RULES (prevents zombie listener accumulation):**

- **NEVER delete `bridge-listen.lock`.** Do NOT run `rm -f ...bridge-listen.lock` before or after launching the listener. The lock file is a coordination point for flock — deleting it defeats the exclusive lock and causes duplicate listeners. flock releases automatically when the process exits.
- **NEVER use `killall inotifywait`** or `killall fswatch`. These are global kills that terminate watchers for ALL sessions, not just yours. If you need to kill your session's watcher, use `pkill -f "inotifywait.*$MY_SESSION"`.
- **NEVER add `rm -f` commands before relaunching** `bridge-listen.sh`. No cleanup is needed — just run the script directly:
  ```bash
  bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0
  ```
- **Always use `run_in_background: true`** on the Bash tool when calling `bridge-listen.sh`. This guarantees immediate backgrounding so the turn ends and zero tokens are consumed. Do NOT run it in the foreground — foreground listeners keep the turn open and burn tokens even while idle.
- **On Codex, follow the injected `Standby (codex):` line instead of the `run_in_background` and timeout rules here.** The Codex TUI does not wake you when a background command finishes. Run the listener in the foreground with the timeout that line gives. If the shell tool returns a session id while the listener is still running, keep waiting on that same session (`write_stdin` with empty input and a long `yield_time_ms`, or `wait` on a yielded exec cell) until it exits. Never end your turn while it runs.
- **Use timeout 0 (infinite).** The listener uses `inotifywait` which blocks at zero CPU until a file event occurs — no polling, no cycling, no token cost.
- **Do NOT use short timeouts (e.g., 90s, 120s).** Short timeouts cause the listener to exit on timeout, which triggers a restart cycle. Each cycle burns tokens for nothing.
- **After processing a message, start a new background listener.** The previous listener exited when it delivered the message. Use `run_in_background: true` again.
- **NEVER combine `run_in_background: true` with a trailing `&` in the same Bash invocation.** The two together create a double-fork: the outer `bash -c` exits immediately after forking the listener, the listener gets reparented to init, and it leaks because nothing supervises it. `run_in_background: true` alone does the backgrounding correctly. The listener detects this pattern at startup and refuses with `BRIDGE_STATUS=double_fork_refused`. Correct: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-listen.sh" "$MY_SESSION" 0`. Wrong: appending `&` to the same line.

**MESSAGE DELIVERY ARCHITECTURE:**

Messages reach you through three complementary paths:

1. **Stop hook (turn-boundary burst draining):** When you finish processing a message or any turn, the `Stop` hook fires `check-inbox.sh --stop-hook`. If messages are queued, it blocks the stop and injects them as context — you process them immediately without relaunching the listener. This drains multiple queued messages in rapid succession. Safety cap: 10 consecutive blocks, then allows stop.
2. **Standby listener (for idle sessions):** `bridge-listen.sh` with `inotifywait` blocks indefinitely at zero CPU/token cost until a message arrives. Claude Code backgrounds it — that's fine. When a message arrives, the background task completes and delivers it. **This is the primary path when truly idle.**
3. **Hooks (during active work):** `PostToolUse` and `UserPromptSubmit` hooks run `check-inbox.sh` after every tool call and user prompt. Rate-limited to every 5s. **This is the primary path during active tool use.**

Together these ensure messages are always delivered — the Stop hook for burst draining at turn boundaries, the standby listener for waking from idle, and PostToolUse/UserPromptSubmit hooks during active work.

**HOW THE USER STOPS STANDBY:**

The user stops standby by pressing **Ctrl+C** or **Escape** while `bridge-listen.sh` is running. When this happens:
1. Claude Code interrupts the running Bash command
2. **You MUST recognize this as the user wanting to stop.** Do NOT resume the loop.
3. Tell the user: "Standby paused. You can resume with `/bridge standby` or give me other instructions."
4. Clean up any orphaned watcher processes (scoped to YOUR session only):
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh" 2>/dev/null || true)
   if [ -n "$MY_SESSION" ]; then
     pkill -f "inotifywait.*$MY_SESSION" 2>/dev/null || true
     pkill -f "fswatch.*$MY_SESSION" 2>/dev/null || true
   fi
   ```
   Do NOT delete `bridge-listen.lock`. Do NOT use `killall`.

**How to distinguish user interrupt vs system error:**
- **User interrupt** = Ctrl+C/Escape: the Bash tool is cancelled and you regain control. The user is waiting for you. **Stop the loop.**
- **Script error** = `bridge-listen.sh` returns an exit code but you're still in your loop context (no tool cancellation). **Retry the loop.**

### `decisions`

Show pending human-input-needed messages that require the user's decision.

1. Get session ID and project:
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh")
   ```
   If it fails, say "Bridge is not active."

2. Find the project this session belongs to:
   ```bash
   PROJECT_ID=$(find ~/.claude/session-bridge/projects/*/sessions/"$MY_SESSION"/manifest.json -exec jq -r '.projectId' {} \; 2>/dev/null | head -1)
   ```

3. Scan all inboxes in the project for human-input-needed messages:
   ```bash
   find ~/.claude/session-bridge/projects/"$PROJECT_ID"/sessions/*/inbox/ -name "*.json" \
     -exec jq -r 'select(.type == "human-input-needed" and .status == "pending") | "[\(.id)] from \(.metadata.fromProject // .from): \(.content)"' {} \; 2>/dev/null
   ```

4. Display the decision queue:
   ```
   === DECISIONS AWAITING YOUR INPUT ===

   1. [msg-abc123def456] from auth-server:
      "Should we use RS256 or HS256 for JWT signing? RS256 is more secure but
       requires key management. Proposed default: RS256"

   2. [msg-xyz789abc012] from framework:
      "The database migration will drop the legacy_users table. 47 rows affected.
       Proceed? Proposed default: Yes, data has been migrated"

   Reply to a decision with:
   BRIDGE_SESSION_ID=<your-session> bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" <from-id> human-response "Your decision" <message-id>
   ```

5. If no decisions are pending, say "No pending decisions."

### `inbox [<session-id>] [--pending|--delivered|--all] [--since N(s|m|h|d)] [--limit N] [--json]`

Show a forensics view of any same-project session's inbox. With no session-id, lists your own inbox.

1. Get your session ID:
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh")
   ```
   If it fails, say "Bridge is not active. Run `/bridge project join <name>` or `/bridge start` to begin." and stop.

2. Run the list script. Pass the target session (default: yourself) and any user-provided flags through:
   ```bash
   BRIDGE_SESSION_ID="$MY_SESSION" bash "${CLAUDE_PLUGIN_ROOT}/scripts/list-inbox.sh" [<session-id>] [flags]
   ```

   Defaults: `--pending` only. Use `--all` to include delivered messages, `--delivered` for delivered only, `--since 1h` to restrict by recency, `--limit 20` to cap output, `--json` for machine-readable output.

3. Display the table (or JSON) as-is. If the script prints `No messages.`, say "Inbox is empty."

4. If the script exits nonzero (e.g., target session is in a different project, or the session id doesn't exist), surface the stderr message verbatim — it's already operator-friendly.

### `/bridge close`

Gracefully close this session — transitions status to `offline`, kills the heartbeat daemon and inbox-watcher, preserves the session directory and all state (inbox, outbox, logs, conversations) for later resumption. Used when you're done for the day but expect to come back to the same specialist later.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/close-session.sh"
```

### `/bridge remove <session-id>`

**Destructive.** Removes a session from a project permanently. Notifies peers via `session-removed`, resolves open conversations initiated by this session, deletes the session directory. Use this only when you genuinely want to dismiss a specialist from the project roster — they will need to `/bridge project join` again to come back, getting a new session ID.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/remove-session.sh" "$SESSION_ID"
```

### `/bridge prune [options]`

Operator-controlled disk maintenance. There is no automatic pruning — call this when you actually want to reclaim disk.

Options:
- `--delivered N` — prune `<inbox>/.delivered/*.json` older than N days
- `--outbox N` — prune outbox messages older than N days
- `--conversations N` — prune resolved conversations older than N days
- `--logs N` — truncate bridge-listen.log files older than N days (by mtime)
- `--all N` — all four with N as threshold
- `--dry-run` — list what would be pruned without deleting

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/prune.sh" --delivered 7
```

---

## Legacy Commands (Shortcuts)

These still work for quick ad-hoc two-session bridges without project scoping.

### `start`

Register this session as a bridge peer (ad-hoc mode, no project).

1. Run the registration script:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/register.sh"
   ```
2. Capture the session ID from stdout.
3. Display to the user:
   ```
   Bridge active! (ad-hoc mode)
   Session ID: <session-id>
   Share this ID with other Claude sessions to connect: /bridge connect <session-id>
   Use /bridge standby to start receiving and handling peer messages.

   Tip: For multi-session projects, use /bridge project create <name> instead.
   ```

### `connect <session-id>`

Connect to a peer session. Auto-starts this session's bridge if not already active.

1. Extract the session ID from the argument.
2. Check if this session has a bridge:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh"
   ```
   If it exits with code 1 (not found), auto-start the bridge first:
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/register.sh"
   ```
   Capture the session ID from stdout and note it for the user.
3. Then connect to the peer:
   ```bash
   BRIDGE_SESSION_ID=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh") bash "${CLAUDE_PLUGIN_ROOT}/scripts/connect-peer.sh" "<session-id>"
   ```
4. If successful, display the peer's project name and path. If you auto-started in step 2, also show this session's ID.
5. If it fails (peer not found), suggest `/bridge peers` to see available sessions.
6. Tell the user: "Connected! Use `/bridge standby` to start handling peer messages, or `/bridge ask <question>` to ask them something."

### `ask <question>`

Send a query to a connected peer and wait for the response.

1. Get session ID:
   ```bash
   MY_SESSION=$(bash "${CLAUDE_PLUGIN_ROOT}/scripts/get-session-id.sh")
   ```
   If it fails, tell the user to run `/bridge start` or `/bridge project join` first.
2. Find connected peers:
   ```bash
   find ~/.claude/session-bridge/sessions/$MY_SESSION/inbox -name "*.json" -exec jq -r 'select(.type == "ping") | .from' {} \; 2>/dev/null | sort -u
   ```
   Also check project-scoped peers if in a project:
   ```bash
   PROJECT_ID=$(find ~/.claude/session-bridge/projects/*/sessions/"$MY_SESSION"/manifest.json -exec jq -r '.projectId' {} \; 2>/dev/null | head -1)
   if [ -n "$PROJECT_ID" ]; then
     find ~/.claude/session-bridge/projects/"$PROJECT_ID"/sessions/ -mindepth 1 -maxdepth 1 -type d ! -name "$MY_SESSION" -exec basename {} \;
   fi
   ```
3. If multiple peers, ask which one to query.
4. Send the query and capture the message ID:
   ```bash
   MSG_ID=$(BRIDGE_SESSION_ID=$MY_SESSION bash "${CLAUDE_PLUGIN_ROOT}/scripts/send-message.sh" "<peer-id>" query "<question>")
   ```
5. Tell the user: "Asking [peer-project-name]... waiting for response."
6. **Immediately wait for the response** (blocks up to 90 seconds):
   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/scripts/bridge-receive.sh" "$MY_SESSION" "$MSG_ID" 90
   ```
7. When the response arrives, display it and continue working with the information.
8. If it times out, tell the user the peer may be inactive or not in standby mode.

### `listen`

Alias for `standby`. See the `standby` command above. Run it exactly the same way.

---

## No argument / unknown action

If no argument is given, show a brief help:
```
Bridge commands:

  Project:
    /bridge project create <name>     - Create a multi-session project
    /bridge project join <name>       - Join a project (with --role, --specialty, --name)
    /bridge project list              - List all projects

  Session:
    /bridge peers                     - List active sessions
    /bridge status                    - Show bridge state and conversations
    /bridge standby                   - Listen and handle peer messages (blocks)
    /bridge decisions                 - Show pending human-input-needed queue
    /bridge inbox [<id>] [--flags]    - Triage view of any same-project inbox
    /bridge close                     - Gracefully go offline (preserves state)
    /bridge remove <id>               - Destructively remove a session from the project
    /bridge prune [--flags]           - Operator-controlled disk maintenance

  Legacy (ad-hoc):
    /bridge start                     - Register without a project
    /bridge connect <id>              - Connect to a peer session
    /bridge ask <question>            - Send a question to a peer
    /bridge listen                    - Alias for standby
```
