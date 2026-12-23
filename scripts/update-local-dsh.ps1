#Requires -Version 5.1
<#
.SYNOPSIS
Updates the locally installed DeepSeek Harness desktop host and every plugin in a DSH profile.

.DESCRIPTION
- Reads the desktop update feed (app-update.yml -> feed URL), compares versions, downloads the
  installer, verifies its SHA512, then installs it silently after closing DSH.
- For every dependency in the profile package.json, resolves the newest candidate:
  npm packages use "pnpm view" and GitHub dependencies use the default-branch HEAD commit.
  Candidates are checked against the target DSH version using the same rule as DSH's plugin
  compatibility gate (engines.dsh, otherwise @deepseek-ai/dsh* peerDependencies).
- Profile files are backed up before any change. A failed plugin install rolls the profile back.
- Run this script from an external PowerShell window, not from inside DSH, because it must close
  the DSH desktop process while updating.

.PARAMETER Status
Only print the current and target versions; do not change anything.

.PARAMETER DryRun
Print the update plan and exit without changing anything.

.PARAMETER ProfileName
Profile to update. Defaults to "desktop". Alias: -Profile.

.PARAMETER HostVersion
Explicit host version to install (for example 0.3.0-rc.5). By default the newest feed release that
is compatible with every installed plugin is used; if the newest release is blocked, known older
releases are tried in descending order.

.PARAMETER SkipHost
Do not update the DSH desktop host.

.PARAMETER SkipPlugins
Do not update profile plugins.

.PARAMETER NoCloseDsh
Do not close running DSH processes (and do not start DSH afterwards). Use this only for a profile
that is not currently in use.

.PARAMETER NoLaunch
Do not start DSH Desktop after a successful update.

.PARAMETER Yes
Do not ask for confirmation before closing DSH and making changes.

