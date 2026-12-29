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
    if ($line -like 'OPTIONS*') { $s.Write($no, 0, $no.Length); Write-Host "$(Get-Date -Format HH:mm:ss)  $line"; continue }
    if ($head -match '(?im)^expect:\s*100') { $s.Write($go, 0, $go.Length) }
    $got = $h.Length - $end - 4
    while ($got -lt $len) {
      $n = $s.Read($buf, 0, $buf.Length)
      if ($n -le 0) { break }
      $got += $n
    }
    $s.Write($ok, 0, $ok.Length)
    Write-Host "$(Get-Date -Format HH:mm:ss)  $line  $name  $got / $len" -ForegroundColor Green
  } catch {
    Write-Host "$(Get-Date -Format HH:mm:ss)  $($_.Exception.Message)" -ForegroundColor Red
  } finally { $c.Close() }
}
