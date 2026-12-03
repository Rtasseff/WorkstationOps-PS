# web-app-client.ps1 -- What the web-app and web-app-night-run ops share: the
# app's command line, finding its process, and calls to its two loopback-only
# endpoints, /health and /night-run. Dot-sourced by both op files AFTER
# config\web-app.conf.ps1. Nothing here prints; everything returns data.
#
# The app's side (gjesus3 repository): tools\webapp\app.py (start options,
# POST /night-run) and tools\webapp\health.py (GET /health). Both endpoints
# answer only a call from this machine, need no sign-in, and answer 404 to
# anything else.

if (-not $OpsRoot) {
    $OpsRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
}

# The service op's name, for its lock file and restart marker. The night-run op
# reads them too, so this is a constant rather than $OpName.
$WEBAPP_OP = "web-app"

function Get-WebAppScript {
    return (Join-Path $GJESUS3_REPO "tools\webapp\app.py")
}

function Get-WebAppRestartMarker {
    # Written by '.\ops restart web-app' just before it stops the app, so the
    # supervisor logs the exit as asked for and starts the app again at once.
    return (Join-Path $OpsRoot "logs\$WEBAPP_OP.restart")
}

function Test-WebAppLoopbackHost {
    return (@('127.0.0.1', 'localhost', '::1') -contains $WEBAPP_HOST)
}

function Get-WebAppConfigProblems {
    # The settings neither op can do without: a settings file that exists, and a
    # host the app accepts. An empty list means configured. What is IN the file
    # is checked by Read-WebAppConfigFile (verify), and finally by the app.
    $p = @()
    if (-not $WEBAPP_CONFIG) {
        $p += "WEBAPP_CONFIG (the app's settings file) is not set (config\instance.local.ps1)"
    } elseif (-not (Test-Path -LiteralPath $WEBAPP_CONFIG -PathType Leaf)) {
        $p += "the app's settings file does not exist: $WEBAPP_CONFIG"
    }
    if (-not (Test-WebAppLoopbackHost) -and -not $WEBAPP_ALLOW_HTTP) {
        $p += "WEBAPP_HOST '$WEBAPP_HOST' serves other machines but WEBAPP_ALLOW_HTTP is not set; the app refuses that"
    }
    return $p
}

# -- The settings file ---------------------------------------------------------

# The keys the app accepts (tools\webapp\settings.py CONFIG_KEYS).
$WEBAPP_CONFIG_KEYS = @('nas_root', 'production', 'state_dir', 'source_roots')
# Environment variables the app prefers over the file's nas_root / state_dir.
$WEBAPP_ENV_OVERRIDES = @('GJESUS3_WEBAPP_NAS_ROOT', 'GJESUS3_WEBAPP_STATE_DIR')

function Read-WebAppConfigFile {
    # The settings file, read and judged the way the app will. Returns
    # @{ Error; NasRoot; Production; StateDir; SourceRoots; Problems }. Error:
    # the file cannot be used at all. Problems: what the app would refuse, or
    # where it would quietly fall back to a default.
    $r = @{ Error = ''; NasRoot = ''; Production = $false; StateDir = ''; SourceRoots = @(); Problems = @() }
    if (-not $WEBAPP_CONFIG) { $r.Error = "WEBAPP_CONFIG is not set"; return $r }
    if (-not (Test-Path -LiteralPath $WEBAPP_CONFIG -PathType Leaf)) {
        $r.Error = "the settings file does not exist: $WEBAPP_CONFIG"
        return $r
    }
    try {
        $j = Get-Content -LiteralPath $WEBAPP_CONFIG -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        $r.Error = "the settings file is not valid JSON (every backslash must be doubled): $WEBAPP_CONFIG"
        return $r
    }
    if (-not ($j -is [System.Management.Automation.PSCustomObject])) {
        $r.Error = "the settings file must hold one JSON object {...}: $WEBAPP_CONFIG"
        return $r
    }
    $names = @($j.PSObject.Properties | ForEach-Object { $_.Name })
    $unknown = @($names | Where-Object { $WEBAPP_CONFIG_KEYS -notcontains $_ })
    if ($unknown.Count -gt 0) {
        $r.Problems += "unknown key(s) $($unknown -join ', '): the app refuses to start (known: $($WEBAPP_CONFIG_KEYS -join ', '))"
    }
    $r.NasRoot = "$($j.nas_root)".Trim()
    if (-not $r.NasRoot) { $r.Problems += "no nas_root: the app refuses to start" }
    if ($names -contains 'production') {
        if ($j.production -is [bool]) {
            $r.Production = $j.production
        } else {
            $r.Problems += "production must be true or false (no quotes), not '$($j.production)'"
        }
    }
    $r.StateDir = "$($j.state_dir)".Trim()
    if (-not $r.StateDir) {
        $r.Problems += "no state_dir: the app would quietly use %LOCALAPPDATA%\gjesus3-webapp"
    }
    if ($names -contains 'source_roots') {
        if ($j.source_roots -is [array]) {
            foreach ($s in $j.source_roots) {
                $s = "$s".Trim()
                if (-not $s) { continue }
                if ($s -notmatch '^([A-Za-z]:\\|\\\\)') {
                    $r.Problems += "source root '$s' is not a full path (C:\... or \\server\...): the app refuses it"
                }
                $r.SourceRoots += $s
            }
        } else {
            $r.Problems += "source_roots must be a list [...], even for one folder"
        }
    }
    return $r
}

