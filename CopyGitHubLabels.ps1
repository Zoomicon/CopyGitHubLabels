#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Copy GitHub label definitions (name, color, description) from one repo to another using gh CLI.
  Cross-platform: PowerShell 7+ on Windows/macOS/Linux (Windows PowerShell is supported but 7+ recommended).

.DESCRIPTION
  - Copies label definitions only (not label assignments on issues/PRs).
  - PATCH first (update); if 404 Not Found, POST (create).
  - Interactive prompts for missing params when defaults are empty.
  - Requires: gh (GitHub CLI) installed and authenticated.

USAGE
  # Interactive prompts if defaults are not set
  ./CopyGitHubLabels.ps1       # Unix/macOS (ensure executable: chmod +x CopyGitHubLabels.ps1)
  .\CopyGitHubLabels.ps1       # Windows

  # Provide parameters explicitly
  ./CopyGitHubLabels.ps1 -SrcOwner myorg -SrcRepo src -DstOwner myorg -DstRepo dst

  # Dry run and verbose
  ./CopyGitHubLabels.ps1 -DryRun -VerboseLogging
#>

param(
    [string]$SrcOwner = "",
    [string]$SrcRepo  = "",
    [string]$DstOwner = "",
    [string]$DstRepo  = "",
    [switch]$DryRun,
    [switch]$VerboseLogging
)

# -------------------------
# Editable defaults
# If left "", you will be prompted if not provided on the command line.
# -------------------------
$DEFAULT_SRC_OWNER = ""          # e.g. "zoomicon"
$DEFAULT_SRC_REPO  = ""          # e.g. "READCOM_App"
$DEFAULT_DST_OWNER = ""          # e.g. "zoomicon"
$DEFAULT_DST_REPO  = ""          # e.g. "READCOM.Core.Delphi"
# -------------------------

function Show-Usage {
    Write-Host ""
    Write-Host "Usage:"
    Write-Host "  CopyGitHubLabels.ps1 -SrcOwner OWNER -SrcRepo SRC -DstOwner OWNER -DstRepo DST [-DryRun] [-VerboseLogging]"
    Write-Host ""
    Write-Host "If DEFAULT_* values are set above, they will be used when the corresponding parameter is omitted."
    Write-Host ""
}

# Apply defaults from constants when parameters are empty
if ([string]::IsNullOrEmpty($SrcOwner) -and -not [string]::IsNullOrEmpty($DEFAULT_SRC_OWNER)) { $SrcOwner = $DEFAULT_SRC_OWNER }
if ([string]::IsNullOrEmpty($SrcRepo)  -and -not [string]::IsNullOrEmpty($DEFAULT_SRC_REPO))  { $SrcRepo  = $DEFAULT_SRC_REPO  }
if ([string]::IsNullOrEmpty($DstOwner) -and -not [string]::IsNullOrEmpty($DEFAULT_DST_OWNER)) { $DstOwner = $DEFAULT_DST_OWNER }
if ([string]::IsNullOrEmpty($DstRepo)  -and -not [string]::IsNullOrEmpty($DEFAULT_DST_REPO))  { $DstRepo  = $DEFAULT_DST_REPO  }

# Prompt for missing values (interactive only)
function Prompt-NonEmpty([string]$Prompt) {
    while ($true) {
        $val = Read-Host $Prompt
        if ($null -ne $val -and $val.Trim().Length -gt 0) { return $val.Trim() }
        Write-Host "Value cannot be empty. Please try again." -ForegroundColor Yellow
    }
}

# Detect non-interactive (e.g., CI)
$IsInteractive = $Host.UI.RawUI -ne $null -and $Host.Name -ne 'ServerRemoteHost'

# Prompt only if interactive and missing
if ([string]::IsNullOrEmpty($SrcOwner) -and $IsInteractive) { $SrcOwner = Prompt-NonEmpty "Enter SrcOwner (owner of source repo)" }
if ([string]::IsNullOrEmpty($SrcRepo)  -and $IsInteractive) { $SrcRepo  = Prompt-NonEmpty "Enter SrcRepo (name of source repo)" }
if ([string]::IsNullOrEmpty($DstOwner) -and $IsInteractive) { $DstOwner = Prompt-NonEmpty "Enter DstOwner (owner of destination repo)" }
if ([string]::IsNullOrEmpty($DstRepo)  -and $IsInteractive) { $DstRepo  = Prompt-NonEmpty "Enter DstRepo (name of destination repo)" }

# Final required check (for non-interactive runs)
$missing = @()
if ([string]::IsNullOrEmpty($SrcOwner)) { $missing += "SrcOwner" }
if ([string]::IsNullOrEmpty($SrcRepo))  { $missing += "SrcRepo" }
if ([string]::IsNullOrEmpty($DstOwner)) { $missing += "DstOwner" }
if ([string]::IsNullOrEmpty($DstRepo))  { $missing += "DstRepo" }
if ($missing.Count -gt 0) {
    Write-Error "Missing required parameters: $($missing -join ', ')"
    Show-Usage
    exit 2
}

$ErrorActionPreference = 'Stop'

