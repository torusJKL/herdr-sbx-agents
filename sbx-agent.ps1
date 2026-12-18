<#
.SYNOPSIS
    herdr startup plugin: reports Claude Code status for panes running `sbx run` as `claude-sbx`.
.DESCRIPTION
    Runs until the herdr server that started it exits. Dot-source the file to load the
    functions without starting the loop (the tests do this).
#>
Set-StrictMode -Version Latest

[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

$script:AgentLabel = 'claude-sbx'
$script:ReportSource = 'custom:sbx-agent'
$script:MaxAncestorSteps = 10
$script:MaxLogBytes = 1MB
$script:MaxPaneListFailures = 5
$script:TickMilliseconds = 1000

#region Pure decision logic

function Test-SandboxCommandLine {
    <#
    .SYNOPSIS
        True when a command line starts `sbx.exe` with `run` as its first argument.
    #>
    param([AllowNull()][string]$CommandLine)
    if (-not $CommandLine) { return $false }
    return $CommandLine -match '^\s*(?:"[^"]*"|\S+)\s+run(?:\s|$)'
}

function Find-SandboxPanes {
    <#
    .SYNOPSIS
        Maps pane ids to the pid of the `sbx run` process each pane's shell hosts.
    .DESCRIPTION
        Selects `sbx.exe` processes started with `run` from the process table and walks each
        one's parent chain (at most $script:MaxAncestorSteps steps) to the nearest ancestor
        that is a pane shell. The walk stops on a cycle, on a missing parent, and on a parent
        created after its child, which means the parent pid was reused.
    .PARAMETER Processes
        Rows with ProcessId, ParentProcessId, Name, CommandLine and optionally CreationDate.
    .PARAMETER PaneShells
        Hashtable of pane id to shell pid.
    .OUTPUTS
        Hashtable of pane id to sandbox pid. A pane hosting two sandboxes keeps the first.
    #>
    param(
        [object[]]$Processes = @(),
        [hashtable]$PaneShells = @{}
    )
    $byPid = @{}
    foreach ($p in $Processes) { $byPid[[int]$p.ProcessId] = $p }
    $paneByShell = @{}
    foreach ($paneId in $PaneShells.Keys) { $paneByShell[[int]$PaneShells[$paneId]] = $paneId }

    $result = @{}
    foreach ($sandbox in @(Get-SandboxProcesses -Processes $Processes)) {
        $paneId = Find-AncestorPane -Process $sandbox -ProcessesByPid $byPid -PaneByShell $paneByShell
        if ($paneId -and -not $result.ContainsKey($paneId)) { $result[$paneId] = [int]$sandbox.ProcessId }
    }
    return $result
}

function Get-SandboxProcesses {
    <#
    .SYNOPSIS
        Returns the rows of a process table that are `sbx.exe` started with `run`.
    #>
    param([object[]]$Processes = @())
    return @($Processes | Where-Object { $_.Name -eq 'sbx.exe' -and (Test-SandboxCommandLine $_.CommandLine) })
}

function Find-AncestorPane {
    <#
    .SYNOPSIS
        Returns the pane id of the nearest ancestor of a process that is a pane shell, or $null.
    #>
    param(
        [Parameter(Mandatory)]$Process,
        [Parameter(Mandatory)][hashtable]$ProcessesByPid,
        [Parameter(Mandatory)][hashtable]$PaneByShell
    )
    $current = $Process
    $visited = [Collections.Generic.HashSet[int]]::new()
    [void]$visited.Add([int]$Process.ProcessId)
    for ($step = 0; $step -lt $script:MaxAncestorSteps; $step++) {
        $parentId = [int]$current.ParentProcessId
        if (-not $visited.Add($parentId)) { return $null }
        $parent = $ProcessesByPid[$parentId]
        if ($parent -and (Test-PidReused -Parent $parent -Child $current)) { return $null }
        if ($PaneByShell.ContainsKey($parentId)) { return $PaneByShell[$parentId] }
        if (-not $parent) { return $null }
        $current = $parent
    }
    return $null
}

function Test-PidReused {
    <#
    .SYNOPSIS
        True when a "parent" was created after its child, so its pid was reused.
    #>
    param([Parameter(Mandatory)]$Parent, [Parameter(Mandatory)]$Child)
    $parentDate = Get-OptionalProperty $Parent 'CreationDate'
    $childDate = Get-OptionalProperty $Child 'CreationDate'
    if ($null -eq $parentDate -or $null -eq $childDate) { return $false }
    return ([datetime]$parentDate) -gt ([datetime]$childDate)
}

function Get-OptionalProperty {
    <#
    .SYNOPSIS
        Reads a property that may be missing on an object, returning $null instead of throwing.
    #>
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function ConvertFrom-ExplainOutput {
    <#
    .SYNOPSIS
        Parses `herdr agent explain --json` output into a classification result.
    .OUTPUTS
        PSCustomObject with Ok, State, SkipStateUpdate and Error. Ok is false for invalid
        JSON or JSON without a `state`.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Json)
    try {
        $parsed = $Json | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Ok = $false; State = $null; SkipStateUpdate = $false; Error = "invalid explain JSON: $($_.Exception.Message)" }
    }
    $state = Get-OptionalProperty $parsed 'state'
    if (-not $state) {
        return [pscustomobject]@{ Ok = $false; State = $null; SkipStateUpdate = $false; Error = 'explain JSON has no state' }
    }
    return [pscustomobject]@{
        Ok              = $true
        State           = [string]$state
        SkipStateUpdate = [bool](Get-OptionalProperty $parsed 'skip_state_update')
        Error           = $null
    }
}

