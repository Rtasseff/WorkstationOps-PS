# web-app-night-run.ps1 -- The daily 21:00 trigger of the gjesus3 web app's
# night run: one local call, POST http://127.0.0.1:<port>/night-run.
# Dot-sourced by ops.ps1. Exposes Op-Run / Op-Status / Op-Verify / Op-ScheduleSpec.
#
# BOUNDARY
#   The work is the app's (gjesus3 repository, tools\webapp\app.py): it queues
#   the NI night queue (oldest first, up to the nightly number, when the NI box
#   mode is on) and the copy of its action log to the NAS, as jobs on its one
#   worker. This op only says when, and does not wait for the jobs: /health and
#   the app's administration page show them. Settings are shared with the
#   web-app op (config\web-app.conf.ps1).
#
# WHAT THE ANSWERS MEAN (202, JSON: {"ni": {...} | null, "copy_job": id})
#   ni.started true            -> OK: the night's pulls are queued
#   ni.started false, "already going" -> OK: a second trigger does nothing
#   ni.started false, tunnel down     -> WARNING, not an error: nothing pulled,
#                                        the queue is kept, the next night tries
#                                        again. Notified on a scheduled run.
#   ni null                    -> the app has no NI box mode: only the copy job
#   no answer / anything else  -> ERROR: pending flag and notification, which
#                                 come back every night until a run gets through.
#                                 Nothing is lost: the queue is in the app's state.

$OpName        = "web-app-night-run"
$OpLabel       = "gjesus3 Web App Night Run"
$OpDescription = "Daily trigger of the gjesus3 web app's night run (NI night queue, action log copy to the NAS)"

if (-not $OpsRoot) {
    $OpsRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
}

. (Join-Path $OpsRoot "lib\common-utils.ps1")
. (Join-Path $OpsRoot "config\web-app.conf.ps1")
. (Join-Path $OpsRoot "lib\web-app-client.ps1")

# -- Pending flag helpers ----------------------------------------------------

function Get-NightRunPendingPath { return (Join-Path $OpsRoot "logs\$OpName.pending") }
function Test-NightRunPending    { return (Test-Path (Get-NightRunPendingPath)) }
function Clear-NightRunPending {
    $p = Get-NightRunPendingPath
    if (Test-Path $p) { Remove-Item $p -Force }
}
function Set-NightRunPending {
    param([Parameter(Mandatory)][string]$Reason)
    $Reason | Out-File -FilePath (Get-NightRunPendingPath) -Encoding utf8
}
function Get-NightRunPendingReason {
    $p = Get-NightRunPendingPath
    if (-not (Test-Path $p)) { return $null }
    $r = (Get-Content $p -ErrorAction SilentlyContinue) -join ''
    if (-not $r) { return "unknown" } else { return $r.Trim() }
}

function Invoke-NightRunFailure {
    # An error: log it, raise the flag, notify a scheduled run, exit 1.
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message,
        [switch]$Scheduled
    )
    Write-Log -Level ERROR -Message $Message
    Set-NightRunPending -Reason $Reason
    if ($Scheduled) {
        Send-Notification -Title "gjesus3 night run NOT started" -Message "$Message Nothing is lost: the app keeps its queue. '.\ops logs $OpName'."
    }
    Release-Lock -Name $OpName
    exit 1
}

# -- Op-Run ------------------------------------------------------------------

