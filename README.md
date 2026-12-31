<p align="center">
  <h1 align="center">session-bridge</h1>
  <p align="center">
    <strong>Let your agent sessions work together — Claude Code, Codex, Devin</strong>
  </p>
  <p align="center">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License"></a>
    <img src="https://img.shields.io/badge/tests-1462%20passing-brightgreen" alt="Tests">
    <img src="https://img.shields.io/badge/version-0.4.1-blue" alt="Version 0.4.1">
  </p>
  <p align="center">
    <a href="#how-it-works">How It Works</a> &middot;
    <a href="#getting-started">Getting Started</a> &middot;
    <a href="#hosts">Hosts</a> &middot;
    <a href="#orchestration">Orchestration</a> &middot;
    <a href="#commands">Commands</a> &middot;
    <a href="#under-the-hood">Under the Hood</a> &middot;
    <a href="#developing-against-a-local-checkout">Local Dev</a>
  </p>
</p>

---

Working across multiple repos? Each Claude Code session is isolated — the auth server doesn't know what the frontend changed, the framework doesn't know the API contract shifted. **session-bridge** connects them so they coordinate autonomously.

You talk to one session. It delegates to the others, they collaborate, escalate when stuck, ask you for decisions they can't make, and report back when done. You don't switch terminals.

```mermaid
flowchart LR
    User((You)) -->|natural language| Orch[🎯 Orchestrator<br/><i>your main session</i>]
    Orch -->|task-assign| Auth[🔐 auth-server<br/><i>JWT, sessions</i>]
    Orch -->|task-assign| FW[📚 framework<br/><i>shared libs, DB</i>]
    Orch -->|task-assign| UI[🎨 dashboard<br/><i>frontend</i>]
    Auth -. escalate .-> FW
    FW -->|task-complete| Auth
    Auth -->|task-complete| Orch
    UI -->|task-complete| Orch
    Orch -->|summary + decisions| User
```

---

## How It Works

**session-bridge** is a Claude Code plugin. Sessions communicate through JSON messages on the local filesystem — no server, no network, no extra API cost. The agent that made the changes answers questions about them, with its full context.

**Key concepts:**

- **Projects** group sessions together. Sessions in "plextura-suite" are isolated from "website-redesign".
- **Roles** define behavior. The **orchestrator** assigns tasks and tracks progress. **Specialists** do the work.
- **Conversations** thread messages with state tracking. When a specialist escalates to another specialist, conversations chain together. Results flow back up.
- **Natural language** drives everything. You say "fix these issues" and the orchestrator routes work to the right specialist based on their registered specialty. No `/bridge` commands needed for day-to-day use.
- **Auto-join** means setup is one-time. After the first join, opening Claude in that directory automatically reconnects to the project.

---

## Getting Started

### Install

```bash
# Dependencies
brew install jq                    # macOS
sudo apt install jq inotify-tools  # Linux (inotify-tools recommended for instant message delivery)

# Clone
git clone https://github.com/DiAhman/claude-code-session-bridge.git ~/claude-code-session-bridge
```

**Load the plugin** (choose one):

```bash
# Option A: Per-session
claude --plugin-dir ~/claude-code-session-bridge/plugins/session-bridge

# Option B: Permanent (add to ~/.claude/settings.json)
```
```json
{
  "extraKnownMarketplaces": {
    "session-bridge": {
      "source": {
        "source": "directory",
        "path": "~/claude-code-session-bridge"
      }
    }
  },
  "enabledPlugins": {
    "session-bridge@session-bridge": true
  }
}
```

### One-Time Setup

Open a terminal for each component of your project. Run the setup commands once — they're remembered forever after.