function Get-ReportDecision {
    <#
    .SYNOPSIS
        Returns the state to report for a classification, or $null to send nothing (design D6).
    .PARAMETER Classification
        A successful result of ConvertFrom-ExplainOutput.
    .PARAMETER ReportedState
        The last state reported for the pane, or $null if it was never reported.
    #>
    param([Parameter(Mandatory)]$Classification, [AllowNull()][string]$ReportedState)
    if ($Classification.SkipStateUpdate) { return $null }
    if ($Classification.State -eq $ReportedState) { return $null }
    return $Classification.State
}

function Compare-TrackedPanes {
    <#
    .SYNOPSIS
        Decides which panes to start tracking and which to release after a discovery.
    .PARAMETER Tracked
        Hashtable of pane id to tracked record (with SbxPid).
    .PARAMETER Discovered
        Hashtable of pane id to sandbox pid from the latest discovery.
    .OUTPUTS
        PSCustomObject with Track (hashtable pane id to pid, new or changed sandboxes) and
        Release (pane ids that no longer host the sandbox they were tracked with).
    #>
    param([hashtable]$Tracked = @{}, [hashtable]$Discovered = @{})
    $track = @{}
    $release = [Collections.Generic.List[string]]::new()
    foreach ($paneId in $Discovered.Keys) {
        if (-not $Tracked.ContainsKey($paneId) -or $Tracked[$paneId].SbxPid -ne $Discovered[$paneId]) {
            $track[$paneId] = $Discovered[$paneId]
        }
    }
    foreach ($paneId in $Tracked.Keys) {
        if (-not $Discovered.ContainsKey($paneId)) { $release.Add($paneId) }
    }
    return [pscustomobject]@{ Track = $track; Release = @($release | Sort-Object) }
}

function Format-ScreenText {
    <#
    .SYNOPSIS
        Trims trailing whitespace from every line and trailing blank lines, ending with one newline.
    .DESCRIPTION
        Works around a herdr 0.9.5 panic in `agent explain --file` on untrimmed screens
        (design D5). Claude's detection rules ignore trailing whitespace.
    #>
    param([AllowEmptyString()][string]$Text)
    $lines = $Text -split '\r?\n' | ForEach-Object { $_.TrimEnd() }
    return (($lines -join "`n").TrimEnd()) + "`n"
}

#endregion

#region herdr and OS I/O

function Invoke-Herdr {
    <#
    .SYNOPSIS
        Runs the herdr CLI and returns its stdout, stderr and exit code. Never throws.
    .DESCRIPTION
        Uses $env:HERDR_BIN_PATH, falling back to `herdr` on PATH for manual runs.
        A binary that can't be started gives ExitCode -1.
    #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    $bin = if ($env:HERDR_BIN_PATH) { $env:HERDR_BIN_PATH } else { 'herdr' }
    try {
        $all = & $bin @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } catch {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; ErrorText = $_.Exception.Message }
    }
    $stdout = @($all | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = @($all | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    return [pscustomobject]@{ ExitCode = $exitCode; Output = ($stdout -join "`n"); ErrorText = ($stderr -join "`n") }
}

function Get-SbxPids {
    <#
    .SYNOPSIS
        Returns the sorted pids of all running `sbx` processes (the cheap per-tick gate).
    #>
    return @(Get-Process -Name sbx -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.Id } | Sort-Object)
}

function Get-ProcessTable {
    <#
    .SYNOPSIS
        Loads the Windows process table rows needed to match sandboxes to panes.
    #>
    return @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, CommandLine, CreationDate |
            Select-Object ProcessId, ParentProcessId, Name, CommandLine, CreationDate)
}