.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\update-local-dsh.ps1 -Status
.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\update-local-dsh.ps1 -DryRun
.EXAMPLE
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\update-local-dsh.ps1
#>
[CmdletBinding()]
param(
    [Alias('Profile')]
    [string]$ProfileName = 'desktop',
    [string]$DshHome = (Join-Path $env:USERPROFILE '.dsh'),
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\DeepSeek Harness'),
    [string]$FeedUrl = '',
    [string]$HostVersion = '',
    [switch]$Status,
    [switch]$DryRun,
    [switch]$SkipHost,
    [switch]$SkipPlugins,
    [switch]$NoCloseDsh,
    [switch]$NoLaunch,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:LogFile = $null
$script:WorkDir = Join-Path $env:TEMP 'dsh-local-updater'
$script:CompatHelper = Join-Path $script:WorkDir 'plugin-compat.cjs'
$script:ApplyHelper = Join-Path $script:WorkDir 'apply-manifest.cjs'
$script:NodeExe = $null
$script:PnpmCjs = $null

function Join-Path3 {
    param([string]$Base, [string]$Part1, [string]$Part2)
    return (Join-Path (Join-Path $Base $Part1) $Part2)
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Initialize-Log {
    $logDir = Join-Path $resolvedDshHome 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    $script:LogFile = Join-Path $logDir 'update-local-dsh.log'
    if ((Test-Path -LiteralPath $script:LogFile) -and ((Get-Item -LiteralPath $script:LogFile).Length -gt 1MB)) {
        Move-Item -LiteralPath $script:LogFile -Destination ($script:LogFile + '.old') -Force
    }
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($Level -eq 'ERROR') { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow }
    else { Write-Host $line }
    if ($script:LogFile) {
        try {
            [IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
        } catch {
            Write-Host ("[WARN] Cannot write log file: " + $_.Exception.Message)
        }
    }
}

function ConvertTo-SemVer {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $trimmed = $Text.Trim()
    if ($trimmed.StartsWith('v')) { $trimmed = $trimmed.Substring(1) }
    $m = [regex]::Match($trimmed, '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$')
    if (-not $m.Success) { return $null }
    return [pscustomobject]@{
        Major = [int]$m.Groups[1].Value
        Minor = [int]$m.Groups[2].Value
        Patch = [int]$m.Groups[3].Value
        Pre = $m.Groups[4].Value
    }
}

function Compare-SemVer {
    param([string]$Left, [string]$Right)
    $a = ConvertTo-SemVer $Left
    $b = ConvertTo-SemVer $Right
    if ($null -eq $a -or $null -eq $b) { throw "Cannot compare versions '$Left' and '$Right'" }
    foreach ($field in @('Major', 'Minor', 'Patch')) {
        if ($a.$field -lt $b.$field) { return -1 }
        if ($a.$field -gt $b.$field) { return 1 }
    }
    if (-not $a.Pre -and -not $b.Pre) { return 0 }
    if (-not $a.Pre) { return 1 }
    if (-not $b.Pre) { return -1 }
    $ai = $a.Pre.Split('.')
    $bi = $b.Pre.Split('.')
    $count = [Math]::Max($ai.Length, $bi.Length)
    for ($i = 0; $i -lt $count; $i++) {
        if ($i -ge $ai.Length) { return -1 }
        if ($i -ge $bi.Length) { return 1 }
        $x = $ai[$i]
        $y = $bi[$i]
        $xn = $x -match '^\d+$'
        $yn = $y -match '^\d+$'
        if ($xn -and $yn) {
            $xi = [long]$x
            $yi = [long]$y
            if ($xi -lt $yi) { return -1 }
            if ($xi -gt $yi) { return 1 }
        } elseif ($xn -and -not $yn) {
            return -1
        } elseif (-not $xn -and $yn) {
            return 1
        } else {
            $cmp = [string]::CompareOrdinal($x, $y)
            if ($cmp -lt 0) { return -1 }
            if ($cmp -gt 0) { return 1 }
        }
    }
    return 0
}

function Get-CurrentHostVersion {
    $runtimeJson = Join-Path3 $InstallDir 'resources' 'runtime\primary-runtime\runtime.json'
    if (-not (Test-Path -LiteralPath $runtimeJson)) {
        throw "DSH runtime metadata not found: $runtimeJson"
    }
    $meta = Get-Content -LiteralPath $runtimeJson -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $meta.desktopVersion) { throw "desktopVersion missing in $runtimeJson" }
    return [string]$meta.desktopVersion
}

function Get-FeedInfo {
    $baseUrl = 'https://download.deepseek.com/dsh-desk/feeds/win-x64/'
    $channel = 'nightly'
    $appUpdate = Join-Path3 $InstallDir 'resources' 'app-update.yml'
    if (Test-Path -LiteralPath $appUpdate) {
        $yml = Get-Content -LiteralPath $appUpdate -Raw -Encoding UTF8
        $m = [regex]::Match($yml, '(?m)^\s*url:\s*(\S+)\s*$')
        if ($m.Success) { $baseUrl = $m.Groups[1].Value.Trim() }
        $m = [regex]::Match($yml, '(?m)^\s*channel:\s*(\S+)\s*$')
        if ($m.Success) { $channel = $m.Groups[1].Value.Trim() }
    }
    $effectiveUrl = $FeedUrl
    if ([string]::IsNullOrWhiteSpace($effectiveUrl)) {
        $effectiveUrl = $baseUrl.TrimEnd('/') + '/' + $channel + '.yml'
    }
    Write-Log "Reading update feed: $effectiveUrl"
    $response = Invoke-WebRequest -UseBasicParsing -Uri $effectiveUrl -TimeoutSec 30
    if ($response.Content -is [byte[]]) {
        $text = [Text.Encoding]::UTF8.GetString($response.Content)
    } else {
        $text = [string]$response.Content
    }

    $m = [regex]::Match($text, '(?m)^version:\s*(\S+)\s*$')
    if (-not $m.Success) { throw "Cannot parse version from $effectiveUrl" }
    $version = $m.Groups[1].Value.Trim()

    $m = [regex]::Match($text, '(?m)^sha512:\s*(?:>-?\s*)?(?:\r?\n\s*)?([A-Za-z0-9+/=]+)\s*$')
    if (-not $m.Success) { throw "Cannot parse sha512 from $effectiveUrl" }
    $sha512 = $m.Groups[1].Value.Trim()

    $url = ''
    $m = [regex]::Match($text, '(?m)^path:\s*(?:>-?\s*)?(?:\r?\n\s*)?(https?://\S+)\s*$')
    if ($m.Success) { $url = $m.Groups[1].Value.Trim() }
    if (-not $url) {
        $m = [regex]::Match($text, 'url:\s*(?:>-?\s*)?(?:\r?\n\s*)?(https?://\S+?\.exe)')
        if ($m.Success) { $url = $m.Groups[1].Value.Trim() }
    }
    if (-not $url) { throw "Cannot parse installer URL from $effectiveUrl" }

    $size = 0
    $m = [regex]::Match($text, '(?m)^\s+size:\s*(\d+)\s*$')
    if ($m.Success) { $size = [long]$m.Groups[1].Value }

    return [pscustomobject]@{ Version = $version; Url = $url; Sha512 = $sha512; Size = $size }
}

function Get-KnownHostRelease {
    param([string]$Version)
    $base = 'https://download.deepseek.com/dsh-desk/bin/win-x64/stable/'
    if ($Version -eq '0.3.0-rc.5') {
        return [pscustomobject]@{
            Version = '0.3.0-rc.5'
            Url = $base + 'deepseek-harness-0.3.0-rc.5-win-x64.exe'
            Sha512 = '4yCg1u5eZXULCDoK/B628OdpjNvcCWxz1aKSPz2rjsPCGxCPwSFj8DII0vpZb49oniVvpO3u+Embvk47gbeiXA=='
            Size = 312752944
        }
    }
    if ($Version -eq '0.3.0-rc.4') {
        return [pscustomobject]@{
            Version = '0.3.0-rc.4'
            Url = $base + 'deepseek-harness-0.3.0-rc.4-win-x64.exe'
            Sha512 = 'v17xQYa8xEJT+McY7D4PJmrMO/Rz+R2h447gAtECY1OVO8AWh10tzFqEKc9I43Xhi7uU5r9MXpazyGZEAhls2A=='
            Size = 312770288
        }
    }
    if ($Version -eq '0.3.0-rc.2') {
        return [pscustomobject]@{
            Version = '0.3.0-rc.2'
            Url = $base + 'deepseek-harness-0.3.0-rc.2-win-x64.exe'
            Sha512 = 'NZ65rWC/sdicOeSLc57jshUH9ELEtakAJBkWCgR9IoEXKX/8ovks6DuJlNZ7UOp+ASKtGMRp5a4mC5FLKUQISw=='
            Size = 312603688
        }
    }
    return $null
}

function Get-BundledToolPaths {
    $deps = Join-Path3 $InstallDir 'resources' 'runtime\primary-runtime\dependencies'
    $nodeExe = Join-Path3 $deps 'node' 'bin\node.exe'
    $pnpmCjs = Join-Path3 $deps 'pnpm' 'bin\pnpm.cjs'
    if (-not (Test-Path -LiteralPath $nodeExe)) { throw "Bundled Node.js not found: $nodeExe" }
    if (-not (Test-Path -LiteralPath $pnpmCjs)) { throw "Bundled pnpm not found: $pnpmCjs" }
    return [pscustomobject]@{
        NodeExe = $nodeExe
        PnpmCjs = $pnpmCjs
        NodeBin = (Split-Path -Parent $nodeExe)
        PnpmBin = (Split-Path -Parent $pnpmCjs)
        PnpmRoot = (Join-Path $deps 'pnpm')
    }
}

function Find-SemverPath {
    param([string]$PnpmRoot)
    $candidates = @(
        (Join-Path3 $PnpmRoot 'dist' 'node_modules\semver'),
        (Join-Path $PnpmRoot 'node_modules\semver')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'package.json')) { return $candidate }
    }
    $found = Get-ChildItem -LiteralPath $PnpmRoot -Recurse -Filter 'package.json' -ErrorAction SilentlyContinue |
        Where-Object { $_.Directory.Name -eq 'semver' } | Select-Object -First 1
    if ($found) { return $found.Directory.FullName }
    throw "Cannot locate the semver package bundled with pnpm under $PnpmRoot"
}