function Get-WebAppEnvOverrides {
    # GJESUS3_WEBAPP_NAS_ROOT / _STATE_DIR set anywhere a scheduled task would
    # inherit them. Returns "NAME (scopes)" strings; empty when none is set.
    $found = @()
    foreach ($n in $WEBAPP_ENV_OVERRIDES) {
        $scopes = @()
        foreach ($scope in 'Process', 'User', 'Machine') {
            if ([Environment]::GetEnvironmentVariable($n, $scope)) { $scopes += $scope }
        }
        if ($scopes.Count -gt 0) { $found += "$n ($($scopes -join ', '))" }
    }
    return $found
}

# -- The command line ---------------------------------------------------------

function ConvertTo-ProcessArgument {
    # One argument for a Windows command line, by the CommandLineToArgvW rules:
    # quoted when it holds a space or a quote, with the backslashes before a
    # quote and at the end doubled. Start-Process joins an array with bare
    # spaces, so a path with a space would otherwise reach python as two
    # arguments.
    param([AllowEmptyString()][string]$Value)
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Get-WebAppArgumentList {
    # python -u: unbuffered, so the app's output reaches its file as it happens.
    # The paths (root, production, state, sources) are in the settings file;
    # nothing on this line may repeat them, because a command-line value would
    # win over the file.
    $a = @(
        '-u'
        (ConvertTo-ProcessArgument (Get-WebAppScript))
        '--config';    (ConvertTo-ProcessArgument $WEBAPP_CONFIG)
        '--port';      [string]$WEBAPP_PORT
        '--host';      $WEBAPP_HOST
        '--no-browser'
    )
    if ($WEBAPP_ALLOW_HTTP) { $a += '--allow-http' }
    return $a
}

# -- Processes ------------------------------------------------------------------

function Get-WebAppProcesses {
    # The app's python process(es): app.py's full path AND this port in the
    # command line. Both are required: 'stop' and 'restart' kill whatever this
    # returns. A copy started by hand from a relative path does not match;
    # Get-WebAppForeignListener reports it as a port collision instead.
    $script  = Get-WebAppScript
    $portPat = "--port\s+$WEBAPP_PORT(\s|$)"
    return @(Get-CimInstance Win32_Process -Filter "Name LIKE 'python%'" -ErrorAction SilentlyContinue |
        Where-Object {
            $cl = [string]$_.CommandLine
            ($cl.IndexOf($script, [StringComparison]::OrdinalIgnoreCase) -ge 0) -and ($cl -match $portPat)
        })
}

function Get-WebAppForeignListener {
    # Something other than this op's app listening on the port: another copy
    # started by hand, or other software. Returns its PID, or $null.
    $ours = @(Get-WebAppProcesses | ForEach-Object { [int]$_.ProcessId })
    $conns = @(Get-NetTCPConnection -State Listen -LocalPort $WEBAPP_PORT -ErrorAction SilentlyContinue)
    foreach ($c in $conns) {
        if ($ours -notcontains [int]$c.OwningProcess) { return [int]$c.OwningProcess }
    }
    return $null
}

function Get-WebAppSupervisorPid {
    # The lock file written by Get-Lock holds the supervisor's PID: the only
    # reliable handle, since the supervisor is just powershell.exe.
    $lockFile = Join-Path $OpsRoot "logs\$WEBAPP_OP.lock"
    if (-not (Test-Path $lockFile)) { return $null }
    $raw = (Get-Content $lockFile -Raw -ErrorAction SilentlyContinue)
    if (-not $raw) { return $null }
    $parsed = 0
    if (-not [int]::TryParse($raw.Trim(), [ref]$parsed)) { return $null }
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$parsed" -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    if (@('powershell.exe', 'pwsh.exe') -notcontains $proc.Name) { return $null }
    return $parsed
}

# -- Calls to the app ---------------------------------------------------------------

function Invoke-WebAppRequest {
    # One call to the app on loopback. Returns @{ Code; Body; Error }, with Code
    # 0 when nothing answered. No proxy: through a proxy the call would no longer
    # come from this machine, and the app answers 404 to that.
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Method = 'GET',
        [int]$TimeoutSeconds = 10
    )
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$WEBAPP_PORT$Path")
        $req.Method = $Method
        $req.Proxy = $null
        $req.KeepAlive = $false
        $req.Timeout = $TimeoutSeconds * 1000
        $req.ReadWriteTimeout = $TimeoutSeconds * 1000
        if ($Method -eq 'POST') { $req.ContentLength = 0 }
        $resp = $req.GetResponse()
    } catch {
        # A 4xx/5xx answer arrives as a WebException that carries the response;
        # PowerShell wraps it, so look down the chain for it.
        $ex = $_.Exception
        while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
        if ($ex -and $ex.Response) {
            $resp = $ex.Response
        } else {
            $msg = if ($ex) { $ex.Message } else { $_.Exception.Message }
            return @{ Code = 0; Body = ''; Error = $msg }
        }
    }
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $body = $reader.ReadToEnd()
        $reader.Close()
        return @{ Code = [int]$resp.StatusCode; Body = $body; Error = '' }
    } catch {
        return @{ Code = [int]$resp.StatusCode; Body = ''; Error = $_.Exception.Message }
    } finally {
        $resp.Close()
    }
}