function Op-Run {
    param(
        [switch]$Scheduled,
        [switch]$Force,
        [switch]$DryRun
    )

    Initialize-Log -Name $OpName
    $mode = if ($Scheduled) { 'Scheduled' } elseif ($DryRun) { 'Dry Run' } else { 'Interactive' }
    Write-Log -Level INFO -Message "=== Night run trigger ($mode) ==="

    $problems = @(Get-WebAppConfigProblems)
    if ($DryRun) {
        foreach ($p in $problems) { Write-Log -Level WARN -Message "Not configured: $p" }
        Write-Log -Level INFO -Message "[DRY RUN] Would POST http://127.0.0.1:$WEBAPP_PORT/night-run (no body, no sign-in) and log the answer."
        $hr = Get-WebAppHealth -TimeoutSeconds 5
        if ($hr.Health) {
            $ni = if ($hr.Health.ni) { "NI night queue $($hr.Health.ni.night_queue) scan(s)" } else { "no NI box mode" }
            Write-Log -Level INFO -Message "[DRY RUN] The app answers /health now (version $($hr.Health.version), $ni)."
        } else {
            Write-Log -Level WARN -Message "[DRY RUN] /health fails now ($($hr.Error)): a real run would fail."
        }
        return
    }

    # The lock first: every failure below releases it.
    if (-not (Get-Lock -Name $OpName)) {
        Write-Log -Level ERROR -Message "Another trigger is in progress."
        exit 1
    }

    if ($problems.Count -gt 0) {
        Invoke-NightRunFailure -Reason "not-configured" -Message "Not configured: $($problems[0])." -Scheduled:$Scheduled
    }

    # The NI part checks the tunnel first (up to ~40 s), so allow well past that.
    $r = Invoke-WebAppRequest -Path '/night-run' -Method POST -TimeoutSeconds 120
    if ($r.Code -eq 0) {
        Invoke-NightRunFailure -Reason "app-down" -Message "The web app did not answer on 127.0.0.1:$WEBAPP_PORT ($($r.Error))." -Scheduled:$Scheduled
    }
    if ($r.Code -ne 202) {
        $hint = if ($r.Code -eq 404) { " 404 means the call was not seen as from this machine, or the app has no /night-run." } else { "" }
        Invoke-NightRunFailure -Reason "http-$($r.Code)" -Message "The web app answered HTTP $($r.Code), not 202.$hint" -Scheduled:$Scheduled
    }
    $ans = $null
    try { $ans = $r.Body | ConvertFrom-Json } catch { $ans = $null }
    if (-not $ans) {
        Invoke-NightRunFailure -Reason "bad-answer" -Message "The web app answered 202 without readable JSON." -Scheduled:$Scheduled
    }

    Write-Log -Level OK -Message "Delivered: the app answered 202."
    if ($null -ne $ans.copy_job) {
        Write-Log -Level INFO -Message "Action log copy to the NAS queued as job $($ans.copy_job)."
    }
    $ni = $ans.ni
    if (-not $ni) {
        Write-Log -Level INFO -Message "The app has no NI box mode: nothing to pull, only the action log copy."
    } elseif ($ni.started) {
        $jobs = @($ni.jobs) -join ', '
        if (-not $jobs) { $jobs = 'none' }
        Write-Log -Level OK -Message "NI night run started: $($ni.scans) scan(s), up to $($ni.limit); tunnel $($ni.tunnel); job(s) $jobs."
    } elseif ($ni.tunnel -eq 'down') {
        Write-Log -Level WARN -Message "NI night run NOT started: $($ni.reason). Nothing pulled; the queue is kept and the next night tries again."
        if ($ni.why) { Write-Log -Level WARN -Message "Tunnel check: $($ni.why)" }
        if ($Scheduled) {
            Send-Notification -Title "gjesus3 NI night run: tunnel down" -Message "Nothing was pulled from the Molecubes box tonight; the queue is kept. The tunnel comes back once someone signs in on the box. The next night run tries again."
        }
    } else {
        Write-Log -Level INFO -Message "NI night run not started: $($ni.reason)."
    }

    if (Test-NightRunPending) {
        Clear-NightRunPending
        Write-Log -Level INFO -Message "Cleared pending flag."
    }
    Release-Lock -Name $OpName
    Invoke-LogRotation -RetentionDays $LOG_RETENTION_DAYS
}

# -- Op-Status ---------------------------------------------------------------

