# Bakunawa.Config.psm1
# Configuration management module for Bakunawa cleaner
# Handles user config files, validation, defaults, and integration

using namespace System.Collections.Generic

# Script-scoped variables
$script:ConfigPath = $null
$script:CurrentConfig = $null
$script:DefaultConfig = $null
$script:ConfigSchema = $null

# Define schema validation rules
$script:ConfigSchema = @{
    version = @{ type = 'string'; required = $true; pattern = '^\d+\.\d+$' }
    metadata = @{ type = 'object'; required = $false }
    cleanupMode = @{ type = 'object'; required = $true }
    exclusions = @{ type = 'object'; required = $true }
    taskCategories = @{ type = 'object'; required = $true }
    riskTiers = @{ type = 'object'; required = $true }
    scheduleSettings = @{ type = 'object'; required = $false }
    behaviorSettings = @{ type = 'object'; required = $false }
}

# Private helper to convert PSCustomObject (from ConvertFrom-Json) to hashtable recursively
function ConvertTo-HashtableFromObject {
    param(
        [Parameter(Mandatory = $true)]
        [object]$InputObject
    )

    if ($null -eq $InputObject) {
        return $null
    }

    # Handle arrays
    if ($InputObject -is [array]) {
        $result = @()
        foreach ($item in $InputObject) {
            $result += ConvertTo-HashtableFromObject -InputObject $item
        }
        # comma preserves single-element arrays from pipeline unwrap
        return , $result
    }

    # Handle PSCustomObject (from ConvertFrom-Json)
    if ($InputObject -is [pscustomobject]) {
        $result = @{}
        $properties = $InputObject | Get-Member -MemberType NoteProperty
        foreach ($prop in $properties) {
            $value = $InputObject.($prop.Name)
            if ($null -eq $value) {
                # PS 5.1 ConvertFrom-Json yields $null for empty JSON arrays ([]);
                # preserve them as empty arrays so schema checks and merges behave
                $result[$prop.Name] = @()
            } else {
                $result[$prop.Name] = ConvertTo-HashtableFromObject -InputObject $value
            }
        }
        return $result
    }

    # Handle hashtables (already in correct form)
    if ($InputObject -is [hashtable]) {
        $result = @{}
        foreach ($key in $InputObject.Keys) {
            $result[$key] = ConvertTo-HashtableFromObject -InputObject $InputObject[$key]
        }
        return $result
    }

    # Primitives (string, int, bool, etc.)
    return $InputObject
}

function Initialize-ConfigModule {
    [CmdletBinding()]
    param(
        [string]$ConfigPath
    )
    
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        $ConfigPath = Join-Path $env:APPDATA 'Bakunawa\config.json'
    }
    
    $script:ConfigPath = $ConfigPath
    Write-Debug "Config module initialized with path: $script:ConfigPath"
}

