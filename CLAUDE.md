# Claude Code Session Bridge

Fork of `PatilShreyas/claude-code-session-bridge` — peer-to-peer communication between Claude Code sessions.

## Project Structure

```
plugins/session-bridge/
  .claude-plugin/plugin.json     # Claude Code manifest (currently v0.4.0; Codex/Devin manifests carry the same version)
  .codex-plugin/plugin.json      # Codex manifest → hooks/codex-hooks.json, skills-portable/
  .devin-plugin/plugin.json      # Devin manifest → hooks/devin-hooks.json only (exclusive)
  commands/bridge.md             # /bridge command definition
  hooks/hooks.json               # Claude Code: SessionStart, UserPromptSubmit, PostToolUse, PreCompact, Stop, SessionEnd
  hooks/codex-hooks.json         # Codex hooks (same events)
  hooks/devin-hooks.json         # Devin hooks (same events + PostCompaction)
  skills/bridge-awareness/SKILL.md  # Agent behavior skill
  skills-portable/               # Generated skills for Codex (bridge-awareness + bridge)
  scripts/                       # Core bash scripts (24 scripts + lib/host.sh, lib/stale-check.sh, lib/path-resolve.sh, lib/find-open-conversation.sh)
  tests/                         # Test suite (~47 test files, ~1200 tests)
  test.sh                        # Test runner
.agents/plugins/marketplace.json     # Codex local marketplace (repo root)
scripts/dev/build-portable-skills.sh # Regenerates skills-portable/ (repo root)
```

## Versioning

Semantic versioning: `0.MINOR.PATCH`. Currently on `0.4.x`.

- **Patch bump** (`0.2.x → 0.2.x+1`): bug fixes, new scripts, test additions, doc updates
- **Minor bump** (`0.2.x → 0.3.0`): breaking protocol changes, new message types that break backward compat
- **Do NOT bump major** until user says so

Version lives in `plugins/session-bridge/.claude-plugin/plugin.json`; the Codex and Devin manifests must carry the same value (tested). Bump it on every commit that changes runtime behavior (scripts, hooks, commands, skill). Don't bump for test-only or doc-only changes.

## Development

### Running Tests

```bash
cd plugins/session-bridge && bash test.sh
```

All tests must pass before committing. Tests use isolated temp directories and clean up after themselves.

### Key Patterns

- Scripts use `set -euo pipefail` and require `jq`
- Atomic file writes: write to temp file + `mv` (prevents partial reads)
- Session IDs: 6-char alphanumeric from `/dev/urandom`
- Message IDs: `msg-` prefix + 12-char alphanumeric
- Date format: ISO 8601 UTC (`date -u +"%Y-%m-%dT%H:%M:%SZ"`)
- macOS + Linux compat: try BSD `date` first, GNU fallback
- Tests source `tests/test-helpers.sh` for assertions
- Each test file is standalone, uses `TEST_TMPDIR` with trap cleanup

### Bridge Directory

Runtime data lives at `~/.claude/session-bridge/` (not in the repo). Tests override with `BRIDGE_DIR` env var pointing to temp dirs.

### Git Remotes

- `origin`: `DiAhman/claude-code-session-bridge` (our fork)
- `upstream`: `PatilShreyas/claude-code-session-bridge` (original)

## Bidirectional Bridge v2 (shipped)

The bidirectional, project-scoped, autonomous multi-session orchestration system is implemented and stable as of v0.3.0. Protocol version: **2.0**.

- **Spec** (historical): `docs/superpowers/specs/2026-03-19-bidirectional-bridge-design.md`
- **Plan** (historical): `docs/superpowers/plans/2026-03-19-bidirectional-bridge.md`
- **Future direction (not yet implemented)**: `docs/superpowers/specs/2026-04-22-departments-hierarchy-brainstorm.md` — a 3-layer (orchestrator → lead → specialist) hierarchy for projects with many specialists.

### v2 Key Concepts

- **Projects** group sessions (`~/.claude/session-bridge/projects/<name>/`)
- **Conversations** thread messages with state tracking (open/waiting/resolved); chained via `parentConversation`
- **Three-path message delivery**:
  - `Stop` hook drains queues at turn boundaries (with safety cap)
  - `UserPromptSubmit` + rate-limited `PostToolUse` deliver during active work
  - `bridge-listen.sh` blocks at zero CPU (`inotifywait`/`fswatch`/poll fallback) when idle