function Initialize-HelperScripts {
    if (-not (Test-Path -LiteralPath $script:WorkDir)) {
        New-Item -ItemType Directory -Path $script:WorkDir -Force | Out-Null
    }
    $compat = @'
'use strict';
const fs = require('fs');
const inputPath = process.argv[2];
const semverPath = process.argv[3];
const outputPath = process.argv[4];
const semver = require(semverPath);
const input = JSON.parse(fs.readFileSync(inputPath, 'utf8'));
const results = input.items.map(function (item) {
  const m = item.manifest || {};
  const ranges = [];
  const engine = m.engines && typeof m.engines.dsh === 'string' ? m.engines.dsh.trim() : '';
  if (engine) {
    ranges.push(engine);
  } else {
    const peers = m.peerDependencies && typeof m.peerDependencies === 'object' ? m.peerDependencies : {};
    Object.keys(peers).forEach(function (name) {
      if (name === '@deepseek-ai/dsh' || name.indexOf('@deepseek-ai/dsh-') === 0) {
        if (typeof peers[name] === 'string' && peers[name].trim()) ranges.push(peers[name].trim());
      }
    });
  }
  if (ranges.length === 0) return { id: item.id, compatible: true, reason: 'no dsh version constraint' };
  for (let i = 0; i < ranges.length; i++) {
    let ok = false;
    try { ok = semver.satisfies(item.hostVersion, ranges[i], { includePrerelease: true }); } catch (e) { ok = false; }
    if (!ok) return { id: item.id, compatible: false, reason: 'host ' + item.hostVersion + ' does not satisfy ' + ranges[i] };
  }
  return { id: item.id, compatible: true, reason: 'satisfies ' + ranges.join(' && ') };
});
fs.writeFileSync(outputPath, JSON.stringify({ results: results }, null, 2), 'utf8');
'@
    $apply = @'
'use strict';
const fs = require('fs');
const manifestPath = process.argv[2];
const changesPath = process.argv[3];
const changes = JSON.parse(fs.readFileSync(changesPath, 'utf8'));
const pkg = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
for (const name of Object.keys(changes)) {
  const spec = changes[name];
  let found = false;
  for (const field of ['dependencies', 'devDependencies', 'optionalDependencies']) {
    if (pkg[field] && Object.prototype.hasOwnProperty.call(pkg[field], name)) {
      pkg[field][name] = spec;
      found = true;
    }
  }
  if (!found) {
    if (!pkg.dependencies) pkg.dependencies = {};
    pkg.dependencies[name] = spec;
  }
}
fs.writeFileSync(manifestPath, JSON.stringify(pkg, null, 2) + '\n', 'utf8');
'@
    Write-Utf8NoBom $script:CompatHelper $compat
    Write-Utf8NoBom $script:ApplyHelper $apply
}

function Get-ProfileDependencies {
    param([string]$ProfileDir)
    $manifestPath = Join-Path $ProfileDir 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) { throw "Profile manifest not found: $manifestPath" }
    $pkg = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($field in @('dependencies', 'devDependencies', 'optionalDependencies')) {
        $deps = $pkg.$field
        if ($null -eq $deps) { continue }
        foreach ($prop in $deps.PSObject.Properties) {
            if ($seen.ContainsKey($prop.Name)) { continue }
            $seen[$prop.Name] = $true
            [void]$list.Add([pscustomobject]@{ Name = $prop.Name; Field = $field; Spec = [string]$prop.Value })
        }
    }
    return $list.ToArray()
}

