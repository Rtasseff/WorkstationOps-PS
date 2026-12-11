# WorkstationOps (Windows)

A small CLI for recurring Windows-side workstation operations. Each operation
(backup, sync, cleanup, …) is a self-contained script under `operations/`
with its own config, schedule, logs, and pending-flag. The dispatcher
(`ops.ps1`) discovers operations automatically and exposes the same commands
(`status`, `verify`, `schedule`, `run`, `logs`) against each of them or in
aggregate.

## Operations

| Name | Cadence | Purpose |
|------|---------|---------|
| `wsl-backup` | Due monthly from the 1st; checked daily @ 14:00 | Full export of the Ubuntu WSL distro to `D:\backup\wsl-gold` (local secondary backup; see `D:\README.md`) |
| `vps-backup` | Daily @ 03:00 | Pull latest ReDIB DB + files backups from the VPS to `X:\backup\ReDIB-Portal` |
| `finder-refresh` | Daily @ 03:00 | Rebuild the gjesus3 researcher Finder index (global + per-project `index.html`) from the registry |
| `gjesus3-relink` | Daily @ 02:30 | Create the gjesus3 project hard links a Mac sync could not make, from `registries\pending_links.csv` |
| `memory-sync` | **Retired 2026-12-02**, scheduled on no machine (was daily @ 22:30) | Commit, pull and push the Claude project memory folder (a git working tree) to its private GitHub repo |
| `molecubes-tunnel` | At logon (long-running service) | Windows-side landing pad for the reverse SSH tunnel from the Molecubes PET/CT acquisition box |
| `omero-web-forward` | At logon (long-running service). **Paused since 2026-12-11**, as is `xnat-web-forward` (port 4081): see "Paused: restarting the image-server forwards" | Forward Windows port 4080 to OMERO.web inside WSL for the gjesus3 researcher pilot |
| `web-app` | At logon (long-running service) | Run the gjesus3 web app (port 5002) and start it again if it dies; `restart` deploys new code |
| `web-app-night-run` | Daily @ 21:00 | Tell the gjesus3 web app to start its night run (NI night queue, action log copy to the NAS) |

### wsl-backup

- **Task Scheduler** fires daily at 2:00 PM, and the op does nothing unless a backup is **due**: from the 1st of the month at 2:00 PM until an export dated that month exists
- If due and WSL is **Stopped**: exports, then restarts WSL. This is rare, because the tunnel services keep WSL running around the clock
- If due and WSL is in **any other state**, including one that can't be read: nothing is stopped. It logs the skip, sets the overdue flag, and shows a Windows notification. Dismissing it is fine: it comes back at 2:00 PM every day until an export succeeds
- `.\ops status wsl-backup` shows OVERDUE from the flag or from the export dates, so it still shows if the task never fired
- `.\ops run wsl-backup` asks before stopping a running WSL, and the default answer is no. It shows GPU use and what goes down. If the GPU is busy or can't be read, you must type the distro name. It then exports and offers to restart
- `--force` skips the question and logs that it did, along with the GPU state

The scheduled run therefore never stops a running WSL: in practice **you start each backup** when a 15-minute outage is acceptable. A run in progress takes down everything inside WSL, including the tunnels' targets, the model service, and the XNAT and OMERO containers, and queued training does not resume on its own.

An export is written as `partial-wsl-ubuntu-<date>.tar` and renamed once it has exited cleanly and passed the size check. A failed or undersized export leaves earlier exports in place, and the backup stays overdue.

**History:** until 2026-11-03 the running check could never match (see `CLAUDE.md`), so every run, scheduled or manual, stopped WSL without asking. The 2026-11-01 run killed a GPU training queue that way.

### vps-backup

- **Task Scheduler** fires every day at 3:00 AM
- Uses Windows-native OpenSSH (`C:\Windows\System32\OpenSSH\ssh.exe` + `scp.exe`) via a `Host vps` alias in `%USERPROFILE%\.ssh\config`
- For each configured *kind* (`db`, `files`), finds the latest `redib_<kind>_YYYYMMDD_HHMMSS.<ext>` on the VPS, pulls it, and prunes older local copies (IT manages historical retention on the drive)
- If the remote latest is already present locally (same name + size), logs "already have it" and skips the copy
- If the VPS is unreachable or `X:` isn't mounted, sets a pending flag surfaced by `.\ops status`

