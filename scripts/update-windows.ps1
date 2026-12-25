# scripts/update-windows.ps1
# Updates LocalRoll for Windows to the latest successful CI build, in one go.
#
# One-time setup:   winget install GitHub.cli    then    gh auth login
# Every update:     powershell -ExecutionPolicy Bypass -File update-windows.ps1
#
# Installs the app next to the source folder, e.g.
#   source:  C:\Users\lixue\Projects\localroll
#   app:     C:\Users\lixue\Projects\LocalRoll-app
# Always the same folder, so Windows Firewall remembers it and does not ask again.
# Another folder:  ... -File update-windows.ps1 -InstallDir D:\Apps\LocalRoll
param(
  [string]$InstallDir = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'LocalRoll-app')
)
$ErrorActionPreference = 'Stop'

# The install folder is wiped on every update — never let that be a source tree.
# (Compare with a trailing '\' so "...\LocalRoll-app" is not taken as inside "...\localroll".)
$repoRoot = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent)).TrimEnd('\') + '\'
$full = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$ic = [StringComparison]::OrdinalIgnoreCase
if ((Test-Path (Join-Path $full '.git')) -or $repoRoot.StartsWith($full + '\', $ic) -or ($full + '\').StartsWith($repoRoot, $ic)) {
  throw "InstallDir $full is (inside) the source folder; pick a separate folder."
}
$repo = 'lixuedenon/localroll'

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
  throw 'GitHub CLI not found. Run: winget install GitHub.cli   (then reopen the terminal)'
}
# Exit codes for update-windows.sh, which says it in Chinese:
# 21 = GitHub not reached, 22 = not logged in. Nothing was changed yet.
function Stop-NoNetwork {
  Write-Host 'GitHub cannot be reached now (tried 3 times). Nothing was changed; run the update again later.'
  exit 21
}
function Stop-NoLogin {
  Write-Host 'Not logged in to GitHub CLI. Run once: gh auth login'
  exit 22
}

# What gh writes to its error output must not end this script by itself
# ('Stop' turns it into an unreadable red error).
$ErrorActionPreference = 'Continue'
# Only looks on this PC: a bad network is not taken for "not logged in".
$null = gh auth token 2>&1
if ($LASTEXITCODE -ne 0) { Stop-NoLogin }

Write-Host 'Looking for the latest successful build...'
$runId = $null
for ($n = 1; $n -le 3; $n++) {
  $said = @(gh run list -R $repo -w CI -b main -s success -L 1 --json databaseId -q '.[0].databaseId' 2>&1 | ForEach-Object { "$_" })
  if ($LASTEXITCODE -eq 0) { $runId = ($said | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1); break }
  Write-Host ($said -join "`n")
  if (($said -join ' ') -match 'HTTP 401|gh auth login') { Stop-NoLogin }
  if ($n -eq 3) { Stop-NoNetwork }
  Write-Host "Trying again in 5 seconds ($($n + 1) of 3)..."
  Start-Sleep -Seconds 5
}
if (-not $runId) { throw 'No successful build found.' }

# Downloaded before Keepnear is closed: if the network fails, it simply
# stays open as it is.
$tmp = Join-Path $env:TEMP "localroll-update-$runId"
for ($n = 1; $n -le 3; $n++) {
  if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
  Write-Host "Downloading build $runId (about 200 MB)..."
  gh run download $runId -R $repo -n LocalRoll-Windows -D $tmp
  if (($LASTEXITCODE -eq 0) -and (Test-Path (Join-Path $tmp 'LocalRoll.exe'))) { break }
  if ($n -eq 3) {
    if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
    Stop-NoNetwork
  }
  Write-Host "The download broke off. Trying again in 5 seconds ($($n + 1) of 3)..."
  Start-Sleep -Seconds 5
}
$ErrorActionPreference = 'Stop'

# Close every running LocalRoll, wherever it was started from, and remember
# copies that run from another folder (those are old and should go).
Write-Host 'Closing LocalRoll...'
$others = @()
$running = Get-Process -Name LocalRoll, 'LocalRoll (1)', 'LocalRoll (2)', localroll_desktop -ErrorAction SilentlyContinue
foreach ($p in $running) {
  try {
    $dir = Split-Path $p.Path -Parent
    if ($dir -and ($dir.TrimEnd('\') -ne $full)) { $others += $dir }
  } catch {}
}
# Asked first (a Keepnear running as administrator can't be closed from a
# normal shell; it sees this file and quits by itself), then made to.
$quitFile = Join-Path $env:TEMP 'keepnear-quit.request'
if ($running) {
  Set-Content -LiteralPath $quitFile -Value 'update' -ErrorAction SilentlyContinue
  for ($i = 0; $i -lt 20; $i++) {
    if (-not (Get-Process -Name LocalRoll, localroll_desktop -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
  }
}
Get-Process -Name LocalRoll, localroll_desktop -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
# Every program started from the app folder too (ffmpeg, ffprobe, screen
# pen, PDF, picker…): one left running keeps the folder from being replaced.
function Get-InFolder {
  Get-Process -ErrorAction SilentlyContinue | Where-Object {
    try { $_.Path -and $_.Path.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase) } catch { $false }
  }
}
Get-InFolder | Stop-Process -Force -ErrorAction SilentlyContinue
# Wait until they are really gone (files stay locked until then).
for ($i = 0; $i -lt 20; $i++) {
  if (-not (Get-Process -Name LocalRoll, localroll_desktop -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 500
}
Remove-Item -LiteralPath $quitFile -ErrorAction SilentlyContinue
if (Get-Process -Name LocalRoll, localroll_desktop -ErrorAction SilentlyContinue) {
  throw 'Keepnear is still running (as administrator?). Quit it from its title bar, then run the update again.'
}

# Old folder moved aside first (all or nothing: if anything in it is in use,
# nothing changes and the old version opens again), new folder in, then the
# old one deleted. Never half a version.
$exe = Join-Path $InstallDir 'LocalRoll.exe'
$old = $full + '.old'
if (Test-Path $old) { Remove-Item -Recurse -Force $old -ErrorAction SilentlyContinue }
if (Test-Path $InstallDir) {
  Write-Host "Replacing the old version in $InstallDir"
  Start-Sleep -Milliseconds 500
  try {
    Rename-Item -LiteralPath $full -NewName (Split-Path $old -Leaf) -ErrorAction Stop
  } catch {
    $who = (Get-InFolder | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ', '
    if (-not $who) { $who = 'another program, or a window showing that folder' }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    if (Test-Path $exe) { Start-Process explorer.exe -ArgumentList ('"' + $exe + '"') }
    throw "Nothing was changed: a file in $InstallDir is in use by $who. The old version was opened again. Close that, then run the update again."
  }
}
Move-Item $tmp $InstallDir
if (Test-Path $old) {
  Remove-Item -Recurse -Force $old -ErrorAction SilentlyContinue
  if (Test-Path $old) { Write-Host "(The old copy $old could not be deleted yet; it goes next time.)" }
}

# Desktop shortcut: always points at this folder (an old shortcut may point
# at a copy somewhere else).
$lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'LocalRoll.lnk'
# "Always open as administrator" switched on in Keepnear: the shortcut runs
# its scheduled task (administrator, no Windows prompt).
$task = $null
try { $task = Get-ScheduledTask -TaskName 'Keepnear' -ErrorAction Stop } catch {}
$s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
if ($task) {
  $s.TargetPath = Join-Path $env:SystemRoot 'System32\schtasks.exe'
  $s.Arguments = '/run /tn "Keepnear"'
  $s.WindowStyle = 7
} else {
  $s.TargetPath = $exe
  $s.Arguments = ''
}
$s.WorkingDirectory = $InstallDir
$s.IconLocation = "$exe,0"
$s.Save()

Write-Host ''
Write-Host "LocalRoll is installed in: $InstallDir"
Write-Host "Start it from the desktop shortcut 'LocalRoll' (it points there)."
foreach ($d in ($others | Select-Object -Unique)) {
  Write-Host ''
  Write-Host "NOTE: an old copy was running from $d" -ForegroundColor Yellow
  Write-Host '      It is not updated by this script. You can delete that folder.' -ForegroundColor Yellow
}
# Through the task when there is one (administrator, from any shell);
# otherwise the way this shell runs.
if ($task) {
  schtasks /run /tn 'Keepnear' | Out-Null
} else {
  # Through Explorer: as the signed-in user, not as administrator, even
  # when this shell runs as administrator (Keepnear then can't take
  # drag and drop, and what it opens can't be screenshotted).
  Start-Process explorer.exe -ArgumentList ('"' + $exe + '"')
}
