<#
.SYNOPSIS
    Install or update a tool from its GitHub release (Windows).

.DESCRIPTION
    Selects the archive for x86_64-pc-windows-msvc from a GitHub release,
    verifies it against the SHA-256 digest GitHub reports for the asset (or
    the release's SHA256SUMS), and installs it per user, without admin rights:

      CLI tool     ~\.local\bin\<binary>.exe
      App          %LOCALAPPDATA%\Programs\<binary>\ plus a Start-menu shortcut

    The kind is taken from -App or -Cli, otherwise from an existing
    installation, otherwise from the install-tool.json in the release archive;
    without any of these the tool is installed as a CLI tool. -App or -Cli
    against an existing installation of the other kind moves the tool: the
    new kind is installed and the old installation removed.

    A running executable is renamed out of the way, so updates never need to
    stop a process first. Each installation writes a receipt, which -All and
    -List use. Receipts are shared with install-tool.sh.

    Environment: GH_TOKEN or GITHUB_TOKEN for private repositories (otherwise
    the token stored by Git's credential helper for github.com is used if
    there is one); INSTALL_TOOL_BIN_DIR and INSTALL_TOOL_APP_DIR override the
    install directories.

.PARAMETER Repo
    GitHub repository, e.g. MathiasCodes/repmon-rust.

.PARAMETER Version
    Release version, e.g. 1.2.0 or v1.2.0. Default: latest release.

.PARAMETER App
    Install with the app layout, overriding the kind found otherwise.

.PARAMETER Cli
    Install as a CLI tool, overriding the kind found otherwise.

.PARAMETER Restart
    Restart the tool afterwards if it was running.

.PARAMETER FromFile
    Install a locally built executable instead of a release.

.PARAMETER Name
    Binary name, if it cannot be derived from the asset or file name.

.PARAMETER All
    Update every tool that has a receipt.

.PARAMETER List
    List installed tools.

.PARAMETER Force
    Reinstall even if the version is already installed.

.PARAMETER DryRun
    Download and verify, but change nothing.

.PARAMETER Help
    Show this help.

.EXAMPLE
    pwsh install-tool.ps1 MathiasCodes/repmon-rust

.EXAMPLE
    pwsh install-tool.ps1 MathiasCodes/vpn-watch -Restart

.EXAMPLE
    pwsh install-tool.ps1 -FromFile target\docker-windows\release\vpn-watch.exe

.EXAMPLE
    pwsh install-tool.ps1 MathiasCodes/repmon-rust -Cli

.EXAMPLE
    pwsh install-tool.ps1 -All

.NOTES
    Version: 1.1.1
    Author:  Mathias Koch
    Date:    2026-12-21
#>
[CmdletBinding(DefaultParameterSetName = 'Release')]
param(
    [Parameter(ParameterSetName = 'Release', Position = 0, Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')]
    [string]$Repo,

    [Parameter(ParameterSetName = 'Release', Position = 1)]
    [string]$Version = '',

    [Parameter(ParameterSetName = 'File', Mandatory = $true)]
    [string]$FromFile,

    [Parameter(ParameterSetName = 'All', Mandatory = $true)]
    [switch]$All,

    [Parameter(ParameterSetName = 'List', Mandatory = $true)]
    [switch]$List,

    [Parameter(ParameterSetName = 'Help', Mandatory = $true)]
    [switch]$Help,

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'File')]
    [switch]$App,

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'File')]
    [switch]$Cli,

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'File')]
    [switch]$Restart,

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'File')]
    [string]$Name = '',

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'All')]
    [switch]$Force,

    [Parameter(ParameterSetName = 'Release')]
    [Parameter(ParameterSetName = 'File')]
    [Parameter(ParameterSetName = 'All')]
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$ApiUrl = 'https://api.github.com'
$Target = 'x86_64-pc-windows-msvc'

if ($Help) {
    Get-Help -Detailed $PSCommandPath
    exit 0
}
if (-not $IsWindows) {
    Write-Error 'install-tool.ps1 supports Windows only; use install-tool.sh on Linux.' -ErrorAction Continue
    exit 1
}
if ($App -and $Cli) {
    Write-Error '-App and -Cli exclude each other.' -ErrorAction Continue
    exit 2
}
$RequestedKind = if ($App) { 'app' } elseif ($Cli) { 'cli' } else { '' }

