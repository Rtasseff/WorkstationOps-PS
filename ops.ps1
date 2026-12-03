# ops.ps1 -- WorkstationOps CLI for Windows
# Usage: .\ops <command> [<operation>] [options]

param(
    [Parameter(Position=0)][string]$Command,
    [Parameter(Position=1)][string]$SubCommand,
    [Parameter(ValueFromRemainingArguments)][string[]]$ExtraArgs
)

$ErrorActionPreference = "Stop"
$OpsRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

. (Join-Path $OpsRoot "lib\common-utils.ps1")
. (Join-Path $OpsRoot "lib\scheduled-task.ps1")

# -- Instance ----------------------------------------------------------------
# config\instance.local.ps1 (gitignored, one per machine) names this machine and
# lists the ONLY operations it lists, runs or schedules. Without it nothing but
# help works: a fresh clone on a new machine must never schedule the whole set.
# Template: config\instance.example.ps1.

$InstanceFile = Join-Path $OpsRoot "config\instance.local.ps1"
if (Test-Path $InstanceFile) {
    . $InstanceFile
} elseif (@("help", "--help", "") -notcontains $Command) {
    Write-Host "This machine has no config\instance.local.ps1, so ops does nothing." -ForegroundColor Red
    Write-Host "Copy config\instance.example.ps1 to config\instance.local.ps1, set INSTANCE_NAME and ENABLED_OPS, and run again." -ForegroundColor Red
    exit 1
}
if (-not $INSTANCE_NAME) { $INSTANCE_NAME = "(no instance)" }
if (-not $ENABLED_OPS) { $ENABLED_OPS = @() }

function Test-OpEnabled {
    param([Parameter(Mandatory)][string]$Name)
    return ($ENABLED_OPS -contains $Name)
}

# -- Operation discovery -----------------------------------------------------

function Get-OpNames {
    $opsDir = Join-Path $OpsRoot "operations"
    if (-not (Test-Path $opsDir)) { return @() }
    # Only the ops this instance enables; an explicit name still resolves (Resolve-OpFile).
    return @(Get-ChildItem -Path $opsDir -Filter "*.ps1" -ErrorAction SilentlyContinue |
        Sort-Object Name | ForEach-Object { $_.BaseName } |
        Where-Object { Test-OpEnabled -Name $_ })
}

function Resolve-OpFile {
    param([Parameter(Mandatory)][string]$Name)
    $opFile = Join-Path $OpsRoot "operations\$Name.ps1"
    if (-not (Test-Path $opFile)) {
        $avail = Get-OpNames
        $msg = "Unknown operation: '$Name'."
        if ($avail.Count -gt 0) { $msg += " Available: $($avail -join ', ')" }
        throw $msg
    }
    return $opFile
}

# -- Renderers ---------------------------------------------------------------

function Show-Status {
    param([hashtable]$Status)
    $label = $Status.Label
    Write-Host ""
    $title = "WorkstationOps [$INSTANCE_NAME] -- $label"
    Write-Host "  $title" -ForegroundColor Cyan
    Write-Host ("  " + ("=" * $title.Length)) -ForegroundColor Cyan
    Write-Host ""
    foreach ($line in $Status.Lines) {
        if ($line -match '^\s*$') {
            Write-Host ""
        } elseif ($line -match '(NOT AVAILABLE|OVERDUE|Never|FAIL|Not configured)') {
            Write-Host "  $line" -ForegroundColor Yellow
        } elseif ($line -match '(Available|\bOK\b|Ready|PASS)' -and $line -notmatch 'NOT AVAILABLE') {
            Write-Host "  $line" -ForegroundColor Green
        } else {
            Write-Host "  $line"
        }
    }
    Write-Host ""
}

function Show-BriefStatus {
    param([hashtable]$Status)
    $color = if ($Status.Brief -match 'offline|FAIL') {
        "Red"
    } elseif (-not $Status.Ok) {
        "Yellow"
    } else {
        "Green"
    }
    Write-Host $Status.Brief -ForegroundColor $color
}

