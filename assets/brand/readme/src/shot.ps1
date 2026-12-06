# Usage: shot.ps1 -Url <file url or path> -Out <png> -W 1280 -H 420 [-Scale 1]
param([string]$Url,[string]$Out,[int]$W=1280,[int]$H=420,[double]$Scale=1)
$edge = "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe"
if (-not ($Url -like 'file:*')) { $Url = ([System.Uri](Resolve-Path $Url).Path).AbsoluteUri }
$prof = Join-Path $env:TEMP ("sg-edge-" + [guid]::NewGuid().ToString('N'))
$outAbs = [System.IO.Path]::GetFullPath($Out)
& $edge --headless=new --disable-gpu --hide-scrollbars --no-first-run --user-data-dir="$prof" --force-device-scale-factor=$Scale --virtual-time-budget=3000 --window-size="$W,$H" --screenshot="$outAbs" $Url 2>$null | Out-Null
Start-Sleep -Milliseconds 200
Remove-Item -Recurse -Force $prof -ErrorAction SilentlyContinue
if (Test-Path $outAbs) { "ok $outAbs" } else { "FAILED $outAbs" }
