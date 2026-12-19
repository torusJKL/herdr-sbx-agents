#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

BeforeDiscovery {
    $sbxExe = 'C:\Users\u\AppData\Local\DockerSandboxes\bin\sbx.exe'
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'sbx-agent.ps1')
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures'

    function Read-Fixture {
        <# .SYNOPSIS Reads a fixture file as UTF-8 text. #>
        param([string]$Name)
        return [IO.File]::ReadAllText((Join-Path $script:Fixtures $Name), [Text.Encoding]::UTF8)
    }

    function New-Proc {
        <# .SYNOPSIS Builds one process-table row. #>
        param([int]$ProcessId, [int]$ParentProcessId, [string]$Name, [string]$CommandLine, [datetime]$CreationDate = '2026-01-01T10:00:00')
        return [pscustomobject]@{ ProcessId = $ProcessId; ParentProcessId = $ParentProcessId; Name = $Name; CommandLine = $CommandLine; CreationDate = $CreationDate }
    }

    function New-HerdrResult {
        <# .SYNOPSIS Builds an Invoke-Herdr result. #>
        param([string]$Output = '', [int]$ExitCode = 0, [string]$ErrorText = '')
        return [pscustomobject]@{ ExitCode = $ExitCode; Output = $Output; ErrorText = $ErrorText }
    }

    function New-TestState {
        <# .SYNOPSIS Creates agent state in a fresh TestDrive folder. #>
        return New-AgentState -StateDir (Join-Path $TestDrive ([guid]::NewGuid()))
    }

    function New-Record {
        <# .SYNOPSIS Builds a tracked pane record. #>
        param([string]$PaneId, [int]$SbxPid, $LastText = $null, $ReportedState = $null, $Agent = 'claude', $Label = 'claude-sbx')
        return [pscustomobject]@{ PaneId = $PaneId; SbxPid = $SbxPid; Agent = $Agent; Label = $Label; LastText = $LastText; ReportedState = $ReportedState }
    }

    function Get-Argv {
        <# .SYNOPSIS Joins Invoke-Herdr arguments for assertions. #>
        param([string[]]$Arguments)
        return $Arguments -join ' '
    }

    $sbxExe = 'C:\Users\u\AppData\Local\DockerSandboxes\bin\sbx.exe'
    $script:SbxRun = "`"$sbxExe`" run --name doc-store"
    $script:SbxLsJson = Read-Fixture 'sbx-ls.json'
}

Describe 'Script loading (1.4)' {
    It 'dot-sourcing defines functions without starting the loop' {
        # Reaching this test at all means BeforeAll's dot-source returned.
        Get-Command Start-SbxAgent -CommandType Function | Should -Not -BeNullOrEmpty
    }

    It 'the manifest declares windows only, herdr 0.9.5 and the startup command' {
        $toml = Get-Content (Join-Path $PSScriptRoot '..' 'herdr-plugin.toml') -Raw
        $toml | Should -Match 'min_herdr_version = "0\.9\.5"'
        $toml | Should -Match 'platforms = \["windows"\]'
        $toml | Should -Match 'command = \["pwsh", "-NoProfile", "-NonInteractive", "-File", "sbx-agent\.ps1"\]'
    }
}

Describe 'Find-SandboxPanes (2.1)' {
    Context 'with the captured fixture' {
        BeforeAll {
            $script:Table = @((Read-Fixture 'win32-process-sbx.json') | ConvertFrom-Json)
            $shellA = [int]((Read-Fixture 'process-info-sbx-pane.json') | ConvertFrom-Json).result.process_info.shell_pid
            $shellB = [int]((Read-Fixture 'process-info-sbx-pane-2.json') | ConvertFrom-Json).result.process_info.shell_pid
            $script:Shells = @{ 'w3Q:p2' = $shellA; 'w3Q:p4' = $shellB }
        }

        It 'matches each herdr sandbox to its pane and ignores the daemon and the sandbox outside herdr' {
            $result = Find-SandboxPanes -Processes $Table -PaneShells $Shells
            $result.Count | Should -Be 2
            $result['w3Q:p2'] | Should -Be 57556
            $result['w3Q:p4'] | Should -Be 61044
        }

        It 'finds nothing for panes that are not shells of a sandbox' {
            $result = Find-SandboxPanes -Processes $Table -PaneShells @{ 'w1:p1' = 12345 }
            $result.Count | Should -Be 0
        }
    }

    Context 'with synthetic process tables' {
        It 'matches <Case>' -ForEach @(
            @{ Case = 'sbx run'; Name = 'sbx.exe'; Cmd = "`"$sbxExe`" run --name x"; Expected = 1 }
            @{ Case = 'unquoted sbx run'; Name = 'sbx.exe'; Cmd = "$sbxExe run x"; Expected = 1 }
            @{ Case = 'sbx daemon start'; Name = 'sbx.exe'; Cmd = "$sbxExe daemon start"; Expected = 0 }
            @{ Case = 'sbx ls'; Name = 'sbx.exe'; Cmd = "`"$sbxExe`" ls"; Expected = 0 }
            @{ Case = 'sbx runner (not run)'; Name = 'sbx.exe'; Cmd = "`"$sbxExe`" runner"; Expected = 0 }
            @{ Case = 'claude.exe'; Name = 'claude.exe'; Cmd = 'C:\bin\claude.exe'; Expected = 0 }
            @{ Case = 'claude-code.exe hard link'; Name = 'claude-code.exe'; Cmd = 'C:\bin\claude-code.exe run --name x'; Expected = 0 }
        ) {
            $table = @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 200 100 $Name $Cmd
            )
            (Find-SandboxPanes -Processes $table -PaneShells @{ 'w1:p1' = 100 }).Count | Should -Be $Expected
        }

        It 'matches a sandbox under a nested shell' {
            $table = @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 150 100 'bash.exe' 'bash' '2026-01-01T09:30:00'
                New-Proc 200 150 'sbx.exe' $SbxRun
            )
            (Find-SandboxPanes -Processes $table -PaneShells @{ 'w1:p1' = 100 })['w1:p1'] | Should -Be 200
        }

        It 'does not match a sandbox with no pane ancestor' {
            $table = @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 300 2 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 200 300 'sbx.exe' $SbxRun
            )
            (Find-SandboxPanes -Processes $table -PaneShells @{ 'w1:p1' = 100 }).Count | Should -Be 0
        }

        It 'stops on a parent-pid cycle' {
            $table = @(
                New-Proc 200 201 'sbx.exe' $SbxRun
                New-Proc 201 202 'a.exe' 'a'
                New-Proc 202 201 'b.exe' 'b'
            )
            (Find-SandboxPanes -Processes $table -PaneShells @{ 'w1:p1' = 999 }).Count | Should -Be 0
        }

        It 'does not match through a reused parent pid' {
            $table = @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T11:00:00'
                New-Proc 200 100 'sbx.exe' $SbxRun '2026-01-01T10:00:00'
            )
            (Find-SandboxPanes -Processes $table -PaneShells @{ 'w1:p1' = 100 }).Count | Should -Be 0
        }
    }
}

