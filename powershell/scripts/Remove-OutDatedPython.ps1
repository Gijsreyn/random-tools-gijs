#Requires -Version 5.1
<#
.SYNOPSIS
    Finds outdated Python interpreters in uv / pip / temp locations and removes them.

.DESCRIPTION
    Vulnerability scanners identify Python by the version stamped into python.exe and
    python3XX.dll. Every virtual environment holds its own copy of python.exe, so one old
    interpreter shows up many times: in the uv cache, in uv's managed Python folder, in tool
    environments and in leftover temp folders.

    This script walks those folders with System.IO.Directory.EnumerateFiles, reads the version
    of every interpreter binary it finds, groups the hits per environment or installation, and
    compares each one with the latest patch release of its series (3.12, 3.13, ...).

    A version is outdated when it is behind the latest patch release of its series, or when the
    whole series is end of life. The baseline comes from https://endoflife.date/api/python.json
    (a public feed; nothing about this machine is sent). Use -Offline or -MinimumVersion when
    the machine has no internet access.

    What is removed (only when outdated):
      UvCache   environments and archives in the uv cache      -> folder deleted (uv rebuilds on demand)
      UvPython  uv-managed Python installs                      -> 'uv python uninstall', else folder deleted
      Temp      environments left behind under %TEMP% and in
                Copilot CLI session folders (~\.copilot)        -> folder deleted
      PreCommit hook environments in the pre-commit cache       -> folder deleted (pre-commit rebuilds on next run)
      UvTool    'uv tool install' environments (opt-in)         -> 'uv tool uninstall', else folder deleted
      Venv      any other virtual environment found (opt-in)    -> folder deleted
    Installed Pythons (python.org installer, Store, install manager) are reported, never removed:
    uninstall those through Settings > Apps, winget or 'py uninstall'.
    The Python bundled with Azure CLI (Kind AzureCli) is reported too, never removed: it is
    replaced by upgrading Azure CLI itself ('az upgrade' or 'winget upgrade Microsoft.AzureCLI').

    Nothing is deleted without confirmation. Run with -WhatIf first.

.PARAMETER Path
    Extra folders to scan besides the default locations, for example C:\source.

.PARAMETER RemoveKind
    Which kinds of findings may be removed. Default: UvCache, UvPython, Temp, PreCommit.
    Everything else that is outdated is listed as ReportOnly.

.PARAMETER MinimumVersion
    Lowest acceptable version per series, for example @{ '3.12' = '3.12.10' }.
    Overrides the online baseline for the series you name.

.PARAMETER AllUsers
    Scan the same locations in every user profile plus C:\Windows\Temp. Run elevated.

.PARAMETER Offline
    Do not look up the latest releases online. Without -MinimumVersion, a version is then only
    outdated when a newer version of the same series exists on this machine.

.PARAMETER KeepEndOfLife
    Do not treat end-of-life series (for example 3.8) as outdated by definition.

.PARAMETER KeepNewest
    Keep the newest version of each series (3.12, 3.13, ...) that is on this machine, even when
    a newer patch release exists. Every folder on that version is kept (Action = Kept); only
    the older ones are removed. Use this when being on the very latest patch is not the goal,
    since scanners tend to report the latest release too. End-of-life series are still removed
    unless -KeepEndOfLife is given.

.PARAMETER ShowAll
    Also return the findings that are current.

.OUTPUTS
    One object per Python folder found: Version, Status, Kind, Action, Reason, Files, Path.
    The console shows Version, Action, Reason and Path; use Format-List * or Select-Object * for the rest.
    Add -Verbose for the scan summary.

.EXAMPLE
    .\Remove-OutdatedPython.ps1 -WhatIf -Verbose
    Shows what would be removed, plus a summary. Changes nothing.

.EXAMPLE
    .\Remove-OutdatedPython.ps1
    Asks for confirmation per finding (answer A for 'Yes to All').

