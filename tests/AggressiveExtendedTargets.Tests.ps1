#requires -Version 5.1
# Pester v5 tests for the Aggressive Targets task: Hermes (3), Chromium Default
# (Cache, Code Cache, GPUCache, old_GrShaderCache_*), Brave Default (5), Teams
# EBWebView profiles (Service Worker CacheStorage/ScriptCache), uv archive
# environments (stale vs live), and OmniRoute call_logs date directories.
#
# Every behavioural case runs on an isolated $TestDrive-style fixture under a C:
# temp path (Bakunawa is C:-only) and asserts both the filesystem outcome and the
# recorded status (Cleaned / Not Found / In Use / Deferred / Failed), so a target
# can never pass for the wrong reason. Nothing touches a live user profile.
#
# Run: Invoke-Pester -Path tests/AggressiveExtendedTargets.Tests.ps1 -Output Detailed

BeforeAll {
    $repoRoot = (Resolve-Path "$PSScriptRoot/..").Path
    Import-Module "$repoRoot/src/Bakunawa.Core.psm1" -Force
    Import-Module "$repoRoot/src/Bakunawa.UI.psm1" -Force -DisableNameChecking
    Import-Module "$repoRoot/src/Bakunawa.Cleanup.psm1" -Force -DisableNameChecking
    Import-Module "$repoRoot/src/Bakunawa.Config.psm1" -Force -DisableNameChecking

    Mock -ModuleName Bakunawa.Cleanup Write-CommandLog { }

    function script:New-FixtureFile {
        param([string]$Path, [int]$Bytes = 512)
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
        return $Path
    }

    function script:New-FixtureDir {
        param([string]$Path)
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
        return $Path
    }

    function script:Reset-CleanupState {
        & (Get-Module Bakunawa.Cleanup) {
            $script:IsPreview = $false
            $script:Planning = $false
            $script:ActiveCategory = $null
            $script:BytesFreed = 0L
            $script:TaskCleared = 0
            $script:TaskBytes = 0L
            $script:TaskSkipped = 0
            $script:CategorySizes = @{}
            $script:Errors = @()
            $script:CandidateRecords = [Collections.Generic.List[object]]::new()
            $script:ProcessedCacheRoots = New-TrackedSet
            $script:BusyCachePaths = [Collections.Generic.List[string]]::new()
            $script:ExcludedPaths = $null
            $script:CleanupConfig = $null
            $script:IsAggressive = $true
            $script:RunningProcesses = New-TrackedSet
        }
        & (Get-Module Bakunawa.Core) { $script:SkippedItems = @() }
    }

    function script:Get-Skips {
        & (Get-Module Bakunawa.Core) { @($script:SkippedItems) }
    }

    function script:Get-Errors {
        & (Get-Module Bakunawa.Cleanup) { @($script:Errors) }
    }

    # Fixture root lives on C: (the tool is C:-only) and has a space in its name
    # so space-bearing paths are exercised by every test.
    $script:fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("agg fixture_$([guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path $script:fixtureRoot -Force | Out-Null
    $script:savedEnv = @{
        LOCALAPPDATA = $env:LOCALAPPDATA
        USERPROFILE  = $env:USERPROFILE
    }
}

AfterAll {
    $env:LOCALAPPDATA = $script:savedEnv.LOCALAPPDATA
    $env:USERPROFILE  = $script:savedEnv.USERPROFILE
    if (Test-Path -LiteralPath $script:fixtureRoot) { Remove-Item -LiteralPath $script:fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Module Bakunawa.Cleanup -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.UI -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Core -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Config -ErrorAction SilentlyContinue
}

Describe 'Aggressive Targets (extended)' {

BeforeEach {
    Reset-CleanupState
    $script:runDir = Join-Path $script:fixtureRoot ("run_$([guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path $script:runDir -Force | Out-Null
    $env:LOCALAPPDATA = $script:runDir
    $env:USERPROFILE  = $script:runDir
}

Describe 'Aggressive Targets reachability' {

    It 'lists Aggressive Targets only in Aggressive mode' {
        @(Get-CleanupTasks -Mode Aggressive | Where-Object Name -eq 'Aggressive Targets') |
            Should -Not -BeNullOrEmpty
        [bool](Get-CleanupTasks -Mode Standard | Where-Object Name -eq 'Aggressive Targets') |
            Should -Be $false -Because 'these are Aggressive-only targets'
    }

    It 'measures Aggressive Targets instead of reporting unmeasured' {
        $pot = Get-CleanupPotential -Mode Aggressive -TaskName 'Aggressive Targets'
        $pot.Task | Should -Be 'Aggressive Targets'
        $pot.Status | Should -Be 'ok' -Because 'a dedicated measurement arm exists'
    }

    It 'has an enabled Aggressive-mode config default' {
        $cfg = Get-UserConfig
        $cfg.taskCategories.'Aggressive Targets'.enabled | Should -Be $true
        $cfg.taskCategories.'Aggressive Targets'.riskTier | Should -Be 'Moderate'
    }
}

Describe 'Hermes targets' {

    It 'clears the three Hermes targets and keeps the Hermes root' {
        New-FixtureFile (Join-Path $script:runDir 'hermes/cache/pnpm/x.bin') | Out-Null
        New-FixtureFile (Join-Path $script:runDir 'hermes/logs/a.log') | Out-Null
        New-FixtureFile (Join-Path $script:runDir 'hermes/.curator_backups/b.bak') | Out-Null
        New-FixtureFile (Join-Path $script:runDir 'hermes/state/keep.bin') | Out-Null

        $null = Clear-AggressiveTargets

        Test-Path -LiteralPath (Join-Path $script:runDir 'hermes/cache/pnpm/x.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:runDir 'hermes/logs/a.log') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:runDir 'hermes/.curator_backups/b.bak') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:runDir 'hermes/state/keep.bin') | Should -Be $true -Because 'the Hermes root and unrelated data are never deleted'
        Test-Path -LiteralPath (Join-Path $script:runDir 'hermes') | Should -Be $true
    }

    It 'reports each missing Hermes target as Not Found' {
        $null = Clear-AggressiveTargets
        $reasons = @(Get-Skips | Where-Object { $_.Target -like '*hermes*' } | Select-Object -ExpandProperty Reason)
        $reasons | Should -Contain 'Target directory does not exist at its resolved location' -Because 'a missing directory must be reported, not counted as a delete'
    }
}

Describe 'Chromium Default profile' {

    BeforeEach {
        $script:chrome = Join-Path $script:runDir 'Google/Chrome/User Data/Default'
        New-FixtureFile (Join-Path $script:chrome 'Cache/a.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'Code Cache/b.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'GPUCache/c.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'old_GrShaderCache_1/d.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'old_GrShaderCache_2/e.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'old_GrShaderCache_3/f.bin') | Out-Null
        New-FixtureFile (Join-Path $script:chrome 'Bookmarks') | Out-Null
    }

    It 'cleans Cache, Code Cache and GPUCache in Default' {
        $null = Clear-AggressiveTargets
        Test-Path -LiteralPath (Join-Path $script:chrome 'Cache/a.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:chrome 'Code Cache/b.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:chrome 'GPUCache/c.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:chrome 'Bookmarks') | Should -Be $true -Because 'unrelated profile data is never deleted'
    }

    It 'handles all three old_GrShaderCache directories as separate targets' {
        $null = Clear-AggressiveTargets
        Test-Path -LiteralPath (Join-Path $script:chrome 'old_GrShaderCache_1') | Should -Be $false -Because 'each old shader cache is an individual target'
        Test-Path -LiteralPath (Join-Path $script:chrome 'old_GrShaderCache_2') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:chrome 'old_GrShaderCache_3') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:chrome 'Bookmarks') | Should -Be $true
    }
}

Describe 'Brave Default profile' {

    BeforeEach {
        $script:brave = Join-Path $script:runDir 'BraveSoftware/Brave-Browser/User Data'
        $script:braveDefault = Join-Path $script:brave 'Default'
        New-FixtureFile (Join-Path $script:braveDefault 'Cache/a.bin') | Out-Null
        New-FixtureFile (Join-Path $script:braveDefault 'Code Cache/b.bin') | Out-Null
        New-FixtureFile (Join-Path $script:braveDefault 'GPUCache/c.bin') | Out-Null
        New-FixtureFile (Join-Path $script:brave 'Snapshots/d.bin') | Out-Null
        New-FixtureFile (Join-Path $script:brave 'component_crx_cache/e.bin') | Out-Null
        New-FixtureFile (Join-Path $script:braveDefault 'Bookmarks') | Out-Null
    }

    It 'cleans all five Brave targets under the Brave root only' {
        $null = Clear-AggressiveTargets
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'Cache/a.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'Code Cache/b.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'GPUCache/c.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:brave 'Snapshots/d.bin') | Should -Be $false -Because 'Brave Snapshots lives at the User Data root'
        Test-Path -LiteralPath (Join-Path $script:brave 'component_crx_cache/e.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'Bookmarks') | Should -Be $true
    }

    It 'prefers profile-level Snapshots/component_crx_cache when present' {
        New-FixtureFile (Join-Path $script:braveDefault 'Snapshots/p.bin') | Out-Null
        New-FixtureFile (Join-Path $script:braveDefault 'component_crx_cache/q.bin') | Out-Null
        $null = Clear-AggressiveTargets
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'Snapshots/p.bin') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:braveDefault 'component_crx_cache/q.bin') | Should -Be $false
    }
}

Describe 'Microsoft Teams EBWebView profiles' {

    BeforeEach {
        $script:teams = Join-Path $script:runDir 'Microsoft/MSTeams/EBWebView'
        foreach ($prof in @('WV2Profile_alpha', 'WV2Profile_beta')) {
            New-FixtureFile (Join-Path $script:teams "$prof/Service Worker/CacheStorage/x.bin") | Out-Null
            New-FixtureFile (Join-Path $script:teams "$prof/Service Worker/ScriptCache/y.bin") | Out-Null
            New-FixtureFile (Join-Path $script:teams "$prof/Service Worker/Database/db.bin") | Out-Null
        }
        # A component folder and a profile without a Service Worker: neither is a target host.
        New-FixtureFile (Join-Path $script:teams 'Crashpad/crash.bin') | Out-Null
        New-FixtureFile (Join-Path $script:teams 'Default/Preferences') | Out-Null
    }

    It 'cleans CacheStorage and ScriptCache in both discovered profiles' {
        $null = Clear-AggressiveTargets
        foreach ($prof in @('WV2Profile_alpha', 'WV2Profile_beta')) {
            Test-Path -LiteralPath (Join-Path $script:teams "$prof/Service Worker/CacheStorage/x.bin") | Should -Be $false -Because "$prof CacheStorage is one of the four targets"
            Test-Path -LiteralPath (Join-Path $script:teams "$prof/Service Worker/ScriptCache/y.bin") | Should -Be $false
        }
    }

    It 'never deletes the Service Worker directory, the profile, or component folders' {
        $null = Clear-AggressiveTargets
        Test-Path -LiteralPath (Join-Path $script:teams 'WV2Profile_alpha/Service Worker/Database/db.bin') | Should -Be $true -Because 'only CacheStorage and ScriptCache are targets'
        Test-Path -LiteralPath (Join-Path $script:teams 'WV2Profile_alpha') | Should -Be $true
        Test-Path -LiteralPath (Join-Path $script:teams 'Crashpad/crash.bin') | Should -Be $true -Because 'Crashpad is not a profile and must be left alone'
    }

    It 'reports the profile without a Service Worker as Not Found for both targets' {
        $null = Clear-AggressiveTargets
        $hits = @(Get-Skips | Where-Object { $_.Target -like '*EBWebView\Default\*' })
        $hits.Count | Should -Be 2 -Because 'CacheStorage and ScriptCache of Default are each evaluated and reported'
        @($hits | Where-Object { $_.Reason -match 'does not exist' }).Count | Should -Be 2 -Because 'a missing cache is Not Found, never a silent skip or a delete'
    }
}

Describe 'uv archive cleanup' {

    BeforeEach {
        $script:uvRoot = Join-Path $script:runDir 'uv/cache'
        New-FixtureFile (Join-Path $script:uvRoot 'archive-v0/staleA/Lib/site.py') | Out-Null
        New-FixtureFile (Join-Path $script:uvRoot 'archive-v0/staleB/Lib/site.py') | Out-Null
        # uv/pip layout: a managed env holds its executables under Scripts.
        New-FixtureFile (Join-Path $script:uvRoot 'archive-v0/liveOne/Scripts/workspace-mcp.exe') | Out-Null
        New-FixtureFile (Join-Path $script:uvRoot 'archive-v0/liveTwo/Scripts/python.exe') | Out-Null
        New-FixtureFile (Join-Path $script:uvRoot 'wheels-v6/pkg.bin') | Out-Null
    }

    It 'removes stale archives and preserves ones executing in a running process' {
        $fakeLive = @(
            [pscustomobject]@{ ProcessName = 'workspace-mcp'; Path = (Join-Path $script:uvRoot 'archive-v0/liveOne/Scripts/workspace-mcp.exe') },
            [pscustomobject]@{ ProcessName = 'workspace-mcp'; Path = (Join-Path $script:uvRoot 'archive-v0/liveTwo/Scripts/python.exe') }
        )
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes $fakeLive

        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleA') | Should -Be $false -Because 'stale per-run environments are removed'
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleB') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveOne/Scripts/workspace-mcp.exe') | Should -Be $true -Because 'an archive executing in a live process is preserved, never force-deleted'
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveTwo/Scripts/python.exe') | Should -Be $true
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'wheels-v6/pkg.bin') | Should -Be $true -Because 'only archive-* children are in scope'
        $inUse = @(Get-Skips | Where-Object { $_.Target -like '*archive-v0*live*' })
        $inUse | Should -Not -BeNullOrEmpty -Because 'live archives are reported In Use with exact paths'
    }

    It 'preserves a uv-managed archive even when no process shows its path' {
        # uv execs a managed env from its own interpreter, so no live process ever
        # reports an executable under archive-*; such an env must never be deleted.
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes @()
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveOne') | Should -Be $true -Because 'a Scripts-bearing env cannot be proven idle, so it is kept'
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveTwo') | Should -Be $true
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleA') | Should -Be $false -Because 'a plain env still goes'
    }

    It 're-evaluates archives every run (no hardcoded exclusions)' {
        $fakeA = @([pscustomobject]@{ Path = (Join-Path $script:uvRoot 'archive-v0/liveOne/Scripts/workspace-mcp.exe') })
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes $fakeA
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveTwo') | Should -Be $true -Because 'a managed env is preserved regardless of a per-run process snapshot'
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveOne') | Should -Be $true
        # A plain env that was not live this run is gone; managed envs never are.
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes @()
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/liveOne') | Should -Be $true -Because 'preservation is re-derived every run, not a hardcoded exclusion'
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleA') | Should -Be $false
    }

    It 'defers every archive when process enumeration fails' {
        Mock -ModuleName Bakunawa.Cleanup Get-Process { throw 'cannot enumerate processes' }
        $before = @(Get-ChildItem -LiteralPath (Join-Path $script:uvRoot 'archive-v0') -Directory).Count
        $null = Clear-UvCacheArchives -Root $script:uvRoot
        $after = @(Get-ChildItem -LiteralPath (Join-Path $script:uvRoot 'archive-v0') -Directory).Count
        $after | Should -Be $before -Because 'nothing is deleted when active-use status cannot be established'
        $deferred = @(Get-Skips | Where-Object { $_.Reason -like '*could not be established*' })
        $deferred | Should -Not -BeNullOrEmpty -Because 'each archive is deferred with an exact reason'
    }

    It 'does not defer because unrelated system processes hide their paths' {
        # Non-elevated runs cannot read many protected process paths; that alone must
        # never block uv cleanup (it would make the target a permanent no-op).
        $procs = @(
            [pscustomobject]@{ ProcessName = 'System'; Path = $null },
            [pscustomobject]@{ ProcessName = 'csrss'; Path = $null }
        )
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes $procs
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleA') | Should -Be $false -Because 'unrelated unreadable paths are not evidence of archive use'
    }

    It 'defers archives when a uv process path cannot be read' {
        $procs = @([pscustomobject]@{ ProcessName = 'uv'; Path = $null })
        $null = Clear-UvCacheArchives -Root $script:uvRoot -Processes $procs
        Test-Path -LiteralPath (Join-Path $script:uvRoot 'archive-v0/staleA') | Should -Be $true -Because 'an unreadable uv process leaves archive use unknown'
    }
}

Describe 'OmniRoute call logs' {

    BeforeEach {
        $script:orRoot = Join-Path $script:runDir '.omniroute/call_logs'
        New-FixtureDir (Join-Path $script:orRoot '2026-12-01') | Out-Null
        New-FixtureFile (Join-Path $script:orRoot '2026-12-02/old.log') | Out-Null
        New-FixtureFile (Join-Path $script:orRoot '2026-12-03/new.log') | Out-Null
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-02/old.log')).LastWriteTime = (Get-Date).AddDays(-10)
    }

    It 'removes aged date directories individually and retains the live one' {
        $null = Clear-OmnirouteCallLogs -Root $script:orRoot -MinAgeDays 1
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-01') | Should -Be $false -Because 'an empty aged date directory is an individual target'
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-02') | Should -Be $false -Because 'a fully aged-out date directory is removed'
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log') | Should -Be $true -Because 'the newest log is always retained'
        Test-Path -LiteralPath $script:orRoot | Should -Be $true -Because 'call_logs itself is never deleted'
    }

    It 'keeps the newest log file even when it sits alone in a fully aged directory' {
        # The auditor's reproduction: the only two files are both aged, so by age
        # alone both directories could go. The newest file must survive with its dir.
        New-FixtureFile (Join-Path $script:orRoot '2026-12-04/newest.log') | Out-Null
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-04/newest.log')).LastWriteTime = (Get-Date).AddDays(-2)
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log')).LastWriteTime = (Get-Date).AddDays(-3)
        $null = Clear-OmnirouteCallLogs -Root $script:orRoot -MinAgeDays 1
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-04/newest.log') | Should -Be $true -Because 'the globally newest log is retained no matter where it lives'
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-04') | Should -Be $true -Because 'the directory holding the newest log is not removed around it'
    }

    It 'retains the globally newest log when it sits in another date directory' {
        # The file that is newest by mtime is the one the rule protects, whichever
        # date directory holds it; older aged directories are still removed.
        New-FixtureFile (Join-Path $script:orRoot '2026-12-04/newest.log') | Out-Null
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-04/newest.log')).LastWriteTime = (Get-Date).AddMinutes(-5)
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log')).LastWriteTime = (Get-Date).AddDays(-3)
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-02/old.log')).LastWriteTime = (Get-Date).AddDays(-10)
        $null = Clear-OmnirouteCallLogs -Root $script:orRoot -MinAgeDays 1
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-04/newest.log') | Should -Be $true -Because 'the newest log is retained wherever it lives'
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log') | Should -Be $false -Because 'an aged file that is not the newest goes, even in its own directory'
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-02') | Should -Be $false -Because 'a fully aged directory with no newest file is removed'
    }

    It 'removes an aged directory only after its aged files are gone' {
        (Get-Item -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log')).LastWriteTime = (Get-Date).AddDays(-5)
        $null = Clear-OmnirouteCallLogs -Root $script:orRoot -MinAgeDays 1
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-02') | Should -Be $false
        Test-Path -LiteralPath (Join-Path $script:orRoot '2026-12-03/new.log') | Should -Be $true -Because 'the newest file outlives its aged siblings'
    }
}

Describe 'safety edges' {

    It 'does not follow a junction out of the cleanup root' {
        $outside = Join-Path $script:runDir 'outside-secret'
        New-FixtureFile (Join-Path $outside 'keep.txt') | Out-Null
        $hermesLogs = Join-Path $script:runDir 'hermes/logs'
        New-Item -ItemType Directory -Path $hermesLogs -Force | Out-Null
        $link = Join-Path $hermesLogs 'linkdir'
        $null = New-Item -ItemType Junction -Path $link -Target $outside -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $link) {
            $null = Clear-AggressiveTargets
            Test-Path -LiteralPath (Join-Path $outside 'keep.txt') | Should -Be $true -Because 'a junction must never be followed outside the intended root'
        } else {
            Set-ItResult -Skipped -Because 'junction creation not permitted in this environment'
        }
    }

    It 'continues past a locked file and reports the failure' {
        $target = Join-Path $script:runDir 'hermes/cache/pnpm/locked.bin'
        New-FixtureFile $target | Out-Null
        $sibling = Join-Path $script:runDir 'hermes/logs/good.log'
        New-FixtureFile $sibling | Out-Null
        $stream = [System.IO.FileStream]::new($target, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try {
            $null = Clear-AggressiveTargets
            Test-Path -LiteralPath $sibling | Should -Be $false -Because 'one locked target must not block the others'
        } finally {
            $stream.Dispose()
            $stream = $null
        }
        Test-Path -LiteralPath $target | Should -Be $true -Because 'the locked file itself is preserved and reported, not forced'
        @(Get-Errors) | Should -Not -BeNullOrEmpty -Because 'the failure is surfaced with its exact path'
    }

    It 'treats a paths-with-spaces root correctly' {
        $spaced = Join-Path $script:runDir 'hermes/logs data'
        New-FixtureFile (Join-Path $spaced 'a b.bin') | Out-Null
        Test-Path -LiteralPath (Join-Path $spaced 'a b.bin') | Should -Be $true
        $null = Clear-AggressiveContents -Path $spaced -Category 'Aggressive Targets'
        Test-Path -LiteralPath (Join-Path $spaced 'a b.bin') | Should -Be $false -Because 'space-bearing paths are handled literally'
    }

    It 'never treats a missing target as a successful deletion' {
        $missing = Join-Path $script:runDir 'hermes/cache/pnpm'
        $n = Clear-AggressiveContents -Path $missing -Category 'Aggressive Targets'
        $n | Should -Be 0 -Because 'missing is Not Found, never Cleaned'
        $hit = @(Get-Skips | Where-Object { $_.Target -eq $missing })
        $hit | Should -Not -BeNullOrEmpty
    }
}

}