Describe 'ConvertFrom-ExplainOutput (2.2)' {
    It 'parses captured explain output <_>' -ForEach @(Get-ChildItem (Join-Path $PSScriptRoot 'fixtures') -Filter 'explain-*.json' | ForEach-Object Name) {
        $expected = ($_ -replace '^explain-(\w+)\.json$', '$1')
        $result = ConvertFrom-ExplainOutput (Read-Fixture $_)
        $result.Ok | Should -BeTrue
        $result.State | Should -Be $expected
        $result.SkipStateUpdate | Should -BeFalse
    }

    It 'reads skip_state_update' {
        $result = ConvertFrom-ExplainOutput '{"state":"unknown","skip_state_update":true}'
        $result.Ok | Should -BeTrue
        $result.SkipStateUpdate | Should -BeTrue
    }

    It 'treats <Case> as an error' -ForEach @(
        @{ Case = 'malformed JSON'; Json = '{"state": "idle"' }
        @{ Case = 'empty output'; Json = '' }
        @{ Case = 'JSON without state'; Json = '{"agent":"claude"}' }
    ) {
        $result = ConvertFrom-ExplainOutput $Json
        $result.Ok | Should -BeFalse
        $result.Error | Should -Not -BeNullOrEmpty
    }
}

Describe 'Get-ReportDecision (2.3)' {
    It '<Case>' -ForEach @(
        @{ Case = 'skip_state_update keeps the reported state'; State = 'idle'; Skip = $true; Reported = 'working'; Expected = $null }
        @{ Case = 'unchanged state sends nothing'; State = 'idle'; Skip = $false; Reported = 'idle'; Expected = $null }
        @{ Case = 'changed state is reported'; State = 'blocked'; Skip = $false; Reported = 'working'; Expected = 'blocked' }
        @{ Case = 'never reported pane is reported'; State = 'idle'; Skip = $false; Reported = $null; Expected = 'idle' }
    ) {
        $classification = [pscustomobject]@{ Ok = $true; State = $State; SkipStateUpdate = $Skip; Error = $null }
        Get-ReportDecision -Classification $classification -ReportedState $Reported | Should -Be $Expected
    }
}