function Get-InstalledPackageManifest {
    param([string]$ProfileDir, [string]$Name)
    $p = Join-Path3 $ProfileDir 'node_modules' $Name
    $manifestPath = Join-Path $p 'package.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) { return $null }
    try { return (Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-PnpmViewJson {
    param($ToolPaths, [string]$ProfileDir, [string[]]$ViewArgs)
    $previous = $ErrorActionPreference
    $lines = $null
    $code = 1
    try {
        $ErrorActionPreference = 'Continue'
        Push-Location -LiteralPath $ProfileDir
        try {
            $lines = & $ToolPaths.NodeExe $ToolPaths.PnpmCjs view @ViewArgs 2>$null
            $code = $LASTEXITCODE
        } finally { Pop-Location }
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "pnpm view failed (exit $code): $($ViewArgs -join ' ')" }
    $text = ($lines -join [Environment]::NewLine).Trim()
    if (-not $text) { throw "pnpm view returned no output: $($ViewArgs -join ' ')" }
    $parsed = $text | ConvertFrom-Json
    if ($parsed -is [System.Array]) {
        if ($parsed.Count -eq 0) { throw "pnpm view returned an empty array: $($ViewArgs -join ' ')" }
        return $parsed[0]
    }
    return $parsed
}

function Get-NpmLatestCandidate {
    param([string]$PackageName, $ToolPaths, [string]$ProfileDir)
    $tags = Get-PnpmViewJson $ToolPaths $ProfileDir @($PackageName, 'dist-tags', '--json')
    $latest = $null
    if ($tags -and $tags.PSObject.Properties['latest']) { $latest = [string]$tags.latest }
    if ([string]::IsNullOrWhiteSpace($latest)) { throw "No latest dist-tag for $PackageName" }
    $manifest = Get-PnpmViewJson $ToolPaths $ProfileDir @("$PackageName@$latest", 'version', 'engines', 'peerDependencies', '--json')
    return [pscustomobject]@{ Version = $latest; Spec = $latest; Manifest = $manifest }
}

function Get-GitHubSpecParts {
    param([string]$Spec)
    $m = [regex]::Match($Spec, '^(?:github:|git\+https://github\.com/|https://github\.com/)([^/#]+)/([^/#]+?)(?:\.git)?(?:#.*)?$')
    if ($m.Success) { return [pscustomobject]@{ Owner = $m.Groups[1].Value; Repo = $m.Groups[2].Value } }
    return $null
}

function Resolve-GitHubHead {
    param([string]$Owner, [string]$Repo)
    $headers = @{ 'User-Agent' = 'dsh-local-updater'; 'Accept' = 'application/vnd.github+json' }
    try {
        $resp = Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/commits/HEAD" -f $Owner, $Repo) -Headers $headers -TimeoutSec 20
        if ($resp.sha -match '^[0-9a-fA-F]{40}$') { return $resp.sha.ToLowerInvariant() }
    } catch {
        Write-Log ("GitHub API lookup failed for {0}/{1}: {2}" -f $Owner, $Repo, $_.Exception.Message) 'WARN'
    }
    try {
        $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
        if (-not $gitCmd) { $gitCmd = Get-Command git -ErrorAction SilentlyContinue }
        if ($gitCmd) {
            $previous = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $out = & $gitCmd.Source ls-remote ("https://github.com/{0}/{1}.git" -f $Owner, $Repo) HEAD 2>$null
                $code = $LASTEXITCODE
            } finally { $ErrorActionPreference = $previous }
            if ($code -eq 0 -and $out) {
                $first = @($out)[0]
                $parts = ([string]$first) -split '\s+'
                if ($parts.Count -gt 0 -and $parts[0] -match '^[0-9a-fA-F]{40}$') { return $parts[0].ToLowerInvariant() }
            }
        }
    } catch {
        Write-Log ("git ls-remote failed for {0}/{1}: {2}" -f $Owner, $Repo, $_.Exception.Message) 'WARN'
    }
    return $null
}

function Get-GitHubPackageManifest {
    param([string]$Owner, [string]$Repo, [string]$Sha)
    $headers = @{ 'User-Agent' = 'dsh-local-updater' }
    try {
        $m = Invoke-RestMethod -Uri ("https://raw.githubusercontent.com/{0}/{1}/{2}/package.json" -f $Owner, $Repo, $Sha) -Headers $headers -TimeoutSec 20
        if ($m -is [string]) { $m = ($m -replace '^\uFEFF', '') | ConvertFrom-Json }
        if ($m -and $m.version) { return $m }
    } catch {
        Write-Log ("raw.githubusercontent.com lookup failed for {0}/{1}@{2}: {3}" -f $Owner, $Repo, $Sha, $_.Exception.Message) 'WARN'
    }
    $apiHeaders = @{ 'User-Agent' = 'dsh-local-updater'; 'Accept' = 'application/vnd.github+json' }
    $api = Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/contents/package.json?ref={2}" -f $Owner, $Repo, $Sha) -Headers $apiHeaders -TimeoutSec 20
    $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($api.content -replace '\s', '')))
    return ($text | ConvertFrom-Json)
}