- **Auto-join**: `SessionStart` hook reads `.claude/bridge-role` and rejoins project automatically
- **Standby concurrency**: `flock` ensures only one listener per session; `BRIDGE_STATUS=` markers (delivered / already_running / timeout) let the agent reason about listener state without spurious relaunches
- **Visibility lines**: agents emit `← <type> from <project>: <one-sentence summary>` then `→ standby` after each handled message — keeps the transcript readable during bursts
- **Human-in-the-loop**: `human-input-needed` messages with `proposedDefault` and `blocksWork`
- **Session lifecycle**: each session has a four-state machine — `active` (heartbeat producer alive), `offline` (cleanly `/bridge close`-ed or `/exit`-ed), `stale` (was supposed to be active but heartbeat went silent), `removed` (explicit `/bridge remove`, destructive). Recovery on resume is automatic: SessionStart hook → `resume-session.sh` adopts the existing ID, restarts the heartbeat-daemon, flips status back to `active`. No more silent ID changes on restart.
- **Persistence-first cleanup**: nothing is auto-deleted — `bridge-listen.log`, `<inbox>/.delivered/`, conversations, manifests, inboxes, outboxes all survive indefinitely. Disk maintenance is operator-controlled via `/bridge prune --delivered N --outbox N --conversations N --logs N`.
- **Stale detection**: on-demand only (during `send-message.sh` delivery and `/bridge peers` listing). Uses `<session-dir>/heartbeat` file content + PID-liveness check on `heartbeat-daemon.pid`. PID-liveness backstop prevents false positives across laptop sleep/wake.
- **`recipient-stale` notification**: sending to a stale recipient still delivers the message (it queues in the inbox) AND emits a `recipient-stale` notification back to the sender so the orchestrator surfaces the unresponsive state to the user.
- **Lifecycle flag (`manifest.lifecycle`)** — additive field separate from `status`. Values: `normal` (default) or `compacting`. `PreCompact` hook flips it to `compacting`; the first `UserPromptSubmit` after compaction (via `clear-compacting.sh`, wired BEFORE `check-inbox.sh`) flips it back to `normal`. `list-peers.sh` surfaces `active (compacting)`; `send-message.sh` emits a once-per-60s stderr warning when a recipient is mid-compaction.
- **Heartbeat-on-traffic + self-heal** — `send-message.sh` and `bridge-listen.sh` call `write_heartbeat` on every successful message exchange (best-effort, never blocks delivery). `send-message.sh` also calls `ensure_producer_alive` which detached-relaunches a dead `heartbeat-daemon.sh` via `setsid nohup … </dev/null >/dev/null 2>&1 &`. Liveness is now ground truth, not a sidecar guess.
- **`/bridge inbox [<session>]` triage subcommand** — operator + agent visibility into pending/delivered messages for any peer in the same project. Backed by `scripts/list-inbox.sh`, gated by `assert_same_project` so cross-project enumeration is refused. Supports `--pending|--delivered|--all`, `--since <duration>`, `--json`, `--limit N`.
- **Conversation auto-resume-or-create** — `send-message.sh` without `--conversation` now calls `find_open_conversation <sender> <recipient> <project>`. Single open match → silently attaches and emits stderr `auto-attached to <conv-id>`. Zero matches → creates fresh conversation. Multiple matches → refuses with stderr `Multiple open conversations: <id1> <id2>` (exit 2) so the operator picks explicitly.
- **Standby double-fork guard** — `bridge-listen.sh` refuses to start when (a) `$PPID` is dead/zombie AND (b) `/proc/$PPID/cmdline` matches `^bash -c .* &$`. Operator escape hatch: `BRIDGE_INTENTIONAL_DOUBLE_FORK=1`. Prevents the runaway-listener footgun without disturbing normal Claude Code launch.
- **Plaintext persistence** — all bridge files (`<inbox>/*`, `outbox/*`, `conversations/*`, `bridge-listen.log`) are plaintext JSON on local disk under `~/.claude/session-bridge/`. Do NOT send secrets, credentials, API keys, or PII through the bridge. See SKILL.md for the operator-facing warning.

### v0.3.3 patch — hook context delivery + inbox drain (shipped)