Describe 'Compare-TrackedPanes (2.4)' {
    It 'tracks a new sandbox' {
        $plan = Compare-TrackedPanes -Tracked @{} -Discovered @{ 'w1:p1' = 10 }
        $plan.Track['w1:p1'] | Should -Be 10
        $plan.Release | Should -BeNullOrEmpty
    }

    It 'releases an ended sandbox' {
        $plan = Compare-TrackedPanes -Tracked @{ 'w1:p1' = (New-Record 'w1:p1' 10) } -Discovered @{}
        $plan.Release | Should -Be @('w1:p1')
        $plan.Track.Count | Should -Be 0
    }

    It 'releases a closed pane and keeps the others' {
        $tracked = @{ 'w1:p1' = (New-Record 'w1:p1' 10); 'w1:p2' = (New-Record 'w1:p2' 20) }
        $plan = Compare-TrackedPanes -Tracked $tracked -Discovered @{ 'w1:p2' = 20 }
        $plan.Release | Should -Be @('w1:p1')
        $plan.Track.Count | Should -Be 0
    }

    It 'changes nothing for an unchanged set' {
        $plan = Compare-TrackedPanes -Tracked @{ 'w1:p1' = (New-Record 'w1:p1' 10) } -Discovered @{ 'w1:p1' = 10 }
        $plan.Track.Count | Should -Be 0
        $plan.Release | Should -BeNullOrEmpty
    }

    It 'retracks a pane whose sandbox was replaced' {
        $plan = Compare-TrackedPanes -Tracked @{ 'w1:p1' = (New-Record 'w1:p1' 10) } -Discovered @{ 'w1:p1' = 11 }
        $plan.Track['w1:p1'] | Should -Be 11
    }
}

Describe 'Invoke-Herdr (3.1)' {
    BeforeAll { $script:SavedBin = $env:HERDR_BIN_PATH }
    AfterAll { $env:HERDR_BIN_PATH = $script:SavedBin }

    It 'runs the real herdr --version' -Skip:(-not (Get-Command herdr -ErrorAction SilentlyContinue)) {
        $env:HERDR_BIN_PATH = (Get-Command herdr).Source
        $result = Invoke-Herdr -Arguments @('--version')
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match '^herdr \d+\.\d+\.\d+'
    }

    It 'returns a non-zero exit code without throwing' {
        $env:HERDR_BIN_PATH = (Get-Command pwsh).Source
        $result = Invoke-Herdr -Arguments @('-NoProfile', '-Command', '[Console]::Error.WriteLine(''boom''); exit 3')
        $result.ExitCode | Should -Be 3
        $result.ErrorText | Should -Match 'boom'
    }

    It 'returns -1 for a binary that does not exist' {
        $env:HERDR_BIN_PATH = Join-Path $TestDrive 'no-such-herdr.exe'
        { Invoke-Herdr -Arguments @('--version') } | Should -Not -Throw
        (Invoke-Herdr -Arguments @('--version')).ExitCode | Should -Be -1
    }

    It 'the script sets UTF-8 console output' {
        [Console]::OutputEncoding.WebName | Should -Be 'utf-8'
    }
}

Describe 'Discovery (3.2)' {
    BeforeEach {
        $script:State = New-TestState
        $script:Table = @(
            New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
            New-Proc 200 100 'sbx.exe' $SbxRun
            New-Proc 5 1 'sbx.exe' 'C:\x\sbx.exe daemon start' '2026-01-01T08:00:00'
        )
        Mock Get-ProcessTable { $script:Table }
        Mock Invoke-Sbx { New-HerdrResult $script:SbxLsJson }
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } {
            New-HerdrResult '{"result":{"panes":[{"pane_id":"w1:p0","agent":"claude"},{"pane_id":"w1:p1"},{"pane_id":"w1:p2"},{"pane_id":"w1:p3","agent":"claude-sbx"}]}}'
        }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } {
            $shell = @{ 'w1:p1' = 100; 'w1:p2' = 300; 'w1:p3' = 400 }[$Arguments[3]]
            New-HerdrResult "{`"result`":{`"process_info`":{`"shell_pid`":$shell}}}"
        }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } { New-HerdrResult 'screen' }
    }

    It 'makes no herdr call when no sbx runs' {
        Mock Get-SbxPids { @() }
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -Times 0 -Exactly
        Should -Invoke Get-ProcessTable -Times 0 -Exactly
    }

    It 'makes no herdr call when only the daemon runs' {
        Mock Get-SbxPids { @(5) }
        $script:Table = @(New-Proc 5 1 'sbx.exe' 'C:\x\sbx.exe daemon start')
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -Times 0 -Exactly
        $State.LastPidKey | Should -Be '5'
    }

    It 'does not rediscover while the pid set is unchanged' {
        Mock Get-SbxPids { @(5, 200) }
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Get-ProcessTable -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } -Times 1 -Exactly
    }

    It 'skips panes with another agent and stops once every sandbox is matched' {
        Mock Get-SbxPids { @(5, 200) }
        Invoke-Tick -State $State
        $State.Tracked.Keys | Should -Be @('w1:p1')
        $State.Tracked['w1:p1'].SbxPid | Should -Be 200
        $State.Tracked['w1:p1'].Agent | Should -Be 'claude'
        $State.Tracked['w1:p1'].Label | Should -Be 'claude-sbx'
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' -and $Arguments[3] -eq 'w1:p0' } -Times 0 -Exactly
    }

    It 'retries discovery next tick when pane list fails' {
        Mock Get-SbxPids { @(5, 200) }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } { New-HerdrResult -ExitCode 1 -ErrorText 'no server' }
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } -Times 2 -Exactly
        $State.PaneListFailures | Should -Be 2
    }
}