function Invoke-CompatCheck {
    param([string]$HostVersion, $Entries, $ToolPaths)
    $items = New-Object System.Collections.ArrayList
    foreach ($entry in $Entries) {
        [void]$items.Add([pscustomobject]@{ id = $entry.Id; hostVersion = $HostVersion; manifest = $entry.Manifest })
    }
    if ($items.Count -eq 0) { return @{} }
    Initialize-HelperScripts
    $semverDir = Find-SemverPath $ToolPaths.PnpmRoot
    $inputPath = Join-Path $script:WorkDir 'compat-input.json'
    $outputPath = Join-Path $script:WorkDir 'compat-output.json'
    $payload = [pscustomobject]@{ items = @($items.ToArray()) }
    Write-Utf8NoBom $inputPath (ConvertTo-Json -InputObject $payload -Depth 30 -Compress)
    $previous = $ErrorActionPreference
    $nodeOutput = $null
    $code = 1
    try {
        $ErrorActionPreference = 'Continue'
        $nodeOutput = & $ToolPaths.NodeExe $script:CompatHelper $inputPath $semverDir $outputPath 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Compatibility helper failed (exit $code): $($nodeOutput -join ' ')" }
    $parsed = Get-Content -LiteralPath $outputPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $lookup = @{}
    foreach ($row in @($parsed.results)) { $lookup[[string]$row.id] = $row }
    return $lookup
}

function Plan-PluginUpdates {
    param([string]$ProfileDir, [string]$HostVersion, $ToolPaths)
    $deps = Get-ProfileDependencies $ProfileDir
    $rows = New-Object System.Collections.ArrayList
    $entries = New-Object System.Collections.ArrayList
    foreach ($dep in $deps) {
        $installedVersion = $null
        $currentManifest = Get-InstalledPackageManifest $ProfileDir $dep.Name
        if ($currentManifest -and $currentManifest.version) { $installedVersion = [string]$currentManifest.version }
        $candidate = $null
        $candidateError = $null
        $isGit = $false
        $gitSha = $null
        $gitParts = Get-GitHubSpecParts $dep.Spec
        if ($gitParts) {
            $isGit = $true
            try {
                $gitSha = Resolve-GitHubHead $gitParts.Owner $gitParts.Repo
                if (-not $gitSha) { throw "Cannot resolve HEAD commit of $($gitParts.Owner)/$($gitParts.Repo)" }
                $manifest = Get-GitHubPackageManifest $gitParts.Owner $gitParts.Repo $gitSha
                $candidate = [pscustomobject]@{
                    Version = [string]$manifest.version
                    Spec = ('github:{0}/{1}#{2}' -f $gitParts.Owner, $gitParts.Repo, $gitSha)
                    Manifest = $manifest
                    Sha = $gitSha
                }
            } catch {
                $candidateError = $_.Exception.Message
                if ($candidateError.Length -gt 300) { $candidateError = $candidateError.Substring(0, 300) + '...' }
            }
        } elseif ($dep.Spec -match '\^(github:|git\+|https?://|file:)') {
            $candidateError = "Unsupported non-npm spec: $($dep.Spec)"
        } else {
            try { $candidate = Get-NpmLatestCandidate $dep.Name $ToolPaths $ProfileDir }
            catch { $candidateError = $_.Exception.Message }
        }

        $row = [pscustomobject]@{
            Name = $dep.Name
            Spec = $dep.Spec
            InstalledVersion = $installedVersion
            IsGit = $isGit
            TargetVersion = $installedVersion
            TargetSpec = $dep.Spec
            Action = 'current'
            Detail = ''
            Candidate = $candidate
            CandidateError = $candidateError
            CurrentCompatible = $false
            CandidateCompatible = $false
        }
        if ($candidate) {
            [void]$entries.Add([pscustomobject]@{ Id = ($dep.Name + '::candidate'); Manifest = $candidate.Manifest })
            $row.TargetVersion = $candidate.Version
            if ($installedVersion -ne $candidate.Version) { $row.Action = 'update' }
        }
        if ($currentManifest) {
            [void]$entries.Add([pscustomobject]@{ Id = ($dep.Name + '::current'); Manifest = $currentManifest })
        }
        [void]$rows.Add($row)
    }

    $compat = Invoke-CompatCheck $HostVersion $entries.ToArray() $ToolPaths
    $blocking = New-Object System.Collections.ArrayList
    foreach ($row in $rows) {
        $candKey = $row.Name + '::candidate'
        $curKey = $row.Name + '::current'
        if ($compat.ContainsKey($candKey)) { $row.CandidateCompatible = [bool]$compat[$candKey].compatible }
        if ($compat.ContainsKey($curKey)) { $row.CurrentCompatible = [bool]$compat[$curKey].compatible }
        if ($row.Candidate) {
            if ($row.CandidateCompatible) {
                $row.TargetSpec = $row.Candidate.Spec
                if ($row.IsGit) {
                    $sha = $row.Candidate.Sha
                    if ($row.Spec -notmatch ('#' + [regex]::Escape($sha) + '$')) { $row.Action = 'update' }
                }
                $row.Detail = $compat[$candKey].reason
            } else {
                $row.TargetVersion = $row.InstalledVersion
                $row.TargetSpec = $row.Spec
                $row.Action = 'keep'
                $row.Detail = 'latest rejected: ' + $compat[$candKey].reason
                if ($row.CurrentCompatible) {
                    Write-Log ("{0}: latest candidate is incompatible with DSH {1}; keeping installed version {2}" -f $row.Name, $HostVersion, $row.InstalledVersion) 'WARN'
                } else {
                    [void]$blocking.Add($row.Name)
                }
            }
        } else {
            $row.TargetVersion = $row.InstalledVersion
            $row.TargetSpec = $row.Spec
            $row.Action = 'keep'
            if ($row.CurrentCompatible) {
                $row.Detail = 'no candidate (' + $row.CandidateError + '); installed version is compatible'
                Write-Log ("{0}: cannot check latest ({1}); keeping installed version" -f $row.Name, $row.CandidateError) 'WARN'
            } else {
                $row.Detail = 'cannot verify (' + $row.CandidateError + ')'
                [void]$blocking.Add($row.Name)
            }
        }
    }
    return [pscustomobject]@{
        Rows = @($rows.ToArray())
        Updates = @($rows.ToArray() | Where-Object { $_.Action -eq 'update' })
        Blocking = @($blocking.ToArray())
    }
}

function Get-HostProcesses {
    return @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue)
}

function Stop-DshProcesses {
    $procs = @(Get-HostProcesses)
    if ($procs.Count -eq 0) { return }
    Write-Log ("Closing {0} DeepSeek Harness process(es)..." -f $procs.Count)
    foreach ($p in $procs) { try { [void]$p.CloseMainWindow() } catch { } }
    $deadline = (Get-Date).AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 500
        $left = @(Get-HostProcesses)
    } while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($left.Count -gt 0) {
        Write-Log ("Stopping {0} remaining DSH process(es)..." -f $left.Count) 'WARN'
        foreach ($p in $left) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { } }
        Start-Sleep -Seconds 1
    }
    $after = @(Get-HostProcesses)
    if ($after.Count -gt 0) { throw "Could not stop all DeepSeek Harness processes: $($after.Id -join ', ')" }
    Write-Log 'DSH Desktop closed.'
}

