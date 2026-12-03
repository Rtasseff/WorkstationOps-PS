# CLAUDE.md — notes for Claude Code

Quick pointers. For full architecture, read `README.md` — this file only
captures non-obvious constraints.

## Runtime

- **PowerShell 5.1** (Windows-built-in) is the target. Do not use PS 7-only
  syntax (null-coalescing `??`, ternary `?:`, pipeline chain `&&`/`||`).
- **ASCII only in string literals.** A prior bug was smart-quotes and em-
  dashes getting mangled on PS 5.1 (commit 7f15dd8). Use straight quotes,
  hyphens, and ASCII arrows (`->`) in anything that PowerShell parses.
- Run from bash with:
  `powershell.exe -ExecutionPolicy Bypass -File ./ops.ps1 <cmd>`

## Which machine am I on? Dev or deploy

Check before any change: `hostname`, or `$env:COMPUTERNAME`, and the instance name `.\ops status --brief` prints.
Compare hostnames ignoring case (`hostname` prints them in lower case).

| Hostname | Instance name | Role |
|---|---|---|
| `BMG-RTASSEFF` | `dev-workstation` | **Dev**: code changes are made, committed and pushed here (`main` in the OneDrive live folder). |
| `BMG-WKS-RYAN` | `bmg-wks-ryan` | **Box A, the deployment box**: runs the gjesus3 jobs. **Limited changes** only (below). |
| anything else | | Stop and ask Ryan what role this machine has. |