Describe 'Classification (3.3)' {
    BeforeEach {
        $script:State = New-TestState
        $State.Tracked['w1:p1'] = New-Record 'w1:p1' 200
        $script:Screen = "  ❯ hello   `n✳ Thinking…  `n`n"
        Mock Get-SbxPids { @(200) }
        $State.LastPidKey = '200'
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } { New-HerdrResult $script:Screen }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult '{"state":"idle","skip_state_update":false}' }
    }

    It 'does not call explain again for unchanged text' {
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } -Times 1 -Exactly
    }

    It 'calls explain again after a failure even when the text is unchanged' {
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult -ExitCode 101 -ErrorText 'panicked' }
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } -Times 2 -Exactly
        $State.Tracked['w1:p1'].ReportedState | Should -BeNullOrEmpty
        Get-Content $State.LogFile -Raw | Should -Match 'panicked'
    }

    It 'writes trimmed UTF-8 without BOM that round-trips ❯ and ✳' {
        Invoke-Tick -State $State
        $bytes = [IO.File]::ReadAllBytes($State.ScreenFile)
        $bytes[0..2] | Should -Not -Be @(0xEF, 0xBB, 0xBF)
        [Text.Encoding]::UTF8.GetString($bytes) | Should -BeExactly "  ❯ hello`n✳ Thinking…`n"
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq "agent explain --file $($State.ScreenFile) --agent claude --json" } -Times 1 -Exactly
    }

    It 'forces a rediscovery when the pane can no longer be read' {
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } { New-HerdrResult -ExitCode 1 -ErrorText 'pane not found' }
        Invoke-Tick -State $State
        $State.ForceDiscovery | Should -BeTrue
    }
}

Describe 'Format-ScreenText (3.3)' {
    # screen-idle*.txt panic herdr 0.9.5's explain when untrimmed; trimmed, every capture must classify as named.
    It 'lets the real herdr classify the trimmed capture <_>' -ForEach @(Get-ChildItem (Join-Path $PSScriptRoot 'fixtures') -Filter 'screen-*.txt' | ForEach-Object Name) -Skip:(-not (Get-Command herdr -ErrorAction SilentlyContinue)) {
        $expected = ($_ -replace '^screen-([a-z]+).*$', '$1')
        $file = Join-Path $TestDrive 'screen.txt'
        [IO.File]::WriteAllText($file, (Format-ScreenText (Read-Fixture $_)), [Text.UTF8Encoding]::new($false))
        $output = & (Get-Command herdr).Source agent explain --file $file --agent claude --json
        $LASTEXITCODE | Should -Be 0
        (ConvertFrom-ExplainOutput ($output -join "`n")).State | Should -Be $expected
    }
}

Describe 'Report and release (3.4)' {
    BeforeEach {
        $script:State = New-TestState
        $State.Tracked['w1:p1'] = New-Record 'w1:p1' 200
        $State.Tracked['w1:p2'] = New-Record 'w1:p2' 201
        $State.LastPidKey = '200,201'
        Mock Get-SbxPids { @(200, 201) }
        Mock Invoke-Sbx { New-HerdrResult $script:SbxLsJson }
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } { New-HerdrResult "screen of $($Arguments[2])" }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult '{"state":"working","skip_state_update":false}' }
    }

    It 'sends the exact report-agent argv once per change' {
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane report-agent w1:p1 --source custom:sbx-agent --agent claude-sbx --state working' } -Times 1 -Exactly
        $State.Tracked['w1:p1'].ReportedState | Should -Be 'working'
    }

    It 'sends the exact release-agent argv when a sandbox ends' {
        Mock Get-SbxPids { @(201) }
        Mock Get-ProcessTable { @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 201 100 'sbx.exe' $SbxRun
            ) }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } { New-HerdrResult '{"result":{"panes":[{"pane_id":"w1:p2","agent":"claude-sbx"}]}}' }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } { New-HerdrResult '{"result":{"process_info":{"shell_pid":100}}}' }
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane release-agent w1:p1 --source custom:sbx-agent --agent claude-sbx' } -Times 1 -Exactly
        $State.Tracked.Keys | Should -Be @('w1:p2')
    }

    It 'keeps serving other panes when one pane fails' {
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' -and $Arguments[2] -eq 'w1:p1' } { throw 'unexpected' }
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane report-agent w1:p2 --source custom:sbx-agent --agent claude-sbx --state working' } -Times 1 -Exactly
        Get-Content $State.LogFile -Raw | Should -Match 'error w1:p1'
    }

    It 'retries a failed report next tick' {
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'report-agent' } { New-HerdrResult -ExitCode 1 -ErrorText 'nope' }
        Invoke-Tick -State $State
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'report-agent' -and $Arguments[2] -eq 'w1:p1' } -Times 2 -Exactly
        $State.Tracked['w1:p1'].ReportedState | Should -BeNullOrEmpty
    }
}

Describe 'Log (3.5)' {
    It 'is cleared when the state is created' {
        $dir = Join-Path $TestDrive 'log-start'
        New-Item -ItemType Directory $dir | Out-Null
        Set-Content (Join-Path $dir 'sbx-agent.log') 'old line'
        $state = New-AgentState -StateDir $dir
        (Get-Item $state.LogFile).Length | Should -Be 0
    }

    It 'is truncated once it passes 1 MB' {
        $state = New-TestState
        [IO.File]::WriteAllText($state.LogFile, ('x' * (1MB + 1)))
        Write-AgentLog $state 'after truncation'
        $content = Get-Content $state.LogFile -Raw
        $content | Should -Match 'after truncation'
        $content.Length | Should -BeLessThan 100
    }

    It 'keeps appending below the limit' {
        $state = New-TestState
        Write-AgentLog $state 'one'
        Write-AgentLog $state 'two'
        @(Get-Content $state.LogFile).Count | Should -Be 2
    }
}

Describe 'Lifetime (4.1, 4.2)' {
    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid())
        $script:Waits = 0
        $script:Server = [pscustomobject]@{ Id = 4242 }
        Mock Invoke-Sbx { New-HerdrResult $script:SbxLsJson }
        Mock Invoke-Herdr { New-HerdrResult }
    }

    It 'exits after the first tick when the server has exited' {
        $Server | Add-Member ScriptMethod WaitForExit { param($ms) $script:Waits++; $true }
        Mock Invoke-Tick { }
        Start-SbxAgent -StateDir $Dir -Server $Server
        $script:Waits | Should -Be 1
        Should -Invoke Invoke-Tick -Times 1 -Exactly
        Get-Content (Join-Path $Dir 'sbx-agent.log') -Raw | Should -Match 'server process exited'
    }

    It 'exits after 5 consecutive pane list failures' {
        $Server | Add-Member ScriptMethod WaitForExit { param($ms) $script:Waits++; $false }
        Mock Get-SbxPids { @(200) }
        Mock Get-ProcessTable { @(New-Proc 200 100 'sbx.exe' $SbxRun) }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } { New-HerdrResult -ExitCode 1 -ErrorText 'no server' }
        Start-SbxAgent -StateDir $Dir -Server $Server
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } -Times 5 -Exactly
        $script:Waits | Should -Be 4
    }

    It 'exits at once when there is no parent process' {
        Mock Invoke-Tick { }
        Start-SbxAgent -StateDir $Dir -Server $null
        Should -Invoke Invoke-Tick -Times 0 -Exactly
    }

    It 'releases nothing on shutdown while panes are tracked' {
        $Server | Add-Member ScriptMethod WaitForExit { param($ms) $true }
        Mock Get-SbxPids { @(200) }
        Mock Get-ProcessTable { @(
                New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
                New-Proc 200 100 'sbx.exe' $SbxRun
            ) }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } { New-HerdrResult '{"result":{"panes":[{"pane_id":"w1:p1"}]}}' }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } { New-HerdrResult '{"result":{"process_info":{"shell_pid":100}}}' }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult '{"state":"idle"}' }
        Start-SbxAgent -StateDir $Dir -Server $Server
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'report-agent' } -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'release-agent' } -Times 0 -Exactly
    }
}

