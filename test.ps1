<#
.SYNOPSIS
  Verification for the lockstep netcode. Results go to .\test_out (and screenshots to .\shots).

.PARAMETER Determinism
  Headless: record a bot match (4 bots + navmesh drones) to an input log with per-tick state hashes,
  then replay the log twice in one process and once more in a second process running at the same
  time (8x turbo stepping), and compare every tick's hash. Prints the first divergent tick, if any.

.PARAMETER Session
  Scripted localhost session over ENet: a headless server plus two bot clients (windowed, so client 1
  can save screenshots), client 2 with artificial lag, a 1 mm desync injected on client 2 (-InjectAt,
  -1 for none), an 800 ms freeze on client 1 (-Hitch tick:ms, "none" for none), and a spectator that
  joins late. Prints ping, input delay, desyncs and resyncs from each process.

.EXAMPLE
  .\test.ps1                 # both
  .\test.ps1 -Determinism -Ticks 7200
  .\test.ps1 -Session -Seconds 90 -Lag 120 -NoWindows
#>
param(
    [switch]$Determinism,
    [switch]$Session,
    [int]$Ticks = 3600,
    [int]$Seconds = 60,
    [int]$Lag = 80,
    [int]$InjectAt = 2400,
    [string]$Hitch = "1800:800",
    [int]$Port = 7790,
    [switch]$NoWindows,
    [string]$Out = "test_out"
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "tools\godot.ps1")
$godot = Get-Godot -Console
$root = $PSScriptRoot
$out = if ([IO.Path]::IsPathRooted($Out)) { $Out } else { Join-Path $root $Out }
New-Item -ItemType Directory -Force $out | Out-Null
if (-not $Determinism -and -not $Session) { $Determinism = $true; $Session = $true }
$failed = $false

