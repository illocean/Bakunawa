#requires -Version 5.1
# Pester v5 regression tests for yesterday's audit fixes (F-H1..F-M13a).
# Every fixture lives under a C: temp root (Bakunawa is C:-only; $TestDrive and
# GetTempPath() may both be off-C: on this machine), so nothing here touches a
# live profile and nothing is deleted outside its own fixture tree.
#
# Run: Invoke-Pester -Path tests/AuditFixes.Tests.ps1 -Output Detailed

BeforeAll {
    $repoRoot = (Resolve-Path "$PSScriptRoot/..").Path
    Import-Module "$repoRoot/src/Bakunawa.Core.psm1" -Force
    Import-Module "$repoRoot/src/Bakunawa.UI.psm1" -Force -DisableNameChecking
    Import-Module "$repoRoot/src/Bakunawa.Cleanup.psm1" -Force -DisableNameChecking
    Import-Module "$repoRoot/src/Bakunawa.Config.psm1" -Force -DisableNameChecking

    Mock -ModuleName Bakunawa.Cleanup Write-CommandLog { }

    function script:New-FixtureFile {
        param([string]$Path, [int]$Bytes = 512, [int]$AgeDays = 0)
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
        if ($AgeDays -gt 0) { (Get-Item -LiteralPath $Path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-$AgeDays) }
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
            $script:PendingActions = @()
            $script:DefinitionPaths = [System.Collections.Generic.List[object]]::new()
            $script:OrphanRulePaths = @{}
            $script:OrphanCache = $null
            $script:RunningProcesses = New-TrackedSet
        }
        # Exclusion cache lives in Core scope; force re-resolution under the
        # fixture USERPROFILE so Downloads scoping sees the fixture root.
        & (Get-Module Bakunawa.Core) { $script:ExcludedPaths = $null; $script:ExcludedPathsResolvedAt = $null; $script:SkippedItems = @() }
        & (Get-Module Bakunawa.Cleanup) { $script:ExcludedPaths = $null }
    }

    # Fixture root on C: but OUTSIDE C:\Windows - Get-ScanExclusions always
    # protects the whole Windows tree, which would (correctly) refuse these.
    $script:fixtureRoot = "C:\Temp\bakunawa-audit-fixture_$([guid]::NewGuid().ToString('N'))"
    if (-not (Test-Path -LiteralPath $script:fixtureRoot)) { New-Item -ItemType Directory -Path $script:fixtureRoot -Force | Out-Null }
    $script:savedEnv = @{
        USERPROFILE    = $env:USERPROFILE
        LOCALAPPDATA   = $env:LOCALAPPDATA
        APPDATA        = $env:APPDATA
    }
}