.EXAMPLE
    .\Remove-OutdatedPython.ps1 -KeepNewest -WhatIf
    Previews a clean-up that only removes versions for which a newer one of the same series
    is already on this machine.

.EXAMPLE
    .\Remove-OutdatedPython.ps1 -AllUsers -Confirm:$false
    Unattended clean-up of every profile on the machine. Run elevated.

.EXAMPLE
    .\Remove-OutdatedPython.ps1 -Path C:\source -RemoveKind UvCache,UvPython,Temp,Venv -WhatIf
    Also scans C:\source and includes project virtual environments in the preview.

.EXAMPLE
    .\Remove-OutdatedPython.ps1 -WhatIf | Export-Csv .\python-findings.csv -NoTypeInformation
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string[]] $Path,

    [ValidateSet('UvCache', 'UvPython', 'UvTool', 'Temp', 'PreCommit', 'Venv')]
    [string[]] $RemoveKind = @('UvCache', 'UvPython', 'Temp', 'PreCommit'),

    [hashtable] $MinimumVersion = @{},

    [switch] $AllUsers,
    [switch] $Offline,
    [switch] $KeepEndOfLife,
    [switch] $KeepNewest,
    [switch] $ShowAll
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$BaselineUri = 'https://endoflife.date/api/python.json'
# python.exe, pythonw.exe, python3.exe, python3.13.exe, python3.13t.exe / python3.dll, python313.dll, python313_d.dll
$BinaryName  = '^(python(w|3(\.\d+)?t?)?(_d)?\.exe|python3\d*t?(_d)?\.dll)$'

#region Helpers

function ConvertTo-PyVersion {
    # '3.14.0b1' -> object with a sortable key. Returns $null for anything that is not a Python version.
    param([string] $Text)
    if ($Text -notmatch '^\s*(\d+)\.(\d+)(?:\.(\d+))?(?:(a|b|rc)(\d+))?') { return $null }
    $stage = if ($Matches[4]) { @{ a = 0; b = 1; rc = 2 }[$Matches[4]] } else { 3 }   # final sorts last
    $patch = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
    $num   = if ($Matches[5]) { [int]$Matches[5] } else { 0 }
    [pscustomobject]@{
        Text         = $Matches[0].Trim()
        Series       = '{0}.{1}' -f $Matches[1], $Matches[2]
        Key          = '{0:D3}.{1:D3}.{2:D4}.{3}.{4:D3}' -f [int]$Matches[1], [int]$Matches[2], $patch, $stage, $num
        IsPrerelease = $stage -lt 3
    }
}