Describe 'Agent resolution (any-agent 2.1-2.3)' {
    BeforeAll {
        $script:Rows = @($SbxLsJson | ConvertFrom-Json)
        $script:AgentTable = @((Read-Fixture 'win32-process-sbx-agents.json') | ConvertFrom-Json)
        function Get-FixtureCommandLine {
            <# .SYNOPSIS Returns the fixture command line that ends with the given sbx arguments. #>
            param([string]$Suffix)
            return @($script:AgentTable | Where-Object { $_.Name -eq 'sbx.exe' -and $_.CommandLine.EndsWith(" $Suffix") })[0].CommandLine
        }
    }

    It 'resolves the fixture command line "sbx <Suffix>" to <Expected>' -ForEach @(
        @{ Suffix = 'run codex'; Expected = 'codex'; NeedsList = $false }
        @{ Suffix = 'run --name doc-store'; Expected = 'claude'; NeedsList = $true }
        @{ Suffix = 'run doc-store'; Expected = 'claude'; NeedsList = $true }
        @{ Suffix = 'run codex --name x'; Expected = 'codex'; NeedsList = $false }
        @{ Suffix = 'run --cpus 4 --name doc-store'; Expected = 'claude'; NeedsList = $true }
        @{ Suffix = 'run ./my-kit'; Expected = $null; NeedsList = $true }
        @{ Suffix = 'run claude -- --continue'; Expected = 'claude'; NeedsList = $false }
    ) {
        $commandLine = Get-FixtureCommandLine $Suffix
        $commandLine | Should -Not -BeNullOrEmpty
        Resolve-SandboxAgent -CommandLine $commandLine -SandboxList $Rows | Should -Be $Expected
        Test-NeedsSandboxList $commandLine | Should -Be $NeedsList
    }

    It 'does not take a flag value as the agent' {
        Resolve-SandboxAgent -CommandLine "$sbxExe run --cpus 4" -SandboxList $Rows | Should -BeNullOrEmpty
    }

    It 'reads --name=X' {
        Resolve-SandboxAgent -CommandLine "$sbxExe run --name=doc-store" -SandboxList $Rows | Should -Be 'claude'
    }

    It 'leaves a name missing from sbx ls unresolved' {
        Resolve-SandboxAgent -CommandLine "$sbxExe run --name no-such-sandbox" -SandboxList $Rows | Should -BeNullOrEmpty
    }

    It 'ignores agent-looking arguments after --' {
        $commandLine = "$sbxExe run --name no-such-sandbox -- codex"
        Resolve-SandboxAgent -CommandLine $commandLine -SandboxList $Rows | Should -BeNullOrEmpty
        Get-SandboxNameCandidates $commandLine | Should -Be @('no-such-sandbox')
    }

    It 'leaves a named sandbox unresolved without an sbx ls result' {
        Resolve-SandboxAgent -CommandLine "$sbxExe run --name doc-store" -SandboxList $null | Should -BeNullOrEmpty
    }

    It 'does not use a kit reference that sbx ls gives as the agent' {
        $rows = @([pscustomobject]@{ name = 'kit-box'; agent = 'ghcr.io/foo/my-agent:latest' })
        Resolve-SandboxAgent -CommandLine "$sbxExe run --name kit-box" -SandboxList $rows | Should -BeNullOrEmpty
    }

    It 'needs no sbx ls lookup for a command line without a name' {
        Test-NeedsSandboxList "$sbxExe run" | Should -BeFalse
    }

    It 'labels <Agent> as <Expected>' -ForEach @(
        @{ Agent = 'claude'; Expected = 'claude-sbx' }
        @{ Agent = 'codex'; Expected = 'codex-sbx' }
        @{ Agent = 'docker-agent'; Expected = 'docker-agent-sbx' }
        @{ Agent = $null; Expected = 'sbx' }
        @{ Agent = './my-kit'; Expected = 'sbx' }
        @{ Agent = 'ghcr.io/foo/my-agent:latest'; Expected = 'sbx' }
    ) {
        Get-AgentLabel $Agent | Should -Be $Expected
    }

    It 'returns the quoted executable path of a command line' {
        Get-SbxExecutable "`"$sbxExe`" run codex" | Should -Be $sbxExe
    }
}

Describe 'Invoke-Sbx and sbx ls (any-agent 3.1)' {
    BeforeEach { $script:State = New-TestState }

    It 'returns a non-zero exit code and stderr without throwing' {
        $result = Invoke-Sbx -Executable (Get-Command pwsh).Source -Arguments @('-NoProfile', '-Command', '[Console]::Error.WriteLine(''boom''); exit 3')
        $result.ExitCode | Should -Be 3
        $result.ErrorText | Should -Match 'boom'
    }

    It 'kills a call that passes the timeout and returns -1' {
        $elapsed = Measure-Command {
            $script:Result = Invoke-Sbx -Executable (Get-Command pwsh).Source -Arguments @('-NoProfile', '-Command', 'Start-Sleep 30') -TimeoutMilliseconds 1500
        }
        $Result.ExitCode | Should -Be -1
        $Result.ErrorText | Should -Match 'timed out'
        $elapsed.TotalSeconds | Should -BeLessThan 15
    }

    It 'falls back to sbx on PATH for a missing executable and never throws' {
        { Invoke-Sbx -Executable (Join-Path $TestDrive 'no-such-sbx.exe') -Arguments @('--help') -TimeoutMilliseconds 1000 } | Should -Not -Throw
    }

    It 'resolves the agent from a successful mocked sbx ls' {
        Mock Invoke-Sbx { New-HerdrResult $script:SbxLsJson }
        $rows = Get-SandboxList -State $State -Executable $sbxExe
        Resolve-SandboxAgent -CommandLine $SbxRun -SandboxList $rows | Should -Be 'claude'
        Should -Invoke Invoke-Sbx -ParameterFilter { $Executable -eq $sbxExe -and ($Arguments -join ' ') -eq 'ls --json' } -Times 1 -Exactly
    }

    It 'leaves the agent unresolved and logs on <Case>' -ForEach @(
        @{ Case = 'a non-zero exit'; Result = @{ ExitCode = 1; Output = ''; ErrorText = 'daemon not running' }; Log = 'sbx ls exit 1: daemon not running' }
        @{ Case = 'invalid JSON'; Result = @{ ExitCode = 0; Output = '[{"name":'; ErrorText = '' }; Log = 'sbx ls invalid JSON' }
        @{ Case = 'a timeout'; Result = @{ ExitCode = -1; Output = ''; ErrorText = 'timed out after 5000 ms' }; Log = 'timed out' }
    ) {
        $script:SbxResult = [pscustomobject]$Result
        Mock Invoke-Sbx { $script:SbxResult }
        $rows = Get-SandboxList -State $State -Executable $sbxExe
        Resolve-SandboxAgent -CommandLine $SbxRun -SandboxList $rows | Should -BeNullOrEmpty
        Get-AgentLabel (Resolve-SandboxAgent -CommandLine $SbxRun -SandboxList $rows) | Should -Be 'sbx'
        Get-Content $State.LogFile -Raw | Should -Match ([regex]::Escape($Log))
    }
}

Describe 'Discovery resolves agents (any-agent 3.2)' {
    BeforeEach {
        $script:State = New-TestState
        $script:Table = @(
            New-Proc 100 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
            New-Proc 101 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
            New-Proc 102 1 'pwsh.exe' 'pwsh' '2026-01-01T09:00:00'
            New-Proc 200 100 'sbx.exe' "`"$sbxExe`" run codex"
            New-Proc 201 101 'sbx.exe' "`"$sbxExe`" run --name doc-store"
            New-Proc 202 102 'sbx.exe' "`"$sbxExe`" run ./my-kit"
        )
        Mock Get-ProcessTable { $script:Table }
        Mock Invoke-Sbx { New-HerdrResult $script:SbxLsJson }
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } {
            New-HerdrResult '{"result":{"panes":[{"pane_id":"w1:p1"},{"pane_id":"w1:p2"},{"pane_id":"w1:p3"}]}}'
        }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } {
            $shell = @{ 'w1:p1' = 100; 'w1:p2' = 101; 'w1:p3' = 102 }[$Arguments[3]]
            New-HerdrResult "{`"result`":{`"process_info`":{`"shell_pid`":$shell}}}"
        }
    }

    It 'does not call sbx ls for sbx run codex' {
        $script:Table = @($Table[0], $Table[3])
        Update-Discovery -State $State | Should -BeTrue
        Should -Invoke Invoke-Sbx -Times 0 -Exactly
        $State.Tracked['w1:p1'].Agent | Should -Be 'codex'
        $State.Tracked['w1:p1'].Label | Should -Be 'codex-sbx'
    }

    It 'calls sbx ls once for two panes that both need it and stores each agent and label' {
        Update-Discovery -State $State | Should -BeTrue
        Should -Invoke Invoke-Sbx -Times 1 -Exactly
        Should -Invoke Invoke-Sbx -ParameterFilter { $Executable -eq $sbxExe } -Times 1 -Exactly
        $State.Tracked['w1:p1'].Agent | Should -Be 'codex'
        $State.Tracked['w1:p1'].Label | Should -Be 'codex-sbx'
        $State.Tracked['w1:p2'].Agent | Should -Be 'claude'
        $State.Tracked['w1:p2'].Label | Should -Be 'claude-sbx'
        $State.Tracked['w1:p3'].Agent | Should -BeNullOrEmpty
        $State.Tracked['w1:p3'].Label | Should -Be 'sbx'
    }

    It 'stores sbx and no agent for a named sandbox when sbx ls fails' {
        Mock Invoke-Sbx { New-HerdrResult -ExitCode 1 -ErrorText 'daemon not running' }
        $script:Table = @($Table[1], $Table[4])
        Update-Discovery -State $State | Should -BeTrue
        $State.Tracked['w1:p2'].Agent | Should -BeNullOrEmpty
        $State.Tracked['w1:p2'].Label | Should -Be 'sbx'
        Get-Content $State.LogFile -Raw | Should -Match 'daemon not running'
    }
}