function Write-AgentLog {
    <#
    .SYNOPSIS
        Appends a timestamped line to the plugin log, truncating it first once it passes the size limit.
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Message)
    try {
        $file = $State.LogFile
        if ((Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length -gt $script:MaxLogBytes) {
            [IO.File]::WriteAllText($file, '')
        }
        $line = '{0} {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message, [Environment]::NewLine
        [IO.File]::AppendAllText($file, $line, [Text.UTF8Encoding]::new($false))
    } catch {
        # Logging must never stop the plugin.
    }
}

#endregion

#region The tick

function New-AgentState {
    <#
    .SYNOPSIS
        Creates the plugin's mutable state and clears the log.
    #>
    param([Parameter(Mandatory)][string]$StateDir)
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $state = [pscustomobject]@{
        Tracked          = @{}
        LastPidKey       = ''
        ForceDiscovery   = $false
        PaneListFailures = 0
        ScreenFile       = Join-Path $StateDir 'screen.txt'
        LogFile          = Join-Path $StateDir 'sbx-agent.log'
    }
    [IO.File]::WriteAllText($state.LogFile, '')
    return $state
}

function Invoke-Tick {
    <#
    .SYNOPSIS
        One check: rediscover sandbox panes if the sbx pid set changed, then classify and report each tracked pane.
    #>
    param([Parameter(Mandatory)]$State)
    $pids = @(Get-SbxPids)
    $pidKey = $pids -join ','
    if ($pids.Count -eq 0 -and $State.Tracked.Count -eq 0) {
        $State.LastPidKey = ''
        $State.ForceDiscovery = $false
        return
    }
    if ($State.ForceDiscovery -or $pidKey -ne $State.LastPidKey) {
        if (Update-Discovery -State $State) {
            $State.LastPidKey = $pidKey
            $State.ForceDiscovery = $false
        } else {
            $State.ForceDiscovery = $true
        }
    }
    foreach ($paneId in @($State.Tracked.Keys | Sort-Object)) {
        try {
            Update-PaneStatus -State $State -Record $State.Tracked[$paneId]
        } catch {
            Write-AgentLog $State "error ${paneId}: $($_.Exception.Message)"
        }
    }
}

function Update-Discovery {
    <#
    .SYNOPSIS
        Maps running sandboxes to panes (design D4), then releases and tracks panes to match.
    .OUTPUTS
        $true when discovery completed; $false when `pane list` failed and it must be retried.
    #>
    param([Parameter(Mandatory)]$State)
    $processes = @(Get-ProcessTable)
    $sandboxCount = @(Get-SandboxProcesses -Processes $processes).Count
    $discovered = @{}
    if ($sandboxCount -gt 0) {
        $discovered = Find-PaneSandboxes -State $State -Processes $processes -SandboxCount $sandboxCount
        if ($null -eq $discovered) { return $false }
    }
    $plan = Compare-TrackedPanes -Tracked $State.Tracked -Discovered $discovered
    foreach ($paneId in $plan.Release) { Invoke-Release -State $State -PaneId $paneId }
    foreach ($paneId in $plan.Track.Keys) {
        $State.Tracked[$paneId] = [pscustomobject]@{ PaneId = $paneId; SbxPid = $plan.Track[$paneId]; LastText = $null; ReportedState = $null }
        Write-AgentLog $State "track ${paneId} sbx pid $($plan.Track[$paneId])"
    }
    return $true
}

function Find-PaneSandboxes {
    <#
    .SYNOPSIS
        Queries herdr for candidate panes' shell pids until every sandbox is matched.
    .OUTPUTS
        Hashtable of pane id to sandbox pid, or $null when `pane list` failed.
    #>
    param([Parameter(Mandatory)]$State, [object[]]$Processes, [int]$SandboxCount)
    $list = Invoke-Herdr -Arguments @('pane', 'list')
    $panes = $null
    if ($list.ExitCode -eq 0) {
        try { $panes = @(($list.Output | ConvertFrom-Json -ErrorAction Stop).result.panes) } catch { $panes = $null }
    }
    if ($null -eq $panes) {
        $State.PaneListFailures++
        Write-AgentLog $State "error pane list failed ($($State.PaneListFailures) in a row): $($list.ErrorText)"
        return $null
    }
    $State.PaneListFailures = 0

    $candidates = @($panes | Where-Object {
            $agent = Get-OptionalProperty $_ 'agent'
            -not $agent -or $agent -eq $script:AgentLabel
        })
    $shells = @{}
    $found = @{}
    foreach ($pane in $candidates) {
        $info = Invoke-Herdr -Arguments @('pane', 'process-info', '--pane', $pane.pane_id)
        if ($info.ExitCode -ne 0) { continue }
        try {
            $shells[$pane.pane_id] = [int](($info.Output | ConvertFrom-Json -ErrorAction Stop).result.process_info.shell_pid)
        } catch { continue }
        $found = Find-SandboxPanes -Processes $Processes -PaneShells $shells
        if ($found.Count -ge $SandboxCount) { break }
    }
    return $found
}