**Known: `X:` may be unavailable at 03:00.** Observed 2026-04-30 through 2026-05-12: the scheduled 03:00 run found `X:\` not mounted each night, deferred with pending reason `drive-unavailable`, and a manual `.\ops run vps-backup` during business hours pulled the missed exports successfully. The first occurrence is normal (workstation asleep, share remount delayed, etc.); if it recurs more than a couple more times, consider shifting the time in `Op-ScheduleSpec` (`operations\vps-backup.ps1`) to an hour when the workstation is reliably logged in.

### finder-refresh

- **Task Scheduler** fires every day at 3:00 AM
- Rebuilds the researcher Finder from the live registry: the global `registries\index.html` plus one `index.html` per project, written back to the gjesus3 NAS over UNC
- **The generator itself lives in the separate gjesus3-pilot repo** (`tools\generate_index.py`). This op owns only the schedule, logging, and health signal; gjesus3-pilot owns how a Finder is built. The single coupling path is `$GJESUS3_REPO` in `config\finder-refresh.conf.ps1` -- `.\ops verify finder-refresh` fails loudly if that repo is moved
- Unlike `vps-backup`, 3:00 AM is fine here: the target QNAP is always mounted and has no IT maintenance window
- **Health signal:** `.\ops status finder-refresh` reports the published index's build time. If it is older than 30h (a missed daily run) status shows STALE; a failed scheduled run sets a pending flag and a Windows notification, both surfaced by `.\ops status`
- If the NAS is unreachable at 03:00 the run defers cleanly (pending flag) instead of failing hard, exactly like `vps-backup` with an offline drive

### gjesus3-relink

The NI acquisition Mac cannot make hard links over SMB, so a sync registers each acquisition and queues its project link in `registries\pending_links.csv`. This op runs `tools\relink_pending.py` from the gjesus3-pilot repo to create them, through `\\GJESUS3\gjesus3\gjesus3-data`.

- **Schedule:** daily at 02:30, so new links exist before the 03:00 `finder-refresh`. It only runs while the user is logged on, and a missed run catches up later, possibly after the refresh
- **Unattended production writer:** Ryan confirmed nightly running directly on 2026-11-03. `$SCHEDULE_CONFIRMED` in `config\gjesus3-relink.conf.ps1` records that; while it is `$false`, `.\ops schedule` treats the op as manual
- **Non-zero exit** means a row stayed pending or the registry lock was busy. It sets the pending flag and a Windows notification, and the next night's run retries and reminds again. Re-running is always safe
- **NAS unreachable:** skips cleanly and sets the pending flag
- **Old tool:** real runs refuse a `relink_pending.py` without the locked re-read, because it can lose rows queued during a sync. `--dry-run` passes through to the tool and writes nothing
- **Status** shows open rows and the oldest `queued_datetime`, and reports STALE if an open row is older than 30h

**Checking a link by hand:** use `os.path.samefile`. Through SMB a true hard link reports a link count of 1, so a count check makes it look like a copy.

### memory-sync

The Claude project memory for gjesus3 lives in a folder outside OneDrive and outside any repo. Since 2026-11-06 that folder is its own git working tree, pushed to the PRIVATE repo `Rtasseff/gjesus3-memory`. This op keeps it backed up and shared between machines. **Retired on both machines 2026-12-02** (Ryan, 2026-11-25 and 2026-12-02): no machine schedules it or lists it in `$ENABLED_OPS`. Each machine keeps its memory folder as it is, and the repo stays as an archive. The code stays, for an undo: put `memory-sync` back in `$ENABLED_OPS` (on Box A with its three overrides, kept as a comment in `ref-configs\instance.bmg-wks-ryan.ps1`), then `.\ops schedule memory-sync`.

- **A run:** commits every changed `*.md` (sessions write the folder all day), then `pull --rebase` (the other machine's notes), then `push`. It never resets, force-checks-out or deletes anything.
- **A conflict** (two machines edited the same note): the rebase is aborted, so the folder goes back exactly as it was, and the pending flag and a notification ask a person to resolve it.
- **Per machine:** each machine's memory folder is named after where its Claude sessions run, so it differs per machine. Set `$MEMORY_DIR` (and `$GIT`, a full path) in `config\instance.local.ps1`.
- **Status** shows uncommitted notes, ahead/behind, and STALE after 30h without a successful sync.

### molecubes-tunnel

The **first long-running service op** in this repo -- every other operation is a batch
job that exits. `Op-Run` blocks indefinitely and is stopped with `.\ops stop
molecubes-tunnel` (or Ctrl-C in its window).

**That window is the process, not a leftover.** Every tunnel-engine instance puts an
ordinary PowerShell window on the desktop -- one per running op -- even though the
scheduled task launches it `-WindowStyle Hidden`. The flag is not being ignored by this
code; Windows 11 hands the console to Windows Terminal, which does not honor it (see
[Backlog](#backlog)). Closing the window closes the console and kills the supervisor
with it. Stop a service op with `.\ops stop <op>`, never the X.

- **Why:** the Molecubes PET/CT acquisition box (`192.168.0.180`) is NAT'd behind its
  own router and cannot be reached inbound. It dials out to this workstation and we
  ride that connection backward. Physical access to the box is rare and scheduled,
  which is what makes this worth the machinery
- **Why WSL:** Windows has no SSH server installable without admin, which this account
  does not have. So sshd runs inside WSL and a userspace Python forwarder
  (`lib\tcp_forward.py`) exposes it on `0.0.0.0`. Ubuntu 24.04's
  `sshd-socket-generator` reads `Port` from `sshd_config`, so **sshd listens on 2200,
  not 22**
- **The generator of domain meaning lives elsewhere,** exactly as with `finder-refresh`:
  this op owns the Windows half (keepalive, forwarder, ports, health, logs); the
  gjesus3-pilot repo owns what the box is and the procedure carried to it, under
  `equipment\nuclear-imaging\`
- **Health signal:** `.\ops status molecubes-tunnel` probes the workstation's **LAN
  address**, not loopback, and requires a real SSH banner back. Both details matter --
  `wslrelay.exe` mirrors WSL's sshd onto `127.0.0.1:2200`, so a loopback probe reports
  OK even when every forwarder is dead, and a bare TCP connect succeeds even when the
  upstream is gone
- **Self-healing:** the supervisor holds WSL awake with a tagged keepalive
  (`env WSOPS_TUNNEL=<op> sleep infinity` -- the tag lets each tunnel instance find
  its own; without a keepalive the VM idles out, taking sshd with it while the
  forwarders keep answering), re-reads the WSL IP on every rebuild (it is reassigned
  each WSL boot), and rebuilds the whole set if the banner stops arriving
- **Scheduled at logon** (`WorkstationOps-MolecubesTunnel`), because the landing pad being
  down is the one failure with **no recovery** from inside the acquisition box's
  restricted-access room — the operator gets a single entry per visit and cannot step
  out to fix it, so the whole visit is lost. This is the first `Logon`-triggered op;
  the trigger type was added to `lib\scheduled-task.ps1` for it, scoped to this user so
  it does not fire on anyone else's logon, with a 1-minute delay so WSL and the network
  are ready. **`ExecutionTimeLimit` is `PT0S` (no limit)** — the library default of
  `P3D` would kill a persistent service after three days, which is precisely the silent
  failure the schedule exists to prevent. Reverse it with
  `.\ops unschedule molecubes-tunnel`
- **A workstation reboot is not a lost visit.** The acquisition box's LaunchAgent retries
  every 30s indefinitely, so once the landing pad is back the tunnel re-establishes on
  its own — no trip to the box required

**Before every trip to the acquisition box, run the acceptance test.** Access to the box is rare and
scheduled; a failure found at the desk costs minutes, the same failure found at the box costs the
slot and a week.

```powershell
.\ops run molecubes-tunnel          # in its own window, leave running
wsl -d Ubuntu -- bash "/mnt/c/Users/rtasseff/OneDrive - CIC biomaGUNE/WorkstationOps/setup/test-tunnel-path.sh"
```

It exercises the whole chain using a workstation-local rehearsal key in place of the box: sshd in
WSL, both forwarder ports **on the LAN address**, key authentication, that the key **cannot** get a
shell or bind a port outside `permitlisten`, that it **can** open the real `-R` tunnel, that traffic
flows back through it, and that it survives idle (the regression test for the 5-second forwarder
timeout). Exit code 0 means safe to travel.

`setup\harden-tunnel-key.sh` is the companion: run it after the box pushes its key with
`ssh-copy-id`, which always writes an unrestricted entry.

**Generalized 2026-08-10** — the second consumer appeared (the gjesus3 OMERO pilot),
so the op's mechanics were reworked into **`lib\tunnel-engine.ps1`**, exactly as the
note that used to stand here required (rework, not copy). An op file is now a thin
instance definition: header vars + `config\<op>.conf.ps1` + probe choice, then a
dot-source of the engine, which provides Op-Run/Stop/Status/Verify/ScheduleSpec.
Instances share the engine and `lib\tcp_forward.py` but never processes: each has its
own supervisor, lock, logs, scheduled task, tagged WSL keepalive, and forwarders
(matched by script path **and** listen ports), so stopping one cannot take down
another. Probes are per-instance (`ssh-banner` or `http`); there is deliberately no
bare-TCP-connect probe (the forwarder accepts connections even when its upstream is
dead). Runtime behavior of `molecubes-tunnel` was preserved and re-verified 9/9 by
`setup\test-tunnel-path.sh` after the rework. The MRI acquisition machine remains the
likely next instance.

### Tunnel port allocation

One Windows listen port belongs to exactly one instance; `Op-Run` refuses a port that
is already bound by a foreign process, and `Op-Verify` reports it as a collision.
Claim ports here before adding an instance.

| Port | Instance | Purpose |
|------|----------|---------|
| 2200 | `molecubes-tunnel` | reverse-SSH landing pad (primary) |
| 8000 | `molecubes-tunnel` | fallback from the Django-era known-good port |
| 4080 | `omero-web-forward` | OMERO.web for the gjesus3 pilot |
| 4081 | `xnat-web-forward` | XNAT for the gjesus3 DICOM trial |
| 4082 | `oadata-web-forward` | OAData web app |
| 5002 | `web-app` | the gjesus3 web app itself, not a forward (5000 and 5001 are its two old exes) |

### omero-web-forward

Second instance of the tunnel engine: a plain HTTP forward,
`0.0.0.0:4080 -> OMERO.web` in WSL, so researchers on the hardwired network can
browse the gjesus3 OMERO pilot at `http://10.10.2.195:4080/`.

