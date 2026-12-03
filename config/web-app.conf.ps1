# web-app.conf.ps1 -- Configuration for the gjesus3 web app (op web-app) and its
# nightly trigger (op web-app-night-run). Dot-sourced by both op files.
#
# Boundary: the APP lives in the gjesus3 repository (tools\webapp\app.py): its
# pages, its job worker, and what a night run does. WorkstationOps owns starting
# it, watching it, restarting it, and telling it when to go (Ryan, 2026-11-20:
# "all scheduling is going through the workstationops, the functional part of the
# code can exist in the app, but the thing that tells it to go is in
# workstationops").
#
# The tracked values are SAFE DEFAULTS, not a working setup. The settings file
# ($WEBAPP_CONFIG) is empty, so neither op starts anything until a machine's
# config\instance.local.ps1 names one. There is deliberately no default: a
# default could only ever point a test at production, or production at a test.
# Box A's values, and its test copy's, are in ref-configs\README.md.

# -- The code -----------------------------------------------------------------
# The gjesus3 checkout the app runs from (on main), and a Python that has flask
# and cheroot (pip install -r tools\requirements.txt). The same names and values
# as config\finder-refresh.conf.ps1 and config\gjesus3-relink.conf.ps1: on a
# machine that runs all three, one override in instance.local.ps1 serves all.
# A FULL path for Python: the Task Scheduler logon context has an unreliable PATH.
$GJESUS3_REPO   = "C:\Users\rtasseff\OneDrive - CIC biomaGUNE\projects\DataInfra\gjesus3-archive\gjesus3-pilot"
$PYTHON         = "C:\Users\rtasseff\AppData\Local\Microsoft\WindowsApps\PythonSoftwareFoundation.Python.3.13_qbz5n2kfra8p0\python.exe"

# git, for '.\ops restart web-app' (git pull --ff-only in the checkout), and the
# branch the checkout must be on for a restart to deploy it.
$WEBAPP_GIT     = "git"
$WEBAPP_BRANCH  = "main"

# -- The app's settings file (--config) ---------------------------------------
# The app's paths live in ONE JSON file the app reads at start (gjesus3's
# tools\webapp\settings.py; Box A's suggestion, Ryan, 2026-12-03). The op runs
#   python -u tools\webapp\app.py --config <file> --port <p> --host <h> --no-browser [--allow-http]
# The file's keys, and no others (an unknown key makes the app refuse to start):
#   nas_root      an RDM System root (a folder holding registries\). By UNC on a
#                 server: a scheduled task does not see mapped drives.
#   production    true only for the production root (registries\.production);
#                 the app refuses that root without it.
#   state_dir     accounts, session key, action log, job logs, NI queue. On this
#                 machine's own disk, never under the NAS root.
#   source_roots  a list of folders people may pick files from, besides
#                 <root>\staging. By UNC, like the root. Spaces need nothing.
# JSON needs every backslash doubled: "\\\\GJESUS3\\gjesus3\\gjesus3-data".
# Environment variables GJESUS3_WEBAPP_NAS_ROOT and GJESUS3_WEBAPP_STATE_DIR win
# over the file in the app, so verify fails when either is set and the
# supervisor removes them from the app's environment.
# One op runs the test copy or production by naming a different file.
$WEBAPP_CONFIG       = ""
# --host / --port / --allow-http stay on the command line (they are not file
# keys). 127.0.0.1 serves this machine only. 0.0.0.0 serves the institute's PCs
# and needs $WEBAPP_ALLOW_HTTP (plain HTTP, Ryan's ruling of 2026-11-24); the
# first start on 0.0.0.0 happens with Ryan present. /health and /night-run
# answer only on loopback, whatever the host. --no-browser is always passed: a
# supervisor must never open a browser.
$WEBAPP_HOST         = "127.0.0.1"
$WEBAPP_PORT         = 5002
$WEBAPP_ALLOW_HTTP   = $false

# -- What status flags ----------------------------------------------------------
# A job running longer than this is probably stuck (an SFTP pull on a dead
# connection, an SMB stall). It holds the one worker, so everyone else waits.
$WEBAPP_STUCK_JOB_HOURS   = 4
# The registry lock held longer than this.
$WEBAPP_LOCK_HELD_HOURS   = 1
# No night run recorded by the app for longer than this (NI box mode only).
$WEBAPP_NIGHT_STALE_HOURS = 30

# -- Supervisor and restart ---------------------------------------------------
# The process is checked every 5 s; /health is read this often, for the log.
$WEBAPP_HEALTH_INTERVAL_SECONDS = 60
# '.\ops restart web-app' waits this long for an idle worker, then gives up.
$WEBAPP_RESTART_WAIT_MINUTES    = 60

# -- Scheduling -----------------------------------------------------------------
# web-app starts at logon and runs until stopped. web-app-night-run fires daily at
# 21:00: after the day's acquisitions, before the 02:30 relink and 03:00 Finder.
$WEBAPP_TASK_NAME    = "WorkstationOps-web-app"
$NIGHT_RUN_TASK_NAME = "WorkstationOps-web-app-night-run"
$NIGHT_RUN_TIME      = "21:00"

# Log rotation -- these ops' own logs only.
$LOG_RETENTION_DAYS = 90

# -- Per-machine overrides ---------------------------------------------------
# config\instance.local.ps1 (gitignored) may reset any value above for this
# machine. It is read last, so it wins. See config\instance.example.ps1.
$InstanceOverrides = Join-Path $OpsRoot "config\instance.local.ps1"
if (Test-Path $InstanceOverrides) { . $InstanceOverrides }
