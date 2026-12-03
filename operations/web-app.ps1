# web-app.ps1 -- Run the gjesus3 web app as a long-running service: start it,
# start it again if it dies, read its health page, restart it onto new code.
# Dot-sourced by ops.ps1. Exposes Op-Run / Op-Stop / Op-Restart / Op-Status /
# Op-Verify / Op-ScheduleSpec.
#
# BOUNDARY
#   The app is the gjesus3 repository's (tools\webapp\app.py): its pages, its
#   one job worker, its health page. This op owns the process: the command line
#   (config\web-app.conf.ps1 plus the machine's instance.local.ps1), the
#   supervisor, status, verify, restart. Its 21:00 trigger is the separate op
#   web-app-night-run, because one op is one scheduled task.
#
# SERVICE OP (see CLAUDE.md "Service ops")
#   Op-Run never returns. It holds logs\web-app.lock (its PID), starts python
#   with the app's output in logs\web-app.app-out.txt / .app-err.txt, watches
#   the process every 5 s, and starts it again when it exits: at once after a
#   requested restart, after 5 s after a crash of a long-running app, and with a
#   growing pause (15 s doubling up to 10 min) while it keeps failing to start.
#   It never restarts the app because /health is slow or says ok=false: a hung
#   page pool or an unreadable NAS is for a person to judge, and a restart would
#   interrupt the running job. An app already running with exactly this op's
#   command line (its supervisor was killed without 'stop') is adopted, not
#   started twice; one with other settings, or anything else on the port, is
#   refused and retried every 60 s.
#
# RESTART ('.\ops restart web-app [--force] [--dry-run]')
#   git pull --ff-only in the checkout (on main), wait for an idle worker with
#   nothing waiting (--force: do not wait; the running job is marked interrupted
#   and running it again is safe), then stop the app. The supervisor starts it
#   again; without a supervisor, the scheduled task is started.

$OpName        = "web-app"
$OpLabel       = "gjesus3 Web App"
$OpDescription = "Runs the gjesus3 web app (ingest, projects, NI box) and starts it again if it dies"

if (-not $OpsRoot) {
    $OpsRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
}

. (Join-Path $OpsRoot "lib\common-utils.ps1")
. (Join-Path $OpsRoot "config\web-app.conf.ps1")
. (Join-Path $OpsRoot "lib\web-app-client.ps1")

$WEBAPP_OUT_FILE = Join-Path $OpsRoot "logs\$OpName.app-out.txt"
$WEBAPP_ERR_FILE = Join-Path $OpsRoot "logs\$OpName.app-err.txt"

# -- Helpers ------------------------------------------------------------------

function Get-WebAppUrlLine {
    if (Test-WebAppLoopbackHost) {
        return "http://127.0.0.1:$WEBAPP_PORT/  (this machine only)"
    }
    $how = if ($WEBAPP_ALLOW_HTTP) { "plain HTTP" } else { "refused: no WEBAPP_ALLOW_HTTP" }
    return "http://$($env:COMPUTERNAME.ToLower()):$WEBAPP_PORT/  (listening on $WEBAPP_HOST, $how)"
}

function Get-WebAppHealthSummary {
    # One line for the supervisor's log, so it can log only when it changes.
    param([hashtable]$Result)
    $h = $Result.Health
    if (-not $h) { return "$($Result.Error)" }
    if (-not $h.ok) { return "FAIL: $(Get-WebAppUnhealthyReason $h)" }
    return "OK"
}

function Get-WebAppJobLine {
    # The worker, and whether its job looks stuck. Returns @{ Line; Stuck }.
    param($Health)
    $j = $Health.jobs
    if (-not $j) { return @{ Line = "unknown"; Stuck = $false } }
    if (-not $j.running) { return @{ Line = "$($j.worker)"; Stuck = $false } }
    $started = ConvertTo-WebAppTime $j.running.started
    $what = "job $($j.running.id) ($($j.running.action))"
    if (-not $started) { return @{ Line = "busy: $what"; Stuck = $false } }
    $age = (Get-Date) - $started
    $line = "busy: $what since $($started.ToString('yyyy-MM-dd HH:mm')) ($(Get-HumanDuration $age))"
    if ($age.TotalHours -gt $WEBAPP_STUCK_JOB_HOURS) {
        return @{ Line = "FAIL $line -- over ${WEBAPP_STUCK_JOB_HOURS}h, probably stuck; it holds the one worker"; Stuck = $true }
    }
    return @{ Line = $line; Stuck = $false }
}