Describe 'Status per agent (any-agent 3.3)' {
    BeforeEach {
        $script:State = New-TestState
        $State.LastPidKey = '200'
        $script:Screen = 'screen 0'
        Mock Get-SbxPids { @(200) }
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } { New-HerdrResult $script:Screen }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult '{"state":"working","skip_state_update":false}' }
    }

    It 'classifies a Codex pane with Codex rules and reports it as codex-sbx' {
        $State.Tracked['w1:p1'] = New-Record 'w1:p1' 200 -Agent 'codex' -Label 'codex-sbx'
        Invoke-Tick -State $State
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq "agent explain --file $($State.ScreenFile) --agent codex --json" } -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane report-agent w1:p1 --source custom:sbx-agent --agent codex-sbx --state working' } -Times 1 -Exactly
    }

    It 'reports an unresolved pane unknown once, without reading or classifying it' {
        $State.Tracked['w1:p1'] = New-Record 'w1:p1' 200 -Agent $null -Label 'sbx'
        foreach ($i in 1..3) { $script:Screen = "screen $i"; Invoke-Tick -State $State }
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'read' } -Times 0 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } -Times 0 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'report-agent' } -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane report-agent w1:p1 --source custom:sbx-agent --agent sbx --state unknown' } -Times 1 -Exactly
    }

    It 'reports a shell-sbx pane unknown once while its screen changes' {
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' } { New-HerdrResult '{"state":"unknown","skip_state_update":false,"fallback_reason":"unknown_agent"}' }
        $State.Tracked['w1:p1'] = New-Record 'w1:p1' 200 -Agent 'shell' -Label 'shell-sbx'
        foreach ($i in 1..3) { $script:Screen = "screen $i"; Invoke-Tick -State $State }
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'explain' -and $Arguments[5] -eq 'shell' } -Times 3 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'report-agent' } -Times 1 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane report-agent w1:p1 --source custom:sbx-agent --agent shell-sbx --state unknown' } -Times 1 -Exactly
    }
}