# Godot runs as its own process with stdout/stderr in files: Windows PowerShell 5.1 turns native
# stderr into terminating errors under $ErrorActionPreference = Stop.
function Start-Godot([string]$name, [string[]]$arguments, [switch]$Window) {
    $a = @("--path", "`"$root`"")
    if (-not $Window) { $a += "--headless" }
    $a += $arguments
    Start-Process -FilePath $godot -ArgumentList $a -NoNewWindow -PassThru `
        -RedirectStandardOutput (Join-Path $out "$name.log") -RedirectStandardError (Join-Path $out "$name.err")
}

function Read-Hashes([string]$file) {
    $h = @{}
    foreach ($line in [IO.File]::ReadAllLines($file)) {
        $p = $line.Split(" ")
        if ($p.Count -eq 2) { $h[[int]$p[0]] = $p[1] }
    }
    return $h
}

function Compare-Hashes([string]$label, [hashtable]$a, [hashtable]$b) {
    $ticks = @($a.Keys | Where-Object { $b.ContainsKey($_) } | Sort-Object)
    $bad = @($ticks | Where-Object { $a[$_] -ne $b[$_] })
    if ($bad.Count -eq 0) {
        Write-Host ("  {0,-44} {1,6} ticks compared, identical" -f $label, $ticks.Count) -ForegroundColor Green
    } else {
        Write-Host ("  {0,-44} {1,6} ticks compared, {2} differ; first divergent tick {3} ({4} vs {5})" -f `
            $label, $ticks.Count, $bad.Count, $bad[0], $a[$bad[0]], $b[$bad[0]]) -ForegroundColor Red
    }
    return $bad
}

function Show-Log([string]$name, [string]$pattern) {
    Get-Content (Join-Path $out "$name.log") | Where-Object { $_ -cmatch $pattern } | ForEach-Object { "    $_" }
}

if ($Determinism) {
    Write-Host "== Determinism: same input log, every tick's state hash ==" -ForegroundColor Cyan
    $log = Join-Path $out "det.lsrec"
    $rec = Start-Godot "det_record" @("--fixed-fps", "60", "--", "--bots-only", "--players", "4", "--drones", "3",
        "--seed", "4242", "--ticks", $Ticks, "--turbo", "--record", "`"$log`"", "--hash-out", "`"$out\det_record.txt`"")
    $rec.WaitForExit()
    Show-Log "det_record" "^\[(offline|ai)\]"
    if (-not (Test-Path $log)) { throw "recording failed, see $out\det_record.err" }
    # Two client processes at once: A replays twice (fresh physics space each run), B replays with
    # 8x turbo stepping (480 Hz x time_scale 8: each Jolt step still gets exactly 1/60 s).
    $pa = Start-Godot "det_replay_a" @("--fixed-fps", "60", "--", "--replay", "`"$log`"", "--runs", "2", "--hash-out", "`"$out\det_a.txt`"")
    $pb = Start-Godot "det_replay_b" @("--fixed-fps", "60", "--", "--replay", "`"$log`"", "--turbo", "--hash-out", "`"$out\det_b.txt`"")
    $pa.WaitForExit(); $pb.WaitForExit()
    Show-Log "det_replay_a" "^\[replay\] run"
    Show-Log "det_replay_b" "^\[replay\] run"
    $ref = Read-Hashes "$out\det_record.txt"
    $r1 = Compare-Hashes "recording vs process A, run 1" $ref (Read-Hashes "$out\det_a.run1.txt")
    $r2 = Compare-Hashes "recording vs process A, run 2 (same process)" $ref (Read-Hashes "$out\det_a.run2.txt")
    $r3 = Compare-Hashes "recording vs process B (concurrent, turbo)" $ref (Read-Hashes "$out\det_b.txt")
    if ($r1.Count + $r2.Count + $r3.Count -gt 0) { $failed = $true }
}

if ($Session) {
    Write-Host "== Session: server + 2 bot clients over ENet on 127.0.0.1:$Port ==" -ForegroundColor Cyan
    $shots = Join-Path $root "shots"
    New-Item -ItemType Directory -Force $shots | Out-Null
    Remove-Item "$out\session_*.json" -ErrorAction SilentlyContinue
    $srv = Start-Godot "session_server" @("--", "--server", "--bind", "127.0.0.1", "--port", $Port, "--players", "2",
        "--drones", "3", "--seed", "777", "--duration", $Seconds, "--summary", "`"$out\session_server.json`"",
        "--record", "`"$out\session_server.lsrec`"")
    Start-Sleep -Milliseconds 1500
    $win = -not $NoWindows
    $c1args = @()
    if ($win) { $c1args += @("--resolution", "960x540", "--position", "20,40") }
    $c1args += @("--", "--client", "--host", "127.0.0.1", "--port", $Port, "--name", "P1", "--bot", "--exit-on-end", "--hitch", $(if ($Hitch -eq "none") { "-1:0" } else { $Hitch }),
        "--summary", "`"$out\session_c1.json`"", "--hash-out", "`"$out\session_c1.txt`"", "--record", "`"$out\session_c1.lsrec`"")
    if ($win) { $c1args += @("--shots", "`"$shots`"", "--shot-prefix", "client1") }
    $c2args = @()
    if ($win) { $c2args += @("--resolution", "960x540", "--position", "990,40") }
    $c2args += @("--", "--client", "--host", "127.0.0.1", "--port", $Port, "--name", "P2", "--bot", "--exit-on-end",
        "--lag", $Lag, "--inject-desync", $InjectAt, "--summary", "`"$out\session_c2.json`"", "--hash-out", "`"$out\session_c2.txt`"")
    $c1 = Start-Godot "session_c1" $c1args -Window:$win
    $c2 = Start-Godot "session_c2" $c2args -Window:$win
    # A spectator joins a third of the way in: the server answers with a global resync.
    Start-Sleep -Seconds ([Math]::Max(5, [int]($Seconds / 3)))
    $c3 = Start-Godot "session_spectator" @("--", "--client", "--host", "127.0.0.1", "--port", $Port, "--name", "Spectator",
        "--exit-on-end", "--summary", "`"$out\session_spectator.json`"", "--hash-out", "`"$out\session_spectator.txt`"")
    if (-not $srv.WaitForExit(($Seconds + 60) * 1000)) { $srv.Kill(); Write-Host "  server did not exit in time" -ForegroundColor Red; $failed = $true }
    foreach ($p in @($c1, $c2, $c3)) { if (-not $p.WaitForExit(15000)) { $p.Kill() } }

    Write-Host "  server log (every 10 s):"
    $i = 0
    Get-Content "$out\session_server.log" | Where-Object { $_ -match "^\[server\] t=" } | ForEach-Object {
        if ($i % 5 -eq 4) { "    $_" }; $i++ }
    Show-Log "session_server" "DESYNC|RESYNC|joined mid|summary|no input from|on time again"
    Show-Log "session_c1" "freezing|catching up"
    $s = Get-Content "$out\session_server.json" -Raw | ConvertFrom-Json
    Write-Host ""
    Write-Host ("  {0,-10} {1,9} {2,9} {3,8} {4,10} {5,8} {6,8} {7,8} {8,9}" -f "peer", "ping ms", "max ms", "delay", "hash ok", "desyncs", "stalls", "resyncs", "catch-up")
    foreach ($n in @("P1", "P2", "Spectator")) {
        $f = "$out\session_" + @{P1 = "c1"; P2 = "c2"; Spectator = "spectator"}[$n] + ".json"
        if (-not (Test-Path $f)) { Write-Host "  $n wrote no summary" -ForegroundColor Red; $failed = $true; continue }
        $c = Get-Content $f -Raw | ConvertFrom-Json
        $sc = $s.clients.$n
        Write-Host ("  {0,-10} {1,9:N1} {2,9:N1} {3,8} {4,10} {5,8} {6,8} {7,8} {8,9}" -f $n, $c.rtt_avg_ms, $c.rtt_max_ms,
            ("{0}-{1}" -f $c.delay_min, $c.delay_max), ("{0}/{1}" -f $sc.hash_matched, $sc.hash_reports), $sc.desyncs, $c.stalls,
            $c.resyncs_applied, $c.catchup_frames)
    }
    Write-Host ("  server: {0} ticks in {1:N1} s, desync events {2}, mismatched reports {3}, resyncs {4}, forced frames {5} (late inputs dropped {6}), AI {7:N0} us/tick" -f `
        $s.ticks, $s.seconds, $s.desync_events, $s.mismatch_reports, @($s.resyncs).Count, $s.forced_frames, ($s.stale_inputs | Measure-Object -Sum).Sum, $s.ai_us_per_tick)
    foreach ($r in @($s.resyncs)) { Write-Host ("    resync at tick {0}: {1} ({2} bytes, {3} ms)" -f $r.tick, $r.reason, $r.bytes, $r.ms) }
    $natural = @($s.resyncs | Where-Object { $_.reason -notmatch "^join" -and -not ($_.reason -match "P2 @(\d+)" -and [int]$Matches[1] -gt $InjectAt) })
    Write-Host ("  resyncs not caused by the injected desync or the late join: {0}" -f $natural.Count) -ForegroundColor $(if ($natural.Count -eq 0) { "Green" } else { "Yellow" })

    # Cross-process check: both clients' per-tick hashes. P2 diverges on purpose after its injection
    # and is pulled back by the resync; every other tick must match.
    $h1 = Read-Hashes "$out\session_c1.txt"
    $h2 = Read-Hashes "$out\session_c2.txt"
    $bad = Compare-Hashes "client 1 vs client 2 (every tick)" $h1 $h2
    if ($bad.Count -gt 0) {
        $outside = @($bad | Where-Object { $_ -le $InjectAt -or $_ -gt ($InjectAt + 120) })
        Write-Host ("    divergent ticks {0}..{1}, all inside the injected window: {2}" -f $bad[0], $bad[-1], ($outside.Count -eq 0))
        if ($outside.Count -gt 0) { $failed = $true }
    }
    if (Test-Path "$out\session_spectator.txt") {
        $b3 = Compare-Hashes "client 1 vs late spectator" $h1 (Read-Hashes "$out\session_spectator.txt")
        if ($b3.Count -gt 0) { $failed = $true }
    }
    # The recorded log must reproduce client 1's session exactly (it drives -Replay and -Clip).
    $rp = Start-Godot "session_replay" @("--fixed-fps", "60", "--", "--replay", "`"$out\session_c1.lsrec`"", "--hash-out", "`"$out\session_c1_replay.txt`"")
    $rp.WaitForExit()
    $b4 = Compare-Hashes "client 1 live vs replay of its log" $h1 (Read-Hashes "$out\session_c1_replay.txt")
    if ($b4.Count -gt 0) { $failed = $true }
    Get-ChildItem $shots -Filter "client1_*.png" -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  screenshot $($_.FullName)" }
}

if ($failed) { Write-Host "FAILED" -ForegroundColor Red; exit 1 } else { Write-Host "OK" -ForegroundColor Green }