function Get-DefaultConfig {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    
    $default = @{
        version = "1.0"
        metadata = @{
            lastModified = (Get-Date -Format 'o')
            createdBy = "Bakunawa v2.0"
        }
        cleanupMode = @{
            defaultMode = "Standard"
            previewBeforeDelete = $true
            dryRun = $false
            parallelEnabled = $false
        }
        exclusions = @{
            # hardExcluded, allowSymlinkBypass and resolveJunctions were removed: they were
            # defined and validated but no code read them. Exclusions live in the Core module.
            userCustomExclusions = @()
        }
        taskCategories = @{
            "System Caches" = @{ enabled = $true; riskTier = "Safe"; description = "System temporary files and Windows cache" }
            "Browser Caches" = @{ enabled = $true; riskTier = "Safe"; description = "Chrome, Edge, Firefox cache and cookies" }
            "App Caches" = @{ enabled = $true; riskTier = "Safe"; description = "Application-specific cache directories" }
            "Dev Caches" = @{ enabled = $true; riskTier = "Safe"; description = "Development tool caches (git, node, etc)" }
            "AI Agent Caches" = @{ enabled = $true; riskTier = "Safe"; description = "AI agent and local proxy caches (OpenCode, OmniRoute, 9Router, MiMo Code)" }
            "Game Caches" = @{ enabled = $true; riskTier = "Safe"; description = "Game platform caches (Roblox, Steam, Epic, Battle.net)" }
            "Browser Automation Caches" = @{ enabled = $true; riskTier = "Moderate"; description = "Playwright, Puppeteer, Selenium downloaded browsers" }
            "Package Manager Caches" = @{ enabled = $true; riskTier = "Safe"; description = "npm, pip, Hugging Face ML model caches" }
            "Cloud Sync" = @{ enabled = $false; riskTier = "Moderate"; description = "OneDrive, Google Drive, Dropbox sync caches" }
            "Creative Apps" = @{ enabled = $false; riskTier = "Moderate"; description = "Adobe, Affinity, Blender app caches" }
            "Productivity" = @{ enabled = $false; riskTier = "Moderate"; description = "Office, Teams, Slack app caches" }
            "DevOps Tools" = @{ enabled = $false; riskTier = "Moderate"; description = "Docker, Kubernetes, Terraform caches" }
            "User Hidden Folders" = @{ enabled = $false; riskTier = "Moderate"; description = "Hidden user config and cache folders" }
            "Scoop Cache" = @{ enabled = $true; riskTier = "Safe"; description = "Scoop package manager cache" }
            "Rust Cargo Cache" = @{ enabled = $true; riskTier = "Safe"; description = "Rust cargo registry cache" }
            "Go Module Cache" = @{ enabled = $true; riskTier = "Safe"; description = "Go modules cache" }
            "Bun Cache" = @{ enabled = $true; riskTier = "Safe"; description = "Bun package manager cache" }
            "Prefetch" = @{ enabled = $true; riskTier = "Safe"; description = "Windows prefetch cache (Aggressive mode only)" }
            "DISM" = @{ enabled = $false; riskTier = "Moderate"; description = "Windows component store cleanup via DISM (Aggressive mode only; slow)" }
            "Event Logs + Font Cache" = @{ enabled = $true; riskTier = "Moderate"; description = "Clear font cache; Windows event logs are retained (Aggressive mode only)" }
            "Package Maintenance" = @{ enabled = $false; riskTier = "Moderate"; description = "Scoop old-version cleanup (scoop cleanup) plus old Downloads installers and stale portable app updaters (Aggressive mode only)" }
            "Aggressive Targets" = @{ enabled = $true; riskTier = "Moderate"; description = "Hermes, Chromium/Brave Default profile caches, Teams EBWebView service-worker caches, stale uv archive environments, and aged OmniRoute call logs (Aggressive mode only)" }
            "GPU/Shell Caches" = @{ enabled = $true; riskTier = "Safe"; description = "GPU driver and shell extension caches" }
            "Recycle Bin" = @{ enabled = $false; riskTier = "Confirm"; description = "Empty recycle bin (requires confirmation)" }
            "Log Files" = @{ enabled = $false; riskTier = "Moderate"; description = "System and application log files" }
            "Empty/Stale Folders" = @{ enabled = $true; riskTier = "Safe"; description = "Remove empty and stale directories" }
            "Orphan Scan" = @{ enabled = $true; riskTier = "Confirm"; description = "Scan C:; clean eligible stale temp items; review caches and possible app leftovers" }
        }
        riskTiers = @{
            "Safe" = @{ requiresConfirmation = $false; requiresPreview = $false; description = "No user data risk; always safe to delete" }
            "Moderate" = @{ requiresConfirmation = $false; requiresPreview = $true; description = "Minimal user data risk; preview recommended" }
            "Confirm" = @{ requiresConfirmation = $true; requiresPreview = $true; description = "User confirmation required before deletion" }
        }
        scheduleSettings = @{
            autoCleanupEnabled = $false
            scheduleType = "Weekly"
            dayOfWeek = "Sunday"
            time = "02:00"
            notifyOnCompletion = $true
            logResults = $true
        }
        scanSettings = @{
            roots = @()
            minAgeDays = 30
            aggressiveMinAgeDays = 2
        }
        behaviorSettings = @{
            verboseLogging = $false
            trackDeletionHistory = $true
        }
    }
    
    return $default
}