function Show-Verify {
    param([string]$Label, [hashtable]$Result)
    Write-Host ""
    Write-Host "  WorkstationOps -- Verify: $Label" -ForegroundColor Cyan
    Write-Host ""
    foreach ($line in $Result.Lines) {
        if ($line -match '^\[FAIL\]') {
            Write-Host "  $line" -ForegroundColor Red
        } elseif ($line -match '^\[WARN\]') {
            Write-Host "  $line" -ForegroundColor Yellow
        } elseif ($line -match '^\[PASS\]') {
            Write-Host "  $line" -ForegroundColor Green
        } else {
            Write-Host "  $line"
        }
    }
}

# -- Commands ----------------------------------------------------------------

function Invoke-Status {
    $brief = ($ExtraArgs -contains "--brief") -or ($SubCommand -eq "--brief")
    $target = if ($SubCommand -and $SubCommand -notmatch '^--') { $SubCommand } else { $null }

    $names = if ($target) { @($target) } else { Get-OpNames }
    if ($names.Count -eq 0) {
        Write-Host "No operations registered in operations\" -ForegroundColor Yellow
        return
    }

    foreach ($name in $names) {
        try {
            $opFile = Resolve-OpFile -Name $name
            . $opFile
            $st = Op-Status
            if ($brief) { Show-BriefStatus -Status $st } else { Show-Status -Status $st }
        } catch {
            if ($brief) {
                Write-Host "${name}: error -- $_" -ForegroundColor Red
            } else {
                Write-Host ""
                Write-Host "  [ERROR] ${name}: $_" -ForegroundColor Red
                Write-Host ""
            }
        }
    }
}

function Invoke-Verify {
    $target = if ($SubCommand) { $SubCommand } else { $null }
    $names = if ($target) { @($target) } else { Get-OpNames }

    if ($names.Count -eq 0) {
        Write-Host "No operations registered in operations\" -ForegroundColor Yellow
        return
    }

    $allOk = $true
    foreach ($name in $names) {
        try {
            $opFile = Resolve-OpFile -Name $name
            . $opFile
            $res = Op-Verify
            Show-Verify -Label $OpLabel -Result $res
            if (-not $res.Ok) { $allOk = $false }
        } catch {
            Write-Host "  [ERROR] ${name}: $_" -ForegroundColor Red
            $allOk = $false
        }
    }

    Write-Host ""
    Write-Host "  PowerShell version: $($PSVersionTable.PSVersion)" -ForegroundColor Cyan
    Write-Host ""
    if ($allOk) {
        Write-Host "  All checks passed." -ForegroundColor Green
    } else {
        Write-Host "  Some checks failed. See above." -ForegroundColor Red
    }
    Write-Host ""
}

function Invoke-Schedule {
    $target = if ($SubCommand) { $SubCommand } else { $null }
    $names = if ($target) { @($target) } else { Get-OpNames }

    foreach ($name in $names) {
        if (-not (Test-OpEnabled -Name $name)) {
            Write-Host "Operation '$name' is not enabled on this instance ($INSTANCE_NAME); not scheduled. Add it to ENABLED_OPS in config\instance.local.ps1 first." -ForegroundColor Red
            continue
        }
        $opFile = Resolve-OpFile -Name $name
        . $opFile
        $spec = Op-ScheduleSpec
        if (-not $spec) {
            Write-Host "Operation '$name' is always-manual (no schedule)." -ForegroundColor Yellow
            continue
        }
        $res = Register-OpTask -Spec $spec -OpsRoot $OpsRoot -OpName $name
        Write-Host "$($res.Verb) scheduled task '$($res.TaskName)' for $name." -ForegroundColor Green
        $schedLine = "  Trigger: $($spec.Trigger)"
        if ($spec.ContainsKey('DayOfMonth')) { $schedLine += " (day $($spec.DayOfMonth))" }
        # Logon triggers have no Time; printing "at " with nothing after reads as a bug.
        if ($spec.ContainsKey('Time') -and $spec.Time) { $schedLine += " at $($spec.Time)" }
        if ($spec.ContainsKey('Delay')) { $schedLine += " (after $($spec.Delay))" }
        Write-Host $schedLine
        Write-Host "  Verify in Task Scheduler (taskschd.msc) under '$($res.TaskName)'"
    }
}