AfterAll {
    $env:USERPROFILE  = $script:savedEnv.USERPROFILE
    $env:LOCALAPPDATA = $script:savedEnv.LOCALAPPDATA
    $env:APPDATA      = $script:savedEnv.APPDATA
    if (Test-Path -LiteralPath $script:fixtureRoot) { Remove-Item -LiteralPath $script:fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Module Bakunawa.Cleanup -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.UI -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Config -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Core -ErrorAction SilentlyContinue
}

Describe 'Audit fixes' {

BeforeEach {
    Reset-CleanupState
    $script:runDir = Join-Path $script:fixtureRoot ("run_$([guid]::NewGuid().ToString('N'))")
    New-Item -ItemType Directory -Path $script:runDir -Force | Out-Null
    $env:USERPROFILE  = $script:runDir
    $env:LOCALAPPDATA = $script:runDir
    $env:APPDATA      = $script:runDir
}

# ---------------------------------------------------------------- F-H4 ------
Describe 'F-H4 protected extensions at the deletion choke point' {

    It 'refuses a single protected-extension file target' {
        $config = New-FixtureFile "$script:runDir/cache/config.json" 256
        { InModuleScope Bakunawa.Cleanup -Parameters @{ p = $config } { param($p) Remove-ItemSafely -Path $p -Reason 'Test' } } |
            Should -Throw '*Protected file extension*'
        Test-Path -LiteralPath $config | Should -BeTrue
    }

    It 'contents-mode clear leaves the protected file and removes the sibling cache file' {
        $config = New-FixtureFile "$script:runDir/cache/config.json" 256
        $cache  = New-FixtureFile "$script:runDir/cache/data.bin" 1024
        $root   = "$script:runDir/cache"
        $result = Measure-AndClear -Path $root -Category 'Test'
        $result | Should -BeTrue -Because 'the sibling cache file was processed'
        Test-Path -LiteralPath $config | Should -BeTrue
        Test-Path -LiteralPath $cache  | Should -BeFalse
    }

    It 'refuses a directory containing a nested protected-extension file' {
        $nested = New-FixtureFile "$script:runDir/target/sub/settings.env" 128
        $sibling = New-FixtureFile "$script:runDir/target/cache.bin" 512
        $target  = "$script:runDir/target"
        { InModuleScope Bakunawa.Cleanup -ArgumentList $target { param($p) Remove-ItemSafely -Path $p -Reason 'Test' } } |
            Should -Throw '*Protected file extension*'
        Test-Path -LiteralPath $nested  | Should -BeTrue
        Test-Path -LiteralPath $sibling | Should -BeTrue
    }

    It 'deletes an ordinary cache file and returns its measured bytes' {
        $file = New-FixtureFile "$script:runDir/cache/data.bin" 1024
        $freed = InModuleScope Bakunawa.Cleanup -ArgumentList @($file) { param($p) Remove-ItemSafely -Path $p -Reason 'Test' }
        $freed | Should -Be 1024
        Test-Path -LiteralPath $file | Should -BeFalse
    }
}

# ---------------------------------------------------------------- F-H3 ------
Describe 'F-H3 reviewed-orphan preview validates every target' {

    BeforeEach {
        Mock -ModuleName Bakunawa.Cleanup Test-OrphanEvidence { [pscustomobject]@{ Eligible = $true } }
    }

    It 'returns a finding for each of two targets in preview and deletes nothing' {
        $f1 = [IO.Path]::GetFullPath((New-FixtureFile "$script:runDir/a.tmp" 256 90))
        $f2 = [IO.Path]::GetFullPath((New-FixtureFile "$script:runDir/b.tmp" 512 90))
        $m1 = [Bakunawa.Scanner]::Inspect($f1, [string[]]@())
        $m2 = [Bakunawa.Scanner]::Inspect($f2, [string[]]@())
        & (Get-Module Bakunawa.Cleanup) {
            param($p1, $b1, $w1, $c1, $p2, $b2, $w2, $c2)
            $script:OrphanCache = @(
                [pscustomobject]@{ Path = $p1; Size = $b1; LatestWriteUtc = $w1; FileCount = $c1; Category = 'Stale temporary file'; EvidenceRule = 'fixture:verified'; SafeDelete = $true },
                [pscustomobject]@{ Path = $p2; Size = $b2; LatestWriteUtc = $w2; FileCount = $c2; Category = 'Stale temporary file'; EvidenceRule = 'fixture:verified'; SafeDelete = $true }
            )
            # Hashtables here are case-insensitive; the production code keys the
            # lookup by the trimmed full path (Discovery initializes
            # $script:OrphanRulePaths via Initialize-... state init).
            if (-not $script:OrphanRulePaths) { $script:OrphanRulePaths = @{} }
            $script:OrphanRulePaths[$p1.TrimEnd('\')] = [pscustomobject]@{ Name = 'Fixture' }
            $script:OrphanRulePaths[$p2.TrimEnd('\')] = [pscustomobject]@{ Name = 'Fixture' }
            $script:DefinitionPaths = [System.Collections.Generic.List[object]]::new()
        } $f1 $m1.Bytes $m1.LatestWriteUtc $m1.Files $f2 $m2.Bytes $m2.LatestWriteUtc $m2.Files
        $out = @(Clear-ReviewedOrphans -Path @($f1, $f2) -Preview)
        $out.Count | Should -Be 2 -Because 'preview must continue past the first target, not return early'
        Test-Path -LiteralPath $f1 | Should -BeTrue
        Test-Path -LiteralPath $f2 | Should -BeTrue
    }

    It 'still throws when the second target changed since scan (loop reached it)' {
        $f1 = [IO.Path]::GetFullPath((New-FixtureFile "$script:runDir/a.tmp" 256 90))
        $f2 = [IO.Path]::GetFullPath((New-FixtureFile "$script:runDir/b.tmp" 512 90))
        $m1 = [Bakunawa.Scanner]::Inspect($f1, [string[]]@())
        $m2 = [Bakunawa.Scanner]::Inspect($f2, [string[]]@())
        & (Get-Module Bakunawa.Cleanup) {
            param($p1, $b1, $w1, $c1, $p2, $b2, $w2, $c2)
            $script:OrphanCache = @(
                [pscustomobject]@{ Path = $p1; Size = $b1; LatestWriteUtc = $w1; FileCount = $c1; Category = 'Stale temporary file'; EvidenceRule = 'fixture:verified'; SafeDelete = $true },
                [pscustomobject]@{ Path = $p2; Size = $b2; LatestWriteUtc = $w2; FileCount = $c2; Category = 'Stale temporary file'; EvidenceRule = 'fixture:verified'; SafeDelete = $true }
            )
            if (-not $script:OrphanRulePaths) { $script:OrphanRulePaths = @{} }
            $script:OrphanRulePaths[$p1.TrimEnd('\')] = [pscustomobject]@{ Name = 'Fixture' }
            $script:OrphanRulePaths[$p2.TrimEnd('\')] = [pscustomobject]@{ Name = 'Fixture' }
            $script:DefinitionPaths = [System.Collections.Generic.List[object]]::new()
        } $f1 $m1.Bytes $m1.LatestWriteUtc $m1.Files $f2 $m2.Bytes $m2.LatestWriteUtc $m2.Files
        [IO.File]::AppendAllText($f2, 'grown')
        { Clear-ReviewedOrphans -Path @($f1, $f2) -Preview } | Should -Throw '*Changed since scan*'
        Test-Path -LiteralPath $f1 | Should -BeTrue
        Test-Path -LiteralPath $f2 | Should -BeTrue
    }
}

# ---------------------------------------------------------------- F-H1 ------
Describe 'F-H1 candidate record carries its exclusion scope' {

    It 'records the scoped exclusions at planning and deletes through them at execution' {
        $installer = [IO.Path]::GetFullPath((New-FixtureFile "$script:runDir/Downloads/Setup-1.0.exe" 2048 40))

        # Planning pass (as Invoke-CleanupRun would): record the candidate.
        & (Get-Module Bakunawa.Cleanup) {
            $script:Planning = $true
            $script:IsPreview = $true
            $script:ActiveCategory = 'Package Maintenance'
        }
        $null = Clear-DownloadsMaintenance
        $record = & (Get-Module Bakunawa.Cleanup) {
            param($p)
            @($script:CandidateRecords | Where-Object { $_.Path -eq $p }) | Select-Object -First 1
        } $installer
        $record | Should -Not -BeNullOrEmpty -Because 'planning must record the Downloads candidate'
        $record.Path | Should -Be $installer
        @($record.Exclusions).Count | Should -BeGreaterThan 0 -Because 'the scoped exclusion set must ride the record (F-H1)'
        $downloads = Join-Path $script:runDir 'Downloads'
        $leaked = @($record.Exclusions | Where-Object { $_ -and ([IO.Path]::GetFullPath($_) -eq $downloads) })
        $leaked.Count | Should -Be 0 -Because 'the Downloads exclusion itself must be dropped from the scope'

        # Negative control: core exclusions still refuse the same file.
        { [Bakunawa.Scanner]::Inspect($installer, [string[]]@(Get-CoreExcludedPaths)) } |
            Should -Throw '*Protected*'

        # Execution pass through the recorded scope (mirrors the Invoke loop):
        & (Get-Module Bakunawa.Cleanup) { $script:Planning = $false; $script:IsPreview = $false }
        $scopeExcl = InModuleScope Bakunawa.Cleanup -ArgumentList @($record) { param($r) [string[]]@($r.Exclusions) }
        $current = [Bakunawa.Scanner]::Inspect($installer, $scopeExcl)
        $current.Bytes | Should -Be 2048
        $acted = InModuleScope Bakunawa.Cleanup -ArgumentList @($installer, $scopeExcl) { param($p, $e) Remove-ItemSafely -Path $p -Reason 'Package Maintenance' -Exclusions $e }
        $acted | Should -Be 2048
        Test-Path -LiteralPath $installer | Should -BeFalse -Because 'the aged installer must actually be deleted in a real run'
    }
}

# ---------------------------------------------------------------- F-H2 ------
Describe 'F-H2 recycle bin queued during planning' {

    It 'queues the clear action in planning and does not run it in preview' {
        Mock -ModuleName Bakunawa.Cleanup Clear-RecycleBin { }
        & (Get-Module Bakunawa.Cleanup) {
            $script:Planning = $true
            $script:IsPreview = $true
            $script:PendingActions = @()
        }
        Clear-RecycleBinSafe | Should -BeTrue
        $queued = @(& (Get-Module Bakunawa.Cleanup) { @($script:PendingActions) })
        $queued.Count | Should -Be 1 -Because 'planning must queue the recycle-bin clear for the execution phase'
        Should -Invoke -ModuleName Bakunawa.Cleanup Clear-RecycleBin -Times 0 -Exactly

        # Execution phase: run the queued action only now.
        & (Get-Module Bakunawa.Cleanup) { $script:Planning = $false; $script:IsPreview = $false }
        & $queued[0].Action
        Should -Invoke -ModuleName Bakunawa.Cleanup Clear-RecycleBin -Times 1 -Exactly -ParameterFilter { $DriveLetter -eq 'C' }
    }

    It 'does not clear in a direct preview call' {
        Mock -ModuleName Bakunawa.Cleanup Clear-RecycleBin { }
        & (Get-Module Bakunawa.Cleanup) {
            $script:Planning = $false
            $script:IsPreview = $true
        }
        Clear-RecycleBinSafe | Should -BeTrue
        Should -Invoke -ModuleName Bakunawa.Cleanup Clear-RecycleBin -Times 0 -Exactly
    }
}

# ------------------------------------------------------------- F-M13a/M1 ----
Describe 'F-M13a Initialize-CleanupState resets stale state' {

    It 'clears stale ScanRoots / ExtraExcludePaths on re-init without forcing preview flags' {
        # Post-Invoke state: Invoke-CleanupRun's finally leaves IsPreview=$true,
        # Planning=$false. Initialize-CleanupState must clear stale roots/exclusions
        # but leave those flags to their owner (direct Clear-* callers rely on them).
        & (Get-Module Bakunawa.Cleanup) {
            $script:ScanRoots = @('C:\stale-root')
            $script:ExtraExcludePaths = @('C:\stale-exclude')
            $script:IsPreview = $true
            $script:Planning = $false
        }
        $cfg = Get-DefaultConfig
        Mock -ModuleName Bakunawa.Cleanup Get-AllAppDefinitions { @() }
        Initialize-CleanupState -Config $cfg
        $state = & (Get-Module Bakunawa.Cleanup) {
            [pscustomobject]@{
                ScanRoots           = @($script:ScanRoots)
                ExtraExcludePaths   = @($script:ExtraExcludePaths)
                IsPreview           = $script:IsPreview
                Planning            = $script:Planning
            }
        }
        @($state.ScanRoots) -contains 'C:\stale-root' | Should -BeFalse -Because 'stale roots must not survive re-initialization'
        @($state.ExtraExcludePaths) -contains 'C:\stale-exclude' | Should -BeFalse -Because 'stale exclusions must not survive re-initialization'
        $state.IsPreview | Should -BeTrue
        $state.Planning  | Should -BeFalse
    }
}

} # Describe 'Audit fixes'