function Op-Status {
    $problems = @(Get-WebAppConfigProblems)
    $pending  = Test-NightRunPending
    $task     = Get-ScheduledTask -TaskName $NIGHT_RUN_TASK_NAME -ErrorAction SilentlyContinue
    $info     = if ($task) { Get-ScheduledTaskInfo -TaskName $NIGHT_RUN_TASK_NAME -ErrorAction SilentlyContinue } else { $null }
    $hr       = if ($problems.Count -eq 0) { Get-WebAppHealth -TimeoutSeconds 5 } else { @{ Health = $null; Error = "not configured" } }
    $h        = $hr.Health

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("Purpose:        tell the gjesus3 web app to start its night run, daily at $NIGHT_RUN_TIME")
    $lines.Add("")
    foreach ($p in $problems) { $lines.Add("Settings:       Not configured -- $p") }

    if ($task) {
        $last = ""
        if ($info -and $info.LastRunTime -and $info.LastRunTime.Year -gt 2000) {
            $last = ", last run $($info.LastRunTime.ToString('yyyy-MM-dd HH:mm')) (result $($info.LastTaskResult))"
        }
        $lines.Add("Scheduled task: $NIGHT_RUN_TASK_NAME ($($task.State))$last")
    } else {
        $lines.Add("Scheduled task: Not configured (run '.\ops schedule $OpName')")
    }

    if ($pending) {
        $lines.Add("Trigger:        OVERDUE ($(Get-NightRunPendingReason)) -- '.\ops logs $OpName', then '.\ops run $OpName'")
    } else {
        $lines.Add("Trigger:        OK (the last trigger got through, or none has failed)")
    }

    $tunnelDown = $false
    $stale      = $false
    $lastText   = $null
    if (-not $h) {
        $lines.Add("App:            FAIL ($($hr.Error)) -- the night run needs it running")
    } elseif (-not $h.ni) {
        $lines.Add("NI box mode:    off in the app: the night run only copies the action log")
    } else {
        $lines.Add("NI night queue: $($h.ni.night_queue) scan(s) waiting")
        $ln = $h.ni.last_night
        if (-not $ln) {
            $lines.Add("Last night run: Never")
        } else {
            $at = ConvertTo-WebAppTime $ln.at
            $lastText = if ($at) { $at.ToString('yyyy-MM-dd HH:mm') } else { "$($ln.at)" }
            $line = "Last night run: $lastText, tunnel $($ln.tunnel), $($ln.scans) scan(s) of up to $($ln.limit)"
            if ($ln.tunnel -eq 'down') {
                $tunnelDown = $true
                $line += " -- NOT AVAILABLE: nothing pulled, the queue is kept"
            }
            if ($at -and ((Get-Date) - $at).TotalHours -gt $WEBAPP_NIGHT_STALE_HOURS) {
                $stale = $true
                $line += " -- OVERDUE: older than ${WEBAPP_NIGHT_STALE_HOURS}h"
            }
            $lines.Add($line)
        }
    }

    $brief = if ($problems.Count -gt 0) {
        "${OpName}: Not configured"
    } elseif ($pending) {
        "${OpName}: OVERDUE ($(Get-NightRunPendingReason))"
    } elseif (-not $h) {
        "${OpName}: FAIL -- the app does not answer"
    } elseif ($stale) {
        "${OpName}: STALE (no night run since $lastText)"
    } elseif ($tunnelDown) {
        "${OpName}: tunnel down at the last night run ($lastText)"
    } elseif ($lastText) {
        "${OpName}: ok (last $lastText)"
    } else {
        "${OpName}: ok"
    }

    return @{
        Name    = $OpName
        Label   = $OpLabel
        Ok      = ($problems.Count -eq 0 -and -not $pending -and [bool]$h -and -not $stale -and -not $tunnelDown)
        Pending = $pending
        Brief   = $brief
        Lines   = $lines.ToArray()
    }
}

# -- Op-Verify ---------------------------------------------------------------

function Op-Verify {
    $lines = New-Object System.Collections.Generic.List[string]
    $ok = $true

    $problems = @(Get-WebAppConfigProblems)
    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { $lines.Add("[FAIL] $p") }
        $ok = $false
    } else {
        $lines.Add("[PASS] Settings shared with web-app are set (port $WEBAPP_PORT)")
        $hr = Get-WebAppHealth -TimeoutSeconds 5
        if ($hr.Health) {
            $ni = if ($hr.Health.ni) { "NI box mode on" } else { "no NI box mode: the night run only copies the action log" }
            $lines.Add("[PASS] The app answers /health on 127.0.0.1:$WEBAPP_PORT (version $($hr.Health.version); $ni)")
        } else {
            $lines.Add("[FAIL] /health on 127.0.0.1:$WEBAPP_PORT fails ($($hr.Error)): start web-app first")
            $ok = $false
        }
    }

    $task = Get-ScheduledTask -TaskName $NIGHT_RUN_TASK_NAME -ErrorAction SilentlyContinue
    if ($task) {
        $lines.Add("[PASS] Scheduled task '$NIGHT_RUN_TASK_NAME' exists (State: $($task.State))")
    } else {
        $lines.Add("[INFO] No scheduled task yet -- '.\ops schedule $OpName' (daily at $NIGHT_RUN_TIME)")
    }

    return @{ Ok = $ok; Lines = $lines.ToArray() }
}

# -- Op-ScheduleSpec ---------------------------------------------------------

function Op-ScheduleSpec {
    return @{
        TaskName           = $NIGHT_RUN_TASK_NAME
        Description        = $OpDescription
        Trigger            = "Daily"
        # After the day's acquisitions, before the 02:30 relink and 03:00 Finder.
        Time               = $NIGHT_RUN_TIME
        # One call; the app answers within about a minute even when the tunnel
        # check is slow. A wedged run still dies before the next night.
        ExecutionTimeLimit = "PT10M"
    }
}