function Get-WebAppHealth {
    # GET /health. Returns @{ Code; Health; Error }: Health is the parsed JSON
    # (200 when ok, 503 when not), or $null when nothing usable answered.
    param([int]$TimeoutSeconds = 10)
    $r = Invoke-WebAppRequest -Path '/health' -TimeoutSeconds $TimeoutSeconds
    $h = $null
    if ((@(200, 503) -contains $r.Code) -and $r.Body) {
        try { $h = $r.Body | ConvertFrom-Json } catch { $h = $null }
    }
    # Error says what went wrong in words fit to follow "Health: FAIL (...)".
    $err = ''
    if ($r.Code -eq 0) {
        $err = "no answer: $($r.Error)"
    } elseif (-not $h) {
        $err = "HTTP $($r.Code), not the health page"
    }
    return @{ Code = $r.Code; Health = $h; Error = $err }
}

function Get-WebAppUnhealthyReason {
    # Why /health says ok=false, in words.
    param($Health)
    $why = @()
    if (-not $Health.nas_reachable) { $why += "NAS root not readable" }
    if ($Health.jobs -and -not $Health.jobs.alive) { $why += "job worker has died" }
    if ($why.Count -eq 0) { $why += "ok=false" }
    return ($why -join ', ')
}

# -- Small helpers --------------------------------------------------------------------

function ConvertTo-WebAppTime {
    # The app's times are local ISO strings (datetime.now().isoformat()).
    # PS 5.1's ConvertFrom-Json leaves them as strings; a later PowerShell may
    # already have made them DateTimes.
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value }
    $d = [datetime]::MinValue
    $ok = [datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
                               [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)
    if ($ok) { return $d } else { return $null }
}

function Test-WebAppPathInside {
    # True when $Path is $Root or below it (case-insensitive). The same rule as
    # the app's own refusal of a state folder under the NAS root.
    param([string]$Path, [string]$Root)
    try {
        $p = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
        $r = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    } catch {
        return $false
    }
    if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Test-WebAppSamePath {
    # Two spellings of one folder (case, slashes, a trailing backslash).
    param([string]$A, [string]$B)
    try {
        $x = [System.IO.Path]::GetFullPath($A).TrimEnd('\')
        $y = [System.IO.Path]::GetFullPath($B).TrimEnd('\')
    } catch {
        return $false
    }
    return $x.Equals($y, [StringComparison]::OrdinalIgnoreCase)
}

function Invoke-WebAppGit {
    # git -C <checkout> <args>, without letting git's progress lines on stderr
    # abort the run (ops.ps1 sets ErrorActionPreference Stop, and PS 5.1 turns a
    # native command's stderr into errors). Returns @{ Code; Lines }.
    param([Parameter(Mandatory)][string[]]$GitArgs)
    if (-not (Get-Command $WEBAPP_GIT -ErrorAction SilentlyContinue)) {
        return @{ Code = -1; Lines = @("git not found: '$WEBAPP_GIT' (WEBAPP_GIT)") }
    }
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out  = & $WEBAPP_GIT -C $GJESUS3_REPO @GitArgs 2>&1
        $code = $LASTEXITCODE
    } catch {
        $out  = @("$_")
        $code = -1
    } finally {
        $ErrorActionPreference = $saved
    }
    # PS 5.1 renders an empty stderr line as the bare type name; drop those.
    $lines = @($out | ForEach-Object { "$_" } | Where-Object { $_ -ne 'System.Management.Automation.RemoteException' })
    return @{ Code = $code; Lines = $lines }
}

function Test-WebAppPathReachable {
    # Test-Path bounded in time: a wedged SMB share must not hang status/verify.
    param([Parameter(Mandatory)][string]$Path, [int]$TimeoutSeconds = 15)
    $probe = { param($p) Test-Path -LiteralPath $p }
    return [bool](Invoke-WithTimeout -ScriptBlock $probe -ArgumentList @($Path) -TimeoutSeconds $TimeoutSeconds -TimeoutResult $false)
}