$BinDir = if ($env:INSTALL_TOOL_BIN_DIR) { $env:INSTALL_TOOL_BIN_DIR } else { Join-Path $HOME '.local\bin' }
$AppRoot = if ($env:INSTALL_TOOL_APP_DIR) { $env:INSTALL_TOOL_APP_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs' }

function Write-Info([string]$Message) { Write-Host "• $Message" }
function Write-Success([string]$Message) { Write-Host "✓ $Message" -ForegroundColor Green }

# Return the GitHub token, or $null: environment first, then Git's
# credential helper without any interactive prompt.
function Get-GitHubToken {
    $token = if ($env:GH_TOKEN) { $env:GH_TOKEN } elseif ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { $null }
    if (-not $token -and (Get-Command git -ErrorAction SilentlyContinue)) {
        $env:GIT_TERMINAL_PROMPT = '0'
        $env:GCM_INTERACTIVE = 'never'
        try {
            $answer = "protocol=https`nhost=github.com`n`n" | git credential fill 2>$null
            $line = $answer | Where-Object { $_ -like 'password=*' } | Select-Object -First 1
            if ($line) { $token = $line.Substring('password='.Length) }
        } catch {
            $token = $null
        }
    }
    return $token
}

function Get-Headers([string]$Accept) {
    $headers = @{ Accept = $Accept; 'X-GitHub-Api-Version' = '2022-11-28' }
    if ($script:Token) { $headers.Authorization = "Bearer $script:Token" }
    return $headers
}

function Get-ReceiptPath([string]$ToolName, [string]$Kind) {
    if ($Kind -eq 'app') { return Join-Path $AppRoot "$ToolName\.$ToolName.install.json" }
    return Join-Path $BinDir ".$ToolName.install.json"
}

function Write-Receipt([string]$ToolName, [string]$Kind, [string]$ToolRepo, [string]$ToolVersion) {
    $receipt = [ordered]@{
        name      = $ToolName
        kind      = $Kind
        repo      = $ToolRepo
        version   = $ToolVersion
        installed = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    $receipt | ConvertTo-Json | Set-Content -Path (Get-ReceiptPath $ToolName $Kind) -Encoding utf8NoBOM
}

function Get-Receipts {
    $dirs = @($BinDir) + @(Get-ChildItem -Path $AppRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)
    foreach ($dir in $dirs) {
        Get-ChildItem -Path $dir -Filter '.*.install.json' -File -Force -ErrorAction SilentlyContinue |
            ForEach-Object { Get-Content -Raw $_.FullName | ConvertFrom-Json | Add-Member -NotePropertyName dir -NotePropertyValue $dir -PassThru }
    }
}

# Return the receipts of a tool, at most one per kind.
function Get-ToolReceipts([string]$ToolName) {
    foreach ($kind in 'cli', 'app') {
        $path = Get-ReceiptPath $ToolName $kind
        if (Test-Path -LiteralPath $path) { Get-Content -Raw $path | ConvertFrom-Json }
    }
}

# Decide the kind before anything is downloaded: the requested kind wins,
# otherwise the kind the tool is installed as. Install is empty when the
# release manifest decides; Remove is the other installation to remove.
function Get-KindPlan([string]$ToolName, [string]$Requested) {
    $installed = @(Get-ToolReceipts $ToolName | ForEach-Object kind)
    if (-not $Requested) {
        if ($installed.Count -gt 1) { throw "$ToolName is installed as both app and cli; use -App or -Cli to keep one" }
        return @{ Install = $(if ($installed.Count -eq 1) { $installed[0] } else { '' }); Remove = '' }
    }
    $other = @($installed | Where-Object { $_ -ne $Requested })
    return @{ Install = $Requested; Remove = $(if ($other.Count -gt 0) { $other[0] } else { '' }) }
}

# Return the kind a release archive declares in install-tool.json, or ''.
function Get-ManifestKind([string]$Payload) {
    $manifest = Join-Path $Payload 'install-tool.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return '' }
    $json = Get-Content -Raw $manifest | ConvertFrom-Json
    $kind = if ($json.PSObject.Properties['kind']) { $json.kind } else { '' }
    if ($kind -notin 'cli', 'app') { throw "Invalid kind in install-tool.json: '$kind'" }
    return $kind
}

function Get-ShortcutPath([string]$ToolName) {
    return Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\$ToolName.lnk"
}

# Remove a tool's installation of the given kind after it was installed as
# the other kind.
function Remove-Installation([string]$ToolName, [string]$Kind) {
    $path = if ($Kind -eq 'app') { Join-Path $AppRoot $ToolName } else { Join-Path $BinDir "$ToolName.exe" }
    if ($DryRun) {
        Write-Info "Would remove the $Kind installation in $path"
        return
    }
    Remove-Item -LiteralPath (Get-ReceiptPath $ToolName $Kind) -Force -ErrorAction SilentlyContinue
    if ($Kind -eq 'app') { Remove-Item -LiteralPath (Get-ShortcutPath $ToolName) -Force -ErrorAction SilentlyContinue }
    try {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop }
        Write-Success "Removed the $Kind installation in $path"
    } catch {
        Write-Warning "Could not remove $path completely; delete it once $ToolName has stopped"
    }
}

# Replace a file without writing through it: stage beside the destination,
# rename a (possibly running) executable out of the way, then move.
function Install-File([string]$Source, [string]$Destination) {
    $dir = Split-Path -Parent $Destination
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    # Leftovers of earlier updates; still locked ones stay until next time.
    Get-ChildItem -Path $dir -Filter "$(Split-Path -Leaf $Destination).old-*" -File -ErrorAction SilentlyContinue |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

    $staged = "$Destination.new-$PID"
    Copy-Item -LiteralPath $Source -Destination $staged -Force
    try {
        if (Test-Path -LiteralPath $Destination) {
            Move-Item -LiteralPath $Destination -Destination "$Destination.old-$PID" -Force
        }
        Move-Item -LiteralPath $staged -Destination $Destination -Force
        # Succeeds unless the old executable is still running.
        Remove-Item -LiteralPath "$Destination.old-$PID" -Force -ErrorAction SilentlyContinue
    } catch {
        Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
        throw "Could not replace ${Destination}: $_"
    }
    Write-Verbose "Installed: $Destination"
}

function New-StartMenuShortcut([string]$ToolName, [string]$Executable) {
    $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Get-ShortcutPath $ToolName))
    $shortcut.TargetPath = $Executable
    $shortcut.WorkingDirectory = Split-Path -Parent $Executable
    $shortcut.Save()
}

