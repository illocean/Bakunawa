. (Join-Path $PSScriptRoot 'Bakunawa.Discovery.ps1')

# Bakunawa.Cleanup.psm1 â€” Cleanup task execution

# Write-Log is provided by Bakunawa.UI.psm1 (imported after this module with -Scope Global)
# so the global Write-Log will be the themed version from UI.psm1.

# NOTE FOR REVIEWERS: Measure-AndClear is the SINGLE error-collection boundary for deletion work.
# Its internal try/catch appends every terminating failure to $script:Errors - callers must NOT
# wrap Measure-AndClear calls in additional try/catch (that would double-collect).

# Private helper: one consistent sink for per-path cleanup errors (collect-errors-and-continue).
function Get-CleanupFailureReason {
    param([string]$Message)
    if ($Message -match 'protected|excluded|reparse|offline|C: only|Refusing to remove') { return 'protected' }
    if ($Message -match 'evidence') { return 'no evidence' }
    if ($Message -match 'used by another|sharing|in use|owning app|close the browser|running app') { return 'in use' }
    if ($Message -match 'Changed since scan') { return 'changed since scan' }
    if ($Message -match 'denied|unauthorized') { return 'access denied' }
    return 'error'
}

function Register-CleanupError {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Path,
        [AllowEmptyString()][string]$Category,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $script:Errors) { $script:Errors = @() }
    $script:Errors += @{
        Path     = $Path
        Category = $(if ($Category) { $Category } else { 'Uncategorized' })
        Error    = $Message
    }
    if ($script:Planning) { Add-CleanupRecord -Path $Path -Category $Category -Reason (Get-CleanupFailureReason $Message) -Detail $Message }
    if (Get-Command Write-ScanLogText -ErrorAction Ignore) { Write-ScanLogText ("CLEANUP ERROR | {0} | {1} | {2}" -f $Category, $Path, $Message) }
}

function Add-CleanupRecord {
    param([string]$Path, [string]$Category, [Nullable[long]]$Bytes, [string]$Reason,
        [string]$Detail, $Measurement, [string]$Detector = 'Cleanup', [string]$Tier = 'Tier1', $Finding, [string[]]$Exclusions = $null)
    if (-not $script:Planning) { return }
    if ($null -eq $script:CandidateRecords) { $script:CandidateRecords = [Collections.Generic.List[object]]::new() }
    if ($script:ActiveCategory) { $Category = $script:ActiveCategory }
    if (-not $Category) { $Category = 'Discovery' }
    $script:CandidateRecords.Add([pscustomobject]@{
        Path = $Path; Category = $Category; Bytes = $Bytes; Reason = $Reason; Detail = $Detail
        Status = $(if ($Reason) { 'Skipped' } else { 'Eligible' }); Measurement = $Measurement
        Detector = $Detector; Tier = $Tier; Finding = $Finding; Exclusions = $Exclusions; ActedBytes = 0L; OutcomeKnown = $true
    })
}

function Test-CleanupDirectory {
    param([string]$Path)
    if (-not $Path) { return $false }
    $issue = [Bakunawa.Scanner]::PathIssue($Path)
    if ($issue -or (Test-IsExcludedPath $Path)) {
        if (-not $issue) { $issue = 'Protected folder or exclusion' }
        Add-CleanupRecord -Path $Path -Reason (Get-CleanupFailureReason $issue) -Detail $issue
        Register-SkippedItem -Target $Path -Reason $issue
        return $false
    }
    try { return (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).PSIsContainer }
    catch [Management.Automation.ItemNotFoundException] { return $false }
    catch { Register-CleanupError -Path $Path -Message $_.Exception.Message; return $false }
}

# Decides whether a planned target drifted between the planning and execution phases.
function Test-CandidateChanged {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After)
    # A target that grew, or gained files, since the plan was approved may hold data
    # the plan never measured, so it must be abandoned. A newer write timestamp alone
    # is not a change: services rewrite live caches (Prefetch, Downloader, browser
    # caches) between the planning and execution phases, and treating that as drift
    # silently skipped most of a real run. Same-or-smaller size and file count still
    # covers everything the plan accounted for.
    return ($After.Bytes -gt $Before.Bytes -or $After.Files -gt $Before.Files)
}

# Private helper: the single deletion choke point. Re-validates immediately before every
# mutation so nothing is deleted on a stale measurement, and honours preview mode.
# Returns validated bytes for preview or successful processing; failures throw.
function Remove-ItemSafely {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Path,
        [string]$Reason = 'Cleanup',
        [ValidateSet('Tier1','Tier2','Tier3')][string]$Tier = 'Tier1',
        [string]$DetectorName = 'Cleanup',
        # Defaults to every core exclusion. Only a caller that owns a narrower scope
        # (Downloads maintenance) may pass a set derived from it, never an empty one.
        [string[]]$Exclusions = $null,
        [switch]$Preview,
        # Transient staging directories are gated at the entry level (extension,
        # age, busy) and legitimately contain package.json etc.; their caller opts
        # out of the directory-content guard. File targets are always guarded.
        [switch]$AllowProtectedContent
    )
    if ($null -eq $Exclusions -or $Exclusions.Count -eq 0) { $Exclusions = [string[]]@(Get-CoreExcludedPaths) }
    $script:PartialActedBytes = 0L
    $script:PartialOutcomeKnown = $true
    $resolved = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($resolved -eq [IO.Path]::GetPathRoot($resolved).TrimEnd('\') -or
        $resolved -in @((Get-EnvPath 'USERPROFILE'),(Get-EnvPath 'LOCALAPPDATA'),(Get-EnvPath 'APPDATA'),(Get-EnvPath 'SystemRoot'),(Get-EnvPath 'ProgramData'),(Get-EnvPath 'ProgramFiles'),(Get-EnvPath 'ProgramFiles(x86)'))) {
        throw "Refusing to remove a drive or system/profile root: $resolved"
    }
    $measurement = [Bakunawa.Scanner]::Inspect($resolved, $Exclusions)
    if ($script:Planning) {
        Add-CleanupRecord -Path $resolved -Category $Reason -Bytes $measurement.Bytes -Measurement $measurement -Detector $DetectorName -Tier $Tier -Finding $script:CurrentOrphan -Exclusions $Exclusions
        return [long]$measurement.Bytes
    }
    if ($Preview -or $script:IsPreview) { return [long]$measurement.Bytes }
    if ($Tier -eq 'Tier3') { throw "Report-only candidate: $resolved" }
    # Protected config extensions are consulted on every deletion path, including
    # general caches: a file target must never be a config file, and a directory
    # target must never contain one. Same fail-closed rule as transient cleanup,
    # applied at this single choke point.
    $item = Get-Item -LiteralPath $resolved -Force -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        if (Test-ProtectedFileExtension $item.Name) { throw "Protected file extension: $resolved" }
    } elseif (-not $AllowProtectedContent) {
        $protectedChild = @(Get-ChildItem -LiteralPath $resolved -Recurse -File -Force -ErrorAction SilentlyContinue |
            Where-Object { Test-ProtectedFileExtension $_.Name }) | Select-Object -First 1
        if ($protectedChild) { throw "Protected file extension inside target: $($protectedChild.FullName)" }
    }
    # Quarantine was removed: every delete is final, which is what actually frees the space.
    # Re-inspect immediately before the mutation so nothing is deleted on a stale measurement.
    # Growth-only drift rule, mirrored from Test-CandidateChanged: same-or-smaller
    # still proceeds (live caches rewrite constantly), growth is abandoned un-deleted.
    $reinspected = [Bakunawa.Scanner]::Inspect($resolved, $Exclusions)
    if (Test-CandidateChanged -Before $measurement -After $reinspected) { throw "Changed since measurement: $resolved" }
    try { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction Stop }
    catch {
        $failure = $_
        try {
            $remaining = [Bakunawa.Scanner]::Inspect($resolved, $Exclusions)
            $script:PartialActedBytes = [math]::Max(0, $measurement.Bytes - $remaining.Bytes)
        } catch { $script:PartialOutcomeKnown = $false }
        throw $failure
    }
    if (Test-Path -LiteralPath $resolved) { throw "Target remains after removal: $resolved" }
    # Report the fresh measurement when it differs: growth already threw above, so
    # same-or-smaller means the re-inspected bytes are what was actually accounted.
    return [long]$reinspected.Bytes
}

# Recursively expands {placeholder} tokens in a path by enumerating matching
# filesystem entries. Handles paths like <dir>/{profile}/Cache, where
# {profile} maps to Default/Profile 1/Profile 2/etc.
# Returns an array of fully-resolved absolute paths (never returns wildcard).
function Expand-WildcardPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$DirectoriesOnly,
        [switch]$Strict
    )
    if ($Path -notmatch '^C:[\\/]') {
        if ($Strict) { throw "C: only; cannot verify $Path" }
        Add-CleanupRecord -Path $Path -Reason 'protected' -Detail 'C: only'
        return @()
    }
    $patternPath = $Path -replace '\{sub:([^}]+)\}', '$1' -replace '\{profile\}', '*'
    if ($patternPath -match '\{[^}]+\}') { throw "Unknown cleanup path placeholder: $Path" }
    if ($patternPath -notmatch '[*?]' -and -not $Strict) {
        $issue = [Bakunawa.Scanner]::PathIssue($patternPath)
        if (-not $issue) { [IO.Path]::GetFullPath($patternPath) }
        else { Add-CleanupRecord -Path $patternPath -Reason (Get-CleanupFailureReason $issue) -Detail $issue; Register-SkippedItem -Target $patternPath -Reason $issue }
        return
    }
    # Expand one segment at a time so wildcards cannot traverse junctions first.
    $paths = @('C:\')
    foreach ($segment in ($patternPath.Substring(3) -split '[\\/]' | Where-Object { $_ })) {
        $paths = @(foreach ($parent in $paths) {
            try {
                $issue = [Bakunawa.Scanner]::PathIssue($parent)
                if ($issue) { throw $issue }
                if (Test-IsExcludedPath $parent) { throw "Protected path: $parent" }
                if ($segment -match '[*?]' -or $Strict) {
                $pattern = $segment.Replace('[', '`[').Replace(']', '`]')
                foreach ($child in @(Get-ChildItem -LiteralPath $parent -Force -ErrorAction Stop | Where-Object { $_.Name -like $pattern })) {
                    $issue = [Bakunawa.Scanner]::PathIssue($child.FullName)
                    if ($issue) {
                        if ($Strict) { throw $issue }
                        Register-SkippedItem -Target $child.FullName -Reason $issue
                        Add-CleanupRecord -Path $child.FullName -Reason (Get-CleanupFailureReason $issue) -Detail $issue
                    } elseif (-not $DirectoriesOnly -or $child.PSIsContainer) { $child.FullName }
                }
            } else {
                $candidate = Join-Path $parent $segment
                $issue = [Bakunawa.Scanner]::PathIssue($candidate)
                if ($issue) { throw $issue }
                try { $null = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop; $candidate }
                catch [Management.Automation.ItemNotFoundException] { }
            }
            } catch {
                if ($Strict) { throw }
                Register-SkippedItem -Target $parent -Reason $_.Exception.Message
                Add-CleanupRecord -Path $parent -Reason (Get-CleanupFailureReason $_.Exception.Message) -Detail $_.Exception.Message
            }
        })
    }
    $paths
}

# Resolve the age gate for transient (install-staging) entries. Mirrors the orphan
# discovery contract: scanSettings.minAgeDays, or aggressiveMinAgeDays in Aggressive
# mode. A positive per-definition override wins.
function Get-TransientAgeDays {
    [CmdletBinding()]
    param([ValidateRange(0, 3650)][int]$Override = 0)
    if ($Override -gt 0) { return $Override }
    $days = 30
    $cfg = $script:CleanupConfig
    if ($cfg -and $cfg.scanSettings) {
        if ($cfg.scanSettings.minAgeDays) { $days = [int]$cfg.scanSettings.minAgeDays }
        if ($script:IsAggressive -and $cfg.scanSettings.aggressiveMinAgeDays) { $days = [int]$cfg.scanSettings.aggressiveMinAgeDays }
    }
    if ($days -lt 1 -or $days -gt 3650) { $days = 30 }
    return $days
}

# Human-readable detail for a skip decided by Get-TransientEntryMatches.
function Get-TransientSkipDetail {
    param([string]$Reason, [int]$MinAgeDays)
    switch ($Reason) {
        'protected'        { 'Protected folder or exclusion' }
        'in use'           { 'Owning application is running' }
        'not stale'        { "Newest write is less than $MinAgeDays days old; an install may be in progress" }
        'current release'  { 'Currently used release (current junction); kept' }
        'kept latest'      { 'Newest retained entry (keepLatest); kept' }
        default            { $Reason }
    }
}

# Private helper: $true when $Left names a newer version than $Right. Compares the
# numeric runs of each name ('0.100.0' beats '0.99.0', where a plain string sort does
# not) and falls back to an ordinal name compare on a tie so the order is total.
function Compare-VersionName {
    [CmdletBinding()]
    param([string]$Left, [string]$Right)
    $leftParts = @($Left -split '[^0-9]+' | Where-Object { $_ })
    $rightParts = @($Right -split '[^0-9]+' | Where-Object { $_ })
    $count = [Math]::Max($leftParts.Count, $rightParts.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $l = if ($i -lt $leftParts.Count) { [long]$leftParts[$i] } else { -1 }
        $r = if ($i -lt $rightParts.Count) { [long]$rightParts[$i] } else { -1 }
        if ($l -ne $r) { return $l -gt $r }
    }
    return [string]::CompareOrdinal($Left, $Right) -gt 0
}