function Invoke-Unschedule {
    $target = if ($SubCommand) { $SubCommand } else { $null }
    $names = if ($target) { @($target) } else { Get-OpNames }

    foreach ($name in $names) {
        $opFile = Resolve-OpFile -Name $name
        . $opFile
        $spec = Op-ScheduleSpec
        if (-not $spec) { continue }
        $removed = Unregister-OpTask -TaskName $spec.TaskName
        if ($removed) {
            Write-Host "Removed scheduled task '$($spec.TaskName)'." -ForegroundColor Green
        } else {
            Write-Host "Scheduled task '$($spec.TaskName)' does not exist." -ForegroundColor Yellow
        }
    }
}

function Invoke-Run {
    if (-not $SubCommand) {
        $avail = Get-OpNames
        Write-Host "Usage: .\ops run <operation> [options]" -ForegroundColor Red
        if ($avail.Count -gt 0) {
            Write-Host "Available operations: $($avail -join ', ')"
        }
        exit 1
    }

    try {
        $opFile = Resolve-OpFile -Name $SubCommand
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
    if (-not (Test-OpEnabled -Name $SubCommand)) {
        Write-Host "Operation '$SubCommand' is not enabled on this instance ($INSTANCE_NAME). Add it to ENABLED_OPS in config\instance.local.ps1 to run it here." -ForegroundColor Red
        exit 1
    }
    . $opFile

    $splat = @{}
    if ($ExtraArgs -contains "--scheduled") { $splat['Scheduled'] = $true }
    if ($ExtraArgs -contains "--force")     { $splat['Force']     = $true }
    if ($ExtraArgs -contains "--dry-run")   { $splat['DryRun']    = $true }

    Op-Run @splat
}

function Invoke-Stop {
    # Long-running service ops (a landing pad, a daemon) need a stop action; batch
    # ops do not, so Op-Stop is optional and its absence is not an error.
    # An explicit op name is required: op files are dot-sourced into this session,
    # so iterating would let one op's Op-Stop leak onto the next.
    if (-not $SubCommand) {
        $withStop = @()
        foreach ($n in (Get-OpNames)) {
            $content = Get-Content (Join-Path $OpsRoot "operations\$n.ps1") -Raw -ErrorAction SilentlyContinue
            if ($content -match 'function\s+Op-Stop') { $withStop += $n }
        }
        Write-Host "Usage: .\ops stop <operation>" -ForegroundColor Red
        if ($withStop.Count -gt 0) {
            Write-Host "Operations that support stop: $($withStop -join ', ')"
        } else {
            Write-Host "No registered operation defines Op-Stop."
        }
        exit 1
    }

    try {
        $opFile = Resolve-OpFile -Name $SubCommand
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
    . $opFile

    if (-not (Get-Command Op-Stop -ErrorAction SilentlyContinue)) {
        Write-Host "Operation '$SubCommand' has no stop action (it is not a long-running service)." -ForegroundColor Yellow
        return
    }

    Op-Stop
}

function Invoke-Restart {
    # Optional, like Op-Stop: a service op that can be restarted onto new code
    # defines Op-Restart. An explicit, enabled op name is required, because a
    # restart can start the op (through its supervisor or its scheduled task).
    if (-not $SubCommand) {
        $withRestart = @()
        foreach ($n in (Get-OpNames)) {
            $content = Get-Content (Join-Path $OpsRoot "operations\$n.ps1") -Raw -ErrorAction SilentlyContinue
            if ($content -match 'function\s+Op-Restart') { $withRestart += $n }
        }
        Write-Host "Usage: .\ops restart <operation> [--force] [--dry-run]" -ForegroundColor Red
        if ($withRestart.Count -gt 0) {
            Write-Host "Operations that support restart: $($withRestart -join ', ')"
        } else {
            Write-Host "No enabled operation defines Op-Restart."
        }
        exit 1
    }

    try {
        $opFile = Resolve-OpFile -Name $SubCommand
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }
    if (-not (Test-OpEnabled -Name $SubCommand)) {
        Write-Host "Operation '$SubCommand' is not enabled on this instance ($INSTANCE_NAME). Add it to ENABLED_OPS in config\instance.local.ps1 to restart it here." -ForegroundColor Red
        exit 1
    }
    . $opFile

    if (-not (Get-Command Op-Restart -ErrorAction SilentlyContinue)) {
        Write-Host "Operation '$SubCommand' has no restart action." -ForegroundColor Yellow
        return
    }

    $splat = @{}
    if ($ExtraArgs -contains "--force")   { $splat['Force']  = $true }
    if ($ExtraArgs -contains "--dry-run") { $splat['DryRun'] = $true }
    Op-Restart @splat
}

function Invoke-Logs {
    $target = $null
    $n = 50

    if ($SubCommand) {
        if ($SubCommand -match '^\d+$') {
            $n = [int]$SubCommand
        } else {
            $target = $SubCommand
        }
    }

    if ($ExtraArgs.Count -gt 0 -and $ExtraArgs[0] -match '^\d+$') {
        $n = [int]$ExtraArgs[0]
    }

    $logDir = Join-Path $OpsRoot "logs"
    # Exactly <op>-YYYY-MM-DD.log: a plain "<op>-*.log" would also match another
    # op whose name extends this one (web-app vs web-app-night-run).
    $pattern = if ($target) { "^$([regex]::Escape($target))-\d{4}-\d{2}-\d{2}\.log$" } else { '\.log$' }
    $latest = Get-ChildItem -Path $logDir -Filter "*.log" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $pattern } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1

    if (-not $latest) {
        if ($target) {
            Write-Host "No log files found for '$target'." -ForegroundColor Yellow
        } else {
            Write-Host "No log files found." -ForegroundColor Yellow
        }
        return
    }

    Write-Host "--- $($latest.Name) (last $n lines) ---" -ForegroundColor Cyan
    Get-Content $latest.FullName -Tail $n
}

function Invoke-Help {
    $ops = Get-OpNames
    $opList = if ($ops.Count -gt 0) { $ops -join ', ' } else { '(none registered)' }

    Write-Host @"

  WorkstationOps -- Windows operations CLI
  ========================================

  Usage: .\ops <command> [<operation>] [options]

  Commands:
    status [<op>] [--brief]   Show status (aggregate or per-op)
    verify [<op>]             Run pre-flight checks (aggregate or per-op)
    schedule [<op>]           Create/update scheduled task(s)
    unschedule [<op>]         Remove scheduled task(s)
    run <op> [options]        Run operation
        --force               Skip confirmation prompts
        --dry-run             Show what would happen without doing it
        --scheduled           Non-interactive (used by Task Scheduler)
    stop <op>                 Stop a long-running operation (service ops only)
    restart <op> [options]    Restart a service op onto new code (ops that define it)
        --force               Do not wait for running work to finish
        --dry-run             Show what would happen without doing it
    logs [<op>] [N]           Tail latest log (default 50 lines)
    help                      Show this message

  Instance:        $INSTANCE_NAME
  Enabled here:    $opList

  Instance:        config\instance.local.ps1 (gitignored; template instance.example.ps1)
  Configuration:   config\<op>.conf.ps1
  Operations:      operations\<op>.ps1
  Logs:            logs\

"@
}

# -- Dispatch ----------------------------------------------------------------

switch ($Command) {
    "status"      { Invoke-Status }
    "verify"      { Invoke-Verify }
    "schedule"    { Invoke-Schedule }
    "unschedule"  { Invoke-Unschedule }
    "run"         { Invoke-Run }
    "stop"        { Invoke-Stop }
    "restart"     { Invoke-Restart }
    "logs"        { Invoke-Logs }
    "help"        { Invoke-Help }
    "--help"      { Invoke-Help }
    ""            { Invoke-Help }
    default       {
        Write-Host "Unknown command: '$Command'. Run '.\ops help' for usage." -ForegroundColor Red
        exit 1
    }
}