Describe 'Release and candidates per label (any-agent 3.4)' {
    It 'releases a codex-sbx pane under its label' {
        $state = New-TestState
        $state.Tracked['w1:p1'] = New-Record 'w1:p1' 200 -Agent 'codex' -Label 'codex-sbx'
        Mock Invoke-Herdr { New-HerdrResult }
        Invoke-Release -State $state -PaneId 'w1:p1'
        Should -Invoke Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane release-agent w1:p1 --source custom:sbx-agent --agent codex-sbx' } -Times 1 -Exactly
        $state.Tracked.Count | Should -Be 0
    }

    It 'keeps unlabelled and sbx-labelled panes as candidates and skips agents herdr found itself' {
        $panes = @('{"result":{"panes":[{"pane_id":"a","agent":"claude"},{"pane_id":"b","agent":"codex"},{"pane_id":"c","agent":"claude-sbx"},{"pane_id":"d","agent":"codex-sbx"},{"pane_id":"e","agent":"sbx"},{"pane_id":"f"}]}}' | ConvertFrom-Json).result.panes
        (Select-CandidatePanes -Panes $panes).pane_id | Should -Be @('c', 'd', 'e', 'f')
    }

    It 'checks only candidate panes in discovery' {
        $state = New-TestState
        Mock Invoke-Herdr { New-HerdrResult }
        Mock Invoke-Herdr -ParameterFilter { (Get-Argv $Arguments) -eq 'pane list' } {
            New-HerdrResult '{"result":{"panes":[{"pane_id":"a","agent":"claude"},{"pane_id":"b","agent":"codex"},{"pane_id":"c","agent":"claude-sbx"},{"pane_id":"d","agent":"codex-sbx"},{"pane_id":"e","agent":"sbx"},{"pane_id":"f"}]}}'
        }
        Mock Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } { New-HerdrResult '{"result":{"process_info":{"shell_pid":999}}}' }
        $null = Find-PaneSandboxes -State $state -Processes @() -SandboxCount 1
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' } -Times 4 -Exactly
        Should -Invoke Invoke-Herdr -ParameterFilter { $Arguments[1] -eq 'process-info' -and $Arguments[3] -in @('a', 'b') } -Times 0 -Exactly
    }

    It 'no longer defines a script-wide agent label' {
        Get-Variable -Name AgentLabel -Scope Script -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}
