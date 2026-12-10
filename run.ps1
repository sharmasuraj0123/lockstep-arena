<#
.SYNOPSIS
  Play Lockstep Arena.

.EXAMPLE
  .\run.ps1                      # offline practice: you + 1 bot + drones, no network
  .\run.ps1 -Local 2             # headless server + 2 client windows on localhost
  .\run.ps1 -Local 3 -Bots       # same, the clients play themselves
  .\run.ps1 -Server -Players 2   # dedicated headless server (this console)
  .\run.ps1 -Client -Host 192.168.1.20 -Name Ana
  .\run.ps1 -Replay test_out\session_c1.lsrec
  .\run.ps1 -Clip                # 12 s gameplay clip with Movie Maker -> shots\gameplay.mp4
#>
param(
    [switch]$Server,
    [switch]$Client,
    [int]$Local = 0,
    [Alias("Host")][string]$Address = "127.0.0.1",   # -Host works too ($Host itself is reserved)
    [int]$Port = 7777,
    [int]$Players = 2,
    [int]$Drones = 3,
    [string]$Name = "",
    [switch]$Bots,
    [string]$Replay = "",
    [switch]$Clip,
    [int]$Seconds = 12
)
. (Join-Path $PSScriptRoot "tools\godot.ps1")
$console = Get-Godot -Console
$gui = Get-Godot
$root = $PSScriptRoot

if ($Server) {
    & $console --headless --path $root -- --server --port $Port --players $Players --drones $Drones
} elseif ($Client) {
    if (-not $Name) { $Name = "Player" }
    $a = @("--path", $root, "--", "--client", "--host", $Address, "--port", $Port, "--name", $Name)
    if ($Bots) { $a += "--bot" }
    & $console @a
} elseif ($Local -gt 0) {
    $n = [Math]::Max(1, [Math]::Min(4, $Local))
    # The server gets its own console window so its log stays visible.
    Start-Process -FilePath $console -ArgumentList @("--headless", "--path", "`"$root`"", "--",
        "--server", "--bind", "127.0.0.1", "--port", $Port, "--players", $n, "--drones", $Drones)
    Start-Sleep -Milliseconds 800
    $w = 960; $h = 540
    for ($i = 0; $i -lt $n; $i++) {
        $x = 20 + ($i % 2) * ($w + 10); $y = 40 + [Math]::Floor($i / 2) * ($h + 40)
        $a = @("--path", "`"$root`"", "--resolution", "${w}x${h}", "--position", "$x,$y", "--",
            "--client", "--host", "127.0.0.1", "--port", $Port, "--name", "P$($i + 1)")
        if ($Bots) { $a += "--bot" }
        Start-Process -FilePath $gui -ArgumentList $a
    }
    Write-Host "Started a server and $n client window(s) on 127.0.0.1:$Port. Close the server console to stop."
} elseif ($Replay) {
    & $console --path $root -- --replay (Resolve-Path $Replay).Path
} elseif ($Clip) {
    $shots = Join-Path $root "shots"
    New-Item -ItemType Directory -Force $shots | Out-Null
    $avi = Join-Path $shots "gameplay.avi"
    $log = Join-Path $root "test_out\session_c1.lsrec"
    $a = @("--path", $root, "--write-movie", $avi, "--fixed-fps", "60", "--")
    if (Test-Path $log) {
        Write-Host "Recording a replay of $log (the last test.ps1 -Session run)"
        $a += @("--replay", $log, "--seconds", $Seconds, "--camera", "follow")
    } else {
        Write-Host "No session log yet: recording an offline bot match"
        $a += @("--bots-only", "--players", "4", "--ticks", ($Seconds * 60), "--camera", "overview")
    }
    & $console @a
    if (Get-Command ffmpeg -ErrorAction SilentlyContinue) {
        $mp4 = Join-Path $shots "gameplay.mp4"
        & ffmpeg -y -loglevel error -i $avi -c:v libx264 -pix_fmt yuv420p -crf 20 -preset slow -c:a aac -b:a 160k -movflags +faststart $mp4
        Write-Host "Saved $mp4"
    } else {
        Write-Host "Saved $avi (install ffmpeg for an mp4)"
    }
} else {
    & $console --path $root -- --players 2
}