function New-Backup {
    param([string]$ProfileDir)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path $resolvedDshHome 'backups'
    $backupDir = Join-Path $backupRoot ('update-local-dsh-' + $stamp)
    if (-not (Test-Path -LiteralPath $backupRoot)) { New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null }
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    foreach ($name in @('package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml')) {
        $src = Join-Path $ProfileDir $name
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $backupDir $name) -Force
        }
    }
    $runtimeJson = Join-Path3 $InstallDir 'resources' 'runtime\primary-runtime\runtime.json'
    if (Test-Path -LiteralPath $runtimeJson) {
        Copy-Item -LiteralPath $runtimeJson -Destination (Join-Path $backupDir 'host-runtime.json') -Force
    }
    Write-Log "Profile backup created: $backupDir"
    return $backupDir
}

function Invoke-ProfilePnpm {
    param($ToolPaths, [string]$ProfileDir, [string[]]$PnpmArgs)
    $oldPath = $env:Path
    $oldCI = $env:CI
    $previous = $ErrorActionPreference
    $code = 1
    try {
        $env:Path = "$($ToolPaths.NodeBin);$($ToolPaths.PnpmBin);$oldPath"
        $env:CI = 'true'
        $ErrorActionPreference = 'Continue'
        Push-Location -LiteralPath $ProfileDir
        try {
            & $ToolPaths.NodeExe $ToolPaths.PnpmCjs @PnpmArgs 2>&1 | ForEach-Object { Write-Log ([string]$_) }
            $code = $LASTEXITCODE
        } finally { Pop-Location }
    } finally {
        $ErrorActionPreference = $previous
        $env:Path = $oldPath
        if ($null -eq $oldCI) { Remove-Item Env:CI -ErrorAction SilentlyContinue } else { $env:CI = $oldCI }
    }
    return $code
}

function Update-ProfileManifest {
    param([string]$ProfileDir, $Changes, $ToolPaths)
    Initialize-HelperScripts
    $manifestPath = Join-Path $ProfileDir 'package.json'
    $changesPath = Join-Path $script:WorkDir 'manifest-changes.json'
    Write-Utf8NoBom $changesPath (ConvertTo-Json -InputObject $Changes -Depth 5 -Compress)
    $previous = $ErrorActionPreference
    $output = $null
    $code = 1
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $ToolPaths.NodeExe $script:ApplyHelper $manifestPath $changesPath 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Failed to update profile manifest (exit $code): $($output -join ' ')" }
}

function Restore-Profile {
    param([string]$BackupDir, [string]$ProfileDir, $ToolPaths)
    Write-Log "Restoring profile files from $BackupDir" 'WARN'
    foreach ($name in @('package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml')) {
        $bak = Join-Path $BackupDir $name
        if (Test-Path -LiteralPath $bak) {
            Copy-Item -LiteralPath $bak -Destination (Join-Path $ProfileDir $name) -Force
        }
    }
    $installArgs = @('install', '--frozen-lockfile', '--reporter=append-only')
    if (-not (Test-Path -LiteralPath (Join-Path $BackupDir 'pnpm-lock.yaml'))) {
        $installArgs = @('install', '--no-frozen-lockfile', '--reporter=append-only')
    }
    $code = Invoke-ProfilePnpm $ToolPaths $ProfileDir $installArgs
    if ($code -ne 0) { throw "pnpm install failed while restoring the profile (exit $code)" }
    Write-Log 'Profile restored from backup.' 'WARN'
}

function Save-HostInstaller {
    param($FeedInfo)
    $downloadDir = Join-Path $script:WorkDir 'downloads'
    if (-not (Test-Path -LiteralPath $downloadDir)) { New-Item -ItemType Directory -Path $downloadDir -Force | Out-Null }
    $urlPath = ([Uri]$FeedInfo.Url).AbsolutePath
    $fileName = [IO.Path]::GetFileName($urlPath)
    if ([string]::IsNullOrWhiteSpace($fileName)) { $fileName = "deepseek-harness-$($FeedInfo.Version)-win-x64.exe" }
    $dest = Join-Path $downloadDir $fileName
    try {
        $expectedHex = ([BitConverter]::ToString([Convert]::FromBase64String($FeedInfo.Sha512)) -replace '-', '').ToLowerInvariant()
    } catch { throw "Invalid sha512 in update feed: $($FeedInfo.Sha512)" }

    $needDownload = $true
    if (Test-Path -LiteralPath $dest) {
        $existingHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA512).Hash.ToLowerInvariant()
        if ($existingHash -eq $expectedHex) {
            $needDownload = $false
            Write-Log "Using cached, verified installer: $dest"
        } else {
            Write-Log "Cached installer failed hash verification; downloading again: $dest" 'WARN'
        }
    }
    if ($needDownload) {
        Write-Log "Downloading DSH $($FeedInfo.Version): $($FeedInfo.Url)"
        $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
        if ($curl) {
            $previous = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $curl.Source -fL --retry 3 --retry-delay 5 --connect-timeout 30 --silent --show-error -o $dest $FeedInfo.Url
                $code = $LASTEXITCODE
            } finally { $ErrorActionPreference = $previous }
            if ($code -ne 0) { throw "curl failed with exit code $code" }
        } else {
            Invoke-WebRequest -UseBasicParsing -Uri $FeedInfo.Url -OutFile $dest -TimeoutSec 1800
        }
        $actualHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA512).Hash.ToLowerInvariant()
        if ($actualHash -ne $expectedHex) {
            throw "SHA512 verification failed for $dest (expected $expectedHex, got $actualHash)"
        }
        Write-Log 'Installer SHA512 verified.'
    }
    if ($FeedInfo.Size -gt 0) {
        $actualSize = (Get-Item -LiteralPath $dest).Length
        if ($actualSize -ne $FeedInfo.Size) {
            Write-Log ("Installer size differs from feed (feed={0}, actual={1})" -f $FeedInfo.Size, $actualSize) 'WARN'
        }
    }
    return $dest
}

