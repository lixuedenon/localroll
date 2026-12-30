# apps/ios-trial/iphone-test-pc.ps1
# The PC's side of the iPhone test: shows what arrives, keeps nothing.
$ErrorActionPreference = 'Stop'
$port = 53999
$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $port)
$l.Start()
$ips = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | ForEach-Object { $_.IPv4Address.IPAddress }
Write-Host ''
Write-Host 'Type this on the iPhone / 在手机里填这个:' -ForegroundColor Cyan
foreach ($i in $ips) { Write-Host "    $i" -ForegroundColor Yellow }
Write-Host ''
# The PC stays awake while this window is open (a screen may go dark).
Add-Type -Namespace Kn -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
[void][Kn.Power]::SetThreadExecutionState([uint32]2147483649)
$logFile = Join-Path $PSScriptRoot 'iphone-test-log.txt'
function Say($t, $color) {
  $t = "$(Get-Date -Format 'MM-dd HH:mm:ss')  $t"
  Write-Host $t -ForegroundColor $color
  Add-Content -LiteralPath $logFile -Value $t -Encoding UTF8
}
Write-Host 'Waiting... Close this window to stop. / 等着手机，关掉窗口就停止。'
$ok = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nok")
$no = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 501 Not Implemented`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
$go = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
$buf = New-Object byte[] 65536
while ($true) {
  while (-not $l.Pending()) { Start-Sleep -Milliseconds 100 }  # Ctrl+C works
  $c = $l.AcceptTcpClient()
  try {
    $c.ReceiveTimeout = 30000
    $s = $c.GetStream()
    $h = New-Object System.IO.MemoryStream
    $end = -1
    while ($end -lt 0 -and $h.Length -lt 65536) {
      $n = $s.Read($buf, 0, $buf.Length)
      if ($n -le 0) { break }
      $h.Write($buf, 0, $n)
      $head = [Text.Encoding]::ASCII.GetString($h.ToArray())
      $end = $head.IndexOf("`r`n`r`n")
    }
    if ($end -lt 0) { continue }
    $line = $head.Substring(0, $end).Split("`r")[0]
    $len = 0
    if ($head -match '(?im)^content-length:\s*(\d+)') { $len = [long]$Matches[1] }
    $name = ''
    if ($head -match '(?im)^x-name:\s*([\w\-. ]{1,60})') { $name = $Matches[1] }
    if ($line -like 'OPTIONS*') { $s.Write($no, 0, $no.Length); Say $line 'Gray'; continue }
    if ($head -match '(?im)^expect:\s*100') { $s.Write($go, 0, $go.Length) }
    $got = $h.Length - $end - 4
    $isLog = $line -like 'POST /log*'
    $body = New-Object System.IO.MemoryStream
    if ($isLog -and $got -gt 0) { $body.Write($h.ToArray(), $end + 4, [int]$got) }
    while ($got -lt $len) {
      $n = $s.Read($buf, 0, $buf.Length)
      if ($n -le 0) { break }
      if ($isLog -and $body.Length -lt 65536) { $body.Write($buf, 0, $n) }
      $got += $n
    }
    $s.Write($ok, 0, $ok.Length)
    if ($isLog) { Say ([Text.Encoding]::UTF8.GetString($body.ToArray())) 'Cyan' }
    else { Say "$line  $name  $got / $len" 'Green' }
  } catch {
    Say $_.Exception.Message 'Red'
  } finally { $c.Close() }
}