- **#28 fix**: `check-inbox.sh` Default mode now emits via `hookSpecificOutput.additionalContext` with dynamic `hookEventName` (UserPromptSubmit or PostToolUse) — reaches the model. Previously used `systemMessage` which is terminal-only, causing silent message loss on the PostToolUse path. Archival is now gated on emission success (via `EMIT_SUCCESS` flag) so a failed emit leaves the message `pending` for the next hook to retry rather than silently losing it.
- **#27 fix (architectural)**: SessionStart hook chain now runs `check-inbox.sh --drain`, surfacing each pending message individually as actionable turn-input on cold-start. `bridge-listen.sh` refuses launch with `BRIDGE_STATUS=pending_messages` when the caller's inbox has pending items — closes the loop so the plumbing enforces the drain-before-standby invariant (v0.3.2 shipped the SKILL.md guidance as interim mitigation). Escape hatch: `BRIDGE_STANDBY_IGNORE_PENDING=1`.
- **PreCompact bloat filter**: `check-inbox.sh --summary-only` now skips conversations older than 30 days by default (`--stale-conv-days N` override; 0 disables). Prevents accumulated long-tail "waiting" threads from dominating PreCompact context on every `/compact`. Filter falls back to `.createdAt` when `.lastActivity` is unset (the schema doesn't populate `.lastActivity` yet).
- **Summary-only note**: v0.3.3 also confirmed via decompiled Claude Code source that PreCompact's hook executor uses raw stdout as literal "compaction instructions" and never parses `hookSpecificOutput` or `.systemMessage`. The JSON emission Summary-only mode uses is thus interpreted as instructions rather than displayed context. The `--stale-conv-days` filter still meaningfully reduces the size of that stdout blob; reshaping the emission format to clean summary text is scoped as a v0.3.4 candidate.

### v0.3.4 patch — stale-read sweep + PreCompact emission reshape (shipped)

- **#29 fix**: `check-inbox.sh` and `bridge-listen.sh` gain a `_sweep_stale_read` function that silently moves any `status: "read"` file from `inbox/` to `.delivered/` without re-injecting content. Cleans up fossils left by a pre-v0.2.17 cached script briefly in effect during 2026-07-17 through 2026-07-29 (field-observed: 315 fossils on the plextura orchestrator; specialists clean because they restarted through the window and reloaded fresh scripts). Sweep runs BEFORE orphan-recovery in `check-inbox.sh` and BEFORE the v0.3.3 pending-guard in `bridge-listen.sh` so downstream state-checks see genuine state. Also future-proofs against any regression that reintroduces the pattern.
- **PreCompact emission reshape**: `check-inbox.sh --summary-only` now emits the summary as bare stdout text instead of a `{continue, suppressOutput, systemMessage}` JSON envelope. Per v0.3.3 Task 1's decompiled Claude Code v2.1.211 investigation, PreCompact's hook executor uses raw stdout as literal compaction instructions — the JSON envelope was reaching the model AS instructions, not as displayed context. Bare-text emission gets the summary content to the model in its intended shape.
- **SKILL.md wake-from-cold subsection** updated to reflect v0.3.3's automated SessionStart `--drain` + `bridge-listen.sh` pending-guard, and to document the `BRIDGE_STANDBY_IGNORE_PENDING=1` escape hatch. The old text told agents to look for a `pending: N` count from `--summary-only` and manually invoke `check-inbox.sh` — that described the pre-v0.3.3 mode.
- **Test-hygiene**: `test.sh` exports `HEARTBEAT_INTERVAL=1` globally. The plan document's "reduces suite runtime by 30-60s" premise was empirically falsified (measured: full-suite runtime 2m57s → 2m58s, within noise, because test files fire-and-forget the detached daemon). Real observed benefits are (a) orphaned heartbeat-daemon lifetime bounded from up to 60s to ~1s after a test's tmpdir cleanup fires, bounding memory/process pressure under suite load, and (b) ~1s speedup on daemon-heavy tests like `test-send-message.sh` from tighter `ensure_producer_alive` startup overhead. `test-heartbeat-on-traffic.sh`'s per-invocation `HEARTBEAT_INTERVAL=60` override still takes precedence via env-var-before-command shell semantics.

### v0.4.0 — agent-agnostic hosts (shipped)

One bash + jq runtime for Claude Code, Codex CLI and Devin CLI; wire protocol unchanged (2.0). Spec: `docs/superpowers/specs/2026-12-30-v0.4.0-agent-agnostic-hosts-design.md`. Probe evidence: `docs/superpowers/specs/2026-12-30-v0.4.0-phase0-findings.md`. See README "Hosts" for install, trust and sandbox setup.

- **Host selection**: every hook command sets `BRIDGE_HOST`; `scripts/lib/host.sh` (`bridge_host`, `emit_context`, `emit_stop_block`, `emit_summary`) shapes output per host. Unset means `claude-code`. Manifests record an additive `host` field, shown in the `HOST` column of `/bridge peers` (`unknown` when unrecorded).
- **Stop output**: Codex and Devin get the full message text in `reason` and no `hookSpecificOutput` (Codex rejects the whole output if it is present; Devin drops `additionalContext` on Stop). Claude Code's shape is unchanged.
- **Compaction summary**: Claude Code — `PreCompact` stdout is treated as compaction instructions, and `SessionStart(compact)` clears the compacting flag. Codex — `SessionStart` `source=compact` delivers the summary as context. Devin — neither `PreCompact` nor `PostCompaction` text reaches the model and `SessionStart` doesn't fire after `/compact`, so `PostCompaction` sets a marker (`check-inbox.sh --mark-post-compact`) and the next `UserPromptSubmit`/`PostToolUse` injects the summary once (deferred re-injection).
- **`Bridge scripts: "<path>"`**: `${CLAUDE_PLUGIN_ROOT}` is empty or unsubstituted in the model's context on Codex and Devin, so every `SessionStart` `--drain` there injects this line (plus any drain output), as do summaries. SKILL.md's "Script paths" paragraph tells agents to use it. Claude Code output is unchanged.
- **Skills**: Codex loads `skills-portable/` (bridge-awareness plus a generated `bridge` skill). Regenerate after editing SKILL.md or `commands/bridge.md`: `bash scripts/dev/build-portable-skills.sh plugins/session-bridge/skills-portable`. Devin loads the default `skills/` (bridge-awareness only).
- **Liveness hardening**: `heartbeat-daemon.sh` writes a daemon-owned `heartbeat-daemon.tick`; a fresh tick counts as a live producer even when its PID is invisible (sandbox PID namespace). `close-session.sh` and `remove-session.sh` only kill a PID that is running the expected program for that session.
- **Message newlines**: injected bridge context contains real newlines, not literal `\n`, so reply commands are copyable.
- **Test runner**: `test.sh` reports failing or crashing files instead of aborting silently: a file that exits non-zero with no `FAIL:` lines is counted as a failure and its last 20 lines are shown. `BRIDGE_TEST_DIR` overrides the test directory (used by `test-runner-hygiene.sh`).
- **Hook-side heartbeat self-heal (all hosts, Claude Code included)**: `check-inbox.sh` Default, `--rate-limited` and `--drain` call `ensure_producer_alive --host-view` for a registered active/stale project session and relaunch a dead heartbeat-daemon. Hooks run outside any sandbox, so liveness there is an anchored process check, not the tick. **Deliberate Claude Code behaviour change**: a hook may now spawn a heartbeat-daemon when one died. The spawn is flock-locked (spawn-at-most-one) and anchored on the session dir; it adds about 14 ms per hook. Needs `flock`; skipped without it.
- **Watcher heal (Codex only)**: the same hook path also calls `ensure_watcher_alive` when `bridge_host` is `codex`, the one host whose model-run joins lose the inbox-watcher (the Codex sandbox's PID namespace kills it).
- **Codex foreground standby**: on Codex, the injected `Bridge scripts:` line is followed by `Standby (codex): run bridge-listen.sh in the FOREGROUND …`. The Codex TUI does not wake the model when a background terminal exits, so a backgrounded listener's message would wait for the next user input.
- **Auto-join notice**: Codex and Devin get it as `SessionStart` `additionalContext` (verified to reach the model); Claude Code keeps `systemMessage`.
- **Host detection from env markers (display only)**: `bridge_host_recorded` (what manifests store) falls back to model-shell markers when `BRIDGE_HOST` is unset — `CODEX_THREAD_ID` → codex, `DEVIN_TRACEPARENT`/`CHISEL_SESSION_DB` → devin, `CLAUDECODE=1` → claude-code (checked last; it leaks into nested launches). `bridge_host`, which picks hook output shapes, is unchanged: `BRIDGE_HOST` or `claude-code`.
- **Detach**: `project-join.sh` and both `ensure_*` helpers start daemons with `setsid nohup` (`nohup` alone without `setsid`), so a host that kills the caller's session or process group (Codex unified exec) does not take them along.
- **`resume-session.sh`** spawns the heartbeat-daemon through the locked `ensure_producer_alive --host-view` (and the watcher through `ensure_watcher_alive`) instead of an unlocked launch, so a resume racing a hook heal cannot start two.
- **Exact-argv kill matching**: `is_producer_alive` / `producer_pids` read `/proc/<pid>/cmdline` NUL-split and require `bash|sh <…>/heartbeat-daemon.sh <session-dir>` or `bash|sh <…>/inbox-watcher.sh <sid> <project>` exactly; a listener child must be `inotifywait` (or `timeout … fswatch`) with the inbox as one whole argument. `close-session.sh` kills duplicate daemons (no pid file) only on that match, so `grep`/`pgrep` naming the session dir are never signalled. Without `/proc` (macOS) the old word match is the fallback.
- **`BRIDGE_DIR` normalisation**: `scripts/lib/bridge-dir.sh` is the one place it is defaulted, and strips trailing slashes, so `BRIDGE_DIR=<dir>/` builds the same session-dir anchors. Source it instead of writing `${BRIDGE_DIR:-…}` in a new script.
- **To-respond line**: `check-inbox.sh` adds ` --conversation <id>` only when the message has a conversation. Null-conversation types (ping, routing-query, session-ended, recipient-stale) used to get a bare trailing `--conversation `, which made the shown command fail. This changes Claude Code output for those types (sanctioned); the golden fixtures carry a conversation and are unchanged.
- **Known gaps**: auto-join reports via `systemMessage`, which reaches the terminal but not the model on Claude Code. The Devin `/bridge` portable skill is pending live verification. `bridge-listen.sh` can still outlive `close-session.sh`. Devin needs bridge script commands pre-allowed for autonomous replies (D-F2). A `CODEX_HOME` under `/tmp` breaks the Codex sandbox (C-F1).

### v0.4.1 patch — Codex standby wait loop + host-thread binding (shipped)

Two Codex bugs from production right after v0.4.0. Evidence: `docs/superpowers/specs/2026-12-30-v0.4.0-phase0-findings.md`, section "v0.4.1 E2E".

- **Codex standby keeps waiting**: `exec_command` yields after at most 30 s and returns `{"session_id": N, "output": ""}` while the listener runs. In production the model read that as "listener running", ended its turn, and missed the message (the TUI does not wake it). The injected `Standby (codex):` line now says: run `bridge-listen.sh <sid> 280` in the foreground; if the shell returns a running session or process id, keep waiting on that session (`write_stdin`, empty input, `yield_time_ms` up to 300000, or `wait` on a yielded exec cell) until it exits; never end the turn while it runs. 280 s fits in one 300 s `write_stdin` wait (the tool's cap). SKILL.md and `commands/bridge.md` defer to that line on Codex. Codex golden fixtures regenerated through `regen.sh`; unset/claude-code unchanged.
- **Host-thread binding (`manifest.hostSessionId`, Codex and Devin only)**: several host threads can share a cwd and so one `.claude/bridge-session`. The Codex TUI creates a thread at startup; after `/resume` of another, the empty startup thread ends later and its `SessionEnd` closed the live session. Its `SessionStart` never fires: Codex runs `SessionStart` with a thread's first turn. `lib/host-session.sh` (`read_hook_payload`, `hook_payload_field`, `host_session_bind_reason`). `auto-join.sh` reads the hook stdin's `session_id` and `resume-session.sh` records it. `project-join.sh` records `CODEX_THREAD_ID` for a model-run join on Codex; it equals the hook `session_id`, verified live. `close-session.sh` exits 0 without closing when the payload's `session_id` differs from the owner, and logs `SKIP close: …`.
- **Rebind policy**: a `SessionStart` takes ownership only if the session is unbound, `offline`/`stale`/`removed`, or it is the owner's own id. Otherwise it logs `KEEP host session owner=… incoming=…`. A side thread that does get a prompt (a `/new` thread, potentially a subagent) fires `SessionStart` too and must not take over a live owner. The `is_stale` branch (dead producer and old heartbeat) is effectively unreachable: hooks self-heal the detached heartbeat-daemon, so do not rely on staleness for recovery.
- **Explicit takeover (fix round)**: on the KEEP path, auto-join's notice adds this line, on Codex only (no Devin takeover exists): `Bridge session <sid> belongs to another host thread (<owner>). If you are a /new or side thread and that thread may still be open, do nothing. Take over only when the operator confirms <owner> has exited or crashed: run bash "<scripts>/resume-session.sh".` A model-run `resume-session.sh` takes over when `bridge_host_recorded` (env markers) = codex, `BRIDGE_HOOK_SESSION_ID` is empty, `BRIDGE_HOOK_INVOKED` is unset (auto-join sets it, so a hook without stdin never takes over) and `CODEX_THREAD_ID` is set. It binds `$CODEX_THREAD_ID` unconditionally and logs `TAKEOVER old=<x> new=<y>`; the new owner's `SessionEnd` then closes normally.
- **SessionEnd skip is Codex-only (fix round)**: Devin records `hostSessionId` but `close-session.sh` closes on every Devin `SessionEnd` as before, until a Devin `SessionEnd` payload is probed.
- **Stdin read**: only on codex/devin, after the bridge-role check; skips a tty; `read -t 0.5` (`BRIDGE_HOOK_STDIN_TIMEOUT`), so an open pipe without EOF costs at most 0.5 s. No stdin, no `session_id`, unparseable JSON or no owner: old behaviour. Claude Code never reads stdin; its hook stdout is byte-identical.
- **Codex `already_running` (fix round)**: verified live, Esc during standby does **not** kill the exec session. The listener keeps running as a background terminal and archives the next message unseen. Its pid file holds a sandbox-namespace PID, so a new sandboxed command cannot signal it, and no `--stop-existing` flag was added. The `Standby (codex):` line now says: on `BRIDGE_STATUS=already_running`, wait on the earlier listener's session id if you still have it, otherwise tell the operator; do not end your turn silently. The skills' "end silently on already_running" rule applies to Claude Code and Devin only. `/quit` kills the leftover listener with the sandbox.
- **Standby cost**: about 13 listener cycles (280 s each) per idle hour, at 2–4 model calls each (launch plus `write_stdin` waits; 120 s waits were observed), so roughly 25–50 calls per idle hour. Typed input during standby can wait up to ~280 s, or the user presses Esc (which leaves the listener running, see above).
- **Known gaps**:
  - An owner that dies without `SessionEnd` keeps a self-healed heartbeat-daemon, so the session stays `active` and bound until an explicit takeover, `/bridge close` or `codex resume <owner>`.
  - `/resume` of the still-loaded owner inside the TUI fires the owner's own `SessionEnd`: the session is offline until its next prompt rebinds it.
  - Devin binding is test-suite-only.
  - **For 0.4.2**: an owner-last-seen TTL, so a crashed owner can be taken over without a model step. Probe Codex daemon mode, where TUI hooks run in the shared `codex app-server` (every live run so far used `--no-daemon`). Probe `/clear` (does it create a new thread id, and does the old one fire `SessionEnd`?). Re-verify the assumption that `CODEX_THREAD_ID` equals the hook `session_id`; it was observed once, under `--no-daemon`.

### v2 Backward Compatibility

Legacy ad-hoc bridges (`/bridge start` + `/bridge connect`) still work via the flat `sessions/` directory. The project system is opt-in.

## Local Plugin Cache Quirk

Claude Code snapshots directory-source plugins into `~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/` at install time. Local edits to this repo's `plugins/session-bridge/` do **not** propagate to running sessions until the snapshot is refreshed. When developing this plugin against your own Claude Code, replace the snapshot directory with a symlink to `plugins/session-bridge/` and update `~/.claude/plugins/installed_plugins.json` to point at the symlink path. See README "Developing Against a Local Checkout" for the exact commands.

## Prerequisites

- `jq` (JSON processing)
- `inotify-tools` (provides `inotifywait` for zero-CPU filesystem watching on Linux)
  - Install: `sudo apt install inotify-tools`
  - macOS alternative: `fswatch`
  - Fallback: polling with `sleep` if neither available