function Install-DshHost {
    param([string]$InstallerPath, [string]$TargetVersion)
    Write-Log "Installing DSH $TargetVersion (silent)..."
    $proc = Start-Process -FilePath $InstallerPath -ArgumentList '/S', '--updated' -PassThru -Wait
    if ($proc.ExitCode -ne 0) { throw "Installer exited with code $($proc.ExitCode)" }
    Start-Sleep -Seconds 2
    $afterVersion = Get-CurrentHostVersion
    if ($afterVersion -ne $TargetVersion) {
        throw "DSH host version after install is $afterVersion, expected $TargetVersion"
    }
    Write-Log "DSH host updated to $afterVersion."
}

function Start-DshHost {
    $exe = Join-Path $InstallDir 'DeepSeek Harness.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Write-Log "DSH executable not found: $exe" 'WARN'; return }
    Start-Process -FilePath $exe | Out-Null
    Write-Log 'DSH Desktop started.'
}

function Show-Plan {
    param($HostCurrent, $HostTarget, [bool]$HostUpdate, $PluginPlan, [bool]$HostSkipped, [bool]$PluginsSkipped, [string]$TargetHostVersion)
    Write-Log ("DSH host: installed {0}, feed {1}, target {2}, update={3}" -f $HostCurrent, $HostTarget, $TargetHostVersion, $HostUpdate)
    if ($HostSkipped) { Write-Log 'Host update skipped (-SkipHost).' }
    if ($PluginsSkipped) {
        Write-Log 'Plugin update skipped (-SkipPlugins).'
        return
    }
    if (-not $PluginPlan) { return }
    Write-Log ("Plugins checked against DSH {0}:" -f $TargetHostVersion)
    foreach ($row in $PluginPlan.Rows) {
        $installedText = if ($null -ne $row.InstalledVersion) { $row.InstalledVersion } else { 'not installed' }
        Write-Log ("  {0} | installed={1} | target={2} | action={3} | {4}" -f $row.Name, $installedText, $row.TargetVersion, $row.Action, $row.Detail)
    }
    if ($PluginPlan.Updates.Count -gt 0) {
        Write-Log ("Plugin updates planned: {0}" -f (($PluginPlan.Updates | ForEach-Object { $_.Name + ' -> ' + $_.TargetVersion }) -join ', '))
    } else {
        Write-Log 'No plugin updates planned.'
    }
    if ($PluginPlan.Blocking.Count -gt 0) {
        Write-Log ("Plugins with no compatible version for DSH {0}: {1}" -f $TargetHostVersion, ($PluginPlan.Blocking -join ', ')) 'WARN'
    }
}

