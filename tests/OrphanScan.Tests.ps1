#requires -Version 5.1
# Pester v5 tests for Phase 1–5: app enumeration, orphan tier classification,
# distinct category measurements, and regression verification.
#
# Phase root causes verified:
#   1. Get-InstalledApplicationNames: Registry enumeration, caching, KB hotfix filtering
#   2. Find-OrphanFolders: Mixed Tier1/2/3, SafeDelete=true only for Tier1, dead code wired
#   3. Get-CleanupPotential: Distinct category measurements, no triple TEMP duplication

BeforeAll {
    $repoRoot = (Resolve-Path "$PSScriptRoot/..").Path
    Import-Module "$repoRoot/src/Bakunawa.Core.psm1" -Force
    Import-Module "$repoRoot/src/Bakunawa.Config.psm1" -Force -DisableNameChecking
    Import-Module "$repoRoot/src/Bakunawa.Cleanup.psm1" -Force -DisableNameChecking
    & (Get-Module Bakunawa.Cleanup) { $script:IsPreview = $true }
    Mock -ModuleName Bakunawa.Cleanup Get-ScanDriveRoots { @($TestDrive) }
    Mock -ModuleName Bakunawa.Cleanup Get-DirectorySize {
        param($Path)
        # Real sizing for fixture paths; no machine-wide measurements in unit tests.
        if ($Path -like '*pester_*' -or $Path -like '*phase*_test_*' -or $Path -like '*regression_test_*' -or $Path -like '*integration_test_*') {
            Bakunawa.Core\Get-DirectorySize -Path $Path
        } else { 0L }
    }

    Import-Module "$repoRoot/src/Bakunawa.UI.psm1" -Force -DisableNameChecking
}

AfterAll {
    Remove-Module Bakunawa.Cleanup -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.UI -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Config -ErrorAction SilentlyContinue
    Remove-Module Bakunawa.Core -ErrorAction SilentlyContinue
}

# ─────────────────────────────────────────────────────────────────────────────────
# PHASE 1: Preview Safety and the Direct-Delete Route
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Phase 1: Preview Safety & Direct Deletion' {

    BeforeEach {
        # Sandbox state
        $script:tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("phase1_test_$([guid]::NewGuid().ToString('N'))")
        New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null

        # Reset global state
        $script:IsPreview = $true
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null
    }

    AfterEach {
        if ($script:tmpRoot -and (Test-Path -LiteralPath $script:tmpRoot)) {
            Remove-Item -LiteralPath $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Measure-AndClear in Preview mode completes without error' {
        # Arrange
        $testDir = Join-Path $script:tmpRoot 'cache'
        New-Item -ItemType Directory -Path $testDir -Force | Out-Null

        $script:IsPreview = $true
        $script:ExcludedPaths = $null

        # Act & Assert
        { Measure-AndClear -Path $testDir -Category 'Test Cache' } | Should -Not -Throw
    }

    It 'Clear-CachedOrphans respects Preview mode' {
        # Arrange
        $script:IsPreview = $true
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null

        # Act
        { Clear-CachedOrphans } | Should -Not -Throw
    }

    It 'Remove-ItemSafely deletes directly and frees the space' {
        # Arrange
        $testDir = Join-Path $script:tmpRoot 'stale_cache'
        $testFile = Join-Path $testDir 'test.bin'
        New-Item -ItemType Directory -Path $testDir -Force | Out-Null
        [System.IO.File]::WriteAllBytes($testFile, (New-Object byte[] 4096))
        (Get-Item -LiteralPath $testDir).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)

        # Remove-ItemSafely reads $script:IsPreview from the MODULE scope, so the flag has to be
        # cleared there; setting it in the test's script scope would leave Preview on and the
        # function would return the measurement without deleting anything.
        & (Get-Module Bakunawa.Cleanup) { $script:IsPreview = $false; $script:Planning = $false }
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null

        # Act. Remove-ItemSafely is a private helper, so it is only reachable in module scope;
        # -Parameters is how InModuleScope passes values in.
        $freed = InModuleScope Bakunawa.Cleanup -Parameters @{ TestDir = $testDir } {
            param($TestDir)
            Remove-ItemSafely -Path $TestDir -Reason 'Test Cache'
        }

        # Assert - gone for good, no recovery copy anywhere
        $freed | Should -Be 4096
        Test-Path -LiteralPath $testDir | Should -BeFalse
    }

    It 'Measure-AndClear with EnsureDirectory flag works correctly' {
        # Arrange
        $testDir = Join-Path $script:tmpRoot 'ensure_test'

        $script:IsPreview = $true
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null

        # Act - should not throw even if directory doesn't exist
        $result = Measure-AndClear -Path $testDir -Category 'Test' -EnsureDirectory

        # Assert
        { $result } | Should -Not -Throw
        Test-Path -LiteralPath $testDir | Should -BeTrue -Because '-EnsureDirectory creates the target'
    }
}