function Test-ConfigSchema {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNull()]
        [hashtable]$Config
    )
    
    $errors = @()
    
    # Check required top-level keys
    if (-not $Config.version) { $errors += "Missing required field: version" }
    if (-not $Config.cleanupMode) { $errors += "Missing required field: cleanupMode" }
    if (-not $Config.exclusions) { $errors += "Missing required field: exclusions" }
    if (-not $Config.taskCategories) { $errors += "Missing required field: taskCategories" }
    if (-not $Config.riskTiers) { $errors += "Missing required field: riskTiers" }
    
    # Validate version format
    if ($Config.version -and $Config.version -notmatch '^\d+\.\d+$') {
        $errors += "Invalid version format: $($Config.version) (expected X.Y)"
    }
    
    # Validate exclusions structure
    if ($Config.exclusions) {
        if ($Config.exclusions.userCustomExclusions -and -not ($Config.exclusions.userCustomExclusions -is [array])) {
            $errors += "userCustomExclusions must be an array"
        }
    }
    
    # Validate task categories
    if ($Config.taskCategories) {
        foreach ($taskName in $Config.taskCategories.Keys) {
            $task = $Config.taskCategories[$taskName]
            if ($null -eq $task.enabled) { $errors += "Task '$taskName' missing 'enabled' field" }
            if (-not $task.riskTier) { $errors += "Task '$taskName' missing 'riskTier' field" }
            if ($task.riskTier -and -not $Config.riskTiers.ContainsKey($task.riskTier)) {
                $errors += "Task '$taskName' references unknown riskTier: $($task.riskTier)"
            }
        }
    }
    
    # Validate risk tiers
    if ($Config.scanSettings) {
        $age = 0
        if (-not [int]::TryParse([string]$Config.scanSettings.minAgeDays, [ref]$age) -or $age -lt 1 -or $age -gt 3650) {
            $errors += 'scanSettings.minAgeDays must be between 1 and 3650'
        }
        if ($null -ne $Config.scanSettings.roots -and $Config.scanSettings.roots -isnot [array]) {
            $errors += 'scanSettings.roots must be an array'
        }
        if ($Config.scanSettings.roots -is [array]) {
            foreach ($root in $Config.scanSettings.roots) {
                if ($root -is [string] -and -not [string]::IsNullOrWhiteSpace($root) -and $root -notmatch '^[Cc]:\\') {
                    $errors += "scanSettings.roots entry must be a C:\ path: $root"
                }
            }
        }
        if ($null -ne $Config.scanSettings.aggressiveMinAgeDays -and
            (-not [int]::TryParse([string]$Config.scanSettings.aggressiveMinAgeDays, [ref]$age) -or $age -lt 1 -or $age -gt 3650)) {
            $errors += 'scanSettings.aggressiveMinAgeDays must be between 1 and 3650'
        }
    }
    if ($Config.riskTiers) {
        foreach ($tierName in $Config.riskTiers.Keys) {
            $tier = $Config.riskTiers[$tierName]
            if ($null -eq $tier.requiresConfirmation) { $errors += "RiskTier '$tierName' missing 'requiresConfirmation' field" }
            if ($null -eq $tier.requiresPreview) { $errors += "RiskTier '$tierName' missing 'requiresPreview' field" }
        }
    }
    
    return @{
        IsValid = $errors.Count -eq 0
        Errors = $errors
    }
}