**On the deployment box** (Ryan, 2026-11-19): dev is where we develop and push, and Box A is where we mostly pull. Changes
there are limited, not forbidden: "only small code changes are to be made there and still allow for some documentation
changes, particularly status files and backlog files." The same rule is in gjesus3-pilot's `CLAUDE.md`.
- **Allowed there:**
  - **small fixes** found while running the box: a one-file fix to an op, a wrong path, a config default;
  - **documentation**: notes in `README.md`, its Backlog section, `ref-configs\`.
- **Done on dev instead:** anything larger, such as a new operation, a change to the engine, or changes across several
  files. Push it from dev, then pull on the box.
- **How to change it there:**
  - start with `git pull --ff-only`;
  - commit on `main`, small and one thing per commit;
  - push straight away;
  - if the push is refused because dev pushed first, `git pull --rebase` your own unpushed commits and push again;
  - tell the coordinator what you pushed.
- **`config\instance.local.ps1` stays local.** When it changes, update its reference copy in `ref-configs\` in the same go,
  from whichever machine made the change.

Which machine runs which operation: [`ref-configs\README.md`](ref-configs/README.md).

## Every machine has an instance file

`config\instance.local.ps1` (gitignored; template `config\instance.example.ps1`) names the machine and lists
the ops it may run (`ENABLED_OPS`). `ops.ps1` refuses everything but `help` without it, and `run` / `schedule`
refuse an op not in the list. Never delete or rename that file on a live machine: every scheduled task there
would fail at its next run. Removing an op from the list does not unschedule it; `.\ops unschedule <op>` does.

## Testing safely

- **Never run `.\ops run wsl-backup` without `--dry-run`** during
  development. A real run stops the user's WSL distro, killing any GPU training
  inside it, takes about 15 minutes, and writes a 100+ GB tar to
  `D:\backup\wsl-gold`. Never pass `--force` either: it skips the question.
- `.\ops verify`, `.\ops status`, `.\ops status --brief`, and `.\ops run
  wsl-backup --dry-run` are all safe and fast.

## The operation contract

Each `operations/<name>.ps1` must define:

- Header vars: `$OpName`, `$OpLabel`, `$OpDescription`
- Functions: `Op-Run`, `Op-Status`, `Op-Verify`, `Op-ScheduleSpec`
  - `Op-Status` / `Op-Verify` return hashtables, never print to host
  - `Op-Run` may call `exit` — that terminates `ops.ps1` (intentional)
  - `Op-ScheduleSpec` returns `$null` for always-manual ops

`ops.ps1` sets `$OpsRoot` before dot-sourcing an op file. Op files should
reference `$OpsRoot` from the parent scope (with a fallback for standalone
dot-sourcing). All ops share `lib/common-utils.ps1` and
`lib/scheduled-task.ps1` — never duplicate their helpers.

## If the task involves molecubes-tunnel, read the handoff first

**`operations/molecubes-tunnel.HANDOFF.md`** — cold-start briefing: current state, what is verified
vs never tested, a symptom → cause → action triage table, and the traps that have already cost a
wasted trip to the acquisition box. Several of those traps produce *misleading* symptoms (three look
like authentication failures and are not), so diagnosing from first principles tends to go wrong.
Read it before debugging anything tunnel-related.

## Tunnel instances share an engine

`molecubes-tunnel` and `omero-web-forward` are thin instance definitions over
**`lib\tunnel-engine.ps1`** (generalized 2026-08-10). An instance op file sets
header vars, dot-sources its conf, assigns the engine's config contract, then
dot-sources the engine -- which defines all five Op-* functions. Rules:

- **Assign EVERY contract input in every instance file, even empty ones**
  (`''` / `$false` / `@()`): ops.ps1 dot-sources all ops into one session for
  aggregate status, so an unassigned variable inherits the previous op's value.
- **Never probe by bare TCP connect** -- the forwarder accepts connections with
  a dead upstream. Probes are `ssh-banner` or `http`; add new kinds to
  `Test-UpstreamProbe`, not ad hoc.
- **Keepalives are tagged** via `env WSOPS_TUNNEL=<op> sleep infinity`. Do not
  "simplify" to `sh -c "... # tag"` -- wsl.exe/Start-Process quoting splits the
  string and the keepalive exits within seconds (found the hard way 2026-08-10).
- **One listen port, one instance.** Claim ports in README.md "Tunnel port
  allocation"; Op-Run refuses foreign-bound ports.

## Service ops (long-running) vs batch ops

The tunnel instances are ops whose `Op-Run` **never returns** — each supervises a
persistent landing pad / forward. Consequences:

- It defines an optional **`Op-Stop`**, dispatched by `.\ops stop <op>`. `Op-Stop` is
  optional by design; batch ops omit it and `stop` says so rather than failing.
- `stop` **requires an explicit op name.** Op files are dot-sourced into the caller's
  session, so iterating all ops would let one op's `Op-Stop` leak onto the next.
- It reuses `logs/<op>.lock` as the supervisor's PID handle. Started interactively the
  supervisor is just `pwsh.exe`/`powershell.exe`, with the op name nowhere in its
  command line — the lock file is the only reliable way to find it.
- **A service op must set `ExecutionTimeLimit = "PT0S"`** (no limit). The default `P3D`
  in `Register-OpTask` silently kills a persistent service after three days.
- `lib\scheduled-task.ps1` now supports a **`Logon`** trigger (`TASK_TRIGGER_LOGON`)
  alongside Monthly/Daily. `Time` is required for the calendar triggers and ignored for
  `Logon`; the validation and the start-boundary calculation are both conditional, so a
  `Logon` spec that omits `Time` is valid and a `Daily` one that omits it still throws.
  Logon triggers are scoped to the registering user via `UserId` — without that they
  fire on **any** user's logon.

## web-app: a service op without the tunnel engine

`web-app` supervises the gjesus3 web app's python process directly; `web-app-night-run` is its 21:00 trigger. Both
read `config\web-app.conf.ps1` and share `lib\web-app-client.ps1`. Keep these properties:

- **Test on loopback only, against a throwaway root.** Never a real root, never `--production`, never `0.0.0.0` (Ryan
  must be present for a listener other machines can reach). `run` refuses ops missing from `$ENABLED_OPS`, so test from
  a scratch copy of the repo with its own `config\instance.local.ps1`, never by adding the op to a machine's real list.
- **The paths live only in the app's JSON settings file** (`$WEBAPP_CONFIG`, passed as `--config`). Never add
  `--nas-root`, `--state-dir`, `--production` or `--source-root` to the command line: a command-line value wins over
  the file, as do the environment variables `GJESUS3_WEBAPP_NAS_ROOT` / `GJESUS3_WEBAPP_STATE_DIR` (verify fails on
  them; the supervisor drops them for the app).
- **`/health` and `/night-run` answer only loopback.** Requests set `Proxy = $null`: through a proxy the call is no
  longer from this machine, and the app answers 404.
- **The supervisor restarts only on process exit**, never on a slow or `ok: false` health page: that would interrupt the
  running job. It adopts a leftover app only when the command line is exactly the op's.
- **`restart` never stops the app without something to start it again**: the supervisor (through
  `logs\web-app.restart`) or the scheduled task. It checks for one before it pulls or stops anything.

## wsl-backup must never stop WSL by accident

A scheduled run killed a 25-hour GPU queue on 2026-11-01, because the running check
had silently never matched. Keep these properties:

- **`wsl.exe` list output carries a NUL after every character** when piped into PS
  5.1. A regex then fails silently, while `-eq` and `-contains` still pass because
  they ignore NULs, so one check can look fine while another is dead. Read list
  output only through `Get-WslListLines`.
- **`wsl --export` stops a running distro instead of refusing.** There is no separate
  terminate step; don't add one, since the tunnel supervisors restart WSL within
  seconds and would race it.
- **Fail closed.** Only a positive `Stopped` may export unasked. `Running`, `Unknown`
  and anything else mean a reminder on a scheduled run and a question on a manual one.
- **The tunnels hold WSL up 24/7**, so "running" does not mean "busy", and scheduled
  runs are effectively reminder-only by design.

## Scheduled-task gotcha

If you change how `ops.ps1` dispatches `run <op>` (argument shape, op name,
etc.), the existing Task Scheduler entry keeps its old action args and will
fail on next firing. Run `.\ops schedule <op>` after any such change to
re-register.

## Logs and state

- `logs/<op>-YYYY-MM-DD.log` — per-op daily log
- `logs/<op>.lock` — process lock
- `logs/<op>.pending` — deferral flag; file content is the reason string
- Legacy `logs/backup-pending` is still recognized by `wsl-backup` for one
  cycle during migration; drop that compatibility once you've seen a
  successful run under the new name.

## Don't

- Don't reintroduce a `backup` alias for `wsl-backup` — the project
  deliberately uses full op names.
- Don't print from `Op-Status` / `Op-Verify`; return structured data and let
  the dispatcher render it.
- Don't commit without explicit user request.