- **Probe is `http`:** reads a real `HTTP/` status line from
  `/webclient/login/` through the forwarder -- same rigor as the SSH banner
- **This op does not manage the containers.** The OMERO stack (docker-compose in
  WSL) belongs to the omero-trial repo
  (`~/projects/miniProjects/202608_omero-trial` in WSL, github `Rtasseff/omero-trial`);
  the pilot's runbook is `gjesus3-tools\06_omero_trial_runbook.md`. If the stack is
  down this op reports FAIL and keeps probing until it returns
- **Scheduled at logon** (`WorkstationOps-OmeroWebForward`), same service-op contract
  as molecubes-tunnel (`PT0S`, user-scoped trigger, 1-minute delay)
- When the pilot ends: `.\ops unschedule omero-web-forward`, `.\ops stop
  omero-web-forward`, delete `operations\omero-web-forward.ps1` +
  `config\omero-web-forward.conf.ps1`, and free port 4080 in the table above

### xnat-web-forward

Third instance of the tunnel engine: a plain HTTP forward,
`0.0.0.0:4081 -> XNAT nginx` in WSL, so researchers on the hardwired network can
reach the gjesus3 XNAT trial at `http://10.10.2.195:4081/`. This is the DICOM arm
of the image-server spike; `omero-web-forward` is the microscopy arm.

