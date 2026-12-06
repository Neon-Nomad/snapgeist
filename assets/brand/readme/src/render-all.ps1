# Repeatable export of the README banner set from the SVG masters (BRAND.md section 5).
# Run from anywhere:  powershell -ExecutionPolicy Bypass -File render-all.ps1
# Requires only Microsoft Edge (headless). Outputs land in the parent folder; previews in ../previews.
$ErrorActionPreference = 'Continue'
$src  = Split-Path -Parent $MyInvocation.MyCommand.Path
$out  = Split-Path -Parent $src
$prev = Join-Path $out 'previews'
New-Item -ItemType Directory -Force $prev | Out-Null
$shot = Join-Path $src 'shot.ps1'
$edge = "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe"
function U($f){ ([System.Uri](Join-Path $src $f)).AbsoluteUri }

$jobs = @(
  @{f='banner-dark.html';    o='banner-dark.png';    w=1280; h=420},
  @{f='banner-light.html';   o='banner-light.png';   w=1280; h=420},
  @{f='social-preview.html'; o='social-preview.png'; w=1280; h=640},
  @{f='avatar.html';         o='avatar.png';         w=500;  h=500}
)
foreach ($j in $jobs) {
  & $shot -Url (U $j.f) -Out (Join-Path $out $j.o) -W $j.w -H $j.h -Scale 1
  if ($j.f -like 'banner-*') { & $shot -Url (U $j.f) -Out (Join-Path $out ($j.o -replace '\.png$','@2x.png')) -W $j.w -H $j.h -Scale 2 }
  # font check: the page records loaded faces on <html data-fonts>
  $prof = Join-Path $env:TEMP ("sg-edge-" + [guid]::NewGuid().ToString('N'))
  $dom = & $edge --headless=new --disable-gpu --no-first-run --user-data-dir="$prof" --virtual-time-budget=3000 --dump-dom (U $j.f) 2>$null | Out-String
  Remove-Item -Recurse -Force $prof -ErrorAction SilentlyContinue
  if ($dom -match 'data-fonts="([^"]*)"') { "fonts $($j.f): $($Matches[1])" } else { "fonts $($j.f): NOT RECORDED" }
}
# previews: each image at 830 and 360 px (banners) on GitHub dark and light
$pv = @(
  @{i='banner-dark.png';    q='';                 w=1310; h=0},
  @{i='banner-light.png';   q='';                 w=1310; h=0},
  @{i='social-preview.png'; q='&w=830,400';       w=1350; h=0},
  @{i='avatar.png';         q='&w=260,40,20&round=1'; w=760; h=0}
)
foreach ($p in $pv) {
  $u = (U 'preview.html') + "?img=../$($p.i)$($p.q)"
  $name = 'preview-' + ($p.i -replace '\.png$','') + '.png'
  # height: two rows; computed generously, then trimmed by the page background
  $h = if ($p.i -like 'banner-*') { 2*(64+262+28) } elseif ($p.i -like 'social*') { 2*(64+415+28) } else { 2*(64+260+28) }
  & $shot -Url $u -Out (Join-Path $prev $name) -W $p.w -H $h -Scale 1
}