function Get-UserConfig {
    [CmdletBinding()]
    param(
        [string]$ConfigPath,
        [switch]$UseDefault
    )
    
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        $ConfigPath = $script:ConfigPath
    }
    
    # NOTE: returns the same instance; callers may mutate it. Test code depends on this
    # (Reporting.Tests.ps1 seeds disabled tasks via the cached object). Do not clone here.
    if ($script:CurrentConfig -and -not $UseDefault) {
        return $script:CurrentConfig
    }
    
    # Get default config
    $script:DefaultConfig = Get-DefaultConfig
    
    if ($UseDefault) {
        $script:CurrentConfig = $script:DefaultConfig
        return $script:CurrentConfig
    }
    
    # Try to load user config file
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        # Uninitialized module: degrade to defaults, never throw (empty LiteralPath guard)
        Write-Verbose 'Get-UserConfig: no config path configured, using defaults'
        $script:CurrentConfig = $script:DefaultConfig
        return $script:CurrentConfig
    }
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        Write-Debug "Config file not found at $ConfigPath, using defaults"
        $script:CurrentConfig = $script:DefaultConfig
        return $script:CurrentConfig
    }
    
    try {
        $json = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
        # PS 5.1: ConvertFrom-Json has no -AsHashtable; convert PSCustomObject graph manually
        $config = ConvertTo-HashtableFromObject -InputObject ($json | ConvertFrom-Json)
        
        # Merge with defaults first (user config overrides defaults), then validate the
        # merged result: a partial user override that is missing keys must not be thrown
        # out — the defaults fill the gaps and the merged object is what runs.
        $merged = Merge-ConfigWithDefaults $config $script:DefaultConfig
        # Drop non-C: roots up front (warn + drop, mirroring the scanner) so one stale
        # root cannot discard the whole config -- including its exclusions -- via the
        # defaults fallback below. Test-ConfigSchema still reports such roots directly.
        if ($merged.scanSettings -and $merged.scanSettings.roots -is [array]) {
            $badRoots = @($merged.scanSettings.roots | Where-Object { $_ -is [string] -and -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^[Cc]:\\' })
            foreach ($badRoot in $badRoots) { Write-Warning "Dropping scanSettings.roots entry outside the C: boundary: $badRoot" }
            if ($badRoots.Count) { $merged.scanSettings.roots = @($merged.scanSettings.roots | Where-Object { $_ -notin $badRoots }) }
        }
        $validation = Test-ConfigSchema $merged
        if (-not $validation.IsValid) {
            # Should not happen: defaults are schema-complete. If it does, fall back to defaults.
            Write-Warning "Config file validation failed after merge:`n$($validation.Errors -join "`n")`nUsing defaults."
            $script:CurrentConfig = $script:DefaultConfig
            return $script:CurrentConfig
        }
        
        $script:CurrentConfig = $merged
        return $merged
        
    } catch {
        Write-Warning "Failed to load config file: $($_.Exception.Message). Using defaults."
        $script:CurrentConfig = $script:DefaultConfig
        return $script:CurrentConfig
    }
}

# Recursively merge hashtables; arrays are replaced wholesale (intentional: exclusion
# lists and task maps must match exactly what the user configured).
function Merge-Hashtables {
    param([hashtable]$Base, [hashtable]$Override)
    foreach ($key in $Override.Keys) {
        if ($Base[$key] -is [hashtable] -and $Override[$key] -is [hashtable]) {
            if (-not $Base.ContainsKey($key)) { $Base[$key] = @{} }
            Merge-Hashtables -Base $Base[$key] -Override $Override[$key]
        } else {
            $Base[$key] = $Override[$key]
        }
    }
    return $Base
}

function Merge-ConfigWithDefaults {
    [CmdletBinding()]
    param(
        [ValidateNotNull()][hashtable]$UserConfig,
        [ValidateNotNull()][hashtable]$DefaultConfig
    )
    
    $merged = @{}
    
    # Copy all default keys first
    foreach ($key in $DefaultConfig.Keys) {
        if ($DefaultConfig[$key] -is [hashtable]) {
            $merged[$key] = @{}
            foreach ($subKey in $DefaultConfig[$key].Keys) {
                $merged[$key][$subKey] = $DefaultConfig[$key][$subKey]
            }
        } else {
            $merged[$key] = $DefaultConfig[$key]
        }
    }
    
    # Override with user config, recursing into nested hashtables so a partial
    # user override (e.g. exclusions: @{ userCustomExclusions = @(...) }) keeps the
    # default sibling keys instead of replacing the whole hashtable.
    $null = Merge-Hashtables -Base $merged -Override $UserConfig
    
    return $merged
}

# Export public functions
Export-ModuleMember -Function @(
    'Initialize-ConfigModule',
    'Get-DefaultConfig',
    'Get-UserConfig',
    'Test-ConfigSchema',
    'Merge-ConfigWithDefaults'
)