try {
    $resolvedDshHome = [IO.Path]::GetFullPath($DshHome)
    $profileDir = Join-Path (Join-Path $resolvedDshHome 'profiles') $ProfileName
    Initialize-Log
    Write-Log ("Started: profile={0}, profileDir={1}, installDir={2}" -f $ProfileName, $profileDir, $InstallDir)

    $currentHostVersion = Get-CurrentHostVersion
    $feed = $null
    $feedError = $null
    try { $feed = Get-FeedInfo } catch {
        $feedError = $_.Exception.Message
        if ($Status -or $DryRun) { Write-Log "Cannot read update feed: $feedError" 'WARN' }
        else { throw }
    }

    $toolPaths = Get-BundledToolPaths
    $feedVersion = 'unavailable'
    if ($feed) { $feedVersion = $feed.Version }
    $hostUpdate = $false
    $targetHostVersion = $currentHostVersion
    $targetRelease = $null

    if ($HostVersion) {
        if ($feed -and $feed.Version -eq $HostVersion) {
            $targetRelease = $feed
        } else {
            $targetRelease = Get-KnownHostRelease $HostVersion
        }
        if (-not $targetRelease) {
            throw ("Unknown or unsupported -HostVersion '{0}'. Known explicit versions: 0.3.0-rc.5, 0.3.0-rc.4, 0.3.0-rc.2; omit -HostVersion to use the update feed." -f $HostVersion)
        }
    } elseif ($feed) {
        $targetRelease = $feed
    }

    if ($HostVersion -and $targetRelease) {
        $targetHostVersion = $targetRelease.Version
    }
    if ($targetRelease -and -not $SkipHost -and (Compare-SemVer $targetRelease.Version $currentHostVersion) -gt 0) {
        $hostUpdate = $true
        $targetHostVersion = $targetRelease.Version
    }

    $pluginPlan = $null
    if (-not $SkipPlugins) {
        $pluginPlan = Plan-PluginUpdates -ProfileDir $profileDir -HostVersion $targetHostVersion -ToolPaths $toolPaths
    }

    if ($hostUpdate -and -not $HostVersion -and $pluginPlan -and $pluginPlan.Blocking.Count -gt 0) {
        $blockedTarget = $targetHostVersion
        Write-Log ("DSH {0} is blocked by plugins without a compatible version: {1}. Looking for a compatible older host release." -f $blockedTarget, ($pluginPlan.Blocking -join ', ')) 'WARN'
        $chosen = $false
        foreach ($knownVersion in @('0.3.0-rc.5', '0.3.0-rc.4', '0.3.0-rc.2')) {
            if ((Compare-SemVer $knownVersion $currentHostVersion) -le 0) { continue }
            if ((Compare-SemVer $knownVersion $blockedTarget) -ge 0) { continue }
            $candidateRelease = Get-KnownHostRelease $knownVersion
            if (-not $candidateRelease) { continue }
            $candidatePlan = Plan-PluginUpdates -ProfileDir $profileDir -HostVersion $candidateRelease.Version -ToolPaths $toolPaths
            if ($candidatePlan.Blocking.Count -eq 0) {
                Write-Log ("Using DSH {0} instead: every plugin has a compatible version." -f $candidateRelease.Version) 'WARN'
                $targetRelease = $candidateRelease
                $targetHostVersion = $candidateRelease.Version
                $pluginPlan = $candidatePlan
                $chosen = $true
                break
            }
            Write-Log ("DSH {0} is also blocked by: {1}" -f $candidateRelease.Version, ($candidatePlan.Blocking -join ', ')) 'WARN'
        }
        if (-not $chosen) {
            Write-Log ("No known compatible newer host release is available; staying on DSH {0} and planning plugins for it." -f $currentHostVersion) 'WARN'
            $targetRelease = $null
            $hostUpdate = $false
            $targetHostVersion = $currentHostVersion
            $pluginPlan = Plan-PluginUpdates -ProfileDir $profileDir -HostVersion $targetHostVersion -ToolPaths $toolPaths
        }
    }

    Show-Plan -HostCurrent $currentHostVersion -HostTarget $feedVersion -HostUpdate $hostUpdate -PluginPlan $pluginPlan -HostSkipped ([bool]$SkipHost) -PluginsSkipped ([bool]$SkipPlugins) -TargetHostVersion $targetHostVersion

    $hasPlanChanges = $hostUpdate -or ($pluginPlan -and $pluginPlan.Updates.Count -gt 0)
    if ($Status -or $DryRun) {
        if ($DryRun -and $hasPlanChanges) {
            Write-Log 'Dry run: no files, processes, or packages were changed.'
        }
        return
    }
    if (-not $hasPlanChanges) {
        Write-Log 'Everything is up to date.'
        return
    }
    if ($hostUpdate -and $pluginPlan -and $pluginPlan.Blocking.Count -gt 0) {
        throw ("Host update aborted: no compatible plugin version for DSH {0}: {1}" -f $targetHostVersion, ($pluginPlan.Blocking -join ', '))
    }
    if ($hostUpdate -and $SkipPlugins) {
        Write-Log 'Warning: plugins were not checked for compatibility with the new host because -SkipPlugins was used.' 'WARN'
    }

    if (-not $Yes) {
        $answer = Read-Host 'This closes DSH, updates profile plugins, and may update the DSH host. Continue? [y/N]'
        if ($answer -notmatch '^(?i:y|yes)$') {
            Write-Log 'Cancelled by user.'
            return
        }
    }

    $installerPath = $null
    if ($hostUpdate) {
        $installerPath = Save-HostInstaller $targetRelease
    }

    if ($NoCloseDsh) {
        Write-Log 'Skipping DSH process shutdown (-NoCloseDsh); the target profile must not be in use.' 'WARN'
    } else {
        Stop-DshProcesses
    }
    $backupDir = New-Backup -ProfileDir $profileDir
    $planText = ("host {0} -> {1}; plugins: {2}" -f $currentHostVersion, $targetHostVersion, (($pluginPlan.Updates | ForEach-Object { $_.Name + ' ' + $_.InstalledVersion + ' -> ' + $_.TargetVersion }) -join ', '))
    Write-Utf8NoBom (Join-Path $backupDir 'plan.txt') $planText

    $profileChanged = $false
    $changed = $false
    try {
        if ($pluginPlan -and $pluginPlan.Updates.Count -gt 0) {
            $changes = @{}
            foreach ($row in $pluginPlan.Updates) { $changes[$row.Name] = $row.TargetSpec }
            Update-ProfileManifest -ProfileDir $profileDir -Changes $changes -ToolPaths $toolPaths
            $profileChanged = $true
            Write-Log 'Running pnpm install in the profile...'
            $installCode = Invoke-ProfilePnpm $toolPaths $profileDir @('install', '--no-frozen-lockfile', '--reporter=append-only')
            if ($installCode -ne 0) { throw "pnpm install failed with exit code $installCode" }
            foreach ($row in $pluginPlan.Updates) {
                $after = Get-InstalledPackageManifest $profileDir $row.Name
                $actual = if ($after) { [string]$after.version } else { '' }
                if ($actual -ne $row.TargetVersion) {
                    throw ("Installed version mismatch for {0}: got '{1}', expected '{2}'" -f $row.Name, $actual, $row.TargetVersion)
                }
            }
            Write-Log 'Plugin updates installed and verified.'
            $changed = $true
        }

        if ($hostUpdate) {
            Install-DshHost -InstallerPath $installerPath -TargetVersion $targetRelease.Version
            $changed = $true
        }
    } catch {
        $failure = $_
        if ($profileChanged) {
            Write-Log ("Update failed: {0}" -f $failure.Exception.Message) 'ERROR'
            try {
                Restore-Profile -BackupDir $backupDir -ProfileDir $profileDir -ToolPaths $toolPaths
            } catch {
                Write-Log ("Profile rollback failed: {0}" -f $_.Exception.Message) 'ERROR'
                Write-Log ("Backup retained for manual recovery: {0}" -f $backupDir) 'ERROR'
            }
        }
        throw $failure
    }

    if ($changed -and -not $NoLaunch -and -not $NoCloseDsh) { Start-DshHost }
    Write-Log 'Done.'
} catch {
    Write-Log ("ERROR: {0}" -f $_.Exception.Message) 'ERROR'
    exit 1
}