function Update-PaneStatus {
    <#
    .SYNOPSIS
        Reads a tracked pane's screen, classifies it when it changed (design D5) and reports a changed state.
    .DESCRIPTION
        A failed read forces a rediscovery next tick, which drops closed panes. A failed
        classification or report leaves LastText unset, so the next tick retries.
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)]$Record)
    $read = Invoke-Herdr -Arguments @('pane', 'read', $Record.PaneId, '--source', 'detection')
    if ($read.ExitCode -ne 0) {
        Write-AgentLog $State "error pane read $($Record.PaneId): $($read.ErrorText)"
        $State.ForceDiscovery = $true
        return
    }
    if ($read.Output -eq $Record.LastText) { return }

    [IO.File]::WriteAllText($State.ScreenFile, (Format-ScreenText $read.Output), [Text.UTF8Encoding]::new($false))
    $explain = Invoke-Herdr -Arguments @('agent', 'explain', '--file', $State.ScreenFile, '--agent', 'claude', '--json')
    $classification = if ($explain.ExitCode -eq 0) {
        ConvertFrom-ExplainOutput $explain.Output
    } else {
        [pscustomobject]@{ Ok = $false; State = $null; SkipStateUpdate = $false; Error = "explain exit $($explain.ExitCode): $($explain.ErrorText)" }
    }
    if (-not $classification.Ok) {
        Write-AgentLog $State "error classify $($Record.PaneId): $($classification.Error)"
        $Record.LastText = $null
        return
    }

    $newState = Get-ReportDecision -Classification $classification -ReportedState $Record.ReportedState
    $Record.LastText = $read.Output
    if (-not $newState) { return }
    $report = Invoke-Herdr -Arguments @('pane', 'report-agent', $Record.PaneId, '--source', $script:ReportSource, '--agent', $script:AgentLabel, '--state', $newState)
    if ($report.ExitCode -eq 0) {
        Write-AgentLog $State "state $($Record.PaneId) $($Record.ReportedState) -> $newState"
        $Record.ReportedState = $newState
    } else {
        Write-AgentLog $State "error report $($Record.PaneId): $($report.ErrorText)"
        $Record.LastText = $null
    }
}

function Invoke-Release {
    <#
    .SYNOPSIS
        Releases a pane's claude-sbx agent and stops tracking it. A failed release is logged and ignored.
    #>
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$PaneId)
    $result = Invoke-Herdr -Arguments @('pane', 'release-agent', $PaneId, '--source', $script:ReportSource, '--agent', $script:AgentLabel)
    if ($result.ExitCode -eq 0) {
        Write-AgentLog $State "release ${PaneId}"
    } else {
        Write-AgentLog $State "release ${PaneId} failed (ignored): $($result.ErrorText)"
    }
    $State.Tracked.Remove($PaneId)
}

#endregion

#region Lifetime

function Get-ServerProcess {
    <#
    .SYNOPSIS
        Returns this script's parent process (the herdr server when run as a startup hook), or $null.
    #>
    try { return (Get-Process -Id $PID).Parent } catch { return $null }
}

function Start-SbxAgent {
    <#
    .SYNOPSIS
        The main loop: tick, then sleep by waiting up to one second for the server to exit (design D2).
    .DESCRIPTION
        Exits when the server process exits or after 5 consecutive failed `pane list` calls.
        It releases nothing on exit (design D7).
    .PARAMETER Server
        The process to wait on; anything with WaitForExit(int). Defaults to the parent process.
    #>
    param(
        [string]$StateDir = $(if ($env:HERDR_PLUGIN_STATE_DIR) { $env:HERDR_PLUGIN_STATE_DIR } else { Join-Path $PSScriptRoot '.state' }),
        $Server = (Get-ServerProcess)
    )
    $state = New-AgentState -StateDir $StateDir
    if ($null -eq $Server) {
        Write-AgentLog $state 'exit: parent process not found'
        return
    }
    Write-AgentLog $state "start: waiting on server pid $($Server.Id)"
    while ($true) {
        try {
            Invoke-Tick -State $state
        } catch {
            Write-AgentLog $state "error tick: $($_.Exception.Message)"
        }
        if ($state.PaneListFailures -ge $script:MaxPaneListFailures) {
            Write-AgentLog $state "exit: $($state.PaneListFailures) consecutive pane list failures"
            return
        }
        if ($Server.WaitForExit($script:TickMilliseconds)) {
            Write-AgentLog $state 'exit: server process exited'
            return
        }
    }
}

#endregion

if ($MyInvocation.InvocationName -ne '.') {
    Start-SbxAgent
}