function Invoke-Gh {
    param([Parameter(Mandatory = $true)][string[]]$Args)
    $oldEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & gh @Args 2>&1
        $rc = $LASTEXITCODE
        return @{ ExitCode = $rc; Output = ($output -join "`n") }
    } finally {
        $ErrorActionPreference = $oldEAP
    }
}

function Check-Gh {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw "gh (GitHub CLI) not found. Install from https://cli.github.com/ (macOS/Linux) or via winget/choco on Windows."
    }
    $res = Invoke-Gh -Args @("auth","status")
    if ($res.ExitCode -ne 0) {
        throw "gh is not authenticated. Run: gh auth login --web`nDetails:`n$($res.Output)"
    }
    Write-Host "gh is authenticated."
}

function Fetch-Labels {
    Write-Host "Fetching labels from $SrcOwner/$SrcRepo ..."
    $endpoint = "/repos/$SrcOwner/$SrcRepo/labels"
    $res = Invoke-Gh -Args @("api","--paginate",$endpoint,"-H","Accept: application/vnd.github+json")
    if ($res.ExitCode -ne 0) { throw "Failed to fetch labels. gh output:`n$($res.Output)" }

    # ConvertFrom-Json handles arrays and single objects; if output is line-delimited JSON, join it
    try {
        $labels = $res.Output | ConvertFrom-Json
        if ($labels -is [System.Array]) { return $labels }
        return @($labels)
    } catch {
        $lines = $res.Output -split "`n" | Where-Object { $_.Trim() -ne "" }
        $joined = '[' + ($lines -join ',') + ']'
        return ($joined | ConvertFrom-Json)
    }
}

function UrlEncode([string]$s) { [uri]::EscapeDataString($s) }

function Normalize-LabelColor([string]$c) {
    if (-not $c) { throw "Color is missing." }
    $c = $c.Trim()
    if ($c.StartsWith('#')) { $c = $c.Substring(1) }
    if ($c.Length -ne 6 -or $c -notmatch '^[0-9a-fA-F]{6}$') {
        throw "Invalid label color '$c'. Expect 6 hex digits (e.g., f29513)."
    }
    return $c.ToLower()
}

function Ensure-DestinationRepoAccessible {
    $res = Invoke-Gh -Args @("repo","view","$DstOwner/$DstRepo")
    if ($res.ExitCode -ne 0) { throw "Cannot access destination repo '$DstOwner/$DstRepo'.`n$($res.Output)" }
}

# Main flow
try {
    Check-Gh
    Ensure-DestinationRepoAccessible
} catch {
    Write-Error $_
    exit 1
}

try {
    $labels = Fetch-Labels
} catch {
    Write-Error $_
    exit 1
}

if (-not $labels -or $labels.Count -eq 0) {
    Write-Host "No labels to process."
    exit 0
}

$created = 0; $updated = 0; $failed = 0

foreach ($label in $labels) {
    $name        = $label.name
    $colorRaw    = $label.color
    $description = if ($null -ne $label.description) { $label.description } else { "" }

    try { $color = Normalize-LabelColor $colorRaw }
    catch {
        Write-Warning "Skipping label '$name' due to invalid color: $colorRaw"
        $failed++; continue
    }

    $nameEnc = UrlEncode $name
    Write-Host "Processing label: $name"

    if ($DryRun) {
        Write-Host "  [DryRun] PATCH /repos/$DstOwner/$DstRepo/labels/$nameEnc payload: name='$name', color='$color', description='$description'"
        Write-Host "  [DryRun] If PATCH 404, POST /repos/$DstOwner/$DstRepo/labels with same payload"
        continue
    }

    $patchRes = Invoke-Gh -Args @(
        "api","-H","Accept: application/vnd.github+json","-X","PATCH",
        "/repos/$DstOwner/$DstRepo/labels/$nameEnc",
        "-f","name=$name","-f","color=$color","-f","description=$description"
    )

    if ($VerboseLogging) {
        Write-Host "  PATCH exit: $($patchRes.ExitCode)"
        Write-Host "  PATCH output:`n$($patchRes.Output)"
    }

    if ($patchRes.ExitCode -eq 0) {
        Write-Host "  Updated: $name"; $updated++; continue
    }

    if ($patchRes.Output -match "Not Found" -or $patchRes.Output -match "HTTP 404") {
        Write-Host "  Label not found; creating..."
        $postRes = Invoke-Gh -Args @(
            "api","-H","Accept: application/vnd.github+json","-X","POST",
            "/repos/$DstOwner/$DstRepo/labels",
            "-f","name=$name","-f","color=$color","-f","description=$description"
        )

        if ($VerboseLogging) {
            Write-Host "  POST exit: $($postRes.ExitCode)"
            Write-Host "  POST output:`n$($postRes.Output)"
        }

        if ($postRes.ExitCode -eq 0) { Write-Host "  Created: $name"; $created++ }
        else { Write-Warning "  Failed to create '$name' (exit $($postRes.ExitCode)).`n$($postRes.Output)"; $failed++ }
    } else {
        Write-Warning "  PATCH failed for '$name' (exit $($patchRes.ExitCode)).`n$($patchRes.Output)"
        $failed++
    }
}

Write-Host "Done. Updated: $updated, Created: $created, Failed: $failed."