**Terminal 1** — your orchestrator (the session you'll talk to):
```
cd ~/projects/my-app && claude

> /bridge project create my-suite
> /bridge project join my-suite --role orchestrator --specialty "task coordination"
```

**Terminal 2** — a specialist:
```
cd ~/projects/auth-server && claude

> /bridge project join my-suite --role specialist --specialty "authentication, JWT, sessions"
> /bridge standby
```

**Terminal 3** — another specialist:
```
cd ~/projects/shared-framework && claude

> /bridge project join my-suite --role specialist --specialty "shared libraries, database, utilities"
> /bridge standby
```

That's it for setup. **You never need to do this again.** Each session's role, specialty, and project are saved to `.claude/bridge-role` in its directory.

### Every Time After

Just open Claude in each directory. The plugin auto-joins on startup:

```bash
# Terminal 1
cd ~/projects/my-app && claude
# -> "Auto-joined project 'my-suite' as orchestrator"

# Terminal 2
cd ~/projects/auth-server && claude
# -> "Auto-joined project 'my-suite' as specialist (authentication, JWT, sessions)"
# > /bridge standby

# Terminal 3
cd ~/projects/shared-framework && claude
# -> "Auto-joined project 'my-suite' as specialist (shared libraries, database, utilities)"
# > /bridge standby
```

The only manual step is `/bridge standby` for specialists — this puts them into the listen loop so they're ready to receive work. The orchestrator doesn't need standby; you talk to it directly.

### Use It

Back in Terminal 1, just talk naturally:

```
> Here are today's issues: #123 (token expiry bug), #124 (database migration),
  #125 (new user dashboard). Assign them to the right sessions.
```

The orchestrator matches issues to specialists by specialty, sends task assignments, and tracks progress. Specialists wake up, do the work, and report back. You can walk away.

---

## Hosts

The same plugin directory and scripts run on Claude Code, Codex CLI and Devin CLI, and sessions on different hosts can join one project. Each host has its own manifest and hook file. Codex and Devin support is new; it was probed with Codex CLI 0.180.0 and Devin CLI 3000.18.13.

| | Claude Code | Codex CLI | Devin CLI |
|---|---|---|---|
| Install | marketplace or symlink | `codex plugin marketplace add <repo>`, then `codex plugin add session-bridge@session-bridge` | `devin plugins install --local <repo>/plugins/session-bridge` |
| Hook file (in `plugins/session-bridge/`) | `hooks/hooks.json` | `hooks/codex-hooks.json` | `hooks/devin-hooks.json` |
| Trust | no per-hook review | project trust, plus `/hooks` review on install and after updates | trust prompt at install; trust each workspace once |
| Compaction summary | `PreCompact` output is used as compaction instructions; `SessionStart` (`compact`) clears the compacting flag | `SessionStart` with `source: compact` adds it to context | deferred re-injection: `PostCompaction` sets a marker, and the next `UserPromptSubmit` or `PostToolUse` adds the summary once |
| Skills | `bridge-awareness`, plus `commands/bridge.md` | `skills-portable/` (`bridge-awareness` and `bridge`) | `skills/` (`bridge-awareness` only) |
| Standby | `bridge-listen.sh` in the background; the host wakes the model when it exits | `bridge-listen.sh` in the **foreground** with a 280 s timeout, as the injected `Standby (codex):` line says; the model keeps polling the running command session until it exits (the TUI does not wake the model when a background terminal exits) | `bridge-listen.sh` in a background shell; Devin wakes the model when it finishes |
| Producer self-heal (hooks) | heartbeat-daemon | heartbeat-daemon and inbox-watcher | heartbeat-daemon |
| Verified live | yes | TUI: join, auto-join, `/compact`, foreground standby (3 messages and a timeout, no nudge), side threads, `/resume`, quit; `writable_roots` with `codex exec` | TUI: join, auto-join, `/compact`, standby, quit; cross-host replies |
| Known gaps | auto-join messages do not reach the model | `CODEX_HOME` under `/tmp` breaks the sandbox (C-F1); the update flow is untested | autonomous replies need the bridge scripts pre-allowed (D-F2); no verified `/bridge` skill |

On Devin, neither `PreCompact` nor `PostCompaction` text reaches the model, and `SessionStart` does not fire after `/compact`. That is why the summary arrives one hook later there.

On Codex and Devin, `${CLAUDE_PLUGIN_ROOT}` is empty or unsubstituted in the model's context. Every `SessionStart` therefore adds a `Bridge scripts: "<path>"` line, and the `bridge-awareness` skill tells the agent to use that path. On Codex, a `Standby (codex):` line follows it. It tells the agent to run the listener in the foreground. If the shell tool returns a running session id rather than an exit code, the agent keeps waiting on that session (`write_stdin` with empty input and a long `yield_time_ms`) and does not end its turn until the listener exits. Codex's `exec_command` hands back a session id after at most 30 s, and one empty `write_stdin` poll waits at most 300 s, so the listener timeout is 280 s.

**Joining on Codex or Devin.** Ask the agent to run `project-join.sh` from the injected `Bridge scripts:` path, for example: *"Join bridge project my-suite as a specialist: run project-join.sh from the Bridge scripts path in your context."* (Devin has no `/bridge` skill.) The join writes `.claude/bridge-role` in the project directory, so later starts auto-join, as on Claude Code. Auto-join on Codex and Devin was verified live; its notice reaches the model there as `SessionStart` context.

**Self-heal.** Hooks run outside any sandbox, so on every host `check-inbox.sh` (prompt, tool-use and cold-start hooks) relaunches a registered session's heartbeat-daemon if it died. On Codex it also relaunches the inbox-watcher: a join the model runs inside the Codex sandbox loses both when the sandbox's PID namespace ends. The relaunch is locked, so concurrent hooks never start a duplicate.

**One owner thread per session (Codex; Devin records only).**
- **Why.** Several host threads can share a project directory, and so one `.claude/bridge-session`. The Codex TUI creates a thread at startup. If you `/resume` another, the startup thread ends later and fires `SessionEnd`. `/new` leaves the old thread loaded.
- **Binding.** Hooks receive the host's thread id as `session_id`, and `SessionStart` records it in the manifest as `hostSessionId`. A model-run join on Codex records `CODEX_THREAD_ID`, which is the same id.
- **Closing.** On Codex, `close-session.sh` ignores a `SessionEnd` from any other thread. Devin records the owner, but closes on every `SessionEnd` as before: its `SessionEnd` payload has not been probed.
- **Taking over.** A `SessionStart` takes over only when the session is unbound or `offline`, `stale` or `removed`; a thread resuming itself keeps it. A dead heartbeat would also count, but hooks relaunch the detached heartbeat-daemon, so in practice it never goes stale.
- **When the owner is gone (Codex).** If the owner thread dies without `SessionEnd`, the next thread's auto-join notice says `Bridge session <sid> belongs to another host thread (<owner>). If you are a /new or side thread and that thread may still be open, do nothing. Take over only when the operator confirms <owner> has exited or crashed: run bash "<scripts>/resume-session.sh".` Once you confirm, the model runs `resume-session.sh`, which binds its `CODEX_THREAD_ID` and logs `TAKEOVER old=… new=…`. Devin has no takeover and gets no notice.
- **Without a hook payload** (for example a model-run `/bridge close`), the close works as before.

**Host detection.** A session's manifest records its host from `BRIDGE_HOST` (set by the hook command lines) or, when the model runs a script itself, from variables the host sets in the model's shell (`CODEX_THREAD_ID`; `DEVIN_TRACEPARENT` or `CHISEL_SESSION_DB`; `CLAUDECODE=1`). This is for display in `/bridge peers` only; it does not change how hooks behave.

### Before you install on Codex or Devin

> **The install is machine-wide.** A Codex or Devin plugin affects every session on the machine, including sessions that are already running, from their next hook on. A running bridge member picks up the new scripts without a restart. This was observed on Codex; assume the same on Devin.

Codex and Devin install a **copy** of the plugin. Pulling new commits does not change it until you reinstall.

### Claude Code

Use the marketplace settings shown in [Getting Started](#getting-started), or, from inside Claude Code:

```
/plugin marketplace add <repo>
/plugin install session-bridge@session-bridge
```

For a symlinked checkout, see [Developing Against a Local Checkout](#developing-against-a-local-checkout).

### Codex CLI

```bash
codex plugin marketplace add <repo>          # reads <repo>/.agents/plugins/marketplace.json
codex plugin add session-bridge@session-bridge
```

Then start `codex`, run `/hooks`, and review and trust the bridge hooks.

- **Repeat the `/hooks` review after every plugin update.** Per the Codex docs, a changed bundled script needs a new review even if the hook definition is the same. Codex skips unreviewed hooks, and skipped hooks mean **no message delivery**.
- To update, remove the plugin (`codex plugin remove session-bridge@session-bridge`), add it again, then review `/hooks`. Untested end to end: only the re-review prompt after a remove and add was observed.

#### Sandbox: the model must be able to write the bridge directory

Hooks can deliver a message even when the model's shell cannot write to the bridge directory. In that case the reply fails, and the query is consumed without an answer.

Add the bridge directory as a writable root in `~/.codex/config.toml`. Write it as an absolute path (replace `<home>` with your home directory):

```toml
[sandbox_workspace_write]
writable_roots = ["<home>/.claude/session-bridge"]
```

This applies to the `workspace-write` sandbox, so the project must also be trusted; an untrusted directory gets a `read-only` sandbox. The `writable_roots` setup was verified live, with a negative control.

The alternative is `sandbox_mode = "danger-full-access"`. **It disables the sandbox entirely**, for every command the model runs, not just bridge scripts; prefer `writable_roots`. If you use it anyway, it is a top-level key: put it above any `[table]` header in `config.toml`, or TOML reads it as part of that table. Untested.

**Keep `CODEX_HOME` out of `/tmp`.** With the Codex home under `/tmp`, Codex cannot create its sandbox helper binaries, every sandboxed command fails (`bwrap: execvp codex-linux-sandbox: No such file or directory`), and the model may retry it with escalation, outside the sandbox (C-F1).

#### Environment variables do not reach TUI hooks

With your normal Codex home, the interactive TUI runs hooks in the shared Codex app-server daemon. Variables you export in your shell before running `codex`, such as `BRIDGE_DIR` or `BRIDGE_SESSION_ID`, do not reach those hooks. `codex exec` runs hooks in-process and does inherit them.

### Devin CLI

```bash
devin plugins install --local <repo>/plugins/session-bridge
```

Accept the plugin trust prompt (it needs a TTY), then start `devin` in each project directory and trust the workspace once. To update, run `devin plugins remove session-bridge` and install again.

**Pre-allow the bridge scripts for autonomous replies.** When a background listener wakes the model, Devin rejects any approval prompt on that turn, so a reply that needs approval is never sent (D-F2). Allow the reply command in the project's `.devin/config.json`, for example:

```json
{"permissions": {"allow": ["Exec(bash)", "Exec(BRIDGE_SESSION_ID=<session-id> bash)"]}}
```

`Exec(bash)` allows every `bash` command; narrow it if your Devin version supports finer patterns. Allowing it for the session at the first prompt also works.

The Devin manifest loads only `hooks/devin-hooks.json`. Without that restriction Devin would also load Claude Code's `hooks/hooks.json` and fire every hook twice.

### Testing with isolated homes

To try the Codex or Devin adapter without touching your real profile or bridge data, give the host a throwaway home and a scratch `BRIDGE_DIR`. An isolated home has no plugins, so run the install commands above inside it. It holds a **copy of your credentials**: keep it private and delete it when done. If you launch from inside another agent session, unset its `CLAUDE*` and `BRIDGE*` variables first.

The E2E runs used these steps with homes under `/tmp` plus a helper workaround for C-F1. As written here, with homes under `~/bridge-test`, they are untested.

`export CODEX_HOME` stays set in that shell: every later `codex` there uses the test home. Run the recipe in a dedicated terminal, or `unset CODEX_HOME` when done.

```bash
# Codex: keep the home outside /tmp, where Codex cannot create its helper binaries
export CODEX_HOME=~/bridge-test/codex-home
mkdir -m 700 -p "$CODEX_HOME"
install -m 600 ~/.codex/auth.json "$CODEX_HOME/auth.json"
# run the two `codex plugin` install commands. In "$CODEX_HOME/config.toml", set writable_roots
# (see Sandbox above) to the absolute path of ~/bridge-test/bridge. Then, from a scratch project:
BRIDGE_DIR=~/bridge-test/bridge codex --no-daemon     # then /hooks
```

```bash
# Devin: also unset any XDG_{CONFIG,DATA,CACHE}_HOME variables
H=~/bridge-test/devin-home
B=~/bridge-test/bridge
mkdir -m 700 -p "$H/.local/share/devin" "$H/.config/devin"
install -m 600 ~/.local/share/devin/credentials.toml "$H/.local/share/devin/credentials.toml"
HOME="$H" devin plugins install --local <repo>/plugins/session-bridge
# from a scratch project:
HOME="$H" BRIDGE_DIR="$B" devin --process-model in-process
```

Trust the scratch project when the host asks.

### Seeing who runs where

`/bridge peers` shows a `HOST` column for project sessions: `claude-code`, `codex`, `devin`, or `unknown` for sessions registered without a recorded host.

### Known gaps

- **Claude Code:** auto-join reports success and failure through `systemMessage`, which reaches the terminal but not the model. On Codex and Devin it is `SessionStart` context and does reach the model (verified live).
- **All hosts:** `bridge-listen.sh` can outlive `close-session.sh`: it re-arms after its file watcher is killed. A host that does not stop background tasks at session end can leave a listener running for an `offline` session.
- **Codex:** standby works only in the foreground, with the model polling the running command session (the injected `Standby (codex):` line). A model that ends its turn while the listener runs anyway leaves the message in a finished terminal until the next user input.
- **Codex standby cost:** an idle hour is about 13 listener cycles of 280 s. Each cycle costs one model call per tool call: the launch, then each `write_stdin` wait. That is 2 calls with 300 s waits, and 4 with the 120 s waits observed, so roughly 25–50 model calls per idle hour.
- **Codex: typing during standby.** A prompt you type while the model waits on the listener may wait up to about 280 s, until the listener exits. Esc interrupts sooner, but it does not stop the listener: it keeps running as a background terminal and archives the next message unseen. A later launch then gets `BRIDGE_STATUS=already_running`. The injected line tells the model to wait on that session if it still has the id, and otherwise to tell you rather than end its turn. `/quit` ends the leftover listener.
- **Codex and Devin:** if the owning thread dies without a `SessionEnd`, its heartbeat-daemon keeps the session `active` and bound, so peers see a live session that never answers. Hooks keep relaunching that daemon, so the session never turns stale on its own. Recovery is explicit: the takeover above, `/bridge close`, or `codex resume <owner-id>`. An owner-last-seen TTL is planned for 0.4.2. `/resume` of the owner thread inside a running TUI ends and reopens it, so the session is `offline` until the next prompt there.
- **Codex:** a `CODEX_HOME` under `/tmp` breaks the sandbox (C-F1, see [Sandbox](#sandbox-the-model-must-be-able-to-write-the-bridge-directory)). The plugin update flow and `danger-full-access` are untested.
- **Devin:** autonomous replies need the bridge scripts pre-allowed (D-F2, see [Devin CLI](#devin-cli)). The portable `/bridge` skill is pending live verification, so only `bridge-awareness` is loaded.
- **Devin:** the owner is recorded (its `SessionStart` payload carries `session_id`), but `SessionEnd` always closes. The skip is Codex-only until Devin's `SessionEnd` payload is probed.

---

## Orchestration

### Task Delegation Chains

When a specialist hits a problem outside its area, it escalates automatically. Each handoff creates a **conversation** with a `parentConversation` link; when child conversations resolve, results cascade back up the chain.

```mermaid
sequenceDiagram
    autonumber
    participant U as You
    participant O as Orchestrator
    participant A as auth-server
    participant F as framework
    U->>O: Fix issue #123 (token expiry bug)
    O->>A: task-assign #123 [conv-001]
    Note over A: Traces bug into middleware<br/>outside my area
    A->>F: escalate [conv-002, parent=conv-001]
    Note over F: Needs a DB migration
    F->>F: run migration
    F-->>A: task-complete [conv-002 resolved]
    A-->>O: task-complete [conv-001 resolved]
    O-->>U: Done. Summary + diff.
```

### Human-in-the-Loop

Agents don't guess on decisions that need your judgment. They escalate:

```
> /bridge decisions

2 decisions need your input:

1. [auth-server] JWT expiry: 15min vs 1hr tokens?
   Recommendation: 15min (security best practice)
   Status: BLOCKED — waiting on you

2. [framework] Add connection pooling to the database layer?
   Recommendation: yes, pool size 10
   Status: continued with default (will adjust if you disagree)
```

- **Non-blocking**: agent continues with its proposed default. Override later if needed.
- **Blocking**: agent waits in standby until you answer.

The orchestrator collects decisions from all specialists and surfaces them when you interact.

### Peer Routing

Sessions find the right peer automatically:

1. **Topology hints** — `project.json` can define explicit routes
2. **Specialty matching** — scan peer manifests, match problem domain against `specialty`
3. **Orchestrator query** — ask "who handles database migrations?" and get directed

---

## Commands

### Project Management

| Command | Description |
|---------|-------------|
| `/bridge project create <name>` | Create a new multi-session project |
| `/bridge project join <name>` | Join a project (`--role`, `--specialty`, `--name` flags) |
| `/bridge project list` | List all projects on this machine |

### Session Operations

| Command | Description |
|---------|-------------|
| `/bridge peers` | List sessions with roles, specialties, and status |
| `/bridge status` | Show conversations, pending decisions, message counts |
| `/bridge standby` | Enter standby loop (handle messages continuously) |
| `/bridge decisions` | Show pending decisions that need your input |
| `/bridge stop` | Disconnect, notify peers, clean up |

> **You rarely need these.** After setup, just talk to your orchestrator in natural language. The bridge-awareness skill handles routing, messaging, and coordination automatically.

---

## Ad-Hoc Mode

Don't need full orchestration? The original two-session bridge still works:

```
Terminal 1: /bridge start            -> Session ID: a1b2c3
Terminal 2: /bridge connect a1b2c3   -> Connected to 'my-library'
Terminal 1: /bridge standby          -> Standing by...
Terminal 2: "Ask the library what breaking changes it made"
```

No project, no roles, no setup. Good for quick one-off questions between two sessions.

Legacy commands: `/bridge start`, `/bridge connect <id>`, `/bridge ask <question>`, `/bridge listen`.

---

## Under the Hood

### Communication

Three complementary delivery paths, each optimized for a different session state:

```mermaid
flowchart TD
    subgraph idle[Session idle]
        LS[bridge-listen.sh]
        LS -->|inotifywait blocks<br/>zero CPU| W{Message<br/>arrives?}
        W -->|yes| Deliver1[Deliver + exit]
    end
    subgraph active[Actively tool-using]
        TU[Tool call] --> PTU[PostToolUse hook]
        PTU -->|rate-limited 5s| Check1[check-inbox.sh]
        Check1 -->|pending?| Inject1[Inject into context]
    end
    subgraph turn[Turn boundary]
        End[Turn ends] --> Stop[Stop hook]
        Stop --> Check2[check-inbox.sh --stop-hook]
        Check2 -->|pending?| Block[Block stop, inject batch]
        Block --> Handle[Agent processes batch]
        Handle --> End
    end
```

- **At turn boundaries**: `Stop` hook drains the queue when Claude finishes responding. Multiple messages in a burst get handled without relaunching the listener. Safety cap at 10 consecutive blocks.
- **During active work**: `PostToolUse` hook checks inbox every 5 seconds (rate-limited). `UserPromptSubmit` checks immediately when you press Enter.
- **During idle**: `bridge-listen.sh` blocks on `inotifywait` (Linux) or `fswatch` (macOS) — zero CPU, instant wakeup.
- **Status markers**: listener output is prefixed with `BRIDGE_STATUS=delivered` / `already_running` / `timeout` so the agent never double-launches or burns cycles misinterpreting silent exits.
- **Visibility lines**: after handling each message the agent emits a compact two-line trace (`← task-update from web (abc123): migration done, moving to UI` then `→ standby`) so the transcript stays readable even during bursts.
- **Messages**: JSON files in each session's inbox directory. Atomic writes (temp file + `mv`). Protocol version 2.0.

### Conversations

Auto-created on `query` and `task-assign`, auto-resolved on `task-complete`. Threaded via `conversationId`, chained via `parentConversation`.

```mermaid
stateDiagram-v2
    [*] --> open: query / task-assign<br/>creates conversation
    open --> waiting: request sent,<br/>awaiting reply
    waiting --> open: reply received,<br/>more work pending
    open --> resolved: task-complete /<br/>task-cancel
    waiting --> resolved: task-complete /<br/>task-cancel
    resolved --> [*]
```

### Message Types

| Type | Purpose |
|------|---------|
| `task-assign` | Delegate work (creates a new conversation) |
| `query` / `response` | Ask and answer (query creates a conversation if none) |
| `escalate` | Route work to another specialist (creates child conversation) |
| `task-complete` | Report finished work (auto-resolves conversation) |
| `task-update` | Progress report mid-task |
| `task-cancel` / `task-redirect` | Cancel or replace an in-flight task |
| `human-input-needed` / `human-response` | Decision escalation to and from the user |
| `routing-query` | "Who handles X?" — usually answered by the orchestrator |
| `ping` | Connection check |
| `session-ended` | Peer is shutting down — sent automatically on `/bridge stop` |

### Directory Structure

```
~/.claude/session-bridge/
  projects/
    my-suite/
      project.json                # Metadata + topology routing
      conversations/              # Conversation state
      sessions/
        abc123/                   # One session
          manifest.json           # Role, specialty, heartbeat
          inbox/                  # Incoming messages
          outbox/                 # Sent messages
  sessions/                       # Legacy ad-hoc sessions
```

### Auto-Join

On first `/bridge project join`, the plugin saves your config to `.claude/bridge-role` in your project directory:

```json
{
  "role": "specialist",
  "specialty": "authentication, JWT, sessions",
  "name": "auth-server",
  "project": "my-suite"
}
```

A `SessionStart` hook reads this file and auto-joins on every subsequent `claude` launch. The agent sees a confirmation message with project, role, and online peer count.

---

## Platform Support

| Platform | Status | Notes |
|----------|--------|-------|
| Linux | Tested | `inotifywait` for zero-CPU standby |
| macOS | Supported | `fswatch` alternative, BSD `date` fallback |
| Windows | Not supported | |

**Prerequisites**: `jq` (required), `inotify-tools` or `fswatch` (recommended, falls back to polling).

## Running Tests

```bash
cd plugins/session-bridge && bash test.sh
# 353 passed, 0 failed (22 test files)
```

## Developing Against a Local Checkout

If you're editing this plugin and your changes don't seem to take effect: Claude Code **snapshots** directory-source plugins at install time into `~/.claude/plugins/cache/session-bridge/session-bridge/<version>/`. Edits to the source don't propagate until you reinstall the plugin via `/plugin`, or replace the snapshot with a symlink:

```bash
# one-time setup for live development
rm -rf ~/.claude/plugins/cache/session-bridge/session-bridge/<old-version>
ln -s /path/to/claude-code-session-bridge/plugins/session-bridge \
      ~/.claude/plugins/cache/session-bridge/session-bridge/live

# then update ~/.claude/plugins/installed_plugins.json so
# session-bridge's installPath points at .../live
```

After that, every edit is picked up on the next Claude Code restart — no reinstall dance.

<details>
<summary>Plugin file structure</summary>

```
plugins/session-bridge/
  .claude-plugin/plugin.json
  commands/bridge.md
  hooks/hooks.json
  skills/bridge-awareness/SKILL.md
  scripts/
    auto-join.sh                   project-create.sh
    project-join.sh                project-list.sh
    project-update-member.sh       conversation-create.sh
    conversation-update.sh         inbox-watcher.sh
    send-message.sh                check-inbox.sh
    bridge-listen.sh               bridge-receive.sh
    list-peers.sh                  cleanup.sh
    get-session-id.sh              heartbeat.sh
    register.sh                    connect-peer.sh
  test.sh
  tests/ (22 test files, 353 tests)
```

</details>

## Design Documents

- **v2 spec** — [`docs/superpowers/specs/2026-03-19-bidirectional-bridge-design.md`](docs/superpowers/specs/2026-03-19-bidirectional-bridge-design.md)
- **v2 plan** — [`docs/superpowers/plans/2026-03-19-bidirectional-bridge.md`](docs/superpowers/plans/2026-03-19-bidirectional-bridge.md)
- **Departments brainstorm** — [`docs/superpowers/specs/2026-04-22-departments-hierarchy-brainstorm.md`](docs/superpowers/specs/2026-04-22-departments-hierarchy-brainstorm.md) (3-layer hierarchy exploration, not yet implemented)

## Credits

Fork of [PatilShreyas/claude-code-session-bridge](https://github.com/PatilShreyas/claude-code-session-bridge) — the original peer-to-peer bridge concept. v2 adds bidirectional orchestration, project scoping, conversations, auto-join, and human-in-the-loop.

## License

[MIT](LICENSE)