# Private helper: resolve a reparse point to the full path it names, or $null. Only a
# real reparse point whose target resolves inside $ContainerFull qualifies: a path
# outside the container cannot name one of its entries, and a plain directory named
# 'current' is not a pointer at all.
function Get-PointerTarget {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$PointerPath, [string]$ContainerFull)
    if ([string]::IsNullOrWhiteSpace($PointerPath) -or [string]::IsNullOrWhiteSpace($ContainerFull)) { return $null }
    try {
        $pointer = Get-Item -LiteralPath $PointerPath -Force -ErrorAction Stop
        if (-not ($pointer.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $null }
        if (-not $pointer.Target) { return $null }
        $resolved = [IO.Path]::GetFullPath($pointer.Target).TrimEnd('\')
        if ($resolved.StartsWith("$ContainerFull\", [StringComparison]::OrdinalIgnoreCase)) { return $resolved }
    } catch { }
    return $null
}

# Read-only enumeration of disposable entries directly inside a container directory.
# Unlike Expand-WildcardPath this matches names only, never descends, and reports why
# a match would be skipped so callers log the same decision they act on.
# KeepLatest marks the newest N matching entries as 'kept latest', evaluated BEFORE
# the age/exclusion checks so the newest backup can never delete. KeepTargetOf names a
# sibling reparse point (Codex keeps 'current' one level up from 'releases'); the entry
# it resolves to is reported 'current release' and the newest-N fallback is skipped,
# because guessing a new "newest" could delete the live release.
function Get-TransientEntryMatches {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Directory,
        [Parameter(Mandatory)][string[]]$Patterns,
        [ValidateSet('any','file','directory')][string]$EntryType = 'any',
        [ValidateRange(0, 3650)][int]$MinAgeDays = 0,
        [ValidateRange(0, 10000)][int]$KeepLatest = 0,
        [AllowEmptyString()][string]$KeepTargetOf = ''
    )
    if ([string]::IsNullOrWhiteSpace($Directory)) { return }
    # A missing container is normal: the tool simply is not installed here.
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    if (-not [Bakunawa.Scanner]::IsAllowedPath($Directory)) {
        Register-SkippedItem -Reason ([Bakunawa.Scanner]::PathIssue($Directory)) -Target $Directory
        return
    }
    $cutoff = if ($MinAgeDays -gt 0) { (Get-Date).AddDays(-$MinAgeDays) } else { $null }
    try { $entries = @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction Stop) }
    catch { Register-CleanupError -Path $Directory -Message $_.Exception.Message; return }
    # Retention set, keyed by full path. Only consulted for a matching entry, so an
    # out-of-scope pointer can never protect something the caller never targets.
    $retained = @{}
    $dirFull = [IO.Path]::GetFullPath($Directory).TrimEnd('\')
    $pointerTarget = $null
    $pointerIsSibling = $false
    if ($KeepTargetOf) {
        $pointerTarget = Get-PointerTarget -PointerPath ([IO.Path]::GetFullPath((Join-Path $Directory $KeepTargetOf))) -ContainerFull $dirFull
        $pointerIsSibling = $true
    } elseif ($KeepLatest -gt 0) {
        # Default: a 'current' reparse point living inside the container.
        $pointerTarget = Get-PointerTarget -PointerPath (Join-Path $Directory 'current') -ContainerFull $dirFull
    }
    if ($pointerTarget) { $retained[$pointerTarget] = 'current release' }
    # A pointer whose target is nested deeper (a child of a child) is not in the
    # direct-entry set, so only a direct-child pointer suppresses the newest-N rule.
    $nested = $pointerTarget -and $pointerTarget.IndexOf('\', $dirFull.Length + 1) -ge 0
    if ($KeepLatest -gt 0 -and -not $nested) {
        $candidates = @($entries | Where-Object {
            $matched = $false
            foreach ($pattern in $Patterns) { if ($_.Name -like $pattern) { $matched = $true; break } }
            if (-not $matched) { return $false }
            if ($EntryType -eq 'directory' -and -not $_.PSIsContainer) { return $false }
            if ($EntryType -eq 'file' -and $_.PSIsContainer) { return $false }
            return $true
        })
        # Version order when a sibling pointer names the live entry: LastWriteTime
        # would keep a newer, unused build and let the older one the pointer names be
        # deleted, and a plain name sort puts '0.99.0' above '0.100.0'. So take the
        # newest by numeric segments, picked by repeated max-scan (PowerShell cannot
        # sort an array-valued property the way a version compare needs).
        if ($pointerIsSibling) {
            $remaining = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $candidates) { $remaining.Add($entry) }
            for ($i = 0; $i -lt $KeepLatest -and $remaining.Count -gt 0; $i++) {
                $bestIndex = 0
                for ($j = 1; $j -lt $remaining.Count; $j++) {
                    if (Compare-VersionName -Left $remaining[$j].Name -Right $remaining[$bestIndex].Name) { $bestIndex = $j }
                }
                $key = [IO.Path]::GetFullPath($remaining[$bestIndex].FullName).TrimEnd('\')
                if (-not $retained.ContainsKey($key)) { $retained[$key] = 'kept latest' }
                $remaining.RemoveAt($bestIndex)
            }
        } else {
            foreach ($entry in @($candidates | Sort-Object LastWriteTime -Descending | Select-Object -First $KeepLatest)) {
                $key = [IO.Path]::GetFullPath($entry.FullName).TrimEnd('\')
                if (-not $retained.ContainsKey($key)) { $retained[$key] = 'kept latest' }
            }
        }
    }
    # Candidates are reported through their literal path: Get-ChildItem follows a
    # same-named junction, which would report the target instead of the entry.
    foreach ($entry in $entries) {
        $matched = $false
        foreach ($pattern in $Patterns) { if ($entry.Name -like $pattern) { $matched = $true; break } }
        if (-not $matched) { continue }
        if ($EntryType -eq 'directory' -and -not $entry.PSIsContainer) { continue }
        if ($EntryType -eq 'file' -and $entry.PSIsContainer) { continue }
        $literal = Join-Path $Directory $entry.Name
        try { $item = Get-Item -LiteralPath $literal -Force -ErrorAction Stop } catch { $item = $entry }
        $itemKey = [IO.Path]::GetFullPath($item.FullName).TrimEnd('\')
        $reason = $null
        if ($retained.ContainsKey($itemKey)) { $reason = $retained[$itemKey] }
        elseif (Test-IsExcludedPath $item.FullName) { $reason = 'protected' }
        elseif (-not $item.PSIsContainer -and (Test-ProtectedFileExtension $item.Name)) { $reason = 'protected' }
        elseif ($cutoff -and $item.LastWriteTime -ge $cutoff) { $reason = 'not stale' }
        if (-not $reason -and $script:BusyCachePaths) {
            foreach ($busy in $script:BusyCachePaths) {
                if ([Bakunawa.Scanner]::Within($item.FullName, $busy) -or [Bakunawa.Scanner]::Within($busy, $item.FullName)) { $reason = 'in use'; break }
            }
        }
        $bytes = $null
        try { $bytes = [long]([Bakunawa.Scanner]::Inspect($item.FullName, [string[]]@(Get-CoreExcludedPaths))).Bytes } catch { }
        [PSCustomObject]@{ FullName = $item.FullName; Name = $entry.Name; Bytes = $bytes; IsContainer = [bool]$item.PSIsContainer; Reason = $reason }
    }
}

# Downloads maintenance targets. Downloads is a hard-excluded known folder
# (Get-ExcludedPaths), so nothing here may route through Test-IsExcludedPath or
# Expand-WildcardPath, which consult it on every ancestor. Two fixed trees
# only, direct children only (never recursion): old installers at the
# Downloads root, and the portable app's binaries in its own app folder. The
# C:-only guard below is deliberately NOT an exclusion consult: IsAllowedPath
# rejects non-C: and reparse paths without looking at the exclusion list, so
# the user-requested Downloads scope is reachable while any other drive or
# junction never is. Everything else under Downloads is conservatively kept,
# including portable apps that normally reinstall by dropping a new exe beside
# themselves. Returns matches with Bytes so clear and measure agree.
# The Downloads scope is a hard-excluded known folder, so Scanner.Inspect with the
# default exclusion list always rejects product files there ("Protected cleanup target").
# These two fixed trees are the requested Downloads scope; size and delete them with
# that scope minus the Downloads exclusion itself, while keeping every other protection
# (C:-only, reparse-point, protected-extension, age checks). Measurement and deletion
# must use the same list, so both call this helper.
function Get-DownloadsScopeExclusions {
    [CmdletBinding()]
    param()
    $downloads = Join-EnvPath 'USERPROFILE' 'Downloads'
    $core = @(Get-CoreExcludedPaths)
    $scoped = [string[]]@(
        foreach ($excluded in $core) {
            if (-not ([Bakunawa.Scanner]::Within($excluded, $downloads) -or [Bakunawa.Scanner]::Within($downloads, $excluded))) {
                $excluded
            }
        }
    )
    if ($scoped.Count -eq 0 -and $core.Count -gt 0) {
        # Only reachable when the user's Downloads exclusion is the entire list:
        # an empty exclusion list would also admit unintended paths, so keep one
        # non-Downloads exclusion as a fail-closed guard.
        $scoped = [string[]]@('C:\Windows')
    }
    return $scoped
}

function Get-DownloadsMaintenanceMatches {
    [CmdletBinding()]
    param([string]$Category = 'Package Maintenance')
    $downloads = Join-EnvPath 'USERPROFILE' 'Downloads'
    $matches = [System.Collections.Generic.List[object]]::new()
    if (-not $downloads -or -not (Test-Path -LiteralPath $downloads -PathType Container)) { return @() }
    # Reject the whole scope before enumerating anything: a junctioned or
    # off-C: Downloads root must never be enumerated for deletion candidates.
    if (-not [Bakunawa.Scanner]::IsAllowedPath($downloads)) {
        Register-SkippedItem -Reason ([Bakunawa.Scanner]::PathIssue($downloads)) -Target $downloads
        return @()
    }
    # Downloads is a hard-excluded known folder (Get-ExcludedPaths), so Scanner.Inspect
    # with the default exclusion list always rejects product files here ("Protected
    # cleanup target"). These two fixed trees are the requested Downloads scope; size
    # them with that scope minus the Downloads exclusion itself, while keeping every
    # other protection (C:-only, reparse-point, protected-extension, age checks).
    $scopeExclusions = @(Get-DownloadsScopeExclusions)
    $installerPatterns = @('*.Installer.exe', '*Setup*.exe', '*Install*.exe', '*Telegram*.exe', '*-setup.exe', '*.msi')
    $installerCutoff = (Get-Date).AddDays(-30)
    try { $files = @(Get-ChildItem -LiteralPath $downloads -File -Force -ErrorAction Stop) }
    catch { Register-CleanupError -Path $downloads -Category $Category -Message $_.Exception.Message; return @() }
    foreach ($file in $files) {
        $matched = $false
        foreach ($pattern in $installerPatterns) { if ($file.Name -like $pattern) { $matched = $true; break } }
        if (-not $matched) { continue }
        $reason = $null
        if (Test-ProtectedFileExtension $file.Name) { $reason = 'protected' }
        elseif ($file.LastWriteTime -ge $installerCutoff) { $reason = 'not stale' }
        $bytes = $null
        try { $bytes = [long]([Bakunawa.Scanner]::Inspect($file.FullName, $scopeExclusions)).Bytes } catch { }
        $matches.Add([PSCustomObject]@{ FullName = $file.FullName; Name = $file.Name; Bytes = $bytes; IsContainer = $false; Reason = $reason })
    }
    # The portable app keeps its session in tdata beside the executable, so deleting
    # the exe beside it breaks the app until it self-updates. Only the install
    # binaries in the app root are candidates; tdata and every other file stay.
    $appDir = Join-Path $downloads 'Telegram Desktop\AyuGram'
    if ($appDir -and (Test-Path -LiteralPath $appDir -PathType Container)) {
        # An app folder reached through a junction must never be swept as if
        # it were the real install directory.
        if (-not [Bakunawa.Scanner]::IsAllowedPath($appDir)) {
            Register-SkippedItem -Reason ([Bakunawa.Scanner]::PathIssue($appDir)) -Target $appDir
        } else {
        try { $appFiles = @(Get-ChildItem -LiteralPath $appDir -File -Force -ErrorAction Stop) }
        catch { Register-CleanupError -Path $appDir -Category $Category -Message $_.Exception.Message; $appFiles = @() }
        foreach ($file in $appFiles) {
            if ($file.Name -notin @('AyuGram.exe', 'Updater.exe') -and $file.Name -notlike '*.msi' -and $file.Name -notlike '*.zip' -and $file.Name -notlike '*.msix' -and $file.Name -notlike '*.appx') { continue }
            $reason = $null
            if (Test-ProtectedFileExtension $file.Name) { $reason = 'protected' }
            elseif ($file.LastWriteTime -ge $installerCutoff) { $reason = 'not stale' }
            $bytes = $null
            try { $bytes = [long]([Bakunawa.Scanner]::Inspect($file.FullName, $scopeExclusions)).Bytes } catch { }
            $matches.Add([PSCustomObject]@{ FullName = $file.FullName; Name = $file.Name; Bytes = $bytes; IsContainer = $false; Reason = $reason })
        }
        }
    }
    return @($matches)
}

function Clear-DownloadsMaintenance {
    [CmdletBinding()]
    param()
    $cat = 'Package Maintenance'
    $n = 0
    $scopeExclusions = Get-DownloadsScopeExclusions
    foreach ($match in @(Get-DownloadsMaintenanceMatches -Category $cat)) {
        if ($match.Reason) {
            $detail = Get-TransientSkipDetail -Reason $match.Reason -MinAgeDays 30
            Register-SkippedItem -Reason $detail -Target $match.FullName -Category $cat -Bytes $match.Bytes
            Add-CleanupRecord -Path $match.FullName -Category $cat -Bytes $match.Bytes -Reason $match.Reason -Detail $detail
            continue
        }
        try {
            $size = Remove-ItemSafely -Path $match.FullName -Reason $cat -Exclusions $scopeExclusions -Preview:$script:IsPreview
            $script:BytesFreed += $size
            $script:TaskBytes += $size
            $script:TaskCleared++
            if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
            if (-not $script:CategorySizes.ContainsKey($cat)) { $script:CategorySizes[$cat] = [long]0 }
            $script:CategorySizes[$cat] += [long]$size
            Write-CommandLog $(if ($script:IsPreview) { 'PREVIEW' } else { 'PROCESSED' }) "$($match.FullName) ($(Format-FileSize $size))"
            $n++
        } catch {
            Register-CleanupError -Path $match.FullName -Category $cat -Message $_.Exception.Message
        }
    }
    return $n
}

# Check-then-delete for install-staging leftovers. Measure-AndClear cannot do this job:
# it clears a directory's children and ignores non-containers, so a staging file would
# survive and a staging folder's container would be emptied instead of the folder.
function Clear-TransientEntries {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Directory,
        [Parameter(Mandatory)][string[]]$Patterns,
        [ValidateSet('any','file','directory')][string]$EntryType = 'any',
        [ValidateRange(0, 3650)][int]$MinAgeDays = 0,
        [ValidateRange(0, 10000)][int]$KeepLatest = 0,
        [string]$KeepTargetOf = '',
        [string]$Category = 'Dev Caches'
    )
    $count = 0
    foreach ($match in @(Get-TransientEntryMatches -Directory $Directory -Patterns $Patterns -EntryType $EntryType -MinAgeDays $MinAgeDays -KeepLatest $KeepLatest -KeepTargetOf $KeepTargetOf)) {
        if ($match.Reason) {
            $detail = Get-TransientSkipDetail -Reason $match.Reason -MinAgeDays $MinAgeDays
            Register-SkippedItem -Reason $detail -Target $match.FullName -Category $Category -Bytes $match.Bytes
            Add-CleanupRecord -Path $match.FullName -Category $Category -Bytes $match.Bytes -Reason $match.Reason -Detail $detail
            continue
        }
        try {
            # Directory entries were gated by Get-TransientEntryMatches (entry
            # extension, age, busy); staging trees legitimately hold package.json.
            $size = Remove-ItemSafely -Path $match.FullName -Reason $Category -Preview:$script:IsPreview -AllowProtectedContent:($match.IsContainer)
            $script:BytesFreed += $size
            $script:TaskBytes += $size
            $script:TaskCleared++
            if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
            if (-not $script:CategorySizes.ContainsKey($Category)) { $script:CategorySizes[$Category] = [long]0 }
            $script:CategorySizes[$Category] += [long]$size
            Write-CommandLog $(if ($script:IsPreview) { 'PREVIEW' } else { 'PROCESSED' }) "$($match.FullName) ($(Format-FileSize $size))"
            $count++
        } catch {
            Register-CleanupError -Path $match.FullName -Category $Category -Message $_.Exception.Message
        }
    }
    return $count
}

# Read-only accessor for collected cleanup errors (post-run reporting / diagnostics).
# Emits elements directly - callers normalize with @(); do NOT comma-wrap (double-wrap bug).
function Get-CleanupErrorLog {
    [CmdletBinding()]
    param()
    if ($script:Errors) { return @($script:Errors) }
}

# Private helper: clear one entry-mode definition. 0 when the definition is not
# entry-mode, so contents-mode definitions keep their existing behaviour.
function Clear-EntryDefinition {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$App, [string]$Category)
    if ($App.Mode -ne 'entry' -or -not $App.EntryPatterns) { return 0 }
    $ageDays = Get-TransientAgeDays -Override $App.MinAgeDays
    $cleared = 0
    foreach ($dir in @(Expand-WildcardPath -Path $App.Path -DirectoriesOnly)) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        # Get-TransientEntryMatches enforces the exclusion list, IsAllowedPath, the
        # age cutoff and busy-cache checks; Clear-TransientEntries deletes via
        # Remove-ItemSafely, which honours $script:IsPreview.
        $cleared += Clear-TransientEntries -Directory $dir -Patterns @($App.EntryPatterns) `
            -EntryType $App.EntryType -MinAgeDays $ageDays -KeepLatest ($App.KeepLatest) -KeepTargetOf ([string]$App.KeepTargetOf) -Category $Category
    }
    return $cleared
}

# Private helper: resolve an app-definition path through the same placeholder
# expansion the clear functions use, so preview and execution agree on one path.
function Expand-AppDefinitionPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $expandedPath = $Path -replace '\{username\}',$env:USERNAME
    $expandedPath = $expandedPath -replace '\{appdata\}', $env:APPDATA
    $expandedPath = $expandedPath -replace '\{localappdata\}', $env:LOCALAPPDATA
    $expandedPath = $expandedPath -replace '\{programdata\}', $env:PROGRAMDATA
    $expandedPath = $expandedPath -replace '\{commonprogramfiles\}', $env:COMMONPROGRAMFILES
    $expandedPath = $expandedPath -replace '\{systemdrive\}', $env:SYSTEMDRIVE
    $expandedPath = $expandedPath -replace '\{windows\}', $env:WINDIR
    return $expandedPath
}

function Measure-AndClear {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Path, [switch]$EnsureDirectory, [AllowEmptyString()][string]$Category)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not [Bakunawa.Scanner]::IsAllowedPath($Path)) {
        Register-SkippedItem -Reason 'C: only; linked, offline or inaccessible paths are skipped' -Target $Path
        $script:TaskSkipped++
        Add-CleanupRecord -Path $Path -Category $Category -Reason (Get-CleanupFailureReason ([Bakunawa.Scanner]::PathIssue($Path))) -Detail ([Bakunawa.Scanner]::PathIssue($Path))
        return $false
    }
    $Path = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($script:ProcessedCacheRoots -and $script:ProcessedCacheRoots.Contains($Path)) {
        Register-SkippedItem -Reason 'Already processed in this run' -Target $Path
        $script:TaskSkipped++
        Add-CleanupRecord -Path $Path -Category $Category -Reason 'already-processed' -Detail 'Root was cleared earlier in this run'
        return $false
    }
    foreach ($busy in $script:BusyCachePaths) {
        if ([Bakunawa.Scanner]::Within($Path, $busy) -or [Bakunawa.Scanner]::Within($busy, $Path)) {
            Register-SkippedItem -Reason 'Close the owning app to clean this cache' -Target $Path
            $script:TaskSkipped++
            $bytes = $null
            try { $bytes = ([Bakunawa.Scanner]::Inspect($Path, [string[]]@(Get-CoreExcludedPaths))).Bytes } catch { }
            Add-CleanupRecord -Path $Path -Category $Category -Bytes $bytes -Reason 'in use' -Detail 'Owning application is running'
            return $false
        }
    }
    if (Test-IsExcludedPath $Path) {
        Register-SkippedItem -Reason 'Path is excluded from cleanup' -Target $Path
        $script:TaskSkipped++
        Add-CleanupRecord -Path $Path -Category $Category -Reason 'protected' -Detail 'Protected folder or exclusion'
        return $false
    }
    try {
        try { $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
        catch [Management.Automation.ItemNotFoundException] {
            if ($EnsureDirectory -and -not $script:IsPreview -and [Bakunawa.Scanner]::IsAllowedPath($Path)) {
                New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
                $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
            } else { return $false }
        }
        if (-not $item.PSIsContainer) { return $false }
        Write-ReviewLine ("{0}: {1}" -f $(if ($script:IsPreview) { 'Measuring' } else { 'Processing' }), $Path) -ForegroundColor Gray
        # Preserve the cache root and process siblings independently when one is locked.
        $size = 0L; $processed = 0; $failed = 0
        foreach ($item in (Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)) {
            # A child that is excluded, or that holds an exclusion, is left alone:
            # sweeping the parent must not take a protected path with it.
            if (Test-PathProtectedByExclusion $item.FullName) {
                Register-SkippedItem -Reason 'Path is excluded from cleanup' -Target $item.FullName
                $script:TaskSkipped++
                continue
            }
            try {
                $size += Remove-ItemSafely -Path $item.FullName -Reason $(if ($Category) { $Category } else { 'Cache cleanup' }) -Preview:$script:IsPreview
                $processed++
            } catch { $failed++; Register-CleanupError -Path $item.FullName -Category $Category -Message $_.Exception.Message }
        }
        if ($processed -eq 0) { return $false }
        # Only a fully cleared root is marked processed. A partial failure keeps the
        # root retryable on a later call in the same process instead of silently
        # abandoning the failed children.
        if ($failed -eq 0) {
            if ($null -eq $script:ProcessedCacheRoots) { $script:ProcessedCacheRoots = New-TrackedSet }
            [void]$script:ProcessedCacheRoots.Add($Path)
        }
        $script:BytesFreed += $size
        if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
        if ($Category) { $script:CategorySizes[$Category] += $size }
        $script:TaskCleared++; $script:TaskBytes += $size
        Write-CommandLog $(if ($script:IsPreview) { 'PREVIEW' } else { 'PROCESSED' }) "$Path ($(Format-FileSize $size))"
        return $true
    } catch {
        Register-CleanupError -Path $Path -Category $Category -Message $_.Exception.Message
        return $false
    }
}

function Get-CleanupTasks {
    [CmdletBinding()]
    param([ValidateSet('Standard','Aggressive')][string]$Mode = 'Standard')
    $tasks = [System.Collections.Generic.List[System.Object]]::new()
    $null = $tasks.Add([PSCustomObject]@{ Name = 'System Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Browser Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'App Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Dev Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'AI Agent Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Game Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Browser Automation Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Package Manager Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Cloud Sync' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Creative Apps' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Productivity' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'DevOps Tools' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'GPU/Shell Caches' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Recycle Bin' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Thumbnail Cache' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Log Files' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Empty/Stale Folders' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Orphan Scan' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'User Hidden Folders' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Scoop Cache' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Rust Cargo Cache' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Go Module Cache' })
    $null = $tasks.Add([PSCustomObject]@{ Name = 'Bun Cache' })
    if ($Mode -eq 'Aggressive') {
        # Aggressive-only Windows maintenance. The dispatch arms already existed in
        # Invoke-CleanupRun and Get-CleanupPotential; these names light them up.
        $null = $tasks.Add([PSCustomObject]@{ Name = 'Prefetch' })
        $null = $tasks.Add([PSCustomObject]@{ Name = 'DISM' })
        $null = $tasks.Add([PSCustomObject]@{ Name = 'Event Logs + Font Cache' })
        $null = $tasks.Add([PSCustomObject]@{ Name = 'Package Maintenance' })
        # Explicit Aggressive targets: Hermes, Chromium/Brave Default profiles,
        # Teams EBWebView profiles, uv archive environments and OmniRoute call logs.
        $null = $tasks.Add([PSCustomObject]@{ Name = 'Aggressive Targets' })
    }
    return @($tasks)
}

function Get-CleanupPotential {
    [CmdletBinding()]
    param([ValidateSet('Standard','Aggressive')][string]$Mode = 'Standard', [string]$TaskName)
    $results = [System.Collections.Generic.List[System.Object]]::new()
    $tasks = Get-CleanupTasks -Mode $Mode
    if ($TaskName) { $tasks = @($tasks | Where-Object { $_.Name -eq $TaskName }) }
    foreach ($task in $tasks) {
        # $currentTask, never $taskName: reassigning the typed [string]$TaskName
        # parameter to $task.Name makes PowerShell re-validate it on the next
        # loop iteration and throw ParameterArgumentTransformationError.
        $currentTask = $task.Name
        $status = 'ok'
        $bytes = 0L
        $count = 0
        switch ($currentTask) {
            'System Caches' {
                # Mirror Clear-SystemCaches: same roots, same dedupe and stale gate
                # for the temp/tmp scratch roots.
                # WER containers are measured by the dated specs below, not wholesale.
                $sysTargets = @(
                    (Get-EnvPath 'TEMP'), (Join-EnvPath 'LOCALAPPDATA' 'Temp'),
                    $script:SysLoc.WindowsTemp, (Join-EnvPath 'LOCALAPPDATA' 'CrashDumps'),
                    $script:SysLoc.NetDownloader, $script:SysLoc.SoftDistDL, $script:SysLoc.DeliveryOpt,
                    (Join-Path (Get-EnvPath 'SystemDrive') 'temp'),
                    (Join-Path (Get-EnvPath 'SystemDrive') 'tmp')
                ) | Where-Object { $_ } | ForEach-Object { Resolve-FullPath $_ } |
                    Where-Object { $_ -notmatch '^[A-Za-z]:\\(temp|tmp)$' -or (Test-DirectoryFullyStale $_) } |
                    Select-Object -Unique
                foreach ($t in $sysTargets) {
                    if ($t -and (Test-Path -LiteralPath $t -PathType Container)) {
                        $bytes += Get-DirectorySize $t
                        $count++
                    }
                }
                # Report* directories and *.dmp dumps are disposable individually, so
                # measuring the WER/LiveKernel containers themselves would report live
                # diagnostic data. .dmp files are crash artifacts, not diagnostics in
                # use, so they age out after 2 days rather than the scan default.
                $datedSpecs = @(
                    @{ Dir = $script:SysLoc.WerArchive;     Patterns = @('Report*'); Type = 'directory'; MinAgeDays = 0 },
                    @{ Dir = $script:SysLoc.WerQueue;       Patterns = @('Report*'); Type = 'directory'; MinAgeDays = 0 },
                    @{ Dir = $script:SysLoc.LiveKernel;     Patterns = @('*.dmp');   Type = 'file';       MinAgeDays = 2 }
                )
                foreach ($spec in $datedSpecs) {
                    $dir = $spec.Dir
                    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
                    $ageDays = if ($spec.MinAgeDays -gt 0) { Get-TransientAgeDays -Override $spec.MinAgeDays } else { Get-TransientAgeDays }
                    foreach ($match in @(Get-TransientEntryMatches -Directory $dir -Patterns $spec.Patterns -EntryType $spec.Type -MinAgeDays $ageDays)) {
                        if ($match.Reason -or $null -eq $match.Bytes) { continue }
                        $bytes += [long]$match.Bytes
                        $count++
                    }
                }
            }
            'Browser Caches' {
                # Source from app definitions so Brave/Opera/Vivaldi/etc. are
                # fully covered (the prior hardcoded list missed them).
                $applist = Get-AllAppDefinitions -Category 'Browser Caches'
                foreach ($app in $applist) {
                    if (-not $app.Path) { continue }
                    $expandedPath = $app.Path -replace '{username}',$env:USERNAME
                    $expandedPath = $expandedPath -replace '{appdata}', $env:APPDATA
                    $expandedPath = $expandedPath -replace '{localappdata}', $env:LOCALAPPDATA
                    $expandedPath = $expandedPath -replace '{programdata}', $env:PROGRAMDATA
                    $expandedPath = $expandedPath -replace '{systemdrive}', $env:SYSTEMDRIVE
                    foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $resolved -PathType Container) {
                            $bytes += Get-DirectorySize $resolved
                            $count++
                        }
                    }
                }
            }
            'App Caches' {
                $applist = Get-AllAppDefinitions -Category 'App Caches'
                foreach ($app in $applist) {
                    if (-not $app.Name) { continue }
                    $expandedPath = Expand-AppDefinitionPath -Path $app.Path
                    if ($app.Mode -eq 'entry') {
                        if (-not $app.EntryPatterns) { continue }
                        $ageDays = Get-TransientAgeDays -Override $app.MinAgeDays
                        foreach ($dir in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                            if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
                            foreach ($match in @(Get-TransientEntryMatches -Directory $dir -Patterns @($app.EntryPatterns) -EntryType $app.EntryType -MinAgeDays $ageDays -KeepLatest ($app.KeepLatest) -KeepTargetOf ([string]$app.KeepTargetOf))) {
                                if ($match.Reason -or $null -eq $match.Bytes) { continue }
                                $bytes += [long]$match.Bytes
                                $count++
                            }
                        }
                        continue
                    }
                    foreach ($resolvedPath in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if ($resolvedPath) { $bytes += Get-DirectorySize $resolvedPath; $count++ }
                    }
                }
            }
            'AI Agent Caches' {
                # Cleanup only removes targeted temp patterns older than the guardrail,
                # so measuring whole directories over-reported this category badly.
                foreach ($app in @(Get-AllAppDefinitions -Category 'AI Agent Caches')) {
                    if (-not $app.Path) { continue }
                    if ($app.Mode -eq 'entry') {
                        if (-not $app.EntryPatterns) { continue }
                        $ageDays = Get-TransientAgeDays -Override $app.MinAgeDays
                        foreach ($d in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
                            if (-not $d -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }
                            foreach ($match in @(Get-TransientEntryMatches -Directory $d -Patterns @($app.EntryPatterns) -EntryType $app.EntryType -MinAgeDays $ageDays -KeepLatest ($app.KeepLatest) -KeepTargetOf ([string]$app.KeepTargetOf))) {
                                if ($match.Reason -or $null -eq $match.Bytes) { continue }
                                $bytes += [long]$match.Bytes
                                $count++
                            }
                        }
                        continue
                    }
                    $ageDays = if ($app.MinAgeDays -gt 0) { $app.MinAgeDays } else { 3 }
                    foreach ($d in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
                        if (-not $d -or -not (Test-Path -LiteralPath $d -PathType Container)) { continue }
                        foreach ($match in @(Get-TransientEntryMatches -Directory $d -Patterns $script:TargetedPatterns -EntryType 'file' -MinAgeDays $ageDays)) {
                            if ($match.Reason -or $null -eq $match.Bytes) { continue }
                            $bytes += [long]$match.Bytes
                            $count++
                        }
                    }
                }
            }
            'Dev Caches' {
                # Mirror Clear-DevCaches' hardcoded devDirs list.
                $devPotentialDirs = @(
                (Join-EnvPath 'LOCALAPPDATA' 'npm' '_logs'),
                (Join-EnvPath 'LOCALAPPDATA' 'pip' 'Cache'),
                (Join-EnvPath 'LOCALAPPDATA' 'NuGet' 'v3' 'http-cache'),
                (Join-EnvPath 'LOCALAPPDATA' 'Yarn' 'Cache'),
                (Join-EnvPath 'LOCALAPPDATA' 'dotnet' 'NuGet' 'v2' 'http-cache'),
                (Join-EnvPath 'APPDATA' 'Code' 'Cache'),
                (Join-EnvPath 'USERPROFILE' '.android' 'cache')
            )
                foreach ($d in $devPotentialDirs) {
                    if ($d -and (Test-Path -LiteralPath $d -PathType Container)) {
                        $bytes += Get-DirectorySize $d
                        $count++
                    }
                }
                # Mirror Clear-DevCaches: bun/npm/yarn scratch files in the temp root, aged matches only.
                $tmpRoot = Join-EnvPath 'LOCALAPPDATA' 'Temp'
                if ($tmpRoot -and (Test-Path -LiteralPath $tmpRoot -PathType Container)) {
                    foreach ($pat in @('.bun-*', 'npm-*', 'yarn-*')) {
                        foreach ($match in @(Get-TransientEntryMatches -Directory $tmpRoot -Patterns @($pat) -EntryType 'file' -MinAgeDays 1)) {
                            if ($match.Reason -or $null -eq $match.Bytes) { continue }
                            $bytes += [long]$match.Bytes
                            $count++
                        }
                    }
                }
                # Process every Dev Caches app definition across app-definitions/*.json
                $extendedDefs = Get-AllAppDefinitions -Category 'Dev Caches'
                foreach ($app in $extendedDefs) {
                    if (-not $app.Name) { continue }
                    try {
                        $expandedPath = $app.Path -replace '{username}',$env:USERNAME
                        $expandedPath = $expandedPath -replace '{appdata}', $env:APPDATA
                        $expandedPath = $expandedPath -replace '{localappdata}', $env:LOCALAPPDATA
                        $expandedPath = $expandedPath -replace '{programdata}', $env:PROGRAMDATA
                        $expandedPath = $expandedPath -replace '{commonprogramfiles}', $env:COMMONPROGRAMFILES
                        $expandedPath = $expandedPath -replace '{systemdrive}', $env:SYSTEMDRIVE
                        $expandedPath = $expandedPath -replace '{windows}', $env:WINDIR
                        # Mirror Clear-MavenPartialArtifacts: incomplete downloads only,
                        # never the dependency store itself. Same *.part/*.lastUpdated
                        # predicate as the deleter, walked with Get-ChildItem so the
                        # Scanner type filter cannot drop the markers before counting.
                        if ($app.Name -eq 'Maven Repository') {
                            if (Test-Path -LiteralPath $expandedPath -PathType Container) {
                                $mavenFiles = @(Get-ChildItem -LiteralPath $expandedPath -Recurse -File -Force -ErrorAction SilentlyContinue |
                                    Where-Object { $_.Name -like '*.part' -or $_.Name -like '*.lastUpdated' })
                                foreach ($mf in $mavenFiles) {
                                    if (Test-IsExcludedPath $mf.FullName) { continue }
                                    $bytes += [long]$mf.Length
                                    $count++
                                }
                            }
                            continue
                        }
                        # Entry-mode locations name a container of disposable leftovers.
                        # Measuring the container itself would report unrelated data.
                        if ($app.Mode -eq 'entry') {
                            if (-not $app.EntryPatterns) { continue }
                            $ageDays = Get-TransientAgeDays -Override $app.MinAgeDays
                            foreach ($dir in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                                if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
                                foreach ($match in @(Get-TransientEntryMatches -Directory $dir -Patterns @($app.EntryPatterns) -EntryType $app.EntryType -MinAgeDays $ageDays -KeepLatest ($app.KeepLatest) -KeepTargetOf ([string]$app.KeepTargetOf))) {
                                    if ($match.Reason -or $null -eq $match.Bytes) { continue }
                                    $bytes += [long]$match.Bytes
                                    $count++
                                }
                            }
                            continue
                        }
                        foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                            if (Test-Path -LiteralPath $resolved -PathType Container) {
                                $bytes += Get-DirectorySize $resolved
                                $count++
                            }
                        }
                    } catch {
                        Register-CleanupError -Path $expandedPath -Category 'Potential Scan' -Message $_.Exception.Message
                    }
                }
            }
            'User Hidden Folders' {
                # Mirror the cleanup arm's actual targets.
                foreach ($h in @((Join-EnvPath 'USERPROFILE' '.cache'),
                                 (Join-EnvPath 'USERPROFILE' '.config' 'cache'),
                                 (Join-EnvPath 'LOCALAPPDATA' 'VirtualStore'))) {
                    if ($h -and (Test-Path -LiteralPath $h -PathType Container)) {
                        $bytes += Get-DirectorySize $h
                        $count++
                    }
                }
            }
            'Scoop Cache' {
                # Mirror the cleanup arm: only scoop\cache is cleared; scoop\apps
                # holds installed applications and is never reclaimed.
                $scoopDir = (Join-EnvPath 'USERPROFILE' 'scoop' 'cache')
                if ($scoopDir -and (Test-Path -LiteralPath $scoopDir -PathType Container)) {
                    $bytes += Get-DirectorySize $scoopDir
                    $count++
                }
            }
            'Rust Cargo Cache' {
                # Mirror the cleanup arm: only .cargo\registry\cache is cleared.
                $cargoDir = (Join-EnvPath 'USERPROFILE' '.cargo' 'registry' 'cache')
                if ($cargoDir -and (Test-Path -LiteralPath $cargoDir -PathType Container)) {
                    $bytes += Get-DirectorySize $cargoDir
                    $count++
                }
            }
            'Go Module Cache' {
                # Mirror the cleanup arm: only go\pkg\mod\cache is cleared.
                $goDir = (Join-EnvPath 'USERPROFILE' 'go' 'pkg' 'mod' 'cache')
                if ($goDir -and (Test-Path -LiteralPath $goDir -PathType Container)) {
                    $bytes += Get-DirectorySize $goDir
                    $count++
                }
            }
            'Bun Cache' {
                $bunDir1 = (Join-EnvPath 'USERPROFILE' '.bun' 'install' 'cache')
                $bunDir2 = (Join-EnvPath 'LOCALAPPDATA' 'bun' 'install' 'cache')
                foreach ($bd in @($bunDir1, $bunDir2)) {
                    if ($bd -and (Test-Path -LiteralPath $bd -PathType Container)) {
                        $bytes += Get-DirectorySize $bd
                        $count++
                    }
                }
            }
            { $_ -in @('Game Caches','Browser Automation Caches') } {
                foreach ($app in @(Get-AllAppDefinitions -Category $currentTask)) {
                    foreach ($path in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $path -PathType Container) {
                            $bytes += Get-DirectorySize $path
                            $count++
                        }
                    }
                }
            }
            'Package Manager Caches' {
                foreach ($pmc in @(
                    (Join-EnvPath 'APPDATA' 'npm-cache'),
                    # %LOCALAPPDATA%\pip\Cache is the same directory as the old
                    # %USERPROFILE%\AppData\Local\pip\Cache entry; listing both
                    # double-counted the estimate.
                    (Join-EnvPath 'LOCALAPPDATA' 'pip\Cache'),
                    (Join-EnvPath 'USERPROFILE' '.cache\huggingface'),
                    (Join-EnvPath 'LOCALAPPDATA' 'huggingface\cache')
                )) {
                    if ($pmc -and (Test-Path -LiteralPath $pmc -PathType Container)) {
                        $bytes += Get-DirectorySize $pmc
                        $count++
                    }
                }
            }
            'Prefetch' {
                $pf = $script:SysLoc.Prefetch
                if ($pf -and (Test-Path -LiteralPath $pf -PathType Container)) {
                    $bytes = Get-DirectorySize $pf
                    $count = 1
                }
            }
            'Event Logs + Font Cache' {
                # Event logs are retained; only the font cache is reclaimable here.
                $fc = Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'FontCache'
                if ($fc -and (Test-Path -LiteralPath $fc -PathType Container)) {
                    $bytes = Get-DirectorySize $fc
                    $count = 1
                }
            }
            'DISM' {
                # Component-store savings depend on servicing history and are not
                # predictable; reported as no estimate rather than a guess.
            }
            'Package Maintenance' {
                # Scoop's savings depend on which versions are still cached and are
                # not predictable; reported as no estimate rather than a guess.
                # The Downloads installers are measured so the user sees the reclaim.
                foreach ($match in @(Get-DownloadsMaintenanceMatches -Category 'Package Maintenance')) {
                    if ($match.Reason -or $null -eq $match.Bytes) { continue }
                    $bytes += [long]$match.Bytes
                    $count++
                }
            }
            'Aggressive Targets' {
                # Mirror Clear-AggressiveTargets: measure only the disposable bytes.
                $agg = Get-AggressiveTargetsPotential
                $bytes += [long]$agg.Bytes
                $count += [int]$agg.Count
            }
            'GPU/Shell Caches' {
                # Must mirror Clear-GpuAndShellCaches.
                foreach ($g in @((Join-EnvPath 'LOCALAPPDATA' 'NVIDIA' 'DXCache'),
                                  (Join-EnvPath 'LOCALAPPDATA' 'NVIDIA' 'GLCache'),
                                  (Join-EnvPath 'LOCALAPPDATA' 'AMD' 'DxCache'),
                                  (Join-EnvPath 'LOCALAPPDATA' 'AMD' 'VkCache'),
                                  (Join-EnvPath 'LOCALAPPDATA' 'D3DSCache'))) {
                    if ($g -and (Test-Path -LiteralPath $g -PathType Container)) {
                        $bytes += Get-DirectorySize $g
                        $count++
                    }
                }
            }
            'Log Files' {
                # Must mirror Clear-SystemLogFiles: event logs and C:\Windows\Logs are
                # retained, so measuring them here would over-report the category.
                foreach ($l in @((Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'WebCache'),
                                  (Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'IECompatCache'))) {
                    if ($l -and (Test-Path -LiteralPath $l -PathType Container)) {
                        $bytes += Get-DirectorySize $l
                        $count++
                    }
                }
                # Bakunawa's own logs: only individual files older than 24 hours are in scope.
                $ownLogs = Join-EnvPath 'LOCALAPPDATA' 'Bakunawa' 'Logs'
                if ($ownLogs -and (Test-Path -LiteralPath $ownLogs -PathType Container)) {
                    foreach ($match in @(Get-TransientEntryMatches -Directory $ownLogs -Patterns @('*.txt') -EntryType 'file' -MinAgeDays 1)) {
                        if ($match.Reason -or $null -eq $match.Bytes) { continue }
                        $bytes += [long]$match.Bytes
                        $count++
                    }
                }
            }
            'Thumbnail Cache' {
                # Mirror Clear-ThumbnailCache: only thumbcache_*.db + IconCache.db.
                $thumbDir = (Join-EnvPath 'LOCALAPPDATA' 'Microsoft\Windows\Explorer')
                if ($thumbDir -and (Test-Path -LiteralPath $thumbDir -PathType Container)) {
                    foreach ($tf in @(Get-ChildItem -LiteralPath $thumbDir -File -Force -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -like 'thumbcache_*.db' -or $_.Name -ieq 'IconCache.db' })) {
                        if (Test-IsExcludedPath $tf.FullName) { continue }
                        $bytes += [long]$tf.Length
                        $count++
                    }
                }
            }
            'Empty/Stale Folders' {
                # Measure empty directories in approved stale-cleanup roots
                $staleRoots = @(
                    (Join-EnvPath 'LOCALAPPDATA' 'Temp'),
                    (Join-EnvPath 'APPDATA' 'Microsoft' 'Windows' 'Recent')
                )
                foreach ($root in $staleRoots) {
                    if ($root -and (Test-Path -LiteralPath $root -PathType Container)) {
                        try {
                            $emptyDirs = @([Bakunawa.Scanner]::Walk($root, [string[]]@(Get-CoreExcludedPaths)) |
                                Where-Object { $_.Kind -eq 'EmptyDirectory' -and $_.Complete })
                            foreach ($dir in $emptyDirs) {
                                $bytes += 0  # Empty dirs are 0 bytes, but count them
                                $count++
                            }
                        } catch {
                            # Silently continue on access errors
                        }
                    }
                }
            }
            'Orphan Scan' {
                # Call Phase 3's rewritten Find-OrphanFolders to get real orphan findings (Tier1+2/3)
                try {
                    $orphanFindings = Find-OrphanFolders
                    if ($orphanFindings) {
                        # Mirror Clear-CachedOrphans' eligibility gate; Tier2/3 findings without evidence are not deleted.
                        foreach ($orphan in @($orphanFindings | Where-Object { $_.SafeDelete -and $_.EvidenceRule })) {
                            $bytes += $orphan.Size
                            $count++
                        }
                    }
                } catch {
                    Register-CleanupError -Path 'Orphan Scan' -Category 'Orphan Scan' -Message $_.Exception.Message
                    $bytes = 0
                    $count = 0
                }
            }
            'Cloud Sync' {
                $applist = Get-AllAppDefinitions -Category 'Cloud Sync'
                foreach ($app in $applist) {
                    $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                    foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $resolved -PathType Container) {
                            $bytes += Get-DirectorySize $resolved
                            $count++
                        }
                    }
                }
            }
            'Creative Apps' {
                $applist = Get-AllAppDefinitions -Category 'Creative Apps'
                foreach ($app in $applist) {
                    $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                    foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $resolved -PathType Container) {
                            $bytes += Get-DirectorySize $resolved
                            $count++
                        }
                    }
                }
            }
            'Productivity' {
                $applist = Get-AllAppDefinitions -Category 'Productivity'
                foreach ($app in $applist) {
                    $expandedPath = Expand-AppDefinitionPath -Path $app.Path
                    if ($app.Mode -eq 'entry') {
                        if (-not $app.EntryPatterns) { continue }
                        $ageDays = Get-TransientAgeDays -Override $app.MinAgeDays
                        foreach ($dir in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                            if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
                            foreach ($match in @(Get-TransientEntryMatches -Directory $dir -Patterns @($app.EntryPatterns) -EntryType $app.EntryType -MinAgeDays $ageDays -KeepLatest ($app.KeepLatest) -KeepTargetOf ([string]$app.KeepTargetOf))) {
                                if ($match.Reason -or $null -eq $match.Bytes) { continue }
                                $bytes += [long]$match.Bytes
                                $count++
                            }
                        }
                        continue
                    }
                    foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $resolved -PathType Container) {
                            $bytes += Get-DirectorySize $resolved
                            $count++
                        }
                    }
                }
            }
            'DevOps Tools' {
                $applist = Get-AllAppDefinitions -Category 'DevOps Tools'
                foreach ($app in $applist) {
                    $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                    foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                        if (Test-Path -LiteralPath $resolved -PathType Container) {
                            $bytes += Get-DirectorySize $resolved
                            $count++
                        }
                    }
                }
            }
            'Recycle Bin' {
                $bytes = Get-DirectorySize -Path 'C:\$Recycle.Bin'
            }
            default {
                # A task without a measurement arm would otherwise report zero bytes
                # as if nothing were there. Say so instead of guessing.
                $status = 'not-measured'
            }
        }
        [void]$results.Add([PSCustomObject]@{
            Task = $currentTask
            Target = $currentTask
            EstimatedBytes = $bytes
            FileCount = $count
            Status = $status
        })
    }
    return @($results | Sort-Object EstimatedBytes -Descending)
}
function Remove-FilesByPattern {
    [CmdletBinding()]
    param([ValidateNotNullOrEmpty()][string]$Directory, [ValidateNotNullOrEmpty()][string[]]$Patterns, [string]$Category = 'General')
    if (-not (Test-CleanupDirectory $Directory)) { return 0 }
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push([IO.Path]::GetFullPath($Directory))
    $count = 0
    while ($pending.Count) {
        $current = $pending.Pop()
        try {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or (Test-IsExcludedPath $current)) { continue }
            foreach ($child in (Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop)) {
                if ($child.PSIsContainer) { $pending.Push($child.FullName); continue }
                $matches = $false
                foreach ($pattern in $Patterns) { if ($child.Name -like $pattern) { $matches = $true; break } }
                if (-not $matches) { continue }
                try {
                    $size = Remove-ItemSafely -Path $child.FullName -Reason $Category -Preview:$script:IsPreview
                    $script:BytesFreed += $size; $script:TaskBytes += $size; $script:TaskCleared++
                    if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
                    $script:CategorySizes[$Category] += $size
                    $count++
                } catch { Register-CleanupError -Path $child.FullName -Category $Category -Message $_.Exception.Message }
            }
        } catch { Register-CleanupError -Path $current -Category $Category -Message $_.Exception.Message }
    }
    return $count
}

# True when every direct child of a directory predates the configured cleanup age.
# Guards the conventional scratch roots (C:\temp, C:\tmp), which routinely hold a user's
# own install-staging and scratch files and must not be swept just because they are named
# like a temp directory.
function Test-DirectoryFullyStale {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $cutoff = (Get-Date).AddDays(-(Get-TransientAgeDays))
    # An un-enumerable directory (access denied, etc.) cannot be proven stale, so treat
    # it as not-fully-stale rather than sweeping it on a vacuous "every child is old".
    try { $children = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop) }
    catch { return $false }
    if ($children.Count -eq 0) { return $true }
    foreach ($child in $children) { if ($child.LastWriteTime -ge $cutoff) { return $false } }
    return $true
}

function Clear-SystemCaches {
    [CmdletBinding()]
    param()
    $cat = 'System Caches'; $n = 0
    # C:\temp and C:\tmp are conventional scratch roots, not owned temp directories. Only
    # sweep them when nothing in them has been touched since the configured cleanup age.
    foreach ($scratch in @((Join-Path (Get-EnvPath 'SystemDrive') 'temp'),
                            (Join-Path (Get-EnvPath 'SystemDrive') 'tmp'))) {
        if ($scratch -and (Test-Path -LiteralPath $scratch -PathType Container) -and -not (Test-DirectoryFullyStale $scratch)) {
            Register-SkippedItem -Reason 'Scratch root has recent files; not swept as system cache' -Target $scratch
        }
    }
    # Resolve then dedupe: %TEMP% and %LOCALAPPDATA%\Temp are usually the same directory
    $targets = @(
        (Get-EnvPath 'TEMP'), (Join-EnvPath 'LOCALAPPDATA' 'Temp'),
        $script:SysLoc.WindowsTemp, (Join-EnvPath 'LOCALAPPDATA' 'CrashDumps'),
        $script:SysLoc.WerArchive, $script:SysLoc.WerQueue, $script:SysLoc.NetDownloader,
        (Join-Path (Get-EnvPath 'SystemDrive') 'temp'),
        (Join-Path (Get-EnvPath 'SystemDrive') 'tmp')
    ) | Where-Object { $_ } | ForEach-Object { Resolve-FullPath $_ } |
        Where-Object { $_ -notmatch '^[A-Za-z]:\\(temp|tmp)$' -or (Test-DirectoryFullyStale $_) } |
        Select-Object -Unique
    foreach ($t in $targets) { if ($t -and (Measure-AndClear $t -EnsureDirectory -Category $cat)) { $n++ } }
    if (-not [Bakunawa.Scanner]::IsAllowedPath($script:SysLoc.WindowsRoot)) { return $n }
    # The task loop is the planning pass ($script:IsPreview is always true), so the
    # old stop/restart block here never ran: SoftwareDistribution candidates were
    # deleted later, mid-write, and the finally clause restarted nothing. Record the
    # services instead; the execution phase stops them before mutating and restarts
    # them afterwards.
    foreach ($svc in 'wuauserv','bits','dosvc') {
        $s = Get-Service $svc -EA SilentlyContinue
        if ($s -and $s.Status -ne 'Stopped') {
            if ($null -eq $script:PendingServices) { $script:PendingServices = @() }
            $script:PendingServices += $svc
        }
    }
    if ($script:SysLoc.SoftDistDL -and (Measure-AndClear $script:SysLoc.SoftDistDL -EnsureDirectory -Category $cat)) { $n++ }
    if ($script:SysLoc.DeliveryOpt -and (Measure-AndClear $script:SysLoc.DeliveryOpt -EnsureDirectory -Category $cat)) { $n++ }
    # Dated crash artifacts: entry mode, so only the entries old enough to be stale
    # are removed and the containers themselves survive.
    foreach ($wer in @($script:SysLoc.WerArchive, $script:SysLoc.WerQueue)) {
        if (-not $wer -or -not (Test-Path -LiteralPath $wer -PathType Container)) { continue }
        $n += Clear-TransientEntries -Directory $wer -Patterns @('Report*') `
            -EntryType 'directory' -MinAgeDays (Get-TransientAgeDays) -Category $cat
    }
    if ($script:SysLoc.LiveKernel -and (Test-Path -LiteralPath $script:SysLoc.LiveKernel -PathType Container)) {
        # Crash dumps are artifacts, not diagnostics in use: 2 days, not the scan default.
        $n += Clear-TransientEntries -Directory $script:SysLoc.LiveKernel -Patterns @('*.dmp') `
            -EntryType 'file' -MinAgeDays (Get-TransientAgeDays -Override 2) -Category $cat
    }
    $n
}

function Clear-ChromiumCaches {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$UserDataRoot, [AllowEmptyString()][string]$Label)
    $cat = 'Browser Caches'; $n = 0

    if (-not [Bakunawa.Scanner]::IsAllowedPath($UserDataRoot) -or -not (Test-Path -LiteralPath $UserDataRoot -PathType Container)) { return 0 }
    $running = if ($script:RunningProcesses) { $script:RunningProcesses } else { Get-RunningProcessNames }
    $processNames = switch ($Label) { 'Chrome' { @('chrome') } 'Edge' { @('msedge') } 'Brave' { @('brave') } 'Opera' { @('opera') } 'Vivaldi'{ @('vivaldi') } default { @() } }
    if ($processNames.Count -gt 0 -and (Test-AnyProcessRunning -RunningProcesses $running -Names $processNames)) {
        Register-SkippedItem -Reason 'close the browser for a deeper cache cleanup' -Target $Label
        return 0
    }

    $cacheDirs = @('Cache','Code Cache','GPUCache','Media Cache','DawnCache','ShaderCache','GrShaderCache','GraphiteDawnCache','DawnWebGPUCache','Crashpad')

    # Iterate every profile subdirectory (Default, Profile 1, ...) so per-profile
    # caches are actually reached. Fall back to root-level cache dirs only when
    # the root has no profile subdirectories at all (very old profiles).
    $profileDirs = @(Get-ChildItem -LiteralPath $UserDataRoot -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' -or $_.Name -like 'Guest Profile' })
    $targets = if ($profileDirs.Count -gt 0) {
        $profileDirs
    } else {
        @([pscustomobject]@{ FullName = $UserDataRoot })
    }

    foreach ($prof in $targets) {
        foreach ($d in $cacheDirs) {
            $p = Join-Path $prof.FullName $d
            if ($p -and (Measure-AndClear $p -EnsureDirectory -Category $cat)) { $n++ }
        }
    }
    return $n
}

function Clear-AppCaches {
    [CmdletBinding()]
    param()
    $applist = Get-AllAppDefinitions -Category 'App Caches'
    $cat = 'App Caches'; $total = 0

    foreach ($app in $applist) {
        # Skip if any required fields are missing
        if (-not $app.Name) { continue }

        # Expand wildcards in path
        try {
            $expandedPath = $app.Path -replace '\{username\}',$env:USERNAME
            $expandedPath = $expandedPath -replace '\{appdata\}', $env:APPDATA
            $expandedPath = $expandedPath -replace '\{localappdata\}', $env:LOCALAPPDATA
            $expandedPath = $expandedPath -replace '\{programdata\}', $env:PROGRAMDATA
            $expandedPath = $expandedPath -replace '\{commonprogramfiles\}', $env:COMMONPROGRAMFILES
            $expandedPath = $expandedPath -replace '\{systemdrive\}', $env:SYSTEMDRIVE
            $expandedPath = $expandedPath -replace '\{windows\}', $env:WINDIR

            $appsubcat = "$($app.Name) - $($app.Category)"
            if ($app.Mode -eq 'entry') {
                $total += Clear-EntryDefinition -App $app -Category $appsubcat
                continue
            }
            foreach ($resolvedPath in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                if ($resolvedPath) {
                    if (Measure-AndClear $resolvedPath -Category $appsubcat) { $total++ }
                }
            }
        } catch {
            Register-CleanupError -Path $expandedPath -Category $appsubcat -Message $_.Exception.Message
        }
    }
    return $total
}

# Maven's local repository is a dependency store, not a cache: offline builds and
# existing projects resolve against it, so it is never cleared wholesale. Only files
# that are incomplete by definition are reclaimable: *.part (a download that never
# finished) and *.lastUpdated (Maven's fetch-failure markers, rewritten by the next
# resolution attempt). The definition's `java` process gate keeps this off while any
# JVM runs, because Maven runs on one and a build may be mid-resolve.
function Clear-MavenPartialArtifacts {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$RepositoryPath, [string]$Category = 'Dev Caches')
    if ([string]::IsNullOrWhiteSpace($RepositoryPath)) { return 0 }
    if (-not (Test-CleanupDirectory $RepositoryPath)) { return 0 }
    # Same busy gate as Measure-AndClear: a running owner skips the whole location.
    foreach ($busy in @($script:BusyCachePaths)) {
        if ([Bakunawa.Scanner]::Within($RepositoryPath, $busy) -or [Bakunawa.Scanner]::Within($busy, $RepositoryPath)) {
            Register-SkippedItem -Reason 'Close the owning app to clean this cache' -Target $RepositoryPath
            $script:TaskSkipped++
            Add-CleanupRecord -Path $RepositoryPath -Category $Category -Reason 'in use' -Detail 'Owning application is running'
            return 0
        }
    }
    return (Remove-FilesByPattern -Directory $RepositoryPath -Patterns @('*.part', '*.lastUpdated') -Category $Category)
}

function Clear-DevCaches {
    [CmdletBinding()]
    param()
    # Wildcard patterns must never be pushed through Join-EnvPath: it normalises the
    # result with [IO.Path]::GetFullPath, which rejects '*' and returns $null. Passing
    # that $null to Expand-WildcardPath's mandatory [string] parameter threw a
    # *terminating* error, aborting this function before the definitions loop below ever
    # ran. Build the wildcard entries from the resolved parent instead, and skip any
    # entry that still failed to resolve so one missing variable cannot sink the arm.
    $tempRoot = Join-EnvPath 'LOCALAPPDATA' 'Temp'
    $devDirs = @(
        (Join-EnvPath 'LOCALAPPDATA' 'npm' '_logs'),
        (Join-EnvPath 'LOCALAPPDATA' 'pip' 'Cache'),
        (Join-EnvPath 'LOCALAPPDATA' 'NuGet' 'v3' 'http-cache'),
        (Join-EnvPath 'LOCALAPPDATA' 'Yarn' 'Cache'),
        (Join-EnvPath 'LOCALAPPDATA' 'dotnet' 'NuGet' 'v2' 'http-cache'),
        (Join-EnvPath 'APPDATA' 'Code' 'Cache'),
        $(if ($tempRoot) { Join-Path $tempRoot 'npm-*' }),
        $(if ($tempRoot) { Join-Path $tempRoot 'yarn-*' }),
        (Join-EnvPath 'USERPROFILE' '.android' 'cache')
    )
    $cat = 'Dev Caches'; $n = 0
    foreach ($d in $devDirs) {
        if (-not $d) { continue }
        foreach ($path in @(Expand-WildcardPath -Path $d -DirectoriesOnly)) {
            if ($path -and (Measure-AndClear $path -Category $cat)) { $n++ }
        }
    }

    # Bun stages pid-scoped scratch files (.bun-<pid>-<hash>.node/.dll) directly in the
    # temp root, where the wildcard roots above cannot match them. They are leftovers
    # once bun is not running, and the age gate keeps files a live run may have written.
    if ($tempRoot -and -not (Test-AnyProcessRunning -RunningProcesses $script:RunningProcesses -Names @('bun'))) {
        $n += Clear-TransientEntries -Directory $tempRoot -Patterns @('.bun-*') -EntryType 'file' `
            -MinAgeDays 1 -Category $cat
    }

    # Process every Dev Caches app definition across app-definitions/*.json
    $extendedDefs = Get-AllAppDefinitions -Category 'Dev Caches'
    foreach ($app in $extendedDefs) {
        if (-not $app.Name) { continue }
        try {
            $expandedPath = $app.Path -replace '{username}',$env:USERNAME
            $expandedPath = $expandedPath -replace '{appdata}',$env:APPDATA
            $expandedPath = $expandedPath -replace '{localappdata}',$env:LOCALAPPDATA
            $expandedPath = $expandedPath -replace '{programdata}',$env:PROGRAMDATA
            $expandedPath = $expandedPath -replace '{commonprogramfiles}',$env:COMMONPROGRAMFILES
            $expandedPath = $expandedPath -replace '{systemdrive}',$env:SYSTEMDRIVE
            $expandedPath = $expandedPath -replace '{windows}',$env:WINDIR

            # Maven's repository store is only ever reclaimed for incomplete downloads
            # (see Clear-MavenPartialArtifacts); it never falls through to Measure-AndClear.
            if ($app.Name -eq 'Maven Repository') {
                $n += Clear-MavenPartialArtifacts -RepositoryPath $expandedPath -Category "$cat - $($app.Name)"
                continue
            }

            # Entry-mode locations hold disposable leftovers, not a cache root. They must
            # never reach Measure-AndClear: that would clear the container's children,
            # deleting the tool's own files (the npm prefix holds its shims).
            if ($app.Mode -eq 'entry') {
                if ($app.EntryPatterns) {
                    # Clear-DevCaches is called with the raw definition path (entries
                    # resolve per directory); Clear-EntryDefinition is what expands it.
                    if ($app.Path -match '[*?]' -or $app.KeepLatest -or $app.KeepTargetOf) {
                        $n += Clear-EntryDefinition -App $app -Category $cat
                    } else {
                        $n += Clear-TransientEntries -Directory $expandedPath -Patterns @($app.EntryPatterns) `
                            -EntryType $app.EntryType -MinAgeDays (Get-TransientAgeDays -Override $app.MinAgeDays) -Category $cat
                    }
                }
                continue
            }

            foreach ($resolvedPath in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                if ($resolvedPath) {
                    if (Measure-AndClear $resolvedPath -Category "$cat - $($app.Name)") { $n++ }
                }
            }
        } catch {
            Register-CleanupError -Path $expandedPath -Category $cat -Message $_.Exception.Message
        }
    }
    return $n
}

function Clear-GpuAndShellCaches {
    [CmdletBinding()]
    param()
    $locations = @(
        (Join-EnvPath 'LOCALAPPDATA' 'NVIDIA' 'DXCache'),
        (Join-EnvPath 'LOCALAPPDATA' 'NVIDIA' 'GLCache'),
        (Join-EnvPath 'LOCALAPPDATA' 'AMD' 'DxCache'),
        (Join-EnvPath 'LOCALAPPDATA' 'AMD' 'VkCache'),
        (Join-EnvPath 'LOCALAPPDATA' 'D3DSCache')
    )
    $cat = 'GPU/Shell Caches'; $n = 0
    foreach ($loc in $locations) {
        if ($loc -and (Measure-AndClear $loc -Category $cat)) { $n++ }
    }
    return $n
}

function Clear-RecycleBinSafe {
    [CmdletBinding()]
    param()
    # Planning runs with IsPreview always true, so an inline Clear-RecycleBin there
    # would never execute. Queue it like DISM/scoop: the execution phase runs the
    # queued action only in a real (non-preview) run. A direct call outside a
    # planning pass (IsPreview=$false, no queued runner) still clears immediately.
    try {
        if ($script:Planning) {
            $script:PendingActions += [PSCustomObject]@{ Name = 'Recycle Bin'; Category = 'Recycle Bin'; Action = {
                Write-CommandLog 'RUN' 'Recycle Bin on C:'
                Clear-RecycleBin -DriveLetter C -Force -ErrorAction Stop
                Write-CommandLog 'CLEAR' 'Recycle Bin on C:'
            } }
            if ($script:IsPreview) { Write-CommandLog 'PREVIEW' 'Recycle Bin on C:' }
        } elseif (-not $script:IsPreview) {
            Clear-RecycleBin -DriveLetter C -Force -ErrorAction Stop
            Write-CommandLog 'CLEAR' 'Recycle Bin on C:'
        } else {
            Write-CommandLog 'CLEAR PREVIEW' 'Recycle Bin on C:'
        }
        return $true
    } catch {
        Register-CleanupError -Path 'Recycle Bin' -Category 'Recycle Bin' -Message $_.Exception.Message
          return $false
      }
}

function Clear-SystemLogFiles {
    [CmdletBinding()]
    param()
    # Windows event logs and C:\Windows\Logs are diagnostics, not junk. Deleting them
    # destroys forensic history and WEF continuity, and the live .evtx files are protected
    # only by an OS file lock, so a partial delete is the normal outcome. Retention is a
    # user decision; report these as retained instead of clearing them.
    Register-SkippedItem -Reason 'Windows event logs and C:\Windows\Logs are retained as diagnostics' -Target "$env:SystemRoot\System32\winevt\Logs"
    Register-SkippedItem -Reason 'Windows event logs and C:\Windows\Logs are retained as diagnostics' -Target "$env:SystemRoot\Logs"
    $logDirs = @(
        (Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'WebCache'),
        (Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'IECompatCache')
    )
    $cat = 'Log Files'; $n = 0
    foreach ($logDir in $logDirs) {
        if ($logDir -and (Measure-AndClear $logDir -Category $cat)) { $n++ }
    }
    # Bakunawa's own operation logs: retention removes individual files older than
    # 24 hours and never the log directory. The age gate keeps everything from the
    # most recent 24 hours, including the log this run is writing; a locked file
    # fails per file and is reported instead of being forced open.
    $ownLogs = Join-EnvPath 'LOCALAPPDATA' 'Bakunawa' 'Logs'
    if ($ownLogs) {
        $n += Clear-TransientEntries -Directory $ownLogs -Patterns @('*.txt') `
            -EntryType 'file' -MinAgeDays 1 -Category $cat
    }
    return $n
}

function Remove-EmptyDirectories {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$RootPath)
    if (-not (Test-CleanupDirectory $RootPath)) { return }
    $resolved = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    foreach ($entry in [Bakunawa.Scanner]::Walk($resolved, [string[]]@(Get-CoreExcludedPaths))) {
        if ($entry.Kind -in @('Error','Skipped')) { Register-CleanupError -Path $entry.Path -Category 'Empty folders' -Message $entry.Message }
        if ($entry.Kind -ne 'EmptyDirectory' -or $entry.Path -eq $resolved -or -not $entry.Complete) { continue }
        try {
            $null = Remove-ItemSafely -Path $entry.Path -Reason 'Empty temp folder' -Preview:$script:IsPreview
            $script:TaskCleared++
        } catch { Register-CleanupError -Path $entry.Path -Category 'Empty folders' -Message $_.Exception.Message }
    }
}

function Remove-StaleJunkFolders {
    [CmdletBinding()]
    param()
    $staleLocations = @(
        (Join-EnvPath 'LOCALAPPDATA' 'Temp'),
        (Join-EnvPath 'APPDATA' 'Microsoft' 'Windows' 'Recent')
    )
    foreach ($loc in $staleLocations) {
        Remove-EmptyDirectories -RootPath $loc
    }
}

function Find-OrphanFolders {
    [CmdletBinding()]
    param([string[]]$Roots, [ValidateRange(1,3650)][int]$OlderThanDays = 30, [switch]$Refresh)
    Invoke-OrphanDiscovery @PSBoundParameters
}

function Clear-CachedOrphans {
    [CmdletBinding()]
    param([switch]$Preview)
    $isDryRun = $Preview -or $script:IsPreview
    $totalSize = 0L; $count = 0
    foreach ($orphan in @($script:OrphanCache)) {
        if (-not $orphan) { continue }
        if (-not $orphan.SafeDelete -or -not $orphan.EvidenceRule) {
            Add-CleanupRecord -Path $orphan.Path -Category 'Orphan Scan' -Bytes $orphan.Size -Reason 'no evidence' -Detail $orphan.Reason
            continue
        }
        try {
            $app = $script:OrphanRulePaths[$orphan.Path]
            if (-not $app -or -not (Test-OrphanEvidence -App $app).Eligible) { throw 'Orphan evidence no longer passes.' }
            $current = [Bakunawa.Scanner]::Inspect($orphan.Path, [string[]]@(Get-ScanExclusions))
            $before = [pscustomobject]@{ Bytes = [long]$orphan.Size; Files = [int]$orphan.FileCount }
            if (Test-CandidateChanged -Before $before -After $current) {
                throw 'Target changed since scan; rescan required.'
            }
            $script:CurrentOrphan = $orphan
            $totalSize += Remove-ItemSafely -Path $orphan.Path -Reason $orphan.Category -Tier $orphan.Tier -DetectorName 'Find-OrphanFolders' -Preview:$isDryRun
            $count++
        } catch { Register-CleanupError -Path $orphan.Path -Category 'Orphan Scan' -Message $_.Exception.Message }
        finally { $script:CurrentOrphan = $null }
    }
    $script:BytesFreed += $totalSize; $script:TaskBytes += $totalSize; $script:TaskCleared += $count
    if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
    $script:CategorySizes['Orphan Files'] = $totalSize
    if (-not $isDryRun) { $script:OrphanCacheTime = $null }
    return $count
}

function Clear-Prefetch {
    [CmdletBinding()]
    param()
    $prefetchDir = "$env:SystemRoot\Prefetch"
    $cat = 'Prefetch'; $n = 0
    if ($prefetchDir -and (Measure-AndClear $prefetchDir -Category $cat)) { $n++ }
    return $n
}

function Clear-EventLogs {
    [CmdletBinding()]
    param()
    # Event log storage can be redirected. Preserve diagnostics rather than clear another drive.
    Register-SkippedItem -Reason 'Event logs are retained; storage may be redirected outside C:' -Target 'Event Logs'
    return $false
}

function Clear-FontCache {
    [CmdletBinding()]
    param()
    $fontCache = Join-EnvPath 'LOCALAPPDATA' 'Microsoft' 'Windows' 'FontCache'
    $cat = 'Font Cache'
    return (Measure-AndClear $fontCache -Category $cat)
}

function Clear-ThumbnailCache {
    [CmdletBinding()]
    param()
    $thumbDir = (Join-EnvPath 'LOCALAPPDATA' 'Microsoft\Windows\Explorer')
    $cat = 'Thumbnail Cache'; $n = 0
    if (-not (Test-CleanupDirectory $thumbDir)) { return 0 }
    # Only target the thumbnail DB files; leave other Explorer state (IconCache.db is also here)
    try {
        $files = Get-ChildItem -LiteralPath $thumbDir -File -Force -ErrorAction Stop |
            Where-Object { $_.Name -like 'thumbcache_*.db' -or $_.Name -ieq 'IconCache.db' }
    } catch { Register-CleanupError -Path $thumbDir -Category $cat -Message $_.Exception.Message; return 0 }

    # Thumbnail cache files (thumbcache_*.db, IconCache.db) are small, safe, and isolated.
    # Explorer rebuilds them on demand, so a permanent delete is the right trade here.
    foreach ($f in $files) {
        if (Test-IsExcludedPath $f.FullName) { continue }
        $sz = $f.Length
        try {
        Write-CommandLog "CLEAR $(if($script:IsPreview){'PREVIEW'}else{''})" "$($f.FullName) ($([math]::Round($sz/1MB,2)) MB)"
        $deletedSize = Remove-ItemSafely -Path $f.FullName -Reason $cat -Tier 'Tier1' `
            -DetectorName 'Clear-ThumbnailCache' -Preview:$script:IsPreview
        $script:BytesFreed += [long]$deletedSize
        if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
        if (-not $script:CategorySizes.ContainsKey($cat)) { $script:CategorySizes[$cat] = [long]0 }
        $script:CategorySizes[$cat] += [long]$deletedSize
        $script:TaskCleared++; $script:TaskBytes += [long]$deletedSize
        $n++
        } catch { Register-CleanupError -Path $f.FullName -Category $cat -Message $_.Exception.Message }
    }
    return $n
}

# ---------------------------------------------------------------------------
# Aggressive Targets (Aggressive mode only)
#
# These are the exact directories the Aggressive profile must account for. Each
# requested target is resolved, evaluated and reported with one of the statuses
# the run report understands:
#   Cleaned   -> the target's disposable contents (or the entry itself) were removed
#   Not Found -> the target does not exist at its resolved location
#   In Use    -> an owning process holds the target, or a live archive owns it
#   Deferred  -> cleanup could not proceed safely; the exact reason is reported
#   Failed    -> an actual delete/inspect operation failed; the error is reported
# A missing directory is never counted as a delete and a locked one never drops
# out of the report. Every helper below stays inside a validated application root
# and never expands a target into its parent.
# ---------------------------------------------------------------------------

# Resolve one application root via environment variables, then return its full
# path only when it exists as a directory. Never falls back to a whole-drive scan.
function Resolve-TargetRoot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Segments)
    $root = Get-EnvPath $Segments[0]
    if (-not $root) { return $null }
    $path = $root
    for ($i = 1; $i -lt $Segments.Count; $i++) { $path = Join-Path $path $Segments[$i] }
    try { $path = [IO.Path]::GetFullPath($path).TrimEnd('\') } catch { return $null }
    return $path
}

# Record a non-cleaned status for a target in both report sinks (the SkippedItems
# list and the per-category CandidateRecords), so the target always appears.
function Register-TargetStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][ValidateSet('not found','in use','deferred','protected')][string]$Reason,
        [Parameter(Mandatory)][string]$Detail,
        [Nullable[long]]$Bytes
    )
    Register-SkippedItem -Reason $Detail -Target $Path -Category $Category -Bytes $Bytes
    Add-CleanupRecord -Path $Path -Category $Category -Bytes $Bytes -Reason $Reason -Detail $Detail
    $script:TaskSkipped++
}

# Contents-mode target: clear a cache directory's children, keep the directory.
# Existence, exclusion, C:-only and busy-process gates are enforced by the shared
# helpers; this wrapper only adds the explicit Not Found accounting.
function Clear-AggressiveContents {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Path, [Parameter(Mandatory)][string]$Category)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        Register-TargetStatus -Path '<unresolved>' -Category $Category -Reason 'not found' -Detail 'Application root did not resolve'
        return 0
    }
    $issue = [Bakunawa.Scanner]::PathIssue($Path)
    if ($issue) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'protected' -Detail $issue
        return 0
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'not found' -Detail 'Target directory does not exist at its resolved location'
        return 0
    }
    $beforeBytes = $script:BytesFreed
    if (Measure-AndClear -Path $Path -Category $Category) {
        # Success must be explicit in both phases: record the cleaned status so
        # the target never silently disappears from the report. ('cleaned' is a
        # Detail, not a Reason: Register-TargetStatus Reasons are the skip set.)
        $clearedBytes = [long]($script:BytesFreed - $beforeBytes)
        Add-CleanupRecord -Path $Path -Category $Category -Bytes $clearedBytes -Detail 'cleaned'
        return 1
    }
    # Directory exists but nothing was cleared (empty, all excluded, or locked):
    # register deferred instead of dropping from the report.
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'not found' -Detail 'Target directory no longer exists'
    } else {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'deferred' -Detail 'Target directory exists but nothing was cleared (empty, excluded, or locked)'
    }
    return 0
}

# Entry-mode target: remove the named entry itself (not its parent). Used for
# single-purpose directories whose whole content is disposable (old shader
# caches, uv archive environments, aged log-date directories).
function Remove-AggressiveEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Category)
    $issue = [Bakunawa.Scanner]::PathIssue($Path)
    if ($issue) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'protected' -Detail $issue
        return 0
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'not found' -Detail 'Target directory does not exist at its resolved location'
        return 0
    }
    foreach ($busy in @($script:BusyCachePaths)) {
        if ([Bakunawa.Scanner]::Within($Path, $busy) -or [Bakunawa.Scanner]::Within($busy, $Path)) {
            Register-TargetStatus -Path $Path -Category $Category -Reason 'in use' -Detail 'Owning application is running'
            return 0
        }
    }
    if (Test-IsExcludedPath $Path) {
        Register-TargetStatus -Path $Path -Category $Category -Reason 'protected' -Detail 'Protected folder or exclusion'
        return 0
    }
    try {
        $size = Remove-ItemSafely -Path $Path -Reason $Category -Preview:$script:IsPreview
        $script:BytesFreed += $size
        $script:TaskBytes += $size
        $script:TaskCleared++
        if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
        if (-not $script:CategorySizes.ContainsKey($Category)) { $script:CategorySizes[$Category] = [long]0 }
        $script:CategorySizes[$Category] += [long]$size
        Write-CommandLog $(if ($script:IsPreview) { 'PREVIEW' } else { 'PROCESSED' }) "$Path ($(Format-FileSize $size))"
        return 1
    } catch {
        Register-CleanupError -Path $Path -Category $Category -Message $_.Exception.Message
        return 0
    }
}

# Enumerate a directory's direct children that match one of the wildcard names,
# as literal paths. Read-only; returns an empty array when the parent is absent.
function Get-MatchingChildDirectories {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Parent, [Parameter(Mandatory)][string[]]$Patterns)
    if ([string]::IsNullOrWhiteSpace($Parent) -or -not (Test-Path -LiteralPath $Parent -PathType Container)) { return @() }
    $issue = [Bakunawa.Scanner]::PathIssue($Parent)
    if ($issue) { return @() }
    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($child in @(Get-ChildItem -LiteralPath $Parent -Directory -Force -ErrorAction SilentlyContinue)) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        foreach ($pattern in $Patterns) {
            if ($child.Name -like $pattern) { $result.Add($child.FullName); break }
        }
    }
    return @($result)
}

# Live uv archive detection. Returns the set of archive directories a running
# process is executing from. Uses each process's executable path (no WMI spawn);
# returns Status='failed' when processes are visible but a path cannot be read,
# so a caller can defer instead of assuming stale.
function Get-UvLiveArchivePaths {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ArchiveRoot, [object[]]$Processes)
    $live = New-TrackedSet
    if ($null -eq $Processes) {
        try { $Processes = @(Get-Process -ErrorAction Stop) }
        catch { return [pscustomobject]@{ Live = $live; Status = 'failed'; Detail = "Process enumeration failed: $($_.Exception.Message)" } }
    }
    $exes = [System.Collections.Generic.List[string]]::new()
    $uvLike = 0
    foreach ($proc in $Processes) {
        $uvish = $false
        try { $uvish = $proc.ProcessName -like 'uv*' } catch { }
        if ($uvish) { $uvLike++ }
        $exe = $null
        try { $exe = $proc.Path } catch { $exe = $null }
        if (-not $exe) { continue }
        $exes.Add($exe)
        # The archive directory is the segment directly under the archive root.
        if ([Bakunawa.Scanner]::Within($exe, $ArchiveRoot)) {
            $rel = $exe.Substring($ArchiveRoot.Length).TrimStart('\')
            $segment = $rel.Split('\')[0]
            if ($segment) { [void]$live.Add((Join-Path $ArchiveRoot $segment).TrimEnd('\')) }
        }
    }
    # uv/pip installs cache entries into a `Scripts\` dir but executes them from the
    # install environment, and a uv-managed tool's interpreter lives in its archive.
    # A running uv process with no readable executable path inside the uv cache proves
    # neither idleness nor a specific occupant, so the whole tree is deferred. Only
    # uv processes can matter: unrelated unreadable system paths (common non-elevated)
    # must not block cleanup, since uv-managed envs are kept structurally anyway.
    if ($uvLike -gt 0) {
        $cacheRoot = Split-Path $ArchiveRoot -Parent
        $known = @($exes | Where-Object { [Bakunawa.Scanner]::Within($_, $cacheRoot) }).Count -gt 0
        if (-not $known) {
            return [pscustomobject]@{ Live = $live; Status = 'failed'; Detail = "$uvLike running uv process(es); none reports an executable inside the uv cache, so archive use cannot be ruled out" }
        }
    }
    return [pscustomobject]@{ Live = $live; Status = 'ok'; Detail = $null }
}

# Dedicated uv archive cleanup. Enumerates archive-* containers, then each direct
# child (a per-run environment). Removes children no running process is executing
# from; defers any child whose live status cannot be established. Never uses age
# as proof and never calls `uv cache prune` (it refuses while the cache is in use).
function Clear-UvCacheArchives {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Root, [object[]]$Processes, [string]$Category = 'uv Cache Archives')
    if ([string]::IsNullOrWhiteSpace($Root)) {
        $Root = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'uv', 'cache')
    }
    if (-not $Root) {
        Register-TargetStatus -Path '<uv cache root>' -Category $Category -Reason 'not found' -Detail 'uv cache root did not resolve from LOCALAPPDATA'
        return 0
    }
    $issue = [Bakunawa.Scanner]::PathIssue($Root)
    if ($issue) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'protected' -Detail $issue
        return 0
    }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'not found' -Detail 'uv cache root does not exist at its resolved location'
        return 0
    }
    $archiveContainers = @(Get-MatchingChildDirectories -Parent $Root -Patterns @('archive-*'))
    if ($archiveContainers.Count -eq 0) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'not found' -Detail 'No archive-* directories under the uv cache root'
        return 0
    }
    $cleared = 0
    foreach ($container in $archiveContainers) {
        $live = Get-UvLiveArchivePaths -ArchiveRoot $container -Processes $Processes
        $children = @()
        try { $children = @(Get-ChildItem -LiteralPath $container -Directory -Force -ErrorAction Stop) }
        catch {
            Register-TargetStatus -Path $container -Category $Category -Reason 'deferred' -Detail "Cannot enumerate archive container: $($_.Exception.Message)"
            continue
        }
        if ($children.Count -eq 0) {
            Register-TargetStatus -Path $container -Category $Category -Reason 'not found' -Detail 'Archive container holds no per-run environments'
            continue
        }
        foreach ($child in $children) {
            $full = $child.FullName
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Register-TargetStatus -Path $full -Category $Category -Reason 'deferred' -Detail 'Archive entry is a reparse point; not followed'
                continue
            }
            if ($live.Status -ne 'ok') {
                Register-TargetStatus -Path $full -Category $Category -Reason 'deferred' -Detail "Active-use status could not be established: $($live.Detail)"
                continue
            }
            if ($live.Live.Contains($full.TrimEnd('\'))) {
                $bytes = $null
                try { $bytes = [long]([Bakunawa.Scanner]::Inspect($full, [string[]]@(Get-CoreExcludedPaths))).Bytes } catch { }
                Register-TargetStatus -Path $full -Category $Category -Reason 'in use' -Detail 'Archive is executing in a running process (workspace-mcp/uv); re-evaluated next run' -Bytes $bytes
                continue
            }
            # A uv-managed archive (uv/pip layout: a Scripts dir with executables)
            # runs its interpreter out of its own tree, so its processes never show
            # an executable path inside archive-*. Its occupant cannot be proven
            # idle, so it is In Use by construction, never deleted on a live check.
            $scripts = Join-Path $full 'Scripts'
            $isManaged = $false
            if (Test-Path -LiteralPath $scripts -PathType Container) {
                $isManaged = @(Get-ChildItem -LiteralPath $scripts -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.exe', '.cmd', '.bat') }).Count -gt 0
            }
            if ($isManaged) {
                $bytes = $null
                try { $bytes = [long]([Bakunawa.Scanner]::Inspect($full, [string[]]@(Get-CoreExcludedPaths))).Bytes } catch { }
                Register-TargetStatus -Path $full -Category $Category -Reason 'in use' -Detail 'uv-managed archive: its interpreter runs from this tree, so it cannot be proven idle; preserved (recoverable with `uv cache prune`)' -Bytes $bytes
                continue
            }
            $cleared += Remove-AggressiveEntry -Path $full -Category $Category
        }
    }
    return $cleared
}

# OmniRoute call_logs cleanup. Date-named subdirectories are the targets: aged
# date directories are removed, the newest log file anywhere in the tree is always
# retained, and nothing younger than the age gate is touched. Each date directory
# is reported individually.
function Clear-OmnirouteCallLogs {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Root, [int]$MinAgeDays = 1, [string]$Category = 'OmniRoute Call Logs')
    if ([string]::IsNullOrWhiteSpace($Root)) {
        $Root = Resolve-TargetRoot -Segments @('USERPROFILE', '.omniroute', 'call_logs')
    }
    if (-not $Root) {
        Register-TargetStatus -Path '<.omniroute\call_logs>' -Category $Category -Reason 'not found' -Detail 'OmniRoute call_logs root did not resolve from USERPROFILE'
        return 0
    }
    $issue = [Bakunawa.Scanner]::PathIssue($Root)
    if ($issue) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'protected' -Detail $issue
        return 0
    }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'not found' -Detail 'call_logs directory does not exist at its resolved location'
        return 0
    }
    try { $dateDirs = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction Stop |
        Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }) }
    catch {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'deferred' -Detail "Cannot enumerate call_logs date directories: $($_.Exception.Message)"
        return 0
    }
    if ($dateDirs.Count -eq 0) {
        Register-TargetStatus -Path $Root -Category $Category -Reason 'not found' -Detail 'No date-named log directories under call_logs'
        return 0
    }
    $cutoff = (Get-Date).AddDays(-$MinAgeDays)
    # Locate the single newest log file across the whole tree; it is always kept.
    # Compare every file to a running maximum independent of enumeration order.
    $newestFile = $null
    foreach ($d in $dateDirs) {
        try { $dirFiles = @(Get-ChildItem -LiteralPath $d.FullName -File -Force -ErrorAction Stop) }
        catch {
            Register-TargetStatus -Path $d.FullName -Category $Category -Reason 'deferred' -Detail "Cannot enumerate date directory: $($_.Exception.Message)"
            continue
        }
        foreach ($f in $dirFiles) {
            if (-not $newestFile -or $f.LastWriteTime -gt $newestFile.LastWriteTime) { $newestFile = $f }
        }
    }
    $cleared = 0
    foreach ($d in $dateDirs) {
        $files = @()
        try { $files = @(Get-ChildItem -LiteralPath $d.FullName -File -Force -ErrorAction Stop) }
        catch {
            Register-TargetStatus -Path $d.FullName -Category $Category -Reason 'deferred' -Detail "Cannot enumerate date directory: $($_.Exception.Message)"
            continue
        }
        if ($files.Count -eq 0) {
            # An empty date directory holds no logs: removing it is safe and idempotent.
            $cleared += Remove-AggressiveEntry -Path $d.FullName -Category $Category
            continue
        }
        $hasLive = @($files | Where-Object { $_.LastWriteTime -ge $cutoff }).Count -gt 0
        $holdsNewest = $false
        if ($newestFile) { $holdsNewest = @($files | Where-Object { $_.FullName -eq $newestFile.FullName }).Count -gt 0 }
        if (-not $hasLive -and -not $holdsNewest) {
            # Every file is aged out and this directory does not hold the newest log.
            $cleared += Remove-AggressiveEntry -Path $d.FullName -Category $Category
            continue
        }
        # Retained directory: delete only aged files, never the newest log file.
        foreach ($f in $files) {
            if ($f.LastWriteTime -ge $cutoff) { continue }
            if ($newestFile -and $f.FullName -eq $newestFile.FullName) { continue }
            try {
                $size = Remove-ItemSafely -Path $f.FullName -Reason $Category -Preview:$script:IsPreview
                $script:BytesFreed += $size; $script:TaskBytes += $size; $script:TaskCleared++
                if (-not $script:CategorySizes) { $script:CategorySizes = @{} }
                if (-not $script:CategorySizes.ContainsKey($Category)) { $script:CategorySizes[$Category] = [long]0 }
                $script:CategorySizes[$Category] += [long]$size
                $cleared++
            } catch { Register-CleanupError -Path $f.FullName -Category $Category -Message $_.Exception.Message }
        }
        Register-TargetStatus -Path $d.FullName -Category $Category -Reason 'deferred' -Detail 'Retained: holds a live log or the newest log file; aged files above were removed individually'
    }
    return $cleared
}

# The single Aggressive Targets handler. Builds the explicit inventory, resolves
# each application root, and reports every requested target. Errors are caught per
# target so one failure cannot stop the rest.
function Clear-AggressiveTargets {
    [CmdletBinding()]
    param()
    $cat = 'Aggressive Targets'; $total = 0

    # A. Hermes: three independent targets under the discovered Hermes data root.
    $hermesRoot = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'hermes')
    foreach ($sub in @('cache\pnpm', 'logs', '.curator_backups')) {
        $p = if ($hermesRoot) { Join-Path $hermesRoot $sub } else { $null }
        try { $total += Clear-AggressiveContents -Path $p -Category $cat } catch { Register-CleanupError -Path $p -Category $cat -Message $_.Exception.Message }
    }

    # B. Chromium Default profile: three cache roots plus every old_GrShaderCache_*
    # directory, each handled as its own target.
    $chromiumDefault = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'Google', 'Chrome', 'User Data', 'Default')
    foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
        $p = if ($chromiumDefault) { Join-Path $chromiumDefault $sub } else { $null }
        try { $total += Clear-AggressiveContents -Path $p -Category $cat } catch { Register-CleanupError -Path $p -Category $cat -Message $_.Exception.Message }
    }
    $oldShaders = @(Get-MatchingChildDirectories -Parent $chromiumDefault -Patterns @('old_GrShaderCache_*'))
    $shaderIssue = if ($chromiumDefault) { [Bakunawa.Scanner]::PathIssue($chromiumDefault) } else { $null }
    if ($shaderIssue) {
        Register-TargetStatus -Path $chromiumDefault -Category $cat -Reason 'protected' -Detail "Cannot enumerate Chromium Default profile: $shaderIssue"
    } elseif ($oldShaders.Count -eq 0) {
        $probe = if ($chromiumDefault) { Join-Path $chromiumDefault 'old_GrShaderCache_*' } else { '<Chrome Default>\old_GrShaderCache_*' }
        Register-TargetStatus -Path $probe -Category $cat -Reason 'not found' -Detail 'No old_GrShaderCache_* directories under the Chromium Default profile'
    } else {
        foreach ($shader in $oldShaders) {
            try { $total += Remove-AggressiveEntry -Path $shader -Category $cat } catch { Register-CleanupError -Path $shader -Category $cat -Message $_.Exception.Message }
        }
    }

    # C. Brave Default profile: five targets. Snapshots/component_crx_cache live at
    # the profile when present, else at the Brave User Data root; both are inside
    # the Brave root and never another Chromium browser's tree.
    $braveUserData = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'BraveSoftware', 'Brave-Browser', 'User Data')
    $braveDefault = if ($braveUserData) { Join-Path $braveUserData 'Default' } else { $null }
    foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
        $p = if ($braveDefault) { Join-Path $braveDefault $sub } else { $null }
        try { $total += Clear-AggressiveContents -Path $p -Category $cat } catch { Register-CleanupError -Path $p -Category $cat -Message $_.Exception.Message }
    }
    foreach ($sub in @('Snapshots', 'component_crx_cache')) {
        $profilePath = if ($braveDefault) { Join-Path $braveDefault $sub } else { $null }
        $rootPath = if ($braveUserData) { Join-Path $braveUserData $sub } else { $null }
        $p = if ($profilePath -and (Test-Path -LiteralPath $profilePath -PathType Container)) { $profilePath } else { $rootPath }
        try { $total += Clear-AggressiveContents -Path $p -Category $cat } catch { Register-CleanupError -Path $p -Category $cat -Message $_.Exception.Message }
    }

    # D. Microsoft Teams EBWebView: discover profile directories (never hardcode
    # names) and clear Service Worker\CacheStorage and ScriptCache in each. The
    # Service Worker directory and the profile itself are never removed. A
    # profile is a direct subdirectory that matches a profile shape or actually
    # holds a Service Worker tree, so EBWebView component folders (Crashpad,
    # BrowserMetrics, ...) are not mistaken for profiles.
    $teamsRoot = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'Microsoft', 'MSTeams', 'EBWebView')
    $teamsProfiles = @()
    if ($teamsRoot -and (Test-Path -LiteralPath $teamsRoot -PathType Container)) {
        $teamsProfiles = @(Get-ChildItem -LiteralPath $teamsRoot -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $isProfileName = ($_.Name -eq 'Default') -or ($_.Name -like 'Profile *') -or ($_.Name -like 'WV2Profile*') -or ($_.Name -eq 'Guest Profile')
                $hasServiceWorker = Test-Path -LiteralPath (Join-Path $_.FullName 'Service Worker') -PathType Container
                -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and ($isProfileName -or $hasServiceWorker)
            })
    }
    if ($teamsProfiles.Count -eq 0) {
        $probe = if ($teamsRoot) { $teamsRoot } else { '<EBWebView root>' }
        Register-TargetStatus -Path $probe -Category $cat -Reason 'not found' -Detail 'No EBWebView profile directories found'
    } else {
        foreach ($prof in $teamsProfiles) {
            foreach ($sub in @('Service Worker\CacheStorage', 'Service Worker\ScriptCache')) {
                $p = Join-Path $prof.FullName $sub
                try { $total += Clear-AggressiveContents -Path $p -Category $cat } catch { Register-CleanupError -Path $p -Category $cat -Message $_.Exception.Message }
            }
        }
    }

    # E. uv cache archives: dedicated mechanism, never `uv cache prune`.
    try { $total += Clear-UvCacheArchives } catch { Register-CleanupError -Path 'uv archive cache' -Category $cat -Message $_.Exception.Message }

    # F. OmniRoute call logs: date directories, newest 1 log file retained.
    try { $total += Clear-OmnirouteCallLogs } catch { Register-CleanupError -Path '.omniroute\call_logs' -Category $cat -Message $_.Exception.Message }

    return $total
}

# Measurement mirror of Clear-AggressiveTargets for Get-CleanupPotential. Read-only:
# sums the disposable bytes of every requested target without deleting anything.
function Get-AggressiveTargetsPotential {
    [CmdletBinding()]
    param()
    $bytes = 0L; $count = 0
    $excl = [string[]]@(Get-CoreExcludedPaths)
    $sizeOf = {
        param($p)
        if ($p -and (Test-Path -LiteralPath $p -PathType Container) -and [Bakunawa.Scanner]::IsAllowedPath($p)) {
            try { return [long]([Bakunawa.Scanner]::Inspect($p, $excl)).Bytes } catch { return 0L }
        }
        return 0L
    }
    $hermesRoot = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'hermes')
    foreach ($sub in @('cache\pnpm', 'logs', '.curator_backups')) {
        if ($hermesRoot) { $b = & $sizeOf (Join-Path $hermesRoot $sub); if ($b -gt 0) { $bytes += $b; $count++ } }
    }
    $chromiumDefault = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'Google', 'Chrome', 'User Data', 'Default')
    foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
        if ($chromiumDefault) { $b = & $sizeOf (Join-Path $chromiumDefault $sub); if ($b -gt 0) { $bytes += $b; $count++ } }
    }
    foreach ($s in @(Get-MatchingChildDirectories -Parent $chromiumDefault -Patterns @('old_GrShaderCache_*'))) {
        $b = & $sizeOf $s; if ($b -gt 0) { $bytes += $b; $count++ }
    }
    $braveUserData = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'BraveSoftware', 'Brave-Browser', 'User Data')
    $braveDefault = if ($braveUserData) { Join-Path $braveUserData 'Default' } else { $null }
    foreach ($sub in @('Cache', 'Code Cache', 'GPUCache')) {
        if ($braveDefault) { $b = & $sizeOf (Join-Path $braveDefault $sub); if ($b -gt 0) { $bytes += $b; $count++ } }
    }
    foreach ($sub in @('Snapshots', 'component_crx_cache')) {
        $profilePath = if ($braveDefault) { Join-Path $braveDefault $sub } else { $null }
        $rootPath = if ($braveUserData) { Join-Path $braveUserData $sub } else { $null }
        $p = if ($profilePath -and (Test-Path -LiteralPath $profilePath -PathType Container)) { $profilePath } else { $rootPath }
        $b = & $sizeOf $p; if ($b -gt 0) { $bytes += $b; $count++ }
    }
    $teamsRoot = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'Microsoft', 'MSTeams', 'EBWebView')
    if ($teamsRoot -and (Test-Path -LiteralPath $teamsRoot -PathType Container)) {
        foreach ($prof in @(Get-ChildItem -LiteralPath $teamsRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object {
            $isProfileName = ($_.Name -eq 'Default') -or ($_.Name -like 'Profile *') -or ($_.Name -like 'WV2Profile*') -or ($_.Name -eq 'Guest Profile')
            $hasServiceWorker = Test-Path -LiteralPath (Join-Path $_.FullName 'Service Worker') -PathType Container
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and ($isProfileName -or $hasServiceWorker)
        })) {
            foreach ($sub in @('Service Worker\CacheStorage', 'Service Worker\ScriptCache')) {
                $b = & $sizeOf (Join-Path $prof.FullName $sub); if ($b -gt 0) { $bytes += $b; $count++ }
            }
        }
    }
    # uv: measure only children not executing in a running process.
    $uvRoot = Resolve-TargetRoot -Segments @('LOCALAPPDATA', 'uv', 'cache')
    foreach ($container in @(Get-MatchingChildDirectories -Parent $uvRoot -Patterns @('archive-*'))) {
        if ([Bakunawa.Scanner]::PathIssue($container)) { continue }
        $live = Get-UvLiveArchivePaths -ArchiveRoot $container
        foreach ($child in @(Get-ChildItem -LiteralPath $container -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($live.Status -ne 'ok') { continue }
            if ($live.Live.Contains($child.FullName.TrimEnd('\'))) { continue }
            # A uv-managed archive (uv/pip layout: a Scripts dir with executables)
            # runs its interpreter out of its own tree and is never touched here.
            $scripts = Join-Path $child.FullName 'Scripts'
            $isManaged = $false
            if (Test-Path -LiteralPath $scripts -PathType Container) {
                $isManaged = @(Get-ChildItem -LiteralPath $scripts -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.exe', '.cmd', '.bat') }).Count -gt 0
            }
            if ($isManaged) { continue }
            $b = & $sizeOf $child.FullName; if ($b -gt 0) { $bytes += $b; $count++ }
        }
    }
    # OmniRoute: measure with the same semantics as the deleter -- date-named
    # directories only, the globally newest log file retained, aged files only,
    # and empty date directories contribute no bytes.
    $orRoot = Resolve-TargetRoot -Segments @('USERPROFILE', '.omniroute', 'call_logs')
    if ($orRoot -and (Test-Path -LiteralPath $orRoot -PathType Container)) {
        $cutoff = (Get-Date).AddDays(-1)
        $orDateDirs = @(Get-ChildItem -LiteralPath $orRoot -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
        $newestMirror = $null
        foreach ($d in $orDateDirs) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -Force -ErrorAction SilentlyContinue)) {
                if (-not $newestMirror -or $f.LastWriteTime -gt $newestMirror.LastWriteTime) { $newestMirror = $f }
            }
        }
        foreach ($d in $orDateDirs) {
            $files = @(Get-ChildItem -LiteralPath $d.FullName -File -Force -ErrorAction SilentlyContinue)
            if ($files.Count -eq 0) { continue }
            # Mirror the deleter's retained-directory branch: a directory holding
            # live files (or the newest log) still sheds its aged files, so sum
            # aged files here instead of contributing zero.
            $sum = 0L
            foreach ($f in $files) {
                if ($f.LastWriteTime -ge $cutoff) { continue }
                if ($newestMirror -and $f.FullName -eq $newestMirror.FullName) { continue }
                $sum += [long]$f.Length
            }
            if ($sum -gt 0) { $bytes += $sum; $count++ }
        }
    }
    return [pscustomobject]@{ Bytes = $bytes; Count = $count }
}

function Invoke-CleanupRun {
    [CmdletBinding()]
    param(
        [ValidateSet('Standard','Aggressive','Preview')][string]$Mode = 'Standard',
        [switch]$WhatIf,
        [AllowNull()][hashtable]$Config
    )
    
    $script:BytesFreed = 0L
    $script:CategorySizes = @{}
    $script:Errors = @()
    $preview = ($WhatIf.IsPresent -or ($Mode -eq 'Preview'))
    $script:IsPreview = $true
    $script:Planning = $true
    $script:ActiveCategory = 'Discovery'
    $script:CandidateRecords = [Collections.Generic.List[object]]::new()
    # Commands that cannot run during the planning pass (where IsPreview is always
    # true) are queued here and executed after candidate processing in real runs.
    $script:PendingActions = @()
    # Services that guard queued cleanup targets (wuauserv/bits/dosvc hold
    # SoftwareDistribution files); stopped and restarted by the execution phase.
    $script:PendingServices = @()
    try {
    $effectiveMode = if ($Mode -eq 'Preview') { 'Standard' } else { $Mode }
    
    # Load config if not provided
    if (-not $Config) {
        try {
            if (Get-Command Get-UserConfig -ErrorAction SilentlyContinue) {
                $Config = Get-UserConfig -ErrorAction SilentlyContinue
            }
        } catch {
            Write-Debug "Failed to load user config, using defaults: $($_.Exception.Message)"
        }
    }

    Initialize-CleanupState -Config $Config -Aggressive:($effectiveMode -eq 'Aggressive') -ModeName $effectiveMode
    $Config = $script:CleanupConfig
    $preview = ($preview -or [bool]$Config.cleanupMode.dryRun)

    # Get tasks based on mode
    $tasks = Get-CleanupTasks -Mode $effectiveMode
    
    # Filter tasks based on config if available
    if ($Config -and $Config.taskCategories) {
        $tasks = @($tasks | Where-Object { 
            $task = $_
            $enabled = $Config.taskCategories[$task.Name].enabled
            if ($null -eq $enabled) { $true } else { $enabled }
        })
    }
    
    Reset-CleanupProgress

    $modeNote = if ($preview) { 'nothing will be deleted' } else { 'planning, then revalidating and processing eligible candidates' }
    Write-Host ''
    Write-ReviewLine ("Bakunawa - {0}: {1} tasks - {2}" -f $Mode, $tasks.Count, $modeNote)

    $runStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $script:RunCleared = 0

    # Process tasks
    foreach ($task in $tasks) {
        $taskName = $task.Name
        $script:ActiveCategory = $taskName

        Start-Step -Name $taskName -Total $tasks.Count

        # Per-task statistics (rendered by Finish-Step below)
        $script:TaskCleared = 0
        $script:TaskSkipped = 0
        $script:TaskBytes   = [long]0
        
        $errorsBefore = @($script:Errors).Count
        try {
        switch ($taskName) {
            'System Caches' { $null = Clear-SystemCaches }
            'Browser Caches' {
                # Definitions already point to exact cache directories, including profile tokens.
                foreach ($app in (Get-AllAppDefinitions -Category 'Browser Caches')) {
                    if (-not $app.Path) { continue }
                    foreach ($path in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
                        $null = Measure-AndClear -Path $path -Category 'Browser Caches'
                    }
                }
            }
             'App Caches' { $null = Clear-AppCaches }
             'Dev Caches' { $null = Clear-DevCaches }
             # Scoop/Rust/Go/Bun are owned by the Dev Caches app definitions; route
             # each named task to the same owner instead of the default no-arm branch.
             'Scoop Cache' { $null = Clear-DevCaches }
             'Rust Cargo Cache' { $null = Clear-DevCaches }
             'Go Module Cache' { $null = Clear-DevCaches }
             'Bun Cache' { $null = Clear-DevCaches }
             'AI Agent Caches' { $null = Clear-AIAgentCaches }
             'Game Caches' { $null = Clear-GameCaches }
             'Browser Automation Caches' { $null = Clear-BrowserAutomationCaches }
             'Package Manager Caches' { $null = Clear-PackageManagerCaches }
             'GPU/Shell Caches' { $null = Clear-GpuAndShellCaches }
            'Recycle Bin' { $null = Clear-RecycleBinSafe }
            'Thumbnail Cache' { $null = Clear-ThumbnailCache }
            'Log Files' { $null = Clear-SystemLogFiles }
            'Empty/Stale Folders' { 
                $tempDirs = @((Get-EnvPath 'TEMP'), (Join-EnvPath 'LOCALAPPDATA' 'Temp'), $script:SysLoc.WindowsTemp)
                foreach ($tempDir in $tempDirs) {
                    $null = Remove-EmptyDirectories -RootPath $tempDir
                }
                $null = Remove-StaleJunkFolders
            }
            'Orphan Scan' { 
                $null = Find-OrphanFolders  # Scans and caches orphans
                $null = Clear-CachedOrphans # Deletes cached orphans (respects preview mode)
            }
            'Prefetch' { $null = Clear-Prefetch }
            'DISM' { 
                if (-not [Bakunawa.Scanner]::IsAllowedPath((Get-EnvPath 'SystemRoot'))) {
                    Register-SkippedItem -Reason 'Windows servicing is restricted to C:' -Target 'DISM'
                    break
                }
                # The task loop is the planning pass, where $script:IsPreview is always
                # true, so the old inline else-branch was dead code that never ran DISM.
                # Queue the command; the execution phase runs it only in real runs.
                if ($preview) { Write-CommandLog 'PREVIEW' 'DISM /Online /Cleanup-Image /StartComponentCleanup' }
                $script:PendingActions += [PSCustomObject]@{ Name = 'DISM'; Category = 'DISM'; Action = {
                    $dism = Join-Path (Get-EnvPath 'SystemRoot') 'System32\dism.exe'
                    Write-CommandLog 'RUN' 'DISM /Online /Cleanup-Image /StartComponentCleanup'
                    & $dism /Online /Cleanup-Image /StartComponentCleanup | ForEach-Object { Write-CommandLog 'DISM' $_ }
                    if ($LASTEXITCODE -notin @(0,3010)) { throw "DISM exited with code $LASTEXITCODE" }
                    if ($LASTEXITCODE -eq 3010) { Write-CommandLog 'INFO' 'Restart Windows to finish component cleanup.' }
                } }
            }
             'Event Logs + Font Cache' { 
                 $null = Clear-EventLogs
                 $null = Clear-FontCache
             }
             'Package Maintenance' {
                 # Scoop cache cleanup cannot run during the planning pass (IsPreview is
                 # always true there) and Preview must never delete, so it is queued
                 # like DISM and runs only in the execution phase of a real run.
                 if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
                     Register-SkippedItem -Reason 'Scoop not installed' -Target 'scoop'
                 } else {
                     # -a, not '*': a bare '*' is glob-expanded by PowerShell against the
                     # current directory and reaches scoop as a filename, so only one
                     # app (or none) would be cleaned. -a is scoop's own all-apps switch.
                     if ($preview) { Write-CommandLog 'PREVIEW' 'scoop cleanup -a' }
                     $script:PendingActions += [PSCustomObject]@{ Name = 'scoop cleanup'; Category = 'Package Maintenance'; Action = {
                         Write-CommandLog 'RUN' 'scoop cleanup -a'
                         & scoop cleanup -a | ForEach-Object { Write-CommandLog 'SCOOP' $_ }
                         if ($LASTEXITCODE -ne 0) { throw "scoop cleanup exited with code $LASTEXITCODE" }
                     } }
                 }
                 $null = Clear-DownloadsMaintenance
             }
             'Aggressive Targets' {
                 # Explicit, individually accounted Aggressive targets. Each target's
                 # route catches its own errors so one failure cannot stop the rest.
                 $null = Clear-AggressiveTargets
             }
             'Cloud Sync' {
                 # OneDrive, Google Drive, Dropbox temp files
                 $applist = Get-AllAppDefinitions -Category 'Cloud Sync'
                 foreach ($app in $applist) {
                     if ($app.Path) {
                         $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                         foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                             if ($resolved) {
                                 Measure-AndClear $resolved -Category 'Cloud Sync' -EA SilentlyContinue | Out-Null
                             }
                         }
                     }
                 }
             }
             'Creative Apps' {
                 # Adobe, Affinity, Blender, etc. caches
                 $applist = Get-AllAppDefinitions -Category 'Creative Apps'
                 foreach ($app in $applist) {
                     if ($app.Path) {
                         $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                         foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                             if ($resolved) {
                                 Measure-AndClear $resolved -Category 'Creative Apps' -EA SilentlyContinue | Out-Null
                             }
                         }
                     }
                 }
             }
             'Productivity' {
                 # Office, Slack, Teams, etc. caches
                 $applist = Get-AllAppDefinitions -Category 'Productivity'
                 foreach ($app in $applist) {
                     if ($app.Path) {
                         $expandedPath = Expand-AppDefinitionPath -Path $app.Path
                         if ($app.Mode -eq 'entry') {
                             if ($app.EntryPatterns) { $null = Clear-EntryDefinition -App $app -Category 'Productivity' }
                             continue
                         }
                         foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                             if ($resolved) {
                                 Measure-AndClear $resolved -Category 'Productivity' -EA SilentlyContinue | Out-Null
                             }
                         }
                     }
                 }
             }
             'DevOps Tools' {
                 # Docker, Kubernetes, Terraform, etc. caches
                 $applist = Get-AllAppDefinitions -Category 'DevOps Tools'
                 foreach ($app in $applist) {
                     if ($app.Path) {
                         $expandedPath = $app.Path -replace '{username}',$env:USERNAME -replace '{appdata}', $env:APPDATA -replace '{localappdata}', $env:LOCALAPPDATA
                         foreach ($resolved in @(Expand-WildcardPath -Path $expandedPath -DirectoriesOnly)) {
                             if ($resolved) {
                                 Measure-AndClear $resolved -Category 'DevOps Tools' -EA SilentlyContinue | Out-Null
                             }
                         }
                     }
                 }
             }
             'User Hidden Folders' {
                 # Hidden system files and caches
                 $hiddenFolders = @(
                     (Join-EnvPath 'USERPROFILE' '.cache'),
                     (Join-EnvPath 'USERPROFILE' '.config\cache'),
                     (Join-EnvPath 'LOCALAPPDATA' 'VirtualStore')
                 )
                 foreach ($hf in $hiddenFolders) {
                     if ($hf) {
                         Measure-AndClear $hf -Category 'User Hidden' -EA SilentlyContinue | Out-Null
                     }
                 }
             }
              # Scoop, Rust, Go and Bun caches are cleaned by the Dev Caches app-def loop; their old redundant arms returned 'nothing found' because ProcessedCacheRoots correctly skipped already-cleared roots.
        }

        } catch {
            Register-CleanupError -Path $taskName -Category $taskName -Message $_.Exception.Message
        }

        # Compose informative per-task summary
        $script:RunCleared += $script:TaskCleared
        $parts = @()
        $taskErrors = @($script:Errors).Count - $errorsBefore
        if ($taskErrors -gt 0) { $parts += ("$taskErrors error(s)") }
        if ($script:TaskCleared -gt 0) { $parts += ('{0} path{1}' -f $script:TaskCleared, $(if ($script:TaskCleared -eq 1) { '' } else { 's' })) }
        if ($script:TaskBytes -gt 0)   { $parts += (Format-FileSize $script:TaskBytes) }
        if ($script:TaskSkipped -gt 0) { $parts += ('{0} skipped' -f $script:TaskSkipped) }
        $summary = if ($parts.Count -gt 0) { $parts -join '  |  ' } else { 'nothing found' }
        Finish-Step -Summary $summary
    }


    $script:ActiveCategory = $null
    foreach ($skip in @(Get-CoreSkippedItems)) {
        if (@($script:CandidateRecords | Where-Object Path -eq $skip.Target).Count) { continue }
        Add-CleanupRecord -Path $skip.Target -Category $skip.Category -Bytes $skip.Bytes -Reason (Get-CleanupFailureReason $skip.Reason) -Detail $skip.Reason
    }
    $script:Planning = $false
    $script:IsPreview = $preview
    $script:ActiveCategory = $null
    # Select outermost eligible targets once, before any mutation, in both modes.
    $records = [Collections.Generic.List[object]]::new()
    $selected = New-TrackedSet
    foreach ($row in @($script:CandidateRecords | Where-Object Status -eq 'Eligible' | Sort-Object { $_.Path.Length })) {
        $ancestor = $row.Path; $covered = $false
        while ($ancestor) {
            if ($selected.Contains($ancestor)) { $covered = $true; break }
            $ancestor = [IO.Path]::GetDirectoryName($ancestor)
        }
        if ($covered) { continue }
        [void]$selected.Add($row.Path)
        $records.Add($row)
    }
    $candidates = @($records)
    # ponytail: skipped parent totals compare planned paths; use ancestor byte totals if huge reports make this costly.
    foreach ($row in @($script:CandidateRecords | Where-Object Status -eq 'Skipped' | Sort-Object { $_.Path.Length })) {
        if (@($records | Where-Object { $_.Path -eq $row.Path -or [Bakunawa.Scanner]::Within($row.Path, $_.Path) }).Count) { continue }
        if ($null -ne $row.Bytes) {
            $covered = [long](($records | Where-Object { [Bakunawa.Scanner]::Within($_.Path, $row.Path) } | Measure-Object Bytes -Sum).Sum)
            $row.Bytes = [math]::Max(0, $row.Bytes - $covered)
        }
        $records.Add($row)
    }
    $restartServices = @()
    try {
    if (-not $preview) {
        # Stop the services holding Windows Update download files so candidates
        # under SoftwareDistribution are not deleted mid-write; restarted below.
        foreach ($svc in @($script:PendingServices | Select-Object -Unique)) {
            $s = Get-Service $svc -EA SilentlyContinue
            if ($s -and $s.Status -ne 'Stopped') {
                Write-CommandLog 'STOP' $svc
                Stop-Service $svc -Force -EA SilentlyContinue
                $restartServices += $svc
            }
        }
    }
    if (-not $preview) {
        # One process snapshot per execution phase: enumerating for every candidate
        # cost a full Get-Process walk per row (seconds on orphan-heavy runs).
        $runningNow = Get-RunningProcessNames
        foreach ($row in $candidates) {
            $script:PartialActedBytes = 0L
            $script:PartialOutcomeKnown = $true
            try {
                Write-ReviewLine ("Processing: {0}" -f $row.Path) -ForegroundColor Gray
                if ($row.Finding) {
                    $app = $script:OrphanRulePaths[$row.Path]
                    if (-not $row.Finding.EvidenceRule -or -not $app -or -not (Test-OrphanEvidence -App $app).Eligible) { throw 'No evidence: orphan rule no longer passes.' }
                }
                # Use the exclusion scope recorded at planning time (Downloads)
                # when present; fall back to core exclusions fail-closed.
                $rowExclusions = if ($row.PSObject.Properties['Exclusions'] -and $null -ne $row.Exclusions -and @($row.Exclusions).Count -gt 0) { [string[]]@($row.Exclusions) } else { [string[]]@(Get-CoreExcludedPaths) }
                $current = [Bakunawa.Scanner]::Inspect($row.Path, $rowExclusions)
                if (Test-CandidateChanged -Before $row.Measurement -After $current) { throw 'Changed since scan; rescan required.' }
                foreach ($app in $script:DefinitionPaths) {
                    if (-not $app.Process -or -not (Test-AnyProcessRunning -RunningProcesses $runningNow -Names @($app.Process))) { continue }
                    if ([Bakunawa.Scanner]::Within($row.Path, $app.Path) -or [Bakunawa.Scanner]::Within($app.Path, $row.Path)) { throw "In use: $($app.Name)" }
                }
                $row.ActedBytes = Remove-ItemSafely -Path $row.Path -Reason $row.Category -Tier $row.Tier -DetectorName $row.Detector -Exclusions $rowExclusions
                $row.Status = 'Acted'
            } catch {
                $row.ActedBytes = $script:PartialActedBytes
                $row.OutcomeKnown = $script:PartialOutcomeKnown
                $row.Status = 'Skipped'; $row.Detail = $_.Exception.Message
                $row.Reason = Get-CleanupFailureReason $row.Detail
                Register-CleanupError -Path $row.Path -Category $row.Category -Message $row.Detail
            }
        }
    }
    if (-not $preview) {
        foreach ($pending in @($script:PendingActions)) {
            try { & $pending.Action }
            catch { Register-CleanupError -Path $pending.Name -Category $pending.Category -Message $_.Exception.Message }
        }
    }
    $script:PendingActions = @()
    $script:PendingServices = @()
    } finally {
        foreach ($svc in $restartServices) { Write-CommandLog 'START' $svc; Start-Service $svc -EA SilentlyContinue }
    }
    $categoryReport = @(foreach ($group in @($records | Group-Object Category)) {
        $identified = [long](($group.Group | Measure-Object Bytes -Sum).Sum)
        $acted = [long](($group.Group | Measure-Object ActedBytes -Sum).Sum)
        $unknownOutcomes = @($group.Group | Where-Object { -not $_.OutcomeKnown }).Count
        $reasons = @(foreach ($reason in @($group.Group | Where-Object { $_.Status -ne 'Acted' } | Group-Object { if ($_.Reason) { $_.Reason } else { 'eligible' } })) {
            [pscustomobject]@{ Reason = $reason.Name; Bytes = $(if (@($reason.Group | Where-Object { -not $_.OutcomeKnown }).Count) { $null } else { [long](($reason.Group | Measure-Object Bytes -Sum).Sum) - [long](($reason.Group | Measure-Object ActedBytes -Sum).Sum) }); UnknownSizePaths = @($reason.Group | Where-Object { $null -eq $_.Bytes }).Count }
        })
        [pscustomobject]@{ Category = $group.Name; IdentifiedBytes = $identified; ActedBytes = $(if ($unknownOutcomes) { $null } else { $acted }); NotActedBytes = $(if ($unknownOutcomes) { $null } else { $identified - $acted }); ConfirmedActedBytes = $acted; Reasons = $reasons; UnknownSizePaths = @($group.Group | Where-Object { $null -eq $_.Bytes }).Count; UnknownOutcomePaths = $unknownOutcomes }
    })
    foreach ($task in $tasks) {
        if ($task.Name -notin @($categoryReport.Category)) {
            $categoryReport += [pscustomobject]@{ Category = $task.Name; IdentifiedBytes = 0L; ActedBytes = 0L; NotActedBytes = 0L; Reasons = @(); UnknownSizePaths = 0 }
        }
    }
    $script:CategorySizes = @{}
    foreach ($group in $categoryReport) { $script:CategorySizes[$group.Category] = $(if ($preview) { [long](($candidates | Where-Object Category -eq $group.Category | Measure-Object Bytes -Sum).Sum) } else { $group.ActedBytes }) }
    $script:BytesFreed = if ($preview) { [long](($candidates | Measure-Object Bytes -Sum).Sum) } else { [long](($records | Measure-Object ActedBytes -Sum).Sum) }
    $script:RunCleared = if ($preview) { $candidates.Count } else { @($records | Where-Object Status -eq 'Acted').Count }
    $denied = @($records | Where-Object { $_.Reason -eq 'access denied' })

    $runStopwatch.Stop()
    # Return results
    return [PSCustomObject]@{
        Mode = $Mode
        Candidates = $candidates
        Outcomes = @($records)
        CategoryReport = $categoryReport
        UnknownOutcomePaths = @($records | Where-Object { -not $_.OutcomeKnown }).Count
        IsComplete = ($denied.Count -eq 0 -and @($records | Where-Object { $null -eq $_.Bytes -or -not $_.OutcomeKnown }).Count -eq 0 -and (-not $script:LastScanReport -or $script:LastScanReport.IsComplete))
        BytesFreed = [long]$script:BytesFreed
        IsPreview = [bool]$script:IsPreview
        PathsCleared = [int]$script:RunCleared
        CategorySizes = $script:CategorySizes
        Errors = $script:Errors
        SkippedItems = @(Get-CoreSkippedItems)
        OrphanFounds = @($script:OrphanCache | Where-Object { $_ }).Count
        ScanReport = $script:LastScanReport
        DurationSec = [math]::Round($runStopwatch.Elapsed.TotalSeconds, 1)
    }
    } finally { $script:Planning = $false; $script:IsPreview = $true; $script:ActiveCategory = $null; $script:CurrentOrphan = $null; $script:PendingActions = @(); $script:PendingServices = @() }
}

function Clear-DefinitionCaches {
    [CmdletBinding()]
    param([string]$Category)
    $count = 0
    foreach ($app in @(Get-AllAppDefinitions -Category $Category)) {
        foreach ($path in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
            if (Measure-AndClear -Path $path -Category $Category) { $count++ }
        }
    }
    return $count
}

function Clear-GameCaches { Clear-DefinitionCaches -Category 'Game Caches' }
function Clear-BrowserAutomationCaches { Clear-DefinitionCaches -Category 'Browser Automation Caches' }

function Clear-PackageManagerCaches {
    [CmdletBinding()]
    param()
    Write-CommandLog 'SCAN' 'Package Manager Caches'
    $cat = 'Dev Caches'; $n = 0
    
    # npm cache: resolved from the app definition so one source of truth drives the
    # path. npm 5+ writes %LOCALAPPDATA%\npm-cache; legacy installs used %APPDATA%.
    foreach ($npmCache in @(Get-AllAppDefinitions -Category 'Dev Caches' |
            Where-Object { $_.Name -eq 'npm-cache' -and $_.Mode -ne 'entry' } |
            ForEach-Object { $_.Path })) {
        if ($npmCache -and (Measure-AndClear $npmCache -Category $cat)) { $n++ }
    }
    
    # pip cache (Python)
    $pipCache = @(
        # %LOCALAPPDATA%\pip\Cache is the same directory as the old
        # %USERPROFILE%\AppData\Local\pip\Cache entry.
        (Join-EnvPath 'LOCALAPPDATA' 'pip\Cache')
    )
    foreach ($pc in $pipCache) {
        if ($pc) {
            if (Measure-AndClear $pc -Category $cat) { $n++ }
        }
    }
    
    # Hugging Face cache (ML models)
    $hfCache = @(
        (Join-EnvPath 'USERPROFILE' '.cache\huggingface'),
        (Join-EnvPath 'LOCALAPPDATA' 'huggingface\cache')
    )
    foreach ($hc in $hfCache) {
        if ($hc) {
            if (Measure-AndClear $hc -Category $cat) { $n++ }
        }
    }
    
    return $n
}

# --- AI Agent Safety Guardrails ---
# Protected extensions: never delete these in AI/dev directories
$script:ProtectedExtensions = @('.json', '.yaml', '.yml', '.env', '.toml', '.ini', '.cfg', '.conf', '.config')

# Targeted file patterns: only delete these in AI/dev directories
$script:TargetedPatterns = @('*.tmp', '*.log', '*.bak', '*.cache', '*.blob', '*.sqlite-shm', '*.sqlite-wal')

function Test-ProtectedFileExtension {
    param([string]$FileName)
    $ext = [IO.Path]::GetExtension($FileName).ToLower()
    return $script:ProtectedExtensions -contains $ext
}

function Test-TargetedFilePattern {
    param([string]$FileName)
    foreach ($pattern in $script:TargetedPatterns) {
        if ($FileName -like $pattern) { return $true }
    }
    return $false
}

function Clear-AIAgentCaches {
    [CmdletBinding()]
    param()
    Write-CommandLog 'SCAN' 'AI Agent Caches'
    $cat = 'AI Agent Caches'; $n = 0

    # Get-AllAppDefinitions already resolves env+path to a full path.
    foreach ($app in @(Get-AllAppDefinitions -Category 'AI Agent Caches')) {
        if (-not $app.Path) { continue }
        # Entry-mode locations (date-named container children) run through the
        # shared entry plumbing; contents-mode definitions keep the file-pattern
        # behaviour unchanged.
        if ($app.Mode -eq 'entry') {
            if ($app.EntryPatterns) { $n += Clear-EntryDefinition -App $app -Category $cat }
            continue
        }
        # A positive per-definition minAgeDays raises the guardrail for that location;
        # the default stays the documented 3 days.
        $minAgeDays = if ($app.MinAgeDays -gt 0) { $app.MinAgeDays } else { 3 }
        foreach ($resolvedPath in @(Expand-WildcardPath -Path $app.Path -DirectoriesOnly)) {
            if (-not $resolvedPath) { continue }
            if (-not (Test-Path -LiteralPath $resolvedPath -PathType Container)) { continue }
            # Get-TransientEntryMatches enforces the exclusion list, IsAllowedPath,
            # the age cutoff and busy-cache checks; Clear-TransientEntries deletes
            # via Remove-ItemSafely, which honours $script:IsPreview.
            $n += Clear-TransientEntries -Directory $resolvedPath -Patterns $script:TargetedPatterns `
                -EntryType 'file' -MinAgeDays $minAgeDays -Category $cat
        }
    }
    return $n
}

Export-ModuleMember -Function @(
    'Measure-AndClear',
    'Get-CleanupTasks',
    'Get-CleanupPotential',
    'Remove-FilesByPattern',
    'Expand-WildcardPath',
    'Get-TransientEntryMatches',
    'Clear-TransientEntries',
    'Get-DownloadsMaintenanceMatches',
    'Get-DownloadsScopeExclusions',
    'Clear-DownloadsMaintenance',
    'Test-CandidateChanged',
    'Get-TransientAgeDays',
    'Clear-SystemCaches',
    'Clear-ChromiumCaches',
    'Clear-AppCaches',
    'Clear-DevCaches',
    'Clear-GpuAndShellCaches',
    'Clear-GameCaches',
    'Clear-BrowserAutomationCaches',
    'Clear-PackageManagerCaches',
    'Clear-RecycleBinSafe',
    'Clear-SystemLogFiles',
    'Remove-EmptyDirectories',
    'Remove-StaleJunkFolders',
    'Find-OrphanFolders',
    'Get-ScanDriveRoots',
    'Get-OrphanScanReport',
    'Clear-ReviewedOrphans',
    'Initialize-CleanupState',
    'Set-CleanupSessionScope',
    'Clear-CachedOrphans',
    'Clear-Prefetch',
    'Clear-AIAgentCaches',
    'Test-ProtectedFileExtension',
    'Test-TargetedFilePattern',
    'Clear-EventLogs',
    'Clear-FontCache',
    'Get-CleanupErrorLog',
    'Resolve-TargetRoot',
    'Register-TargetStatus',
    'Clear-AggressiveContents',
    'Remove-AggressiveEntry',
    'Get-MatchingChildDirectories',
    'Clear-AggressiveTargets',
    'Clear-UvCacheArchives',
    'Clear-OmnirouteCallLogs',
    'Get-UvLiveArchivePaths',
    'Get-AggressiveTargetsPotential',
    'Invoke-CleanupRun'
)