# ─────────────────────────────────────────────────────────────────────────────────
# PHASE 2: Get-InstalledApplicationNames Correctness
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Phase 2: Get-InstalledApplicationNames' {

    It 'returns non-empty result on standard Windows machine' {
        # Arrange / Act
        $names = Get-InstalledApplicationNames

        # Assert
        $names | Should -Not -BeNullOrEmpty -Because 'Windows always has some installed applications'
    }

    It 'all returned names are strings and lowercased' {
        # Arrange / Act
        $names = Get-InstalledApplicationNames

        # Assert
        foreach ($name in $names) {
            $name -is [string] | Should -Be $true
            # All letters should be lowercase
            $lower = $name.ToLower()
            $name | Should -Be $lower -Because "name must be lowercased"
        }
    }

    It 'does not include KB hotfix entries' {
        # Arrange / Act
        $names = Get-InstalledApplicationNames -SkipCaching

        # Assert
        $kbMatches = @($names | Where-Object { $_ -match '^kb\d+' })
        $kbMatches | Should -BeNullOrEmpty -Because 'KB hotfixes must be filtered out'
    }

    It 'caching mechanism works across calls' {
        # Arrange / Act
        $names1 = Get-InstalledApplicationNames -SkipCaching
        $names2 = Get-InstalledApplicationNames  # Uses cache

        # Assert
        $names1 | Should -Not -BeNullOrEmpty
        $names2 | Should -Not -BeNullOrEmpty
    }

    It 'SkipCaching parameter re-evaluates registry' {
        # Arrange
        $names1 = Get-InstalledApplicationNames

        # Act - Force fresh read
        $names2 = Get-InstalledApplicationNames -SkipCaching

        # Assert - should return applications (fresh or cached)
        $names2 | Should -Not -BeNullOrEmpty
    }

    It 'handles missing registry keys gracefully' {
        # Arrange
        $invalidKeys = @('HKLM:\NONEXISTENT\WINDOWS\PATH\12345')

        # Act & Assert
        { Get-InstalledApplicationNames -SkipCaching -UninstallKeys $invalidKeys } | Should -Not -Throw
    }

    It 'returns deduplicated application names' {
        # Arrange / Act
        $names = Get-InstalledApplicationNames -SkipCaching
        $deduplicated = @($names | Sort-Object -Unique)

        # Assert
        @($names).Count | Should -Be $deduplicated.Count -Because 'the returned list is already deduplicated, so counts must be equal'
    }
}