- **Probe is `http`:** reads a real `HTTP/` status line from
  `/app/template/Login.vm` through the forwarder
- **This op does not manage the containers.** The XNAT stack (docker-compose in
  WSL) belongs to the xnat-trial repo
  (`~/projects/miniProjects/202608_xnat-trial` in WSL, github `Rtasseff/xnat-trial`);
  the trial's runbook is `gjesus3-tools\08_xnat_trial_runbook.md`. If the stack is
  down this op reports FAIL and keeps probing until it returns
- **Health interval is 30s**, same reasoning as omero-web-forward: humans in a
  browser rather than a scarce physical visit, so a 30s detection gap is fine and
  keeps probe chatter low
- **Scheduled at logon** (`WorkstationOps-XnatWebForward`), same service-op contract
  as the other instances (`PT0S`, user-scoped trigger, 1-minute delay)
- When the trial ends: `.\ops unschedule xnat-web-forward`, `.\ops stop
  xnat-web-forward`, delete `operations\xnat-web-forward.ps1` +
  `config\xnat-web-forward.conf.ps1`, and free port 4081 in the table above

### Paused: restarting the image-server forwards

**`omero-web-forward` and `xnat-web-forward` are paused on the dev workstation since 2026-12-11** (Ryan's go). The
pilots themselves have been stopped since 2026-11-23, so both supervisors only retried. Each logged "Upstream not
answering" every 20 s, day and night: about 840 KB a day per op, in the OneDrive folder. What was done:

- Both stopped with `.\ops stop <op>`: supervisor, forwarders and their own WSL keepalives. The pilots' containers were
  not touched.
- Their logon tasks `WorkstationOps-OmeroWebForward` and `WorkstationOps-XnatWebForward` are **disabled, not
  deleted**. Each keeps its trigger and its action (`ops.ps1 run <op> --scheduled`).
- Both are out of the dev workstation's `$ENABLED_OPS`, with a note there. Otherwise a plain `.\ops schedule` would
  re-register them as enabled, and `.\ops status` would show them offline.
- The op files, their configs and ports 4080 / 4081 in the allocation table stay as they are.

These forwarders are switched on and off by hand, along with their pilot. The forwarding engine is not changed for
this, because the Molecubes tunnel shares it (Ryan, 2026-12-11). When a pilot stops, switch its forwarder off; when it
comes back, switch it on. image-server-leader decides when the pilots go up and down. Ryan or this repo's session
runs the steps below.

**To switch one off** (OMERO: `omero-web-forward`, `WorkstationOps-OmeroWebForward`, port 4080. XNAT:
`xnat-web-forward`, `WorkstationOps-XnatWebForward`, port 4081):

1. `.\ops stop omero-web-forward`
2. `Disable-ScheduledTask -TaskName WorkstationOps-OmeroWebForward` (disable, don't delete).
3. Take it out of `$ENABLED_OPS` in `config\instance.local.ps1`, and out of `ref-configs\instance.dev-workstation.ps1`.

**To restart one:**

1. Start the pilot itself first, from its runbook (`gjesus3-tools\06_omero_trial_runbook.md` or
   `08_xnat_trial_runbook.md`). The forward has nothing to forward until its containers answer inside WSL.
2. Add the op back to `$ENABLED_OPS` in `config\instance.local.ps1`, and to `ref-configs\instance.dev-workstation.ps1`.
3. Switch its task back on and start it the way it is scheduled, not from Git Bash:
   `Enable-ScheduledTask -TaskName WorkstationOps-OmeroWebForward`, then
   `Start-ScheduledTask -TaskName WorkstationOps-OmeroWebForward`. If the task has gone missing,
   `.\ops schedule omero-web-forward` registers it again.
4. Check: `.\ops status omero-web-forward` shows `Port 4080: OK`, and `http://10.10.2.195:4080/` opens from another
   PC on the hardwired network. `.\ops logs omero-web-forward` should show "port 4080 verified end-to-end".

### oadata-web-forward

Fourth instance of the tunnel engine, added 2026-10-22: a plain HTTP forward,
`0.0.0.0:4082 -> oa-web` in WSL, so colleagues on the hardwired network can use
the OAData web app at `http://10.10.2.195:4082/`.

- **Probe is `http`:** reads a real `HTTP/` status line from `/health` through the
  forwarder. `/health` is unauthenticated and never redirects (200, or 503 when the
  app's tracker DB is unreadable -- either way the forward itself is up)
- **This op does not manage the app.** OAData (`~/projects/OAData` in WSL) runs as
  the lingering systemd user service `oa-web` (`oa web --host 0.0.0.0 --port 4082`);
  WSL side is `systemctl --user status|restart oa-web`. If the app is down this op
  reports FAIL and keeps probing until it returns
- **Same port on both sides (4082):** wslrelay also mirrors it onto Windows
  loopback, which the port-collision guard ignores
- **Scheduled at logon** (`WorkstationOps-OADataWebForward`), same service-op
  contract as the other instances (`PT0S`, user-scoped trigger, 1-minute delay)
- To retire it: `.\ops unschedule oadata-web-forward`, `.\ops stop
  oadata-web-forward`, delete `operations\oadata-web-forward.ps1` +
  `config\oadata-web-forward.conf.ps1`, and free port 4082 in the table above

### web-app

The gjesus3 web app (`tools\webapp\app.py` in the gjesus3 repository) as a long-running service: one Python
process, started at logon and started again if it dies. Added 2026-12-03 for Box A's switch to the web app. Ryan's rule
(2026-11-20): the work is the app's, and "the thing that tells it to go is in workstationops".

- **Two places hold the settings.** The paths are in **the app's own settings file**, a JSON file the app reads through
  `--config` (Box A's suggestion, Ryan, 2026-12-03). It has the keys `nas_root`, `production` (`true` only for the
  real root), `state_dir` and `source_roots` (a list), and no others: the app refuses an unknown key. Every backslash in
  it is doubled. The **op's own settings** are in `config\web-app.conf.ps1`, shared with `web-app-night-run`:
  `$WEBAPP_CONFIG` (which settings file), `$WEBAPP_PORT`, `$WEBAPP_HOST` and `$WEBAPP_ALLOW_HTTP`. The tracked
  `$WEBAPP_CONFIG` is empty, so nothing starts until a machine's `config\instance.local.ps1` names a file. A default
  could only point a test at production, or production at a test. One op runs the test copy or production by naming a
  different file. The code and Python are `$GJESUS3_REPO` and `$PYTHON`, the same names as `finder-refresh` and
  `gjesus3-relink`, so one override serves all three. Box A's values, its settings file's reference copy and the test
  copy's: [`ref-configs\README.md`](ref-configs/README.md).
- **The command line** is `python -u tools\webapp\app.py --config <file> --port <p> --host <h> --no-browser`, plus
  `--allow-http` when set. It repeats no path, because a command-line value would win over the file. So would the
  environment variables `GJESUS3_WEBAPP_NAS_ROOT` and `GJESUS3_WEBAPP_STATE_DIR`: the supervisor removes them from the
  app's environment and logs a warning, and `verify` fails while either is set on the machine. The app's output goes to
  `logs\web-app.app-out.txt` / `.app-err.txt`, and the last lines of the error file are copied into the op's log
  whenever the app exits.
- **The supervisor** checks the process every 5 s. After a crash of an app that had been up, it starts it again after
  5 s. While it keeps failing to start (the root unreadable, the port taken), the pause grows from 15 s to 10 min, and a
  scheduled run notifies after three failures in a row, then once an hour while they continue. It **never** restarts
  the app because `/health` is slow or says `ok: false`: an unreadable NAS or a full page pool is for a person to judge,
  and a restart would interrupt the running job. A supervisor that was killed without `stop` leaves the app running;
  the next supervisor adopts it rather than starting a second one, but only if its command line is exactly the op's.
  A copy with other settings (a stopgap started by hand), or anything else on the port, is refused every 60 s until
  someone stops it.
- **Status** reads `GET http://127.0.0.1:5002/health` (the app answers it only from the machine itself) and flags:
  `ok` false (NAS root unreadable, or the job worker died), a job running over 4 h (probably stuck: it holds the one
  worker), the registry lock held over 1 h, and the app running with another root or production flag than its
  settings file now says (a restart picks the file up). Jobs waiting,
  the NI night queue, the Data Office's pending counts, the last night run and the version are reported. If the
  checkout is ahead of the version the app runs, status says a restart would run it. A copy of the app started by hand
  holds the port and is never shown as plain OK.
- **`.\ops restart web-app`** runs `git pull --ff-only` in the checkout (which must be on `main`), waits up to 60 min
  for the worker to be idle with nothing waiting, then stops the app. The supervisor starts it again at once, and
  restart reports the version it came back with. If no supervisor runs, it starts the scheduled task instead. It
  refuses before pulling or stopping anything if neither exists. `--force` does not wait: the running job is marked
  **interrupted**, and running it again is safe (what is already in gjesus3 is skipped). `--dry-run` shows each step.
  A failed pull, a busy worker at the deadline, or a `/health` that gives nothing usable means nothing is restarted.
  When pages hang while the worker is idle, the server's 30-request pool is full: `restart --force`.
- **`.\ops verify web-app`** reads the settings file the way the app does and checks: valid JSON with only known keys,
  a `nas_root`, a `state_dir`, `production` a true/false, `source_roots` a list of full paths, and neither environment
  override set. Then it checks that Python imports `flask` and `cheroot`, the checkout and its branch, and that the root
  is an RDM System root. It also checks that `production` agrees with `registries\.production` (each way), that the
  state folder exists and is not under the root, that the source folders are reachable, and that the port is free or
  held by this op's app.
- **`.\ops stop web-app`** stops the supervisor, then the app, and says which job, if any, it interrupted.
- **Scheduled at logon** (`WorkstationOps-web-app`), the service-op contract (`PT0S`, user-scoped trigger, 1-minute
  delay). Known, as for the tunnels: a visible window; closing it stops the app.
- **Plain HTTP to the institute's PCs** (`$WEBAPP_HOST = "0.0.0.0"` with `$WEBAPP_ALLOW_HTTP`) is Ryan's ruling of
  2026-11-24. The first start on `0.0.0.0` happens with Ryan present. Agents make no firewall or antivirus change.

### web-app-night-run

The daily 21:00 trigger of the web app's night run: one local call, `POST http://127.0.0.1:5002/night-run`. It runs
after the day's acquisitions and before the 02:30 `gjesus3-relink` and 03:00 `finder-refresh`. The app queues the work
as jobs on its one worker, and this op does not wait for them: the NI night queue, oldest first and up to the nightly
number, and the copy of its action log to `<root>\registries\webapp\actions.jsonl`. `.\ops status web-app` and the
app's administration page show them.

- **202 and started:** logged with the scan count and job ids
- **202, "a night run is already going":** a second trigger does nothing; logged, not a problem
- **202, tunnel down** (the Molecubes box after a restart, until someone signs in there): a **warning**, not an error.
  Nothing is pulled, the queue is kept, and the next night tries again. A scheduled run notifies
- **202, no `ni`:** the app has no NI box mode, so only the action log is copied
- **No answer, or any other answer:** an error. It sets the pending flag (`OVERDUE` in status) and, on a scheduled run,
  a notification, which come back every night until a trigger gets through. Nothing is lost: the queue is in the app's
  state folder
- **Status** shows the trigger's state and the app's own record of the last night run (`ni.last_night` on `/health`):
  the tunnel down at the last run, or no night run for 30 h, is flagged

## Instance config: which machine is this?

Since 2026-11-05 every machine needs `config\instance.local.ps1` (gitignored). It names the machine and
lists the only operations it lists, runs or schedules. **Without it, `ops.ps1` does nothing but `help`**, so
a fresh clone on a new machine can never schedule the whole set. Start from the tracked template:

```powershell
Copy-Item config\instance.example.ps1 config\instance.local.ps1
notepad config\instance.local.ps1   # set INSTANCE_NAME and ENABLED_OPS
.\ops status --brief                # the header shows the instance name
```

- `run` and `schedule` refuse an op that isn't in `ENABLED_OPS`; `status`, `verify` and `unschedule` without a
  name cover only the enabled ops. `unschedule <op>` works on any op, because decommissioning needs it.
- **Removing an op from `ENABLED_OPS` does not remove its scheduled task.** Run `.\ops unschedule <op>` first.
- The file is read again at the end of each machine-specific config (`finder-refresh`, `gjesus3-relink`,
  `memory-sync`, `molecubes-tunnel`, `web-app`, `wsl-backup`), so it can override any path there for this machine, e.g.
  `$GJESUS3_REPO`, `$PYTHON` or `$WORKSTATION_IP`. Nothing machine-specific needs editing in a tracked file.
- **Which machine runs what, and a reference copy of each machine's file:** [`ref-configs\`](ref-configs/README.md).
- Why: gjesus3's jobs move to a second machine (Box A) while this workstation keeps the backups and the
  image-server forwards. The same repo serves both; only the list differs. A job must never be scheduled on
  both machines: schedule it on the new one, verify, then unschedule it on the old one.

## Quick start

```powershell
# 1. Verify prerequisites
.\ops verify

# 2. Create the monthly scheduled task
.\ops schedule

# 3. Check status anytime
.\ops status

# 4. Run a backup manually
.\ops run wsl-backup
```

## Command reference

Commands accept an optional `<op>` argument. With no argument they run against
every registered operation; with an argument they target just that one.

| Command | Description |
|---------|-------------|
| `.\ops status [<op>]` | Drive mount state, last backup time/size, schedule state, overdue warning |
| `.\ops status [<op>] --brief` | Single-line per op, suitable for prompt integration |
| `.\ops verify [<op>]` | Pre-flight checks per operation |
| `.\ops schedule [<op>]` | Create/update each op's Task Scheduler job (idempotent) |
| `.\ops unschedule [<op>]` | Remove Task Scheduler job(s) |
| `.\ops run <op>` | Run the named operation interactively |
| `.\ops run <op> --force` | Skip confirmation prompts |
| `.\ops run <op> --dry-run` | Show what would happen without doing it |
| `.\ops stop <op>` | Stop a long-running service op. Requires an explicit op name, and only works for ops that define `Op-Stop` (batch ops report that they have none) |
| `.\ops restart <op> [--force] [--dry-run]` | Restart a service op onto new code. Requires an explicit, enabled op name, and only works for ops that define `Op-Restart` (today `web-app`) |
| `.\ops logs [<op>] [N]` | Show last N lines of the latest log (default 50). With an op, only that op's own `<op>-YYYY-MM-DD.log` |
| `.\ops help` | Usage info, lists registered operations |

## Restore procedure

To restore a WSL distro from a backup export:

```powershell
# 1. (Optional) Unregister the existing distro if corrupted
wsl --unregister Ubuntu

# 2. Import the backup — choose your install location
wsl --import Ubuntu C:\Users\rtasseff\WSL\Ubuntu D:\backup\wsl-gold\wsl-ubuntu-2026-02-01.tar

# 3. Set the default user (replace 'rtasseff' with your WSL username)
ubuntu config --default-user rtasseff

# 4. Verify
wsl -d Ubuntu -- whoami
```

**Note:** `--import` creates a new ext4.vhdx from the tar. Your original install location (typically `%LOCALAPPDATA%\Packages\...`) is not used after import — the path in step 2 becomes the new location.

## Configuration

### `config\wsl-backup.conf.ps1`

| Variable | Default | Description |
|----------|---------|-------------|
| `$DISTRO_NAME` | `Ubuntu` | WSL distro name (as shown by `wsl -l -v`) |
| `$BACKUP_DEST` | `D:\backup\wsl-gold` | Destination for .tar exports (local D:, not backed up; secondary to in-WSL X: sync) |
| `$BACKUP_DRIVE` | `D:\` | Drive to check for availability |
| `$BACKUP_RETENTION` | `1` | Keep N most recent exports |
| `$LOG_RETENTION_DAYS` | `90` | Delete logs older than this |
| `$TASK_NAME` | `WorkstationOps-WSL-Backup` | Task Scheduler job name |
| `$TASK_SCHEDULE` | `Daily` | Trigger type. Daily so the overdue reminder repeats; the op does nothing unless due |
| `$TASK_TIME` | `14:00` | Scheduled time (24h format), and when a backup becomes due on the 1st |
| `$GPU_BUSY_PERCENT` | `30` | On a manual run, GPU utilization at or above this requires typing the distro name |

### `config\vps-backup.conf.ps1`

| Variable | Default | Description |
|----------|---------|-------------|
| `$VPS_HOST` | `vps` | Host alias in `%USERPROFILE%\.ssh\config` |
| `$VPS_REMOTE_DIR` | `/home/deploy/backups/redib` | Remote directory holding the backup files |
| `$VPS_BACKUP_KINDS` | db + files | Array of `@{Kind; Ext; Label}` entries to pull |
| `$BACKUP_DEST` | `X:\backup\ReDIB-Portal` | Local destination |
| `$BACKUP_DRIVE` | `X:\` | Drive to check for availability |
| `$SSH_PROBE_TIMEOUT_SECONDS` | `20` | Wall-clock cap on the reachability probe |
| `$SSH_CMD_TIMEOUT_SECONDS` | `30` | Wall-clock cap on each remote listing |
| `$SCP_TIMEOUT_SECONDS` | `120` | Wall-clock cap on each file transfer |
| `$STALE_AFTER_HOURS` | `36` | Age at which the newest backup is reported STALE |
| `$LOG_RETENTION_DAYS` | `90` | Delete logs older than this |
| `$TASK_NAME` | `WorkstationOps-vps-backup` | Task Scheduler job name |

Retention is always "keep 1 per kind" for vps-backup — IT manages historical retention on the destination drive, so local pruning avoids duplicating that.

**Every ssh and scp call is bounded, and a killed run leaves evidence.** Both were
added on 2026-08-13 after two backups went missing without a trace. `ssh`'s own
`-o ConnectTimeout` covers connection *setup* only: the reachability probe
established a connection, the path died, and ssh sat on the socket for 32 hours
against a 10-second setting. Task Scheduler then killed the run at its
`ExecutionTimeLimit`, which unwinds nothing — so no `Set-VpsPending` branch ran, no
notification fired, and `.\ops status` still read `ok`. Three defences now:

- `Invoke-BoundedNative` runs every ssh/scp under a wall-clock cap and kills the
  child on expiry. Keep the caps summing well under `ExecutionTimeLimit` (`PT10M`),
  or the scheduler kills the op before it can report why it failed
- `-o ServerAliveInterval=5 -o ServerAliveCountMax=3` on every call, so ssh usually
  gives up on its own with a real exit code rather than being killed
- The pending flag is written *before* the first call that can block and cleared on
  success, so a killed run shows up as `OVERDUE`. Independently, a newest backup
  older than `$STALE_AFTER_HOURS` reports `STALE` and fails `.\ops status`

### SSH setup for vps-backup

The op uses Windows-native OpenSSH with a `Host vps` block in `%USERPROFILE%\.ssh\config`:

```
Host vps
    HostName <ip-or-dns>
    User <remote-user>
    IdentityFile ~/.ssh/id_ed25519_vps
    IdentitiesOnly yes
    StrictHostKeyChecking yes
```

The private key must have its NTFS ACL locked down (owner-only, no inheritance), or Windows OpenSSH will refuse to use it:

```powershell
icacls "$env:USERPROFILE\.ssh\id_ed25519_vps" /inheritance:r /grant:r "${env:USERNAME}:(F)"
```

The host's public key must be in `%USERPROFILE%\.ssh\known_hosts` (seed it once via `ssh-keyscan -t ed25519 <ip> >> known_hosts` after verifying the fingerprint).

### `config\finder-refresh.conf.ps1`

| Variable | Default | Description |
|----------|---------|-------------|
| `$GJESUS3_REPO` | `...\projects\DataInfra\gjesus3-archive\gjesus3-pilot` | Path to the gjesus3-pilot repo. **The one cross-repo coupling** -- change this line if you move that repo |
| `$PYTHON` | Store-Python 3.13 full path | Python interpreter. A full path, not the bare `python` alias (Task Scheduler PATH is unreliable) |
| `$NAS_UNC` | `\\GJESUS3\gjesus3\gjesus3-data` | gjesus3 NAS container, by UNC (not a mapped drive) |
| `$STALE_AFTER_HOURS` | `30` | Status reports STALE if the published index is older than this |
| `$LOG_RETENTION_DAYS` | `90` | Delete logs older than this |
| `$TASK_NAME` | `WorkstationOps-finder-refresh` | Task Scheduler job name |

The generator is pure standard library, so `finder-refresh` needs no venv or packages -- just the interpreter and the gjesus3-pilot working tree present on disk.

## Notes

- **wsl-backup export size:** 109 GB and about 15 minutes as of 2026-11, growing with the distro
- **WSL stop:** `wsl --export` does not refuse a running distro; it stops it. The scheduled mode exports only when the distro reads as Stopped, and otherwise reminds. The interactive mode asks first.
- **vps-backup pull size:** Typically tiny (< 1 MB); a few seconds per run
- **Logs:** Written to `logs\<op>-YYYY-MM-DD.log`, auto-rotated after 90 days per each op's `$LOG_RETENTION_DAYS`

## Backlog

Known and deliberately not fixed. Low priority -- recorded so it is not rediagnosed.

- **Service ops are not truly headless.** `molecubes-tunnel` and `omero-web-forward`
  each show a visible PowerShell window, one per running instance, despite
  `lib\scheduled-task.ps1` launching them with `-WindowStyle Hidden`. The flag *is*
  honored -- it governs the classic conhost window, and Windows 11 no longer uses one.
  The default terminal application ("Let Windows decide" = Windows Terminal) triggers a
  console handoff: conhost starts in pseudoconsole mode and passes the session to the
  running `WindowsTerminal.exe`, which opens a normal visible window. Neither
  `-WindowStyle Hidden` nor Task Scheduler's own "Hidden" checkbox reaches it. Cosmetic,
  but the windows accumulate and invite being closed -- which kills the tunnel.

  Diagnosed 2026-08-11. Two checks give *misleading* answers and should not be repeated:
  `GetConsoleWindow()` reports the supervisor's window as not visible (true, and
  irrelevant -- that is the chrome-less pseudoconsole), and an `EnumWindows` scan
  filtered to the supervisor's conhost finds nothing (the visible window belongs to
  `WindowsTerminal.exe`, unrelated to the op by parentage). What identifies them: exactly
  one Windows Terminal window titled with the full `powershell.exe` v1.0 path per running
  service op, matching the only classic `powershell.exe` processes parented to Task
  Scheduler's `svchost.exe`.

  Two fixes exist, both declined for now: set Default terminal application to "Windows
  Console Host" (user-wide side effect for a cosmetic gain), or move the tasks to "Run
  whether user is logged on or not" (S4U -- session 0, no window possible, and it would
  additionally make the tunnels survive logout). The second is worth revisiting after the
  acquisition-box visit; it is a runtime-behavior change and WSL-from-session-0 is
  unverified here, so it is not something to try while the box has never exercised the
  tunnel.

- **`finder-refresh` logs a stale "Global index published" time right after a run.** On Box A (2026-11-19 15:50 by
  hand, and 2026-11-20 03:00 scheduled) the run's own `[OK] Global index published:` line showed the *previous* build's
  time, while the NAS file was new: mtime 03:00:13, stamp "generated 02:00 UTC". `.\ops status finder-refresh`, read
  later, shows the right time. Cause: the SMB client's file-information cache, read straight after the write.
  Cosmetic, since the index itself is correct. A fix would read the build time from the page's own "generated" stamp, or
  re-stat after a short pause.

- **DONE 2026-12-02: `memory-sync` retired on both machines** (Ryan, 2026-11-25; after the gjesus3 web app's
  walk-through). On each: a last sync, then unscheduled and out of its `$ENABLED_OPS`. Once Box A
  settles into production and dev into development, their memories no longer need to be shared. Steps, undo and reasons:
  gjesus3's `tasks\BACKLOG.md`, "Retire the Claude memory sync on both machines". If it is ever brought back, a `diverged-same-notes`
  failure (both machines changed one note, usually `MEMORY.md`) is cleared by hand in the memory folder: if
  `git merge-tree --write-tree HEAD origin/main` exits 0, run `git rebase origin/main` there, then `.\ops run memory-sync`.
  If it reports a conflict, merge that note by hand.

- **Declined (Ryan, 2026-12-11): no engine change for this. Switch the unused forwarders off instead.** The
  forwarding engine is shared with the Molecubes tunnel and stays as it is; see "Paused: restarting the image-server
  forwards". Kept for the record: a tunnel-engine op whose upstream is down logs every 20 s, forever, in OneDrive.
  Found 2026-12-11. `omero-web-forward` and `xnat-web-forward` wrote "Upstream not answering" about every 20 s from
  the pilots' stop (2026-11-23) until they were paused. That came to about 840 KB a day each, about 21 MB in all, in
  `logs\`, which is in the OneDrive folder, where the files kept getting stuck in the sync. Two fixes, either or both:
  (a) in `lib\tunnel-engine.ps1`, log the upstream-down warning when it starts, then once an hour while it lasts, and
  "answering again" when it returns; (b) move `logs\` out of OneDrive, e.g. to a local folder named in the instance
  file. (a) touches the engine `molecubes-tunnel` shares, so it waits for a quiet moment and a test with
  `setup\test-tunnel-path.sh`. (b) changes every op's log, lock and pending paths, which `status` and
  `CLAUDE.md` depend on. The logs already written stay until the 90-day rotation removes them.

## Adding a new operation

Drop two files and the dispatcher picks it up automatically:

1. `operations\<name>.ps1` — dot-sources `lib\common-utils.ps1` and its own
   config, and defines `$OpName` / `$OpLabel` / `$OpDescription` plus four
   functions: `Op-Run`, `Op-Status`, `Op-Verify`, `Op-ScheduleSpec`
   (return `$null` from the last if the op is always-manual).
2. `config\<name>.conf.ps1` — operation-specific variables.

See `operations\wsl-backup.ps1` for the reference shape. Shared utilities
(`Initialize-Log`, `Write-Log`, `Get-Lock`, `Send-Notification`,
`Test-DriveAvailable`, etc.) live in `lib\common-utils.ps1`.