function Get-NormalPath {
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    try { [IO.Path]::GetFullPath($Value).TrimEnd('\') } catch { $null }
}

function Test-IsUnder {
    # True when $Child is $Parent or lies below it.
    param([string] $Child, [string] $Parent)
    $Child.Equals($Parent, [StringComparison]::OrdinalIgnoreCase) -or
    $Child.StartsWith($Parent + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Find-PythonBinary {
    # Streams the full path of every interpreter binary below $Root.
    # Junctions and symlinks are never followed; unreadable folders are skipped.
    param([string] $Root)

    if ($PSVersionTable.PSVersion.Major -ge 6) {
        $options = [IO.EnumerationOptions]::new()
        $options.RecurseSubdirectories = $true
        $options.IgnoreInaccessible    = $true
        $options.AttributesToSkip      = [IO.FileAttributes]::ReparsePoint
        foreach ($pattern in 'python*.exe', 'python3*.dll') {
            try {
                foreach ($file in [IO.Directory]::EnumerateFiles($Root, $pattern, $options)) {
                    if ([IO.Path]::GetFileName($file) -match $BinaryName) { $file }
                }
            }
            catch { Write-Verbose "Scan of '$Root' interrupted: $($_.Exception.Message)" }
        }
        return
    }

    # Windows PowerShell 5.1 (.NET Framework) has no EnumerationOptions: walk the tree by hand.
    $pending = New-Object 'System.Collections.Generic.Stack[string]'
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $dir = $pending.Pop()
        try {
            foreach ($entry in (New-Object IO.DirectoryInfo $dir).EnumerateFileSystemInfos()) {
                if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($entry.Attributes -band [IO.FileAttributes]::Directory) { $pending.Push($entry.FullName) }
                elseif ($entry.Name -match $BinaryName) { $entry.FullName }
            }
        }
        catch { Write-Verbose "Skipped '$dir': $($_.Exception.Message)" }
    }
}

function Get-BinaryVersion {
    param([string] $File)
    try { ConvertTo-PyVersion ([Diagnostics.FileVersionInfo]::GetVersionInfo($File).ProductVersion) } catch { $null }
}

function Get-VenvVersion {
    # Fallback: read the version from pyvenv.cfg ('version_info = 3.13.0' or 'version = 3.13.0').
    param([string] $VenvRoot)
    $cfg = Join-Path $VenvRoot 'pyvenv.cfg'
    if (-not [IO.File]::Exists($cfg)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($cfg)) {
        if ($line -match '^\s*version(_info)?\s*=\s*(\S+)') { return ConvertTo-PyVersion $Matches[2] }
    }
    $null
}

function Remove-Tree {
    # Directory.Delete removes junctions as links and never descends into them.
    param([string] $Directory)
    try { [IO.Directory]::Delete($Directory, $true) }
    catch [UnauthorizedAccessException] {
        # Usually a read-only file. Clear the flag and try once more.
        foreach ($file in [IO.Directory]::EnumerateFiles($Directory, '*', [IO.SearchOption]::AllDirectories)) {
            $attributes = [IO.File]::GetAttributes($file)
            if ($attributes -band [IO.FileAttributes]::ReadOnly) {
                [IO.File]::SetAttributes($file, $attributes -bxor [IO.FileAttributes]::ReadOnly)
            }
        }
        [IO.Directory]::Delete($Directory, $true)
    }
}

function Get-Baseline {
    # Series -> @{ Latest = <version>; Eol = <datetime or $null> }
    $baseline = @{}
    if ($Offline) { return $baseline }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        foreach ($cycle in (Invoke-RestMethod -Uri $BaselineUri -TimeoutSec 20 -UseBasicParsing -Verbose:$false)) {
            $eol = $null
            if ($cycle.eol -is [datetime]) { $eol = $cycle.eol }
            elseif ($cycle.eol -is [string]) { $eol = [datetime]::ParseExact($cycle.eol, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
            $baseline[[string]$cycle.cycle] = @{ Latest = ConvertTo-PyVersion ([string]$cycle.latest); Eol = $eol }
        }
    }
    catch {
        Write-Warning "Could not download the release list from $BaselineUri ($($_.Exception.Message)). Continuing as if -Offline was given."
        $baseline.Clear()
    }
    $baseline
}

#endregion

#region Where to look

$uvCommand = Get-Command uv -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$uvExe     = if ($uvCommand) { $uvCommand.Source } else { $null }

function Get-UvDir {
    # Asks uv itself, so UV_CACHE_DIR, UV_PYTHON_INSTALL_DIR, UV_TOOL_DIR and uv.toml are honoured.
    param([string[]] $Arguments)
    if (-not $uvExe) { return $null }
    try { Get-NormalPath ((& $uvExe @Arguments 2>$null | Select-Object -First 1)) } catch { $null }
}

$myUvPythonDir = Get-UvDir 'python', 'dir'
$myUvToolDir   = Get-UvDir 'tool', 'dir'

$locations = New-Object 'System.Collections.Generic.List[object]'
function Add-Location {
    param([string] $Directory, [string] $Kind)
    $full = Get-NormalPath $Directory
    if (-not $full -or -not [IO.Directory]::Exists($full)) { return }
    foreach ($known in $locations) { if ($known.Path -ieq $full) { return } }
    $locations.Add([pscustomobject]@{ Path = $full; Kind = $Kind })
}

# What uv reports for the current user (covers relocated folders).
Add-Location (Get-UvDir 'cache', 'dir') 'UvCache'
Add-Location $myUvPythonDir 'UvPython'
Add-Location $myUvToolDir 'UvTool'
Add-Location ([IO.Path]::GetTempPath()) 'Temp'
# pre-commit honours PRE_COMMIT_HOME, then XDG_CACHE_HOME, then ~\.cache.
if ($env:PRE_COMMIT_HOME) { Add-Location $env:PRE_COMMIT_HOME 'PreCommit' }
if ($env:XDG_CACHE_HOME)  { Add-Location (Join-Path $env:XDG_CACHE_HOME 'pre-commit') 'PreCommit' }

# Default locations, per profile. $null = classify by content (Venv or Installed).
$perProfile = @(
    @('AppData\Local\uv\cache',                     'UvCache'),
    @('AppData\Roaming\uv\python',                  'UvPython'),   # uv on Windows today
    @('AppData\Roaming\uv\data\python',             'UvPython'),   # as documented in the uv storage reference
    @('AppData\Roaming\uv\tools',                   'UvTool'),
    @('AppData\Roaming\uv\data\tools',              'UvTool'),
    @('AppData\Local\Temp',                         'Temp'),
    @('.copilot\session-state',                     'Temp'),       # scratch environments left by Copilot CLI sessions
    @('.cache\pre-commit',                          'PreCommit'),  # <repo>\py_env-python3.x hook environments
    @('AppData\Local\pip',                          $null),        # pip cache: wheels and HTTP responses
    @('AppData\Local\pypa',                         $null),        # virtualenv app-data
    @('AppData\Local\pipx',                         $null),
    @('pipx',                                       $null),
    @('.virtualenvs',                               $null),
    @('AppData\Local\pypoetry\Cache\virtualenvs',   $null),
    @('AppData\Local\hatch',                        $null),
    @('.pyenv',                                     $null),
    @('AppData\Local\Programs\Python',              $null),        # python.org installer, per user
    @('AppData\Local\Python',                       $null)         # Python install manager
)

$profiles = @($env:USERPROFILE)
if ($AllUsers) {
    $usersRoot = Split-Path $env:USERPROFILE -Parent
    $profiles  = @(Get-ChildItem -LiteralPath $usersRoot -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $_.Name -notin 'Public', 'Default' } |
        ForEach-Object { $_.FullName })
    Add-Location (Join-Path $env:SystemRoot 'Temp') 'Temp'
}
foreach ($userProfile in $profiles) {
    foreach ($entry in $perProfile) { Add-Location (Join-Path $userProfile $entry[0]) $entry[1] }
}

# python.org installer, all users.
foreach ($programFiles in $env:ProgramFiles, ${env:ProgramFiles(x86)}) {
    if ($programFiles -and [IO.Directory]::Exists($programFiles)) {
        foreach ($dir in [IO.Directory]::EnumerateDirectories($programFiles, 'Python*')) { Add-Location $dir $null }
        # Azure CLI ships its own Python in ...\Azure\CLI2. The parent is the scan root so that
        # CLI2 is reported as one folder. Never in -RemoveKind: always report-only.
        Add-Location (Join-Path $programFiles 'Microsoft SDKs\Azure') 'AzureCli'
    }
}
foreach ($extra in @($Path | Where-Object { $_ })) {
    if (-not (Test-Path -LiteralPath $extra -PathType Container)) { Write-Warning "Path not found, skipped: $extra"; continue }
    Add-Location (Convert-Path -LiteralPath $extra) $null
}

#endregion

#region Scan

# Do not scan a folder twice when one location lies inside another.
$scanRoots = @($locations | Where-Object {
        $candidate = $_
        -not ($locations | Where-Object { $_.Path -ine $candidate.Path -and (Test-IsUnder $candidate.Path $_.Path) })
    })

$seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$hits = New-Object 'System.Collections.Generic.List[object]'
$index = 0
foreach ($root in $scanRoots) {
    $index++
    Write-Progress -Activity 'Searching for Python interpreters' -Status $root.Path -PercentComplete (100 * ($index - 1) / $scanRoots.Count)
    foreach ($file in (Find-PythonBinary $root.Path)) {
        if (-not $seen.Add($file)) { continue }

        # The most specific known location decides how the hit is treated.
        $location = $locations | Where-Object { Test-IsUnder $file $_.Path } | Sort-Object { $_.Path.Length } -Descending | Select-Object -First 1
        $parts    = $file.Substring($location.Path.Length + 1).Split('\')
        $dir      = [IO.Path]::GetDirectoryName($file)
        $parent   = [IO.Path]::GetDirectoryName($dir)
        $unit = $null; $kind = $location.Kind

        switch ($location.Kind) {
            'UvCache' {
                # <cache>\<bucket>\<entry>\... : the cache entry is removed as a whole, never a part of it.
                if ($parts.Count -ge 3) { $unit = Join-Path $location.Path (Join-Path $parts[0] $parts[1]) }
            }
            { $_ -in 'UvPython', 'UvTool' } {
                # <dir>\<name>\... ; unfinished downloads live in <dir>\.temp\<name>\...
                if ($parts[0] -eq '.temp' -and $parts.Count -ge 3) { $unit = Join-Path $location.Path (Join-Path $parts[0] $parts[1]) }
                elseif ($parts.Count -ge 2) { $unit = Join-Path $location.Path $parts[0] }
            }
            default {
                $isVenv = $true
                if ((Split-Path $dir -Leaf) -in 'Scripts', 'bin' -and [IO.File]::Exists((Join-Path $parent 'pyvenv.cfg'))) { $unit = $parent }
                elseif ([IO.File]::Exists((Join-Path $dir 'pyvenv.cfg'))) { $unit = $dir }
                else { $unit = $dir; $isVenv = $false }
                if (-not $kind) { $kind = if ($isVenv) { 'Venv' } else { 'Installed' } }
            }
        }

        # A binary lying loose in a scan root has no folder of its own: report the file, never delete the root.
        $loose = (-not $unit) -or ($unit -ieq $location.Path)
        if ($loose) { $unit = $file }
        $hits.Add([pscustomobject]@{ File = $file; Unit = $unit; Kind = $kind; Loose = $loose; Version = Get-BinaryVersion $file })
    }
}
Write-Progress -Activity 'Searching for Python interpreters' -Completed

# One finding per folder. Hits in a nested folder (for example Lib\venv\scripts\nt inside an
# installation) are folded into the outermost folder that was found.
$unitPaths = @($hits | ForEach-Object { $_.Unit } | Sort-Object -Unique)
$topUnits  = @($unitPaths | Where-Object {
        $candidate = $_
        -not ($unitPaths | Where-Object { $_ -ine $candidate -and (Test-IsUnder $candidate $_) })
    })

$baseline    = Get-Baseline
$usingOnline = $baseline.Count -gt 0
$today       = (Get-Date).Date
$findings    = New-Object 'System.Collections.Generic.List[object]'

foreach ($unit in $topUnits) {
    $members = @($hits | Where-Object { Test-IsUnder $_.Unit $unit })
    $own     = $members | Where-Object { $_.Unit -ieq $unit } | Select-Object -First 1
    $version = $members | Where-Object { $_.Version } | ForEach-Object { $_.Version } | Sort-Object Key | Select-Object -First 1   # lowest wins
    if (-not $version) { $version = Get-VenvVersion $unit }

    $findings.Add([pscustomobject]@{
            Version = if ($version) { $version.Text } else { '?' }
            Status  = 'Unknown'
            Kind    = $own.Kind
            Action  = 'None'
            Reason  = 'version could not be read'
            Path    = $unit
            Files   = $members.Count
            Parsed  = $version
            Loose   = [bool]$own.Loose
        })
}

# The newest version of each series found on this machine: the yardstick when offline,
# and what -KeepNewest protects.
$localNewest = @{}
foreach ($finding in ($findings | Where-Object Parsed)) {
    $series = $finding.Parsed.Series
    if (-not $localNewest.ContainsKey($series) -or $finding.Parsed.Key -gt $localNewest[$series].Key) { $localNewest[$series] = $finding.Parsed }
}

foreach ($finding in ($findings | Where-Object Parsed)) {
    $version = $finding.Parsed
    $series  = $version.Series
    $finding.Status = 'Current'
    $finding.Reason = ''
    $endOfLife = $false

    if ($MinimumVersion.ContainsKey($series)) {
        $minimum = ConvertTo-PyVersion ([string]$MinimumVersion[$series])
        if (-not $minimum) { throw "MinimumVersion for '$series' is not a version: $($MinimumVersion[$series])" }
        if ($version.Key -lt $minimum.Key) { $finding.Status = 'Outdated'; $finding.Reason = "below required $($minimum.Text)" }
    }
    elseif ($usingOnline -and $baseline.ContainsKey($series)) {
        $info = $baseline[$series]
        if ($info.Eol -and $info.Eol -le $today -and -not $KeepEndOfLife) {
            $finding.Status = 'Outdated'; $finding.Reason = "$series is end of life since $($info.Eol.ToString('yyyy-MM-dd'))"
            $endOfLife = $true
        }
        elseif ($info.Latest -and $version.Key -lt $info.Latest.Key) {
            $finding.Status = 'Outdated'; $finding.Reason = "latest is $($info.Latest.Text)"
        }
    }
    elseif ($usingOnline) {
        $finding.Status = 'Unknown'; $finding.Reason = "series $series is not in the release list"
    }
    elseif ($version.Key -lt $localNewest[$series].Key) {
        $finding.Status = 'Outdated'; $finding.Reason = "newer $($localNewest[$series].Text) is on this machine"
    }

    if ($finding.Status -eq 'Outdated') {
        # -KeepNewest: the newest version of a series on this machine stays, even when a newer
        # patch release exists. End-of-life series are not covered; see -KeepEndOfLife.
        $isNewestHere = $version.Key -eq $localNewest[$series].Key
        $finding.Action =
            if ($KeepNewest -and $isNewestHere -and -not $endOfLife) { 'Kept' }
            elseif ($finding.Kind -eq 'Installed') { 'ReportOnly' }
            elseif ($finding.Loose) { 'ReportOnly' }
            elseif ($finding.Kind -in $RemoveKind) { 'Remove' }
            else { 'ReportOnly' }
    }
}

#endregion

#region Remove

foreach ($finding in ($findings | Where-Object Action -eq 'Remove' | Sort-Object Kind, Path)) {
    $name   = Split-Path $finding.Path -Leaf
    $parent = Split-Path $finding.Path -Parent

    # Let uv do it for the current user's own folders: it also cleans up registry entries and shims.
    $viaUv = $null
    if ($uvExe -and $finding.Kind -eq 'UvPython' -and $myUvPythonDir -and $parent -ieq $myUvPythonDir) { $viaUv = @('python', 'uninstall', $name) }
    if ($uvExe -and $finding.Kind -eq 'UvTool'   -and $myUvToolDir   -and $parent -ieq $myUvToolDir)   { $viaUv = @('tool', 'uninstall', $name) }
    $operation = if ($viaUv) { "uv $($viaUv -join ' ')  (Python $($finding.Version), $($finding.Reason))" }
                 else { "Delete folder  (Python $($finding.Version), $($finding.Kind), $($finding.Reason))" }

    if (-not $PSCmdlet.ShouldProcess($finding.Path, $operation)) {
        $finding.Action = if ($WhatIfPreference) { 'WouldRemove' } else { 'Skipped' }
        continue
    }
    try {
        if ($viaUv) {
            $output = & $uvExe @viaUv 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) { throw "uv exited with code ${LASTEXITCODE}: $($output.Trim())" }
        }
        if ([IO.Directory]::Exists($finding.Path)) { Remove-Tree $finding.Path }
        $finding.Action = 'Removed'
    }
    catch {
        $finding.Action = 'Failed'
        $finding.Reason = $_.Exception.Message
        Write-Warning "Could not remove '$($finding.Path)': $($_.Exception.Message)"
    }
}

#endregion

#region Report

# The findings go to the pipeline as objects; the summary goes to the verbose stream (-Verbose).
# Four default columns keep the console view a table; Status, Kind and Files are still on the object.
Update-TypeData -TypeName 'OutdatedPython.Finding' -DefaultDisplayPropertySet Version, Action, Reason, Path -Force -WhatIf:$false -Confirm:$false

$sorted = @($findings | Sort-Object @{ Expression = { @{ Outdated = 0; Unknown = 1; Current = 2 }[$_.Status] } }, Kind, Path |
    ForEach-Object {
        [pscustomobject]@{
            PSTypeName = 'OutdatedPython.Finding'
            Version = $_.Version; Status = $_.Status; Kind = $_.Kind; Action = $_.Action
            Reason  = $_.Reason;  Files  = $_.Files;  Path = $_.Path
        }
    })

$count  = { param($property, $value) @($sorted | Where-Object $property -eq $value).Count }
$source = if ($usingOnline) { $BaselineUri } elseif ($MinimumVersion.Count) { '-MinimumVersion only' } else { 'newest version found on this machine (offline)' }
Write-Verbose ("Scanned {0} location(s), found {1} Python folder(s): {2} outdated, {3} current, {4} unknown." -f
    $scanRoots.Count, $sorted.Count, (& $count Status Outdated), (& $count Status Current), (& $count Status Unknown))
Write-Verbose "Baseline: $source"
foreach ($pair in @(@('WouldRemove', 'would be removed (-WhatIf)'), @('Removed', 'removed'), @('Skipped', 'skipped by you'),
        @('Kept', 'kept: newest of its series on this machine (-KeepNewest)'),
        @('Failed', 'failed (in use or access denied?)'), @('ReportOnly', 'outdated but report-only (see -RemoveKind; uninstall installed Pythons via Settings > Apps)'))) {
    $n = & $count Action $pair[0]
    if ($n -gt 0) { Write-Verbose ("{0,4}  {1}" -f $n, $pair[1]) }
}
if (-not $ShowAll -and (& $count Status Current) -gt 0) { Write-Verbose 'Use -ShowAll to list the current ones too.' }
if (@($sorted | Where-Object { $_.Kind -eq 'UvPython' -and $_.Status -eq 'Outdated' }).Count -gt 0) {
    Write-Verbose "Tip: install the replacement with 'uv python install <series>' (for example 3.13); 'uv self update' keeps uv itself current."
}

if (@($sorted | Where-Object { $_.Kind -eq 'AzureCli' -and $_.Status -eq 'Outdated' }).Count -gt 0) {
    Write-Verbose "Tip: the Azure CLI Python is replaced by upgrading Azure CLI: 'az upgrade' or 'winget upgrade Microsoft.AzureCLI'."
}
if (@($sorted | Where-Object { $_.Kind -eq 'PreCommit' -and $_.Status -eq 'Outdated' }).Count -gt 0) {
    Write-Verbose 'Tip: pre-commit rebuilds a hook environment with the Python it finds on PATH, so update that one first.'
}

if ($ShowAll) { $sorted } else { $sorted | Where-Object Status -ne 'Current' }

#endregion