# REFERENCE COPY of config\instance.local.ps1 on the dev workstation (BMG-RTASSEFF, 10.10.2.195).
# As of 2026-12-11 (omero-web-forward and xnat-web-forward paused here). Not read by ops.ps1: only config\instance.local.ps1 is. To rebuild this
# machine's role, copy this file to config\instance.local.ps1 there (see ref-configs\README.md).
# Update this copy whenever that file changes.
# ------------------------------------------------------------------------------------------

# instance.local.ps1 -- THIS machine (gitignored). Template: instance.example.ps1.
# Ryan's workstation: dev for gjesus3 after the Box A port; it keeps the backups
# and the image-server forwards. gjesus3's jobs leave this list only after Box A
# runs them AND '.\ops unschedule <op>' has removed the task here.

$INSTANCE_NAME = "dev-workstation"

$ENABLED_OPS = @(
    "molecubes-tunnel",
    "oadata-web-forward",
    "vps-backup",
    "wsl-backup"
)

# memory-sync RETIRED here 2026-12-02 (Ryan's go): last sync 14:25, task unscheduled.
# Undo: add "memory-sync" back to the list above, then '.\ops schedule memory-sync'.

# omero-web-forward and xnat-web-forward PAUSED here 2026-12-11 (Ryan's go): the pilots are
# stopped (since 2026-11-23). Both stopped with '.\ops stop'; their logon tasks
# WorkstationOps-OmeroWebForward / WorkstationOps-XnatWebForward are DISABLED, not deleted.
# Restart (README.md, "Paused: restarting the image-server forwards"): add them back to the list
# above, then Enable-ScheduledTask and Start-ScheduledTask on each task.
