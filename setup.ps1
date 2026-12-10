<#
.SYNOPSIS
  One-time setup: downloads Godot 4.7.2 (pinned, SHA-256 verified) into .tools\godot and runs
  Godot's first import. Jolt Physics and the navmesh baker are built into Godot; no add-ons.

.PARAMETER CacheFrom
  A folder that may already hold the Godot zip (for example another project's .tools\downloads).
  A copy is used only if its SHA-256 matches; otherwise the zip is downloaded.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\setup.ps1
  powershell -ExecutionPolicy Bypass -File .\setup.ps1 -CacheFrom ..\openworld\.tools\downloads
#>
param([string]$CacheFrom)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$root = $PSScriptRoot
$tools = Join-Path $root ".tools"
$cache = Join-Path $tools "downloads"
New-Item -ItemType Directory -Force $cache | Out-Null
# Keep Godot from scanning the downloaded engine as project files.
Set-Content -Path (Join-Path $tools ".gdignore") -Value "" -Encoding ascii

$packages = @{
    Godot = @{
        Url    = "https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip"
        Sha256 = "731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953"
    }
}

function Test-Hash([string]$file, [string]$sha) {
    return (Test-Path $file) -and ((Get-FileHash $file -Algorithm SHA256).Hash -ieq $sha)
}

function Get-Package([string]$name) {
    $p = $packages[$name]
    $leaf = [IO.Path]::GetFileName($p.Url)
    $file = Join-Path $cache $leaf
    if (-not (Test-Hash $file $p.Sha256) -and $CacheFrom) {
        $other = Join-Path $CacheFrom $leaf
        if (Test-Hash $other $p.Sha256) {
            Write-Host "  copying verified $leaf from $CacheFrom"
            Copy-Item $other $file -Force
        }
    }
    if (-not (Test-Hash $file $p.Sha256)) {
        Write-Host "  downloading $leaf ..."
        & curl.exe -sSL --fail --retry 3 -o $file $p.Url
        if ($LASTEXITCODE -ne 0) { throw "Download failed: $($p.Url)" }
        $hash = (Get-FileHash $file -Algorithm SHA256).Hash
        if ($hash -ine $p.Sha256) {
            Remove-Item $file -Force
            throw "Checksum mismatch for $name (got $hash). Refusing to install."
        }
    } else {
        Write-Host "  using verified $leaf"
    }
    return $file
}

Write-Host "[1/2] Godot 4.7.2"
if ($env:GODOT -and (Test-Path $env:GODOT)) {
    Write-Host "  using `$env:GODOT = $env:GODOT"
} else {
    $godotDir = Join-Path $tools "godot"
    if (-not (Test-Path (Join-Path $godotDir "Godot_v4.7.2-stable_win64_console.exe"))) {
        $zip = Get-Package "Godot"
        $x = Join-Path $tools "extract_godot"
        if (Test-Path $x) { Remove-Item $x -Recurse -Force }
        Expand-Archive -Path $zip -DestinationPath $x -Force
        if (Test-Path $godotDir) { Remove-Item $godotDir -Recurse -Force }
        Move-Item $x $godotDir
    } else {
        Write-Host "  already installed"
    }
}

. (Join-Path $root "tools\godot.ps1")
$godot = Get-Godot -Console

Write-Host "[2/2] First import (scripts, KayKit models, sounds)"
# Run Godot as its own process: Windows PowerShell turns harmless stderr warnings into terminating
# errors when native output is redirected. Output goes to .tools\import.log instead.
$log = Join-Path $tools "import.log"
$p = Start-Process -FilePath $godot -ArgumentList @("--headless", "--path", "`"$root`"", "--import") `
    -NoNewWindow -Wait -PassThru -RedirectStandardOutput "$log.out" -RedirectStandardError "$log.err"
if ($p.ExitCode -ne 0) { throw "Godot import failed (exit $($p.ExitCode)). See $log.err" }
$models = @(Get-ChildItem (Join-Path $root ".godot\imported") -Filter "*.glb-*.scn" -ErrorAction SilentlyContinue).Count
Write-Host "  imported $models character model(s)"

Write-Host ""
Write-Host "Setup complete. Try .\run.ps1 -Local 2 (server + two windows), or .\run.ps1 for offline practice."
