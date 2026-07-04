# aidev-ledger — tracking protocol for this backend

This folder is wired to track AI-assisted dev time/cost with **aidev-ledger**
(global CLI; data in `~/.aidev-ledger`, source in `~/aidev-ledger`).

## Start tracking (run once when you begin working here)

```bash
aidev start --project "Denver Spotlight Backend" --client "Denver Spotlight"
```

Run it **from this folder** — `aidev` records the folder on the project, which
enables folder-aware routing (so commands and the auto-log hook target THIS
project, not the frontend's session). Frontend and backend sessions can be
active at the same time — sessions are per-project.

## Auto-logging (already installed)

`.claude/settings.local.json` here has a **Stop hook** that runs
`aidev tick --strict` after each turn — a heartbeat that keeps this folder's
session's time accurate. `--strict` means folder-only routing: if no session is
active for this folder, it safely no-ops (never logs to another project).

## Log API/tool cost (manual)

```bash
aidev log --tool "Claude Code" --model claude-opus-4-8 --cost 1.25 --note "…"
```

Get the number from `/cost` inside the Claude session, then log it.

## Finish

```bash
aidev status                              # see this + all active sessions
aidev stop                                # finalize this folder's session
aidev invoice --project "Denver Spotlight Backend"
```

Time is **idle-aware**: an open session only counts up to its last heartbeat/log,
so leaving it open won't inflate the total. Full command reference:
`~/aidev-ledger/COMMANDS.md`.