function Get-WebAppLockLine {
    # The registry lock, and whether it has been held too long. @{ Line; Long }.
    param($Health)
    $l = $Health.registry_lock
    if (-not $l -or -not $l.held) { return @{ Line = "free"; Long = $false } }
    $since = ConvertTo-WebAppTime $l.since
    if (-not $since) { return @{ Line = "held"; Long = $false } }
    $age = (Get-Date) - $since
    $line = "held since $($since.ToString('yyyy-MM-dd HH:mm')) ($(Get-HumanDuration $age))"
    if ($age.TotalHours -gt $WEBAPP_LOCK_HELD_HOURS) {
        return @{ Line = "FAIL $line -- over ${WEBAPP_LOCK_HELD_HOURS}h"; Long = $true }
    }
    return @{ Line = $line; Long = $false }
}

function Get-WebAppCheckoutHead {
    $r = Invoke-WebAppGit -GitArgs @('rev-parse', 'HEAD')
    if ($r.Code -ne 0 -or $r.Lines.Count -eq 0) { return $null }
    return $r.Lines[0].Trim()
}

function Wait-WebAppPause {
    # Sleep up to $Seconds, but return early (and say so) when '.\ops restart'
    # asks for a start now.
    param([int]$Seconds)
    $marker = Get-WebAppRestartMarker
    for ($i = 0; $i -lt $Seconds; $i++) {
        if (Test-Path $marker) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Stop-WebAppProcesses {
    $n = 0
    foreach ($p in (Get-WebAppProcesses)) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        $n++
    }
    return $n
}

# -- Op-Run (the supervisor) --------------------------------------------------------

function Op-Run {
    param(
        [switch]$Scheduled,
        [switch]$Force,
        [switch]$DryRun
    )

    Initialize-Log -Name $OpName
    $problems = @(Get-WebAppConfigProblems)
    $argList  = Get-WebAppArgumentList

    if ($DryRun) {
        Write-Log -Level INFO -Message "DRY RUN -- nothing is started."
        foreach ($p in $problems) { Write-Log -Level WARN -Message "Not configured: $p" }
        if ($problems.Count -eq 0) {
            $cfg = Read-WebAppConfigFile
            if ($cfg.Error) { Write-Log -Level WARN -Message "Settings file: $($cfg.Error)" }
            foreach ($p in $cfg.Problems) { Write-Log -Level WARN -Message "Settings file: $p" }
            if (-not $cfg.Error) {
                $prod = if ($cfg.Production) { " (PRODUCTION)" } else { "" }
                Write-Log -Level INFO -Message "Settings file $WEBAPP_CONFIG -> NAS root $($cfg.NasRoot)$prod, state $($cfg.StateDir), $($cfg.SourceRoots.Count) source folder(s)."
            }
        }
        Write-Log -Level INFO -Message "Would run, from ${GJESUS3_REPO}:"
        Write-Log -Level INFO -Message "  $PYTHON $($argList -join ' ')"
        Write-Log -Level INFO -Message "App output would go to $WEBAPP_OUT_FILE and $WEBAPP_ERR_FILE."
        Write-Log -Level INFO -Message "Would check the process every 5 s and start it again if it exits; /health every $WEBAPP_HEALTH_INTERVAL_SECONDS s, for the log."
        return
    }

    $fatal = @()
    foreach ($p in $problems) { $fatal += "Not configured: $p" }
    if (-not (Test-Path -LiteralPath $PYTHON)) { $fatal += "Python not found at '$PYTHON' (PYTHON)" }
    if (-not (Test-Path -LiteralPath (Get-WebAppScript))) { $fatal += "The app is not at '$(Get-WebAppScript)' (GJESUS3_REPO)" }
    if ($fatal.Count -gt 0) {
        foreach ($f in $fatal) { Write-Log -Level ERROR -Message $f }
        Write-Log -Level ERROR -Message "Not started. '.\ops verify $OpName' checks the whole setup."
        if ($Scheduled) {
            Send-Notification -Title "gjesus3 web app NOT started" -Message "$($fatal[0]). Run '.\ops verify web-app'."
        }
        exit 1
    }

    if (-not (Get-Lock -Name $OpName)) {
        Write-Log -Level ERROR -Message "Already running. Use '.\ops stop $OpName' first."
        exit 1
    }

    $marker     = Get-WebAppRestartMarker
    $proc       = $null
    $quickFails = 0
    $lastAlert  = [datetime]::MinValue

    try {
        Write-Log -Level INFO -Message "Starting $OpLabel on $(Get-WebAppUrlLine), settings from $WEBAPP_CONFIG"
        # The app takes these over the settings file. The file is the one place
        # for the paths, so the app never inherits them from this supervisor.
        foreach ($n in $WEBAPP_ENV_OVERRIDES) {
            if (Test-Path "Env:$n") {
                Write-Log -Level WARN -Message "$n is set on this machine and would override the settings file: removed for the app. Remove it for good ('.\ops verify $OpName' fails while it is set)."
                Remove-Item "Env:$n" -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path $marker) { Remove-Item $marker -Force -ErrorAction SilentlyContinue }

        while ($true) {
            # Roll the log over at midnight (the supervisor runs for months).
            Initialize-Log -Name $OpName
            $pause = 0

            # Ours = this checkout's app.py on this port; adoptable only with
            # exactly this op's command line. Anything else on the port is not ours.
            $foreign  = Get-WebAppForeignListener
            $existing = @(Get-WebAppProcesses)
            $expected = $argList -join ' '
            $same = @($existing | Where-Object { ([string]$_.CommandLine).TrimEnd().EndsWith($expected, [StringComparison]::OrdinalIgnoreCase) })
            if ($foreign) {
                $fp = Get-CimInstance Win32_Process -Filter "ProcessId=$foreign" -ErrorAction SilentlyContinue
                $fname = if ($fp) { $fp.Name } else { "unknown" }
                Write-Log -Level ERROR -Message "Port $WEBAPP_PORT is already in use by PID $foreign ($fname), not by this op's app: a copy started by hand? Stop it. Trying again in 60 s."
                $quickFails++
                $pause = 60
            } elseif ($existing.Count -gt 0 -and $same.Count -eq 0) {
                # This checkout and port, other settings: a copy started by hand
                # (e.g. a stopgap start script). Never adopt it.
                Write-Log -Level ERROR -Message "The app is already running (PID $($existing[0].ProcessId)) from this checkout with other settings than this op's: a copy started by hand? Stop it. Trying again in 60 s."
                $quickFails++
                $pause = 60
            } else {
                if ($same.Count -gt 0) {
                    # Left running by a supervisor that was killed without 'stop'.
                    # Adopting it does not interrupt the job it may be running.
                    $proc = Get-Process -Id $same[0].ProcessId -ErrorAction SilentlyContinue
                    $started = $same[0].CreationDate
                    if (-not $started) { $started = Get-Date }
                    Write-Log -Level WARN -Message "The app is already running (PID $($same[0].ProcessId)) without a supervisor: watching it rather than starting another."
                } else {
                    if (Test-Path $marker) { Remove-Item $marker -Force -ErrorAction SilentlyContinue }
                    $started = Get-Date
                    try {
                        $proc = Start-Process -FilePath $PYTHON -ArgumentList $argList -WorkingDirectory $GJESUS3_REPO `
                                              -NoNewWindow -PassThru `
                                              -RedirectStandardOutput $WEBAPP_OUT_FILE -RedirectStandardError $WEBAPP_ERR_FILE
                        Write-Log -Level OK -Message "App started (PID $($proc.Id))."
                    } catch {
                        Write-Log -Level ERROR -Message "Could not start python: $_"
                        $proc = $null
                    }
                }
                # Holding the handle keeps ExitCode readable after the exit.
                if ($proc) { try { $null = $proc.Handle } catch {} }

                $healthState = ""
                $nextHealth  = (Get-Date).AddSeconds(10)
                while ($proc -and -not $proc.HasExited) {
                    Start-Sleep -Seconds 5
                    Initialize-Log -Name $OpName
                    if ((Get-Date) -ge $nextHealth) {
                        $nextHealth = (Get-Date).AddSeconds($WEBAPP_HEALTH_INTERVAL_SECONDS)
                        $hr = Get-WebAppHealth -TimeoutSeconds 10
                        $state = Get-WebAppHealthSummary -Result $hr
                        $young = ((Get-Date) - $started).TotalSeconds -lt 90
                        if ($state -ne $healthState -and -not ($young -and -not $hr.Health)) {
                            if ($hr.Health -and $hr.Health.ok) {
                                Write-Log -Level OK -Message "Health: OK -- version $($hr.Health.version), worker $($hr.Health.jobs.worker), NAS root $($hr.Health.nas_root)"
                                $quickFails = 0
                            } else {
                                Write-Log -Level WARN -Message "Health: $state"
                            }
                            $healthState = $state
                        }
                    }
                }

                $ranFor = (Get-Date) - $started
                $code = $null
                if ($proc) { try { $code = $proc.ExitCode } catch {} }
                if (Test-Path $marker) {
                    Remove-Item $marker -Force -ErrorAction SilentlyContinue
                    Write-Log -Level INFO -Message "Restart asked for ('.\ops restart'): the app stopped after $(Get-HumanDuration $ranFor). Starting it again."
                    $quickFails = 0
                    $pause = 1
                } else {
                    Write-Log -Level WARN -Message "The app exited (code $code) after $(Get-HumanDuration $ranFor)."
                    foreach ($l in @(Get-Content -LiteralPath $WEBAPP_ERR_FILE -Tail 15 -ErrorAction SilentlyContinue)) {
                        if ("$l".Trim()) { Write-Log -Level WARN -Message "app: $l" }
                    }
                    if ($ranFor.TotalSeconds -lt 120) {
                        $quickFails++
                        $pause = [int][math]::Min(15 * [math]::Pow(2, $quickFails - 1), 600)
                    } else {
                        $quickFails = 0
                        $pause = 5
                    }
                }
                $proc = $null
            }

            if ($quickFails -ge 3 -and $Scheduled -and ((Get-Date) - $lastAlert).TotalMinutes -ge 60) {
                Send-Notification -Title "gjesus3 web app keeps failing to start" -Message "It has failed $quickFails times in a row and keeps trying. Run '.\ops logs web-app' and '.\ops verify web-app'."
                $lastAlert = Get-Date
            }
            if ($pause -gt 1) {
                Write-Log -Level INFO -Message "Starting again in $pause s."
            }
            if (Wait-WebAppPause -Seconds $pause) {
                Write-Log -Level INFO -Message "Restart asked for ('.\ops restart'): starting now."
                Remove-Item $marker -Force -ErrorAction SilentlyContinue
                $quickFails = 0
            }
        }
    }
    finally {
        if ($proc -and -not $proc.HasExited) {
            Write-Log -Level INFO -Message "Stopping the app (PID $($proc.Id))."
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
        Release-Lock -Name $OpName
    }
}

# -- Op-Stop ------------------------------------------------------------------

function Op-Stop {
    Initialize-Log -Name $OpName

    # Say what a stop interrupts, while the app can still say it.
    $hr = Get-WebAppHealth -TimeoutSeconds 3
    if ($hr.Health -and $hr.Health.jobs -and $hr.Health.jobs.running) {
        $r = $hr.Health.jobs.running
        Write-Log -Level WARN -Message "Job $($r.id) ($($r.action)) is running: it will show as interrupted. Running it again is safe."
    }

    # The supervisor first: otherwise it starts the app again.
    $supervisor = Get-WebAppSupervisorPid
    if ($supervisor) {
        Write-Log -Level INFO -Message "Stopping the supervisor (PID $supervisor)."
        Stop-Process -Id $supervisor -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    } else {
        Write-Log -Level INFO -Message "No supervisor recorded in the lock file."
    }

    $n = Stop-WebAppProcesses
    if ($n -gt 0) { Write-Log -Level INFO -Message "Stopped $n app process(es)." }

    Release-Lock -Name $OpName
    $marker = Get-WebAppRestartMarker
    if (Test-Path $marker) { Remove-Item $marker -Force -ErrorAction SilentlyContinue }

    Start-Sleep -Seconds 1
    $left = @(Get-WebAppProcesses)
    if ($left.Count -gt 0) {
        Write-Log -Level WARN -Message "$($left.Count) app process(es) still running after stop."
    } else {
        Write-Log -Level OK -Message "$OpLabel stopped."
    }
}

# -- Op-Restart -----------------------------------------------------------------

function Op-Restart {
    param(
        [switch]$Force,
        [switch]$DryRun
    )

    Initialize-Log -Name $OpName
    $mode = if ($DryRun) { "dry run" } elseif ($Force) { "forced: does not wait for the worker" } else { "waits for an idle worker" }
    Write-Log -Level INFO -Message "=== Restart of $OpLabel ($mode) ==="

    $problems = @(Get-WebAppConfigProblems)
    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { Write-Log -Level ERROR -Message "Not configured: $p" }
        exit 1
    }

    # 0. Something must start the app again, or a restart only stops it.
    $supervisor = Get-WebAppSupervisorPid
    $task = if ($supervisor) { $null } else { Get-ScheduledTask -TaskName $WEBAPP_TASK_NAME -ErrorAction SilentlyContinue }
    if (-not $supervisor -and -not $task) {
        Write-Log -Level ERROR -Message "No supervisor is running and there is no scheduled task '$WEBAPP_TASK_NAME' to start one, so a restart would leave the app down. Nothing pulled, nothing stopped. Start it with '.\ops run $OpName' in a window of its own, or '.\ops schedule $OpName'."
        exit 1
    }

    # 1. The new code: the checkout must be on main, and only fast-forwards.
    $br = Invoke-WebAppGit -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    if ($br.Code -ne 0) {
        Write-Log -Level ERROR -Message "Cannot read the checkout at '$GJESUS3_REPO': $($br.Lines -join ' ')"
        exit 1
    }
    $branch = $br.Lines[0].Trim()
    if ($branch -ne $WEBAPP_BRANCH) {
        Write-Log -Level ERROR -Message "The checkout is on '$branch', not '$WEBAPP_BRANCH'. Nothing pulled, nothing restarted."
        exit 1
    }
    if ($DryRun) {
        Write-Log -Level INFO -Message "Would run: git -C `"$GJESUS3_REPO`" pull --ff-only"
    } else {
        Write-Log -Level INFO -Message "git pull --ff-only in $GJESUS3_REPO"
        $pull = Invoke-WebAppGit -GitArgs @('pull', '--ff-only')
        foreach ($l in $pull.Lines) { if ($l.Trim()) { Write-Log -Level INFO -Message "git: $l" } }
        if ($pull.Code -ne 0) {
            Write-Log -Level ERROR -Message "git pull --ff-only failed (exit $($pull.Code)). Nothing restarted: the app keeps running the code it has."
            exit 1
        }
    }
    $head = Get-WebAppCheckoutHead
    $headShort = if ($head) { $head.Substring(0, [math]::Min(7, $head.Length)) } else { "unknown" }
    Write-Log -Level INFO -Message "The checkout is at $headShort."

    # 2. Wait until the worker is idle with nothing waiting.
    $procs      = @(Get-WebAppProcesses)
    $oldVersion = $null
    if ($procs.Count -gt 0) {
        $deadline = (Get-Date).AddMinutes($WEBAPP_RESTART_WAIT_MINUTES)
        $lastNote = [datetime]::MinValue
        while ($true) {
            $hr = Get-WebAppHealth -TimeoutSeconds 10
            $h  = $hr.Health
            if ($h) { $oldVersion = $h.version }
            if ($Force) {
                if ($h -and $h.jobs -and $h.jobs.running) {
                    Write-Log -Level WARN -Message "Forced: job $($h.jobs.running.id) ($($h.jobs.running.action)) is running and will show as interrupted. Running it again is safe."
                } elseif (-not $h) {
                    Write-Log -Level WARN -Message "Forced: /health gives nothing usable ($($hr.Error))."
                }
                break
            }
            if (-not $h) {
                Write-Log -Level ERROR -Message "/health gives nothing usable ($($hr.Error)), so an idle worker cannot be confirmed. Nothing restarted. If pages hang while it is idle, the page pool is full: '.\ops restart $OpName --force'."
                exit 1
            }
            $waiting = [int]$h.jobs.waiting
            if ($h.jobs.worker -eq 'idle' -and $waiting -eq 0) {
                Write-Log -Level OK -Message "The worker is idle and nothing waits."
                break
            }
            $busy = (Get-WebAppJobLine -Health $h).Line
            if ($DryRun) {
                Write-Log -Level INFO -Message "Would wait up to $WEBAPP_RESTART_WAIT_MINUTES min: worker $busy, $waiting waiting."
                break
            }
            if ((Get-Date) -gt $deadline) {
                Write-Log -Level ERROR -Message "Still busy after $WEBAPP_RESTART_WAIT_MINUTES min (worker $busy, $waiting waiting). Nothing restarted; the checkout is at $headShort, the app still runs $oldVersion. Try later, or '.\ops restart $OpName --force' (the running job shows as interrupted; running it again is safe)."
                exit 1
            }
            if (((Get-Date) - $lastNote).TotalSeconds -ge 60) {
                Write-Log -Level INFO -Message "Waiting for the worker: $busy, $waiting waiting."
                $lastNote = Get-Date
            }
            Start-Sleep -Seconds 15
        }
    } else {
        Write-Log -Level INFO -Message "The app is not running."
    }

    if ($DryRun) {
        if ($supervisor) {
            Write-Log -Level INFO -Message "Would stop the app; the supervisor (PID $supervisor) starts it again."
        } else {
            Write-Log -Level INFO -Message "Would stop the app; no supervisor runs, so the scheduled task '$WEBAPP_TASK_NAME' would start it."
        }
        return
    }

    # 3. Stop; the supervisor starts it again, or the scheduled task does.
    $oldPids = @($procs | ForEach-Object { [int]$_.ProcessId })
    if ($supervisor) {
        Set-Content -Path (Get-WebAppRestartMarker) -Value "restart $(Get-Date -Format s)" -Encoding ASCII
        $n = Stop-WebAppProcesses
        Write-Log -Level INFO -Message "Stopped $n app process(es); the supervisor (PID $supervisor) starts it again."
    } else {
        $n = Stop-WebAppProcesses
        if ($n -gt 0) { Write-Log -Level INFO -Message "Stopped $n app process(es) that ran without a supervisor." }
        Start-ScheduledTask -TaskName $WEBAPP_TASK_NAME
        Write-Log -Level INFO -Message "Started the scheduled task '$WEBAPP_TASK_NAME'."
    }

    # 4. Back, and on the new code?
    $deadline = (Get-Date).AddSeconds(120)
    $back = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $fresh = @(Get-WebAppProcesses | Where-Object { $oldPids -notcontains [int]$_.ProcessId })
        if ($fresh.Count -eq 0) { continue }
        $hr = Get-WebAppHealth -TimeoutSeconds 5
        if ($hr.Health) { $back = $hr.Health; break }
    }
    if (-not $back) {
        Write-Log -Level ERROR -Message "The app is not answering 120 s after the restart. See '.\ops logs $OpName' and '.\ops status $OpName'."
        exit 1
    }
    $was = if ($oldVersion) { " (was $oldVersion)" } else { "" }
    Write-Log -Level OK -Message "Back: version $($back.version)$was, worker $($back.jobs.worker), health $(if ($back.ok) {'OK'} else {'FAIL: ' + (Get-WebAppUnhealthyReason $back)})."
    if ($head -and $back.version -and $back.version -ne 'unknown' -and -not $head.StartsWith([string]$back.version)) {
        Write-Log -Level WARN -Message "The app reports $($back.version) but the checkout is at $headShort."
    }
}

# -- Op-Status ----------------------------------------------------------------

function Op-Status {
    $problems   = @(Get-WebAppConfigProblems)
    $supervisor = Get-WebAppSupervisorPid
    $procs      = @(Get-WebAppProcesses)
    $task       = Get-ScheduledTask -TaskName $WEBAPP_TASK_NAME -ErrorAction SilentlyContinue
    $hr         = if ($problems.Count -eq 0) { Get-WebAppHealth -TimeoutSeconds 5 } else { @{ Code = 0; Health = $null; Error = "not configured" } }
    $h          = $hr.Health

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("Purpose:        serve the gjesus3 web app (ingest, projects, NI box)")
    $lines.Add("")

    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { $lines.Add("Settings:       Not configured -- $p") }
        $lines.Add("")
    }
    $lines.Add("Address:        $(Get-WebAppUrlLine)")
    $lines.Add("Settings file:  $WEBAPP_CONFIG")
    $cfg = if ($problems.Count -eq 0) { Read-WebAppConfigFile } else { $null }
    if ($cfg -and $cfg.Error) {
        $lines.Add("                FAIL -- $($cfg.Error)")
        $cfg = $null
    } elseif ($cfg) {
        foreach ($p in $cfg.Problems) { $lines.Add("                FAIL -- $p") }
        $prodTag = if ($cfg.Production) { "  ** PRODUCTION **" } else { "" }
        $lines.Add("NAS root:       $($cfg.NasRoot)$prodTag")
        $lines.Add("State folder:   $($cfg.StateDir)")
    }
    $lines.Add("")

    if ($supervisor) {
        $lines.Add("Supervisor:     running (PID $supervisor)")
    } else {
        $lines.Add("Supervisor:     NOT AVAILABLE (not running)")
    }
    $foreign = $null
    if ($procs.Count -gt 0) {
        $p0 = $procs[0]
        $up = if ($p0.CreationDate) { ", up $(Get-HumanDuration ((Get-Date) - $p0.CreationDate))" } else { "" }
        $lines.Add("App process:    PID $($p0.ProcessId)$up")
    } else {
        if ($problems.Count -eq 0) { $foreign = Get-WebAppForeignListener }
        if ($foreign) {
            $lines.Add("App process:    FAIL -- not running from this op; port $WEBAPP_PORT is held by PID $foreign")
        } else {
            $lines.Add("App process:    not running")
        }
    }

    $flags = @()
    if (-not $h) {
        $lines.Add("Health:         FAIL ($($hr.Error))")
    } else {
        if ($h.ok) {
            $lines.Add("Health:         OK (HTTP $($hr.Code))")
        } else {
            $why = Get-WebAppUnhealthyReason $h
            $lines.Add("Health:         FAIL (HTTP $($hr.Code): $why)")
            $flags += $why
        }
        $head = Get-WebAppCheckoutHead
        $verLine = "$($h.version)"
        if ($head -and $h.version -and $h.version -ne 'unknown' -and -not $head.StartsWith([string]$h.version)) {
            $verLine += "  (the checkout is at $($head.Substring(0, 7)): '.\ops restart $OpName' runs it)"
        }
        $lines.Add("Version:        $verLine")
        if ($cfg -and ([bool]$h.production -ne [bool]$cfg.Production)) {
            $lines.Add("Production:     FAIL -- the app runs with production=$($h.production), the settings file says $($cfg.Production): restart it")
            $flags += "production mismatch"
        }
        if ($cfg -and $cfg.NasRoot -and $h.nas_root -and -not (Test-WebAppSamePath -A $h.nas_root -B $cfg.NasRoot)) {
            $lines.Add("NAS root:       FAIL -- the app runs on $($h.nas_root), not the settings file's root: restart it")
            $flags += "the app runs on another root"
        }
        $job = Get-WebAppJobLine -Health $h
        $lines.Add("Job worker:     $($job.Line)")
        if ($job.Stuck) { $flags += "job $($h.jobs.running.id) running over ${WEBAPP_STUCK_JOB_HOURS}h" }
        $lines.Add("Jobs waiting:   $($h.jobs.waiting)")
        $lock = Get-WebAppLockLine -Health $h
        $lines.Add("Registry lock:  $($lock.Line)")
        if ($lock.Long) { $flags += "registry lock held over ${WEBAPP_LOCK_HELD_HOURS}h" }
        if ($h.pending) {
            $lines.Add("Data Office:    $($h.pending.dicom_regen) DICOM regen, $($h.pending.links) link(s) pending")
        }
        if ($h.ni) {
            $lines.Add("NI night queue: $($h.ni.night_queue) scan(s); pulling now: $($h.ni.pulling_now)")
            $ln = $h.ni.last_night
            if ($ln) {
                $at = ConvertTo-WebAppTime $ln.at
                $atText = if ($at) { $at.ToString('yyyy-MM-dd HH:mm') } else { "$($ln.at)" }
                $lines.Add("Last night run: $atText, tunnel $($ln.tunnel), $($ln.scans) scan(s) of up to $($ln.limit)")
            } else {
                $lines.Add("Last night run: Never")
            }
        }
        if ($h.server_threads) {
            $lines.Add("Server threads: $($h.server_threads) (pages hang while the worker is idle: the pool is full, restart)")
        }
    }
    $lines.Add("")
    if ($task) {
        $lines.Add("Scheduled task: $WEBAPP_TASK_NAME ($($task.State))")
    } else {
        $lines.Add("Scheduled task: Not configured (at logon: '.\ops schedule $OpName')")
    }

    # A copy started by hand (e.g. a stopgap start script) may answer /health
    # perfectly well: it is still not this op's, so it is never plain OK.
    $answering = [bool]$h
    $ok = $answering -and [bool]$h.ok -and $flags.Count -eq 0 -and $problems.Count -eq 0 -and -not $foreign
    $brief = if ($problems.Count -gt 0) {
        "${OpName}: Not configured"
    } elseif ($foreign -and $answering) {
        "${OpName}: not run by this op -- port $WEBAPP_PORT is held by PID $foreign (it answers /health, version $($h.version))"
    } elseif ($foreign) {
        "${OpName}: FAIL -- port $WEBAPP_PORT is held by PID $foreign, not by this op's app"
    } elseif ($answering -and $flags.Count -gt 0) {
        "${OpName}: FAIL -- $($flags -join '; ')"
    } elseif ($answering) {
        $w = if ($h.jobs.worker -eq 'busy') { "busy, $($h.jobs.waiting) waiting" } else { "idle" }
        "${OpName}: OK (port $WEBAPP_PORT, $w, $($h.version))"
    } elseif ($supervisor -or $procs.Count -gt 0) {
        "${OpName}: running but FAIL -- no health answer"
    } else {
        "${OpName}: offline"
    }

    return @{
        Name  = $OpName
        Label = $OpLabel
        Lines = $lines.ToArray()
        Brief = $brief
        Ok    = $ok
    }
}

# -- Op-Verify ----------------------------------------------------------------

function Op-Verify {
    $lines = New-Object System.Collections.Generic.List[string]
    $ok = $true

    # Settings: the op's own, then the app's settings file as the app reads it
    $problems = @(Get-WebAppConfigProblems)
    $cfg = $null
    if ($problems.Count -gt 0) {
        foreach ($p in $problems) { $lines.Add("[FAIL] $p") }
        $ok = $false
    } else {
        $cfg = Read-WebAppConfigFile
        if ($cfg.Error) {
            $lines.Add("[FAIL] $($cfg.Error)")
            $ok = $false
            $cfg = $null
        } else {
            $lines.Add("[PASS] The app's settings file reads as JSON: $WEBAPP_CONFIG")
            foreach ($p in $cfg.Problems) { $lines.Add("[FAIL] Settings file: $p"); $ok = $false }
        }
    }
    foreach ($e in (Get-WebAppEnvOverrides)) {
        $lines.Add("[FAIL] $e is set: the app would take it over the settings file. Remove it (the supervisor also drops it for the app).")
        $ok = $false
    }

    # Python, with what the app needs
    if (Test-Path -LiteralPath $PYTHON) {
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out = & $PYTHON -c "import flask, cheroot; import sys; print(sys.version.split()[0])" 2>&1
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $saved
        }
        if ($code -eq 0) {
            $lines.Add("[PASS] Python $(($out | Select-Object -Last 1)) imports flask and cheroot: $PYTHON")
        } else {
            $lines.Add("[FAIL] Python cannot import flask and cheroot (pip install -r tools\requirements.txt): $(($out | Select-Object -Last 1))")
            $ok = $false
        }
    } else {
        $lines.Add("[FAIL] Python not found at '$PYTHON' (PYTHON in config\web-app.conf.ps1 or instance.local.ps1)")
        $ok = $false
    }

    # The checkout
    if (Test-Path -LiteralPath (Get-WebAppScript)) {
        $lines.Add("[PASS] The app is present: $(Get-WebAppScript)")
        $br = Invoke-WebAppGit -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
        if ($br.Code -ne 0) {
            $lines.Add("[WARN] Cannot read the checkout's branch, so '.\ops restart' cannot pull: $($br.Lines -join ' ')")
        } elseif ($br.Lines[0].Trim() -ne $WEBAPP_BRANCH) {
            $lines.Add("[WARN] The checkout is on '$($br.Lines[0].Trim())', not '$WEBAPP_BRANCH': '.\ops restart' refuses to deploy it")
        } else {
            $lines.Add("[PASS] The checkout is on $WEBAPP_BRANCH")
        }
    } else {
        $lines.Add("[FAIL] The app is not at '$(Get-WebAppScript)' (GJESUS3_REPO)")
        $ok = $false
    }

    if ($cfg -and $cfg.NasRoot) {
        # The NAS root, and production agreeing with its marker
        $reg = Join-Path $cfg.NasRoot "registries"
        if (Test-WebAppPathReachable -Path $reg) {
            $lines.Add("[PASS] The NAS root is an RDM System root: $($cfg.NasRoot)")
            $marked = Test-WebAppPathReachable -Path (Join-Path $reg ".production")
            if ($cfg.Production -and -not $marked) {
                $lines.Add("[FAIL] The settings file says production: true, but the root has no registries\.production: not the production root")
                $ok = $false
            } elseif ($marked -and -not $cfg.Production) {
                $lines.Add("[FAIL] The root is the PRODUCTION root (registries\.production); the app refuses it without production: true in the settings file")
                $ok = $false
            } elseif ($marked) {
                $lines.Add("[PASS] Production root, and the settings file says production: true")
            } else {
                $lines.Add("[PASS] Not the production root, and the settings file does not say production")
            }
        } else {
            $lines.Add("[FAIL] The NAS root is not reachable or holds no registries\: $($cfg.NasRoot)")
            $ok = $false
        }

        # The state folder: present, and not under the root
        if ($cfg.StateDir) {
            if (Test-WebAppPathInside -Path $cfg.StateDir -Root $cfg.NasRoot) {
                $lines.Add("[FAIL] The state folder is under the NAS root; it holds the password hashes: $($cfg.StateDir)")
                $ok = $false
            } elseif (Test-Path -LiteralPath $cfg.StateDir -PathType Container) {
                $lines.Add("[PASS] The state folder exists, outside the NAS root: $($cfg.StateDir)")
            } else {
                $lines.Add("[FAIL] The state folder does not exist: $($cfg.StateDir)")
                $ok = $false
            }
        }

        # Source folders
        foreach ($r in $cfg.SourceRoots) {
            if (Test-WebAppPathReachable -Path $r) {
                $lines.Add("[PASS] Source folder reachable: $r")
            } else {
                $lines.Add("[WARN] Source folder not reachable; nobody can pick files from it: $r")
            }
        }
    }

    if ($problems.Count -eq 0) {
        # The port, and the app if it runs
        $foreign = Get-WebAppForeignListener
        if ($foreign) {
            $lines.Add("[FAIL] Port $WEBAPP_PORT is held by PID $foreign, not by this op's app: port collision")
            $ok = $false
        } elseif (@(Get-WebAppProcesses).Count -gt 0) {
            $hr = Get-WebAppHealth -TimeoutSeconds 5
            if ($hr.Health) {
                $lines.Add("[PASS] The app runs on port $WEBAPP_PORT and answers /health (version $($hr.Health.version))")
            } else {
                $lines.Add("[WARN] The app runs on port $WEBAPP_PORT but /health fails ($($hr.Error))")
            }
        } else {
            $lines.Add("[PASS] Port $WEBAPP_PORT is free (the app is not running)")
        }
    }

    if (-not (Get-Command $WEBAPP_GIT -ErrorAction SilentlyContinue)) {
        $lines.Add("[WARN] git not found ('$WEBAPP_GIT'): '.\ops restart' cannot pull")
    }

    $task = Get-ScheduledTask -TaskName $WEBAPP_TASK_NAME -ErrorAction SilentlyContinue
    if ($task) {
        $lines.Add("[PASS] Scheduled task '$WEBAPP_TASK_NAME' exists (State: $($task.State))")
    } else {
        $lines.Add("[INFO] No scheduled task yet -- '.\ops schedule $OpName' starts it at logon")
    }

    return @{ Ok = $ok; Lines = $lines.ToArray() }
}

# -- Op-ScheduleSpec ----------------------------------------------------------

function Op-ScheduleSpec {
    # Service op: starts at logon, stays up (the same contract as the tunnels).
    #   ExecutionTimeLimit = PT0S -- no limit; the default P3D would kill it.
    #   Delay = PT1M -- the network shares are not necessarily there the instant
    #       the shell is. The supervisor retries regardless.
    # Undo with: .\ops unschedule web-app
    return @{
        TaskName           = $WEBAPP_TASK_NAME
        Description        = "$OpDescription. Starts at logon and runs until stopped with '.\ops stop $OpName'."
        Trigger            = "Logon"
        Delay              = "PT1M"
        ExecutionTimeLimit = "PT0S"
    }
}
