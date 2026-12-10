# Shared helper: finds the Godot binary for run/edit/build scripts.
# Order: $env:GODOT, then .tools\godot (installed by setup.ps1).
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:GodotVersion = "4.7.2-stable"

function Get-Godot([switch]$Console) {
    if ($env:GODOT -and (Test-Path $env:GODOT)) { return $env:GODOT }
    $suffix = if ($Console) { "_console" } else { "" }
    $exe = Join-Path $script:RepoRoot ".tools\godot\Godot_v$($script:GodotVersion)_win64$suffix.exe"
    if (Test-Path $exe) { return $exe }
    throw "Godot $($script:GodotVersion) not found. Run .\setup.ps1 first, or set `$env:GODOT to your Godot executable."
}
