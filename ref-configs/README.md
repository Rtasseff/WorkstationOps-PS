# ref-configs: which machine runs what

*Started 2026-11-19, when the gjesus3 jobs moved to Box A.*

WorkstationOps runs on more than one machine. All of them share **one repository and one `origin/main`**: the same code,
the same tracked configs. What makes a machine different is one file that is **not** in git,
`config\instance.local.ps1`. It names the machine, lists the only operations that machine may run, and holds that
machine's own values. This folder keeps a **reference copy** of each machine's file, so a lost or broken file can be
rebuilt, and the table below says who runs what.

## The machines

| Machine | Address | Its file here | Operations it runs | When |
|---|---|---|---|---|
| **dev workstation** (`BMG-RTASSEFF`, `$INSTANCE_NAME` "dev-workstation") | 10.10.2.195 | [`instance.dev-workstation.ps1`](instance.dev-workstation.ps1) | ~~`memory-sync`~~ | **retired here 2026-12-02** (Ryan's go): unscheduled, out of `$ENABLED_OPS` |
| | | | `molecubes-tunnel` (the NI Mac's landing pad) | at sign-in, long-running. **Being retired** once Box A's tunnel has proven itself; see gjesus3's STATUS |
| | | | `oadata-web-forward` (4082) | at sign-in, long-running |
| | | | ~~`omero-web-forward`~~ (4080), ~~`xnat-web-forward`~~ (4081) | **paused here 2026-12-11** (Ryan's go; the pilots have been stopped since 2026-11-23): stopped, logon tasks disabled (not deleted), out of `$ENABLED_OPS`. Restart: README.md, "Paused: restarting the image-server forwards" |
| | | | `vps-backup` | daily 05:00 |
| | | | `wsl-backup` | daily 14:00 |
| **Box A** (`bmg-wks-ryan`) | 10.10.3.195 | [`instance.bmg-wks-ryan.ps1`](instance.bmg-wks-ryan.ps1) | `gjesus3-relink` | daily 02:30 |
| | | | `finder-refresh` | daily 03:00 |
| | | | ~~`memory-sync`~~ | **retired here 2026-12-02** (Ryan's go): unscheduled, out of `$ENABLED_OPS` |
| | | | `molecubes-tunnel` (the NI Mac's landing pad) | at sign-in, long-running |
| | | | `web-app` (the gjesus3 web app, port 5002) | **since 2026-12-04** (Ryan's go; production). At sign-in, long-running |
| | | | `web-app-night-run` (its night run) | **since 2026-12-04**, as above. Daily 21:00 |

**No `wsl-backup` on Box A, by decision** (Ryan, 2026-12-02): "there should be nothing on WSL that we cannot recreate
if lost." Box A's WSL holds only what gjesus3-pilot's `tools\DEPLOY_MACHINE.md` §4 says how to rebuild; don't add it to
Box A's `$ENABLED_OPS`.

The gjesus3 jobs (`gjesus3-relink`, `finder-refresh`) moved from dev to Box A on 2026-11-19. Each of them runs on
**one** machine only: two machines running the same registry job would race each other. `memory-sync` ran on both, at
different times, because each machine's Claude sessions write their own memory folder. It is **retired on both machines since 2026-12-02** (Ryan's word, 2026-11-25 and 2026-12-02): no machine runs it. Each
machine keeps its memory folder; the private repo stays as an archive; the op's code stays, for an undo (gjesus3's
BACKLOG, "Retire the Claude memory sync on both machines").

Every scheduled operation runs **only while Ryan is signed in** on that machine. After a restart, sign in again (Remote
Desktop is fine; close the window rather than signing out).

## How the per-machine file works

- **The gate.** `ops.ps1` lists, runs and schedules only the operations in `$ENABLED_OPS`. Without the file it does
  nothing but show help, so a fresh clone can never start the whole set by accident.
- **The overrides.** The file is read again **at the end of each machine-specific config**: `finder-refresh`,
  `gjesus3-relink`, `memory-sync`, `molecubes-tunnel`, `web-app` (which `web-app-night-run` shares) and `wsl-backup`. Any value set in it wins over that tracked config.
  The web forwards and `vps-backup` don't read it. The tracked configs still hold the dev workstation's values (its paths,
  its Store Python, its address); other machines override what differs.
- **Scope an override to its operation** when the variable name is shared, e.g. `$TASK_TIME`, which `gjesus3-relink` and
  `memory-sync` both read:

  ```powershell
  if ($OpName -eq 'memory-sync') { $TASK_TIME = "22:45" }
  ```

  An unscoped `$TASK_TIME = "22:45"` would also move the relink the next time it is scheduled.
- **ASCII only** (PowerShell 5.1), and **no secrets**: names, paths, addresses and times only. Credentials live where
  each operation documents them, never in this file or in this folder.

## Keeping the copies current

- **Whenever a machine's `config\instance.local.ps1` changes, update its copy here in the same commit**, and the "As
  of" date in the copy's header.
- **The copies are never read by `ops.ps1`.** Only `config\instance.local.ps1` is, so editing a copy changes nothing on
  any machine.
- **The same goes for a machine's web app settings file** (`webapp.<machine>.json`, the file `$WEBAPP_CONFIG` names):
  update its copy here in the same commit as any change to it. It holds paths only, never a secret.

## The web app on Box A (at the switch)

`web-app` and `web-app-night-run` were built and tried on the dev workstation on 2026-12-03, on loopback against a
throwaway root. **✅ Live on Box A since 2026-12-04** (Ryan's go, Ryan present): tried first on the test copy that
morning (started through Task Scheduler, answered on the LAN, back by itself 17 s after its python was killed, a night
run delivered by hand), then switched to production the same day; both tasks scheduled. Box A's values were decided
after the op's brief (gjesus3 coordinator, 2026-12-03).

**Not in the steps below, done at the switch:** production's state folder was prepared by hand first: the accounts
(`users.json`, `secret.key`) copied from the test copy's `state\`, nothing else (a fresh action log and job list), and
`state\ni_pull.json` naming production's own NI landing folder, `C:\Users\rtasseff\webapp-prod\ni_landing`. The test
copy's settings file is `C:\Users\rtasseff\webapp-proto\webapp.json`; it shares port 5002, so only one runs at a time.

**Two files on Box A hold them** (Box A's suggestion, Ryan, 2026-12-03):

- **The app's own settings file**, `C:\Users\rtasseff\webapp-prod\webapp.json`. The app reads it through `--config`. It
  holds the paths: `nas_root`, `production`, `state_dir`, `source_roots`, and no other key (an unknown key makes the
  app refuse to start). Its reference copy is [`webapp.bmg-wks-ryan.json`](webapp.bmg-wks-ryan.json) here, ready to
  copy into place at the switch. JSON allows no comments, so its notes are here. Every backslash is doubled, a UNC
  path's two become four, and a space needs nothing. `production` is `true` only for the real root. The state folder
  is production's own, not the test copy's (Ryan, 2026-12-03). The shares are by UNC, because a scheduled task sees no
  mapped drives.
- **Box A's `config\instance.local.ps1`**, for the op's own settings: which settings file, the host, and plain HTTP.
  `$GJESUS3_REPO` and `$PYTHON` are already there, naming the `rdm` checkout and python.org's Python 3.13, and the web
  app uses them as they are. The port stays 5002, the tracked default.

  ```powershell
  # web-app + web-app-night-run: the gjesus3 web app (switch of <date>, Ryan's go).
  # Its code and Python are $GJESUS3_REPO and $PYTHON above; its paths are in the JSON file.
  $WEBAPP_CONFIG     = "C:\Users\rtasseff\webapp-prod\webapp.json"
  $WEBAPP_HOST       = "0.0.0.0"       # the institute's PCs, plain HTTP (Ryan, 2026-11-24)
  $WEBAPP_ALLOW_HTTP = $true
  ```

  and `'web-app', 'web-app-night-run'` added to `$ENABLED_OPS`. The instance file and its copy here
  (`instance.bmg-wks-ryan.ps1`) change in the same commit. Both have them since 2026-12-04.

**Neither `GJESUS3_WEBAPP_NAS_ROOT` nor `GJESUS3_WEBAPP_STATE_DIR` may be set on Box A.** The app takes them over the
settings file. `verify` fails while either is set, and the supervisor removes them from the app's environment.

**The test copy** (`C:\Users\rtasseff\webapp-proto\`), to try the op on Box A before the switch. Point `$WEBAPP_CONFIG`
at a settings file of its own, e.g. `C:\Users\rtasseff\webapp-proto\webapp.json`, and keep `$WEBAPP_HOST` at
`127.0.0.1` unless Ryan is present:

```json
{
  "nas_root": "C:\\Users\\rtasseff\\webapp-proto\\testnas",
  "state_dir": "C:\\Users\\rtasseff\\webapp-proto\\state"
}
```

**Steps at the switch, on Box A:**

1. `git pull --ff-only` here.
2. Stop the stopgap (`C:\Users\rtasseff\webapp-prod\start_webapp_prod.ps1`) if it runs. The op refuses to start while
   another process holds port 5002, and it never adopts a copy of the app with other settings.
3. Copy `ref-configs\webapp.bmg-wks-ryan.json` to `C:\Users\rtasseff\webapp-prod\webapp.json`, if the stopgap has not
   already made one. If it has, make the two the same. Add the lines above and the two names to
   `config\instance.local.ps1`, and to `instance.bmg-wks-ryan.ps1` here. Commit and push.
4. `.\ops verify web-app`: every check passes, including "Production root, and the settings file says production:
   true".
5. `.\ops schedule web-app`, then start it through Task Scheduler: `Start-ScheduledTask -TaskName
   WorkstationOps-web-app`. Not from Git Bash (see step 5 of "Rebuilding a machine's role").
6. `.\ops status web-app`: `Health: OK`, the version is the checkout's, and `NAS root` is the production root.
7. `.\ops verify web-app-night-run`, then `.\ops schedule web-app-night-run` (daily 21:00). A first
   `.\ops run web-app-night-run` by hand is safe: it queues the NI night queue and the action log copy.

**Only Box A can show** what dev's loopback test could not: the production root and `--production`, `0.0.0.0` and
Kaspersky's inbound decision, the UNC source shares, the real Molecubes tunnel (up and down), python.org's Python
under Task Scheduler at logon, and the visible window.

**Deploying a new app version** from then on: `.\ops restart web-app`. It pulls `main` in the `rdm` checkout, waits
for an idle worker, and restarts the app, which the supervisor brings back.

## Rebuilding a machine's role

1. Clone the repository (or `git pull` an existing clone) on `main`.
2. Copy that machine's reference file to `config\instance.local.ps1`. Drop the reference header if you like.
3. `.\ops verify`: each enabled operation's checks should pass.
4. `.\ops schedule <op>` for each enabled operation. **Scheduled tasks are not in the copy**; they are made here.
5. For a long-running operation (a tunnel, a web forward), start it the way it is scheduled, through Task Scheduler. Do
   not start it as a hidden or detached process from Git Bash: IT's antivirus blocks that pattern.

## Changing WorkstationOps code

Code changes are made and pushed from the dev workstation (the live folder in OneDrive). A machine only gets a change
when it pulls: on Box A, `git pull --ff-only`, then `.\ops verify` for the operations that change touches. Box A's
Claude session (`gj3-boxa`) does that pull.