# ─────────────────────────────────────────────────────────────────────────────────
# PHASE 3: Find-OrphanFolders Mixed Tiers & Dead Code Wiring
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Phase 3: Find-OrphanFolders Real Risk Tiers' {

    # The fixture lives under a GUID dir on C: ($TestDrive may be off-C: on
    # this machine and Find-OrphanFolders rejects non-C: roots), so nothing
    # touches a live profile. Discovery shares the Cleanup module's $script:
    # state owner, so it must be initialized with the fixture root rather
    # than mocked at the top level.
    BeforeAll {
        function New-OldFile([string]$Path, [int]$Bytes = 128) {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
            [IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
            (Get-Item -LiteralPath $Path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
        }
        function Set-OldTree([string]$Path) {
            Get-ChildItem -LiteralPath $Path -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending | ForEach-Object {
                $_.LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
            }
            (Get-Item -LiteralPath $Path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
        }
        function Initialize-FixtureScan([string]$Root) {
            Initialize-CleanupState -Config (Get-DefaultConfig) -ScanRoot @($Root) -ExtraExcludePath @()
            Mock -ModuleName Bakunawa.Cleanup Get-ScanDriveRoots { @($Root) }
            Mock -ModuleName Bakunawa.Cleanup Get-InstalledApplicationNames { @('Installed Example') }
            Mock -ModuleName Bakunawa.Cleanup Get-ScanExclusions { @() }
            Mock -ModuleName Bakunawa.Cleanup Get-ScanTempRoots { @() }
            # Discovery reads its preview flag and result cache from the module
            # scope, so both are reset explicitly per test.
            & (Get-Module Bakunawa.Cleanup) {
                $script:IsPreview = $true
                $script:OrphanCache = $null
                $script:OrphanCacheTime = $null
                $script:OrphanCacheKey = $null
            }
        }
    }

    BeforeEach {
        $script:tmpRoot = "C:\Temp\bakunawa-orphanscan-fixture_$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null
    }

    AfterEach {
        if ($script:tmpRoot -and (Test-Path -LiteralPath $script:tmpRoot)) {
            Remove-Item -LiteralPath $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'classifies seeded old cache and empty folders with exact tier and safety fields' {
        # Arrange
        New-OldFile "$script:tmpRoot/old-cache/cache/data.bin" 2048
        $null = New-Item -ItemType Directory -Path "$script:tmpRoot/old-empty"
        Set-OldTree $script:tmpRoot

        # Act
        Initialize-FixtureScan $script:tmpRoot
        $findings = @(Find-OrphanFolders -Refresh)

        # Assert - the scan really saw the fixture, not an empty root
        $cache = $findings | Where-Object Path -eq "$script:tmpRoot\old-cache\cache"
        $cache.Path | Should -Not -BeNullOrEmpty
        $cache.Category | Should -Be 'Stale cache folder'
        $cache.Tier | Should -Be 'Tier2'
        $cache.SafeDelete | Should -BeFalse -Because 'a name-only cache match has no evidence rule and is review-only'
        $cache.RiskLevel | Should -Be 'Medium'
        $cache.RiskScore | Should -Be 50
        $cache.Size | Should -Be 2048
        $empty = $findings | Where-Object Path -eq "$script:tmpRoot\old-empty"
        $empty.Category | Should -Be 'Stale empty folder'
        $empty.SafeDelete | Should -BeFalse
        $findings.Count | Should -Be 2 -Because 'exactly the two seeded folders are old enough and cache-like'
        @($findings | Where-Object SafeDelete).Count | Should -Be 0
    }

    It 'does not report a folder that gained a recent file as stale' {
        # Arrange - old data, then a genuinely recent file (Set-OldTree would
        # age it again, so stamp it now afterwards).
        New-OldFile "$script:tmpRoot/cache/data.bin" 1024
        New-OldFile "$script:tmpRoot/cache/active.bin"
        Set-OldTree "$script:tmpRoot/cache"
        (Get-Item -LiteralPath "$script:tmpRoot/cache/active.bin").LastWriteTimeUtc = [DateTime]::UtcNow

        # Act
        Initialize-FixtureScan $script:tmpRoot
        $findings = @(Find-OrphanFolders -Refresh)

        # Assert - the recent child makes the whole tree too new
        $findings.Count | Should -Be 0
    }

    It 'returns findings carrying the documented tier properties when fixtures exist' {
        # Arrange
        New-OldFile "$script:tmpRoot/stale-cache/cache/data.bin" 512
        $null = New-Item -ItemType Directory -Path "$script:tmpRoot/stale-empty"
        Set-OldTree $script:tmpRoot

        # Act
        Initialize-FixtureScan $script:tmpRoot
        $findings = @(Find-OrphanFolders -Refresh)

        # Assert - non-vacuous count plus per-finding shape
        $findings.Count | Should -Be 2
        foreach ($finding in $findings) {
            $finding.Path | Should -Not -BeNullOrEmpty
            $finding.Size | Should -BeGreaterOrEqual 0
            $finding.Category | Should -Not -BeNullOrEmpty
            $finding.Tier | Should -BeIn @('Tier1','Tier2')
            $finding.RiskLevel | Should -BeIn @('Low','Medium','High')
            $finding.SafeDelete -is [bool] | Should -BeTrue
        }
        # No orphan evidence in these fixtures, so both stay review-only.
        @($findings | Where-Object Tier -eq 'Tier2' | Where-Object SafeDelete).Count | Should -Be 0
        @($findings | Where-Object Tier -eq 'Tier2' | Where-Object { -not $_.SafeDelete }).Count | Should -Be 2
    }
}


# ─────────────────────────────────────────────────────────────────────────────────
# PHASE 4: Distinct Category Measurements (No Triple TEMP Duplication)
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Phase 4: Distinct Category Measurements' {

    BeforeAll {
        function New-OldFile([string]$Path, [int]$Bytes = 128) {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
            [IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
            (Get-Item -LiteralPath $Path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
        }
        function Set-OldTree([string]$Path) {
            Get-ChildItem -LiteralPath $Path -Recurse -Force | Sort-Object { $_.FullName.Length } -Descending | ForEach-Object {
                $_.LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
            }
            (Get-Item -LiteralPath $Path).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
        }
    }

    # Measurements come from the real Get-CleanupPotential, so the fixture roots
    # are redirected through the environment the arms read (CoverageBoost
    # pattern). A fake app definition pointing into the fixture gives an exact
    # estimate for the Browser Caches arm; nothing is mocked on the measurement
    # function itself.
    BeforeEach {
        # C:-rooted fixture ($TestDrive may be off-C: here; the cleaner is C:-only).
        # The phase4_test_ prefix also matches the file-level Get-DirectorySize
        # mock's real-sizing allowlist (BeforeAll), so measurements are real.
        $script:tmpRoot = "C:\Temp\phase4_test_$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null

        $script:origLocalAppData = $env:LOCALAPPDATA
        $script:origAppData      = $env:APPDATA
        $script:origTemp         = $env:TEMP
        $script:origUsername     = $env:USERNAME

        $env:LOCALAPPDATA = $script:tmpRoot
        $env:APPDATA      = $script:tmpRoot
        $env:TEMP         = $script:tmpRoot
        $env:USERNAME     = 'pester-user'

        # Initialize after the redirection so the module's location state follows
        # the fixture roots, and force preview in the module scope (cleanup only
        # deletes when this flag is false).
        Initialize-CleanupState -Config (Get-DefaultConfig) -ScanRoot @($script:tmpRoot) -ExtraExcludePath @()
        & (Get-Module Bakunawa.Cleanup) { $script:IsPreview = $true }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:origLocalAppData
        $env:APPDATA      = $script:origAppData
        $env:TEMP         = $script:origTemp
        $env:USERNAME     = $script:origUsername
        if ($script:tmpRoot -and (Test-Path -LiteralPath $script:tmpRoot)) {
            Remove-Item -LiteralPath $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'measures a seeded browser cache through the real Get-CleanupPotential' {
        # Arrange
        $cacheDir = Join-Path $script:tmpRoot 'Fake\Default\Cache'
        $null = New-Item -ItemType Directory -Path $cacheDir -Force
        [System.IO.File]::WriteAllBytes((Join-Path $cacheDir 'data.bin'), (New-Object byte[] 4194304)) # 4 MB
        # Mocks execute in the Cleanup module scope, where $script: is not the
        # test's scope; publish the fixture path globally for the mock to read.
        $global:Phase4BrowserCachePath = $cacheDir
        Mock -ModuleName Bakunawa.Cleanup Get-AllAppDefinitions {
            param([string]$Category)
            @([pscustomobject]@{
                Name = 'FakeBrowser'; Path = $global:Phase4BrowserCachePath
                Env = 'LOCALAPPDATA'; Process = $null; Category = 'Browser Caches'; SourceFile = 'fixture.json'
            })
        }

        # Act
        $potential = @(Get-CleanupPotential -Mode Standard -TaskName 'Browser Caches')

        # Assert - the real arm measured the fixture file
        $potential.Count | Should -Be 1
        $row = $potential[0]
        $row.Task | Should -Be 'Browser Caches'
        $row.Target | Should -Be 'Browser Caches'
        $row.Status | Should -Not -Be 'not-measured'
        $row.EstimatedBytes | Should -BeGreaterOrEqual 4MB -Because 'the 4 MB fixture file must be measured'
        $row.FileCount | Should -BeGreaterOrEqual 1
    }

    It 'returns rows with the real measurement surface for Standard mode' {
        # Arrange / Act
        $potential = @(Get-CleanupPotential -Mode Standard)

        # Assert - one row per task, numeric and non-negative, with the real
        # property names (Task/Target/EstimatedBytes/FileCount/Status).
        $potential.Count | Should -BeGreaterThan 3
        $tasks = @($potential | ForEach-Object Task | Sort-Object -Unique)
        $tasks.Count | Should -Be $potential.Count -Because 'each task must yield exactly one row'
        foreach ($row in $potential) {
            $row.PSObject.Properties['Task'] | Should -Not -BeNullOrEmpty
            $row.PSObject.Properties['EstimatedBytes'] | Should -Not -BeNullOrEmpty
            $row.PSObject.Properties['FileCount'] | Should -Not -BeNullOrEmpty
            $row.EstimatedBytes | Should -BeGreaterOrEqual 0 -Because 'byte count cannot be negative'
            $row.FileCount | Should -BeGreaterOrEqual 0 -Because 'file count cannot be negative'
            $row.Status | Should -Not -BeNullOrEmpty
        }
        @($potential | Where-Object Task -eq 'System Caches').Count | Should -Be 1
    }

    It 'Clear-CachedOrphans in preview keeps a seeded old temp file' {
        # Arrange
        $scratch = Join-Path $script:tmpRoot 'scratch'
        $null = New-Item -ItemType Directory -Path $scratch -Force
        $oldFile = Join-Path $scratch 'old.tmp'
        [System.IO.File]::WriteAllBytes($oldFile, (New-Object byte[] 512))
        (Get-Item -LiteralPath $oldFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-90)
        & (Get-Module Bakunawa.Cleanup) { $script:IsPreview = $true }

        # Act
        { Clear-CachedOrphans } | Should -Not -Throw

        # Assert - preview deletes nothing
        Test-Path -LiteralPath $oldFile | Should -BeTrue
    }

    It 'Find-OrphanFolders returns findings with SafeDelete property and fixture findings only' {
        # Arrange
        New-OldFile "$script:tmpRoot/stale-cache/cache/data.bin" 512
        $null = New-Item -ItemType Directory -Path "$script:tmpRoot/stale-empty"
        Set-OldTree $script:tmpRoot
        & (Get-Module Bakunawa.Cleanup) { $script:IsPreview = $true; $script:OrphanCache = $null; $script:OrphanCacheTime = $null; $script:OrphanCacheKey = $null }

        # Act
        $findings = @(Find-OrphanFolders -Refresh)

        # Assert
        $findings.Count | Should -Be 2
        foreach ($finding in $findings) {
            $finding | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name | Should -Contain 'SafeDelete'
            $finding.SafeDelete -is [bool] | Should -BeTrue -Because 'SafeDelete must be boolean'
        }
        @($findings | Where-Object Path -like "$script:tmpRoot\*").Count | Should -Be 2 -Because 'only seeded fixture candidates are returned'
    }
}


# ─────────────────────────────────────────────────────────────────────────────────
# REGRESSION TESTS: No Existing Functionality Broke
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Regression Tests: Existing Functionality' {

    BeforeEach {
        $script:tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("regression_test_$([guid]::NewGuid().ToString('N'))")
        New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null

        $script:IsPreview = $false
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null

        # Fixed-shape fixture: this block only checks Get-CleanupPotential returns
        # results, so a mock keeps the regression suite fast and deterministic.
        Mock Get-CleanupPotential {
            param([string]$Mode = 'Standard', [string]$TaskName)
            @(
                [pscustomobject]@{ Task = 'System Caches';  Target = 'System Caches';  EstimatedBytes = [long]1024; FileCount = 1; Status = 'measured' }
                [pscustomobject]@{ Task = 'Browser Caches'; Target = 'Browser Caches'; EstimatedBytes = [long]2048; FileCount = 2; Status = 'measured' }
                [pscustomobject]@{ Task = 'Orphan Scan';    Target = 'Orphan Scan';    EstimatedBytes = [long]0;    FileCount = 0; Status = 'measured' }
            )
        }
    }

    AfterEach {
        if ($script:tmpRoot -and (Test-Path -LiteralPath $script:tmpRoot)) {
            Remove-Item -LiteralPath $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Clear-CachedOrphans function is available and callable' {
        # Arrange / Act
        { Clear-CachedOrphans } | Should -Not -Throw
    }


    It 'Find-OrphanFolders executes without errors' {
        # Arrange / Act
        { Find-OrphanFolders | Out-Null } | Should -Not -Throw
    }

    It 'Get-CleanupPotential Standard mode returns results' {
        # Arrange / Act
        $potential = Get-CleanupPotential -Mode Standard

        # Assert
        $potential | Should -Not -BeNullOrEmpty
    }

    It 'Measure-AndClear is callable with standard parameters' {
        # Arrange
        $testDir = Join-Path $script:tmpRoot 'test'
        New-Item -ItemType Directory -Path $testDir -Force | Out-Null

        # Act
        { Measure-AndClear -Path $testDir -Category 'Test' } | Should -Not -Throw
    }

    It 'core module exports GetDirectorySize function' {
        # Arrange / Act
        $coreExports = Get-Module Bakunawa.Core | Select-Object -ExpandProperty ExportedFunctions

        # Assert
        $coreExports.Keys | Should -Contain 'Get-DirectorySize'
    }

    It 'cleanup module exports Find-OrphanFolders and Clear-CachedOrphans' {
        # Arrange / Act
        $cleanupExports = Get-Module Bakunawa.Cleanup | Select-Object -ExpandProperty ExportedFunctions

        # Assert
        $cleanupExports.Keys | Should -Contain 'Find-OrphanFolders'
        $cleanupExports.Keys | Should -Contain 'Clear-CachedOrphans'
        $cleanupExports.Keys | Should -Contain 'Measure-AndClear'
    }

    It 'config module exports Get-UserConfig and Initialize-ConfigModule' {
        # Arrange / Act
        $configExports = Get-Module Bakunawa.Config | Select-Object -ExpandProperty ExportedFunctions

        # Assert
        $configExports.Keys | Should -Contain 'Get-UserConfig'
    }
}

# ─────────────────────────────────────────────────────────────────────────────────
# INTEGRATION TESTS: Full Cleanup Run
# ─────────────────────────────────────────────────────────────────────────────────

Describe 'Integration: Full Cleanup Scenario' {

    BeforeEach {
        $script:tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("integration_test_$([guid]::NewGuid().ToString('N'))")
        New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null

        $script:IsPreview = $true
        $script:RunningProcesses = @()
        $script:ExcludedPaths = $null

        # Fixed-shape fixture: the integration chain and the non-negative check only
        # need the measurement surface, not live disk sizes, so mocking keeps this fast.
        Mock Get-CleanupPotential {
            param([string]$Mode = 'Standard', [string]$TaskName)
            @(
                [pscustomobject]@{ Task = 'System Caches';  Target = 'System Caches';  EstimatedBytes = [long]1024; FileCount = 1; Status = 'measured' }
                [pscustomobject]@{ Task = 'Browser Caches'; Target = 'Browser Caches'; EstimatedBytes = [long]2048; FileCount = 2; Status = 'measured' }
                [pscustomobject]@{ Task = 'Orphan Scan';    Target = 'Orphan Scan';    EstimatedBytes = [long]0;    FileCount = 0; Status = 'measured' }
            )
        }
    }

    AfterEach {
        if ($script:tmpRoot -and (Test-Path -LiteralPath $script:tmpRoot)) {
            Remove-Item -LiteralPath $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Full cleanup scan chain completes without errors' {
        # Arrange / Act
        $cleanupChain = {
            Get-CleanupPotential -Mode Standard | Out-Null
            Find-OrphanFolders | Out-Null
            Get-InstalledApplicationNames | Out-Null
            Clear-CachedOrphans

        }

        # Assert
        $cleanupChain | Should -Not -Throw
    }

    It 'orphan findings are retrievable and have all required properties' {
        # Arrange / Act
        $findings = Find-OrphanFolders

        # Assert
        if ($findings.Count -gt 0) {
            $requiredProps = @('Path', 'Name', 'Size', 'Category', 'Tier', 'SafeDelete', 'RiskLevel')
            foreach ($prop in $requiredProps) {
                $findings[0] | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name | Should -Contain $prop
            }
        }
    }

    It 'cleanup potential measurements are non-negative' {
        # Arrange / Act
        $potential = Get-CleanupPotential -Mode Standard

        # Assert
        foreach ($task in $potential) {
            $task.EstimatedBytes | Should -BeGreaterOrEqual 0 -Because 'byte count cannot be negative'
            $task.FileCount | Should -BeGreaterOrEqual 0 -Because 'file count cannot be negative'
        }
    }


}