function Restart-Tool([string]$ToolName, [string]$Executable) {
    Write-Info "Restarting $ToolName..."
    Get-Process -Name $ToolName -ErrorAction SilentlyContinue | Stop-Process -Force
    foreach ($i in 1..10) {
        if (-not (Get-Process -Name $ToolName -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }
    if (Get-Process -Name $ToolName -ErrorAction SilentlyContinue) { throw "$ToolName is still running" }
    Start-Process -FilePath $Executable -WorkingDirectory (Split-Path -Parent $Executable)
    Write-Success "Started $ToolName"
}

function Get-ExecutablePath([string]$ToolName, [string]$Kind) {
    if ($Kind -eq 'app') { Join-Path $AppRoot "$ToolName\$ToolName.exe" } else { Join-Path $BinDir "$ToolName.exe" }
}

# Install a payload directory with the executable at its root.
function Install-Payload([string]$Payload, [string]$ToolName, [string]$ToolRepo, [string]$ToolVersion, [string]$Kind) {
    if (-not (Test-Path -LiteralPath (Join-Path $Payload "$ToolName.exe"))) {
        throw "$ToolName.exe not found in the package"
    }
    $exe = Get-ExecutablePath $ToolName $Kind
    if ($DryRun) {
        Write-Info "Would install $ToolName $ToolVersion ($Kind) to $(Split-Path -Parent $exe)"
        return
    }

    $wasRunning = [bool](Get-Process -Name $ToolName -ErrorAction SilentlyContinue)
    if ($Kind -eq 'app') {
        $root = (Resolve-Path -LiteralPath $Payload).Path
        Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object FullName -NE (Join-Path $root 'install-tool.json') | ForEach-Object {
            Install-File $_.FullName (Join-Path $AppRoot (Join-Path $ToolName $_.FullName.Substring($root.Length + 1)))
        }
        New-StartMenuShortcut $ToolName $exe
    } else {
        Install-File (Join-Path $Payload "$ToolName.exe") $exe
    }
    Write-Receipt $ToolName $Kind $ToolRepo $ToolVersion
    Write-Success "Installed $ToolName $ToolVersion to $(Split-Path -Parent $exe)"

    if ($wasRunning) {
        if ($Restart) {
            Restart-Tool $ToolName $exe
        } else {
            Write-Warning "$ToolName is still running the previous version; restart it to use $ToolVersion"
        }
    }
}

function Get-ExpectedSha256($Release, $Asset, [string]$ToolRepo) {
    if ($Asset.PSObject.Properties['digest'] -and $Asset.digest -like 'sha256:*') {
        return $Asset.digest.Substring('sha256:'.Length)
    }
    $sums = $Release.assets | Where-Object name -EQ 'SHA256SUMS' | Select-Object -First 1
    if (-not $sums) { throw "No checksum available for $($Asset.name) (no digest, no SHA256SUMS)" }
    $content = Invoke-RestMethod -Uri "$ApiUrl/repos/$ToolRepo/releases/assets/$($sums.id)" -Headers (Get-Headers 'application/octet-stream')
    if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
    foreach ($line in ($content -split "`n")) {
        $parts = $line.Trim() -split '\s+', 2
        if ($parts.Count -eq 2 -and $parts[1].TrimStart('*') -eq $Asset.name) { return $parts[0] }
    }
    throw "$($Asset.name) is not listed in SHA256SUMS"
}

function Install-Release([string]$ToolRepo, [string]$ToolVersion, [string]$ToolName, [string]$Requested, [string]$WorkDir) {
    $url = if ($ToolVersion) { "$ApiUrl/repos/$ToolRepo/releases/tags/v$($ToolVersion.TrimStart('v'))" } else { "$ApiUrl/repos/$ToolRepo/releases/latest" }
    Write-Verbose "Fetching $url"
    try {
        $release = Invoke-RestMethod -Uri $url -Headers (Get-Headers 'application/vnd.github+json')
    } catch {
        throw "Release not found: $ToolRepo $(if ($ToolVersion) { $ToolVersion } else { 'latest' }) (private repositories need a token)"
    }
    $tag = $release.tag_name
    $releaseVersion = $tag.TrimStart('v')

    $assets = @($release.assets | Where-Object { $_.name.EndsWith("-$Target.zip") })
    if ($assets.Count -eq 0) {
        # winstow's established asset name, kept for its WinGet manifests.
        $assets = @($release.assets | Where-Object { $_.name.EndsWith('-windows-x64.zip') })
    }
    if ($assets.Count -eq 0) { throw "Release $tag of $ToolRepo has no package for $Target" }
    if ($assets.Count -gt 1) { throw "Release $tag of $ToolRepo has several packages for $Target" }
    $asset = $assets[0]

    if (-not $ToolName) {
        $ToolName = $asset.name -replace "-v?$([regex]::Escape($releaseVersion))-.*$", ''
        if ($ToolName -eq $asset.name -or -not $ToolName) { throw "Cannot derive the binary name from $($asset.name); use -Name" }
    }

    $plan = Get-KindPlan $ToolName $Requested
    $receipt = Get-ReceiptPath $ToolName $plan.Install
    $installed = if ($plan.Install -and -not $plan.Remove -and (Test-Path -LiteralPath $receipt)) {
        Get-Content -Raw $receipt | ConvertFrom-Json
    }
    # -ne compares case-insensitively, like GitHub repository names.
    if ($installed -and $installed.repo -and $installed.repo -ne $ToolRepo) {
        Write-Info "Moving $ToolName from $($installed.repo) to $ToolRepo"
    } elseif (-not $Force -and $installed -and $installed.version -eq $releaseVersion) {
        Write-Success "$ToolName $releaseVersion is already installed"
        # A running instance may still be an earlier version that an update
        # without -Restart moved aside.
        if ($Restart -and -not $DryRun -and (Get-Process -Name $ToolName -ErrorAction SilentlyContinue)) {
            Restart-Tool $ToolName (Get-ExecutablePath $ToolName $plan.Install)
        }
        return
    }

    Write-Info "Downloading $($asset.name) ($tag)..."
    $expected = Get-ExpectedSha256 $release $asset $ToolRepo
    $archive = Join-Path $WorkDir $asset.name
    Invoke-WebRequest -Uri "$ApiUrl/repos/$ToolRepo/releases/assets/$($asset.id)" -Headers (Get-Headers 'application/octet-stream') -OutFile $archive
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive).Hash
    if ($actual -ne $expected.ToUpperInvariant()) { throw "Checksum mismatch for $($asset.name)" }
    Write-Success 'Checksum verified'

    $payload = Join-Path $WorkDir 'payload'
    Expand-Archive -LiteralPath $archive -DestinationPath $payload -Force
    $declared = Get-ManifestKind $payload
    $kind = $plan.Install
    if (-not $kind) {
        $kind = if ($declared) { $declared } else { 'cli' }
    } elseif (-not $Requested -and $declared -and $declared -ne $kind) {
        Write-Warning "$ToolName is installed as $kind, but the release declares $declared; use $(@{ app = '-App'; cli = '-Cli' }[$declared]) to move it"
    }
    Install-Kind $payload $ToolName $ToolRepo $releaseVersion $kind $plan.Remove
}

# Install the payload as the given kind and remove the installation of the
# other kind, if there is one.
function Install-Kind([string]$Payload, [string]$ToolName, [string]$ToolRepo, [string]$ToolVersion, [string]$Kind, [string]$RemoveKind) {
    if ($RemoveKind) { Write-Info "Moving $ToolName from $RemoveKind to $Kind" }
    Install-Payload $Payload $ToolName $ToolRepo $ToolVersion $Kind
    if ($RemoveKind) { Remove-Installation $ToolName $RemoveKind }
}

$workDir = Join-Path ([IO.Path]::GetTempPath()) "install-tool-$PID"
try {
    switch ($PSCmdlet.ParameterSetName) {
        'List' {
            $receipts = @(Get-Receipts)
            if ($receipts.Count -eq 0) { Write-Info 'No tools installed with install-tool' }
            $receipts | Format-Table name, version, kind, repo, dir -AutoSize
        }
        'Release' {
            New-Item -ItemType Directory -Force -Path $workDir | Out-Null
            $script:Token = Get-GitHubToken
            Install-Release $Repo $Version $Name $RequestedKind $workDir
        }
        'File' {
            New-Item -ItemType Directory -Force -Path (Join-Path $workDir 'payload') | Out-Null
            $file = (Resolve-Path -LiteralPath $FromFile).Path
            $toolName = if ($Name) { $Name } else { [IO.Path]::GetFileNameWithoutExtension($file) }
            $plan = Get-KindPlan $toolName $RequestedKind
            $kind = if ($plan.Install) { $plan.Install } else { 'cli' }
            $known = @(Get-ToolReceipts $toolName | ForEach-Object repo | Where-Object { $_ })
            $toolRepo = if ($known.Count -gt 0) { $known[0] } else { '' }
            Copy-Item -LiteralPath $file -Destination (Join-Path $workDir "payload\$toolName.exe")
            Install-Kind (Join-Path $workDir 'payload') $toolName $toolRepo 'local' $kind $plan.Remove
        }
        'All' {
            $script:Token = Get-GitHubToken
            $failed = 0
            # A tool installed as both kinds has two receipts; Install-Release
            # reports that once.
            foreach ($receipt in @(Get-Receipts | Sort-Object name -Unique)) {
                if (-not $receipt.repo) {
                    Write-Warning "Skipping $($receipt.name): installed from a file without a known repository"
                    continue
                }
                $toolDir = Join-Path $workDir $receipt.name
                New-Item -ItemType Directory -Force -Path $toolDir | Out-Null
                try {
                    Install-Release $receipt.repo '' $receipt.name '' $toolDir
                } catch {
                    Write-Warning "$($receipt.name): $_"
                    $failed++
                }
            }
            if ($failed -gt 0) { throw "$failed tool(s) could not be updated" }
        }
    }
    if ($DryRun) { Write-Info 'Dry run: nothing was changed' }
} catch {
    Write-Error "$_" -ErrorAction Continue
    exit 1
} finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
