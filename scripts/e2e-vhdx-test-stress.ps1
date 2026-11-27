# Snapgeist Tougher 4 GB VHDX + Windows VSS Stress E2E Test
# - 1,200+ mixed-size files (~250 MB+)
# - Concurrent background writer mutating a live file during VSS snapshot
# - Argon2id passphrase encryption
# - Unformatted dst.vhdx partition restore + full SHA-256 verification of every file
# NEVER touches C: or any physical disk — every diskpart selection uses `select vdisk file=...`.

$ErrorActionPreference = "Stop"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Error "This test requires Administrator privileges. Run in an Administrator PowerShell."
    exit 1
}

if ((Test-Path "V:\") -or (Test-Path "W:\")) {
    throw "Drive letter V: or W: is already in use. Free V: and W: before running this test."
}

$Root = Split-Path -Parent $PSScriptRoot
$TestDir = Join-Path $Root "e2e-stress-sandbox"
$SrcVhdx = Join-Path $TestDir "src-stress.vhdx"
$DstVhdx = Join-Path $TestDir "dst-stress.vhdx"
$VaultDir = Join-Path $TestDir "vault.adimg"
$CliExe = Join-Path $Root "target\debug\snapgeist.exe"

if (-not (Test-Path $CliExe)) {
    throw "snapgeist.exe not found at $CliExe. Run 'cargo build -p ad-cli' first."
}

New-Item -ItemType Directory -Force -Path $TestDir | Out-Null
Remove-Item $SrcVhdx, $DstVhdx -Force -ErrorAction SilentlyContinue
if (Test-Path $VaultDir) { Remove-Item $VaultDir -Recurse -Force }

function Run-Diskpart($scriptText) {
    $tmp = [System.IO.Path]::GetTempFileName()
    Set-Content -Path $tmp -Value $scriptText -Encoding ASCII
    try {
        diskpart /s $tmp
        if ($LASTEXITCODE -ne 0) { throw "diskpart failed with exit code $LASTEXITCODE" }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

$writerJob = $null
try {
    Write-Host "1. Creating and formatting 4 GB src-stress.vhdx (GPT + NTFS on V:)..."
    Run-Diskpart @"
create vdisk file="$SrcVhdx" maximum=4096 type=expandable
select vdisk file="$SrcVhdx"
attach vdisk
convert gpt
create partition primary
format fs=ntfs quick label="AnchorStressSrc"
assign letter=V
"@

    Write-Host "2. Generating 1,200 mixed-size files + 4 x 32 MB blobs on V:\..."
    $rng = [System.Random]::new(42)
    1..12 | ForEach-Object {
        $sub = "V:\Tree\Dir$_"
        New-Item -ItemType Directory -Force -Path $sub | Out-Null
        1..100 | ForEach-Object {
            $size = if ($_ % 10 -eq 0) { 65536 } else { 1024 }
            $buf = [byte[]]::new($size)
            $rng.NextBytes($buf)
            [IO.File]::WriteAllBytes("$sub\file_$_.bin", $buf)
        }
    }
    1..4 | ForEach-Object {
        $big = [byte[]]::new(32 * 1024 * 1024)
        $rng.NextBytes($big)
        [IO.File]::WriteAllBytes("V:\big_$_.bin", $big)
    }

    Write-Host "   Hashing all static files on V:\..."
    $expectedHashes = @{}
    Get-ChildItem "V:\" -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring(3)
        $expectedHashes[$rel] = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
    }
    Write-Host ("   Recorded {0} file SHA-256 hashes." -f $expectedHashes.Count)

    Write-Host "3. Starting concurrent background writer on V:\live-writer.log during VSS backup..."
    $writerJob = Start-Job -ScriptBlock {
        for ($i = 1; $i -le 120; $i++) {
            Add-Content -Path "V:\live-writer.log" -Value "tick=$i timestamp=$(Get-Date -Format o)"
            Start-Sleep -Milliseconds 100
        }
    }
    Start-Sleep -Milliseconds 300

    $env:SNAPGEIST_PASSPHRASE = "stress-test-passphrase-2026"
    & $CliExe init --repo $VaultDir --encrypted
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe init failed (exit $LASTEXITCODE)" }

    $backupOut = & $CliExe backup-volume --repo $VaultDir --volume "V:\"
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe backup-volume failed (exit $LASTEXITCODE)" }
    $backupOut | ForEach-Object { Write-Host $_ }

    Wait-Job $writerJob | Out-Null
    Remove-Job $writerJob
    $writerJob = $null

    $snapsJson = (& $CliExe list --repo $VaultDir) | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe list failed (exit $LASTEXITCODE)" }
    $snapId = $snapsJson[0].id

    Write-Host "4. Detaching src-stress.vhdx and creating 4 GB dst-stress.vhdx (GPT + unformatted partition)..."
    Run-Diskpart @"
select vdisk file="$SrcVhdx"
detach vdisk
create vdisk file="$DstVhdx" maximum=4096 type=expandable
select vdisk file="$DstVhdx"
attach vdisk
convert gpt
create partition primary
"@

    $dstDisk = Get-DiskImage -ImagePath $DstVhdx | Get-Disk
    $dstPart = $dstDisk | Get-Partition | Where-Object Type -eq 'Basic'
    $volGuidPath = $dstPart.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1
    $restoreTarget = if ($volGuidPath) { $volGuidPath.TrimEnd('\') } else { "\\?\GLOBALROOT\Device\Harddisk$($dstDisk.Number)\Partition$($dstPart.PartitionNumber)" }

    Write-Host "5. Restoring $snapId into $restoreTarget ..."
    & $CliExe restore-volume --repo $VaultDir --id $snapId --target $restoreTarget
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe restore-volume failed (exit $LASTEXITCODE)" }

    Write-Host "6. Re-attaching dst-stress.vhdx and verifying ALL $($expectedHashes.Count) SHA-256 hashes..."
    Run-Diskpart @"
select vdisk file="$DstVhdx"
detach vdisk
select vdisk file="$DstVhdx"
attach vdisk
"@

    $part = Get-DiskImage -ImagePath $DstVhdx | Get-Disk | Get-Partition | Where-Object Type -eq 'Basic'
    if (-not $part.DriveLetter) {
        $part | Set-Partition -NewDriveLetter W
        $part = $part | Get-Partition
    }
    $RestoredRoot = "$($part.DriveLetter):\"
    $failures = 0
    foreach ($entry in $expectedHashes.GetEnumerator()) {
        $actual = (Get-FileHash (Join-Path $RestoredRoot $entry.Key) -Algorithm SHA256).Hash
        if ($actual -ne $entry.Value) { $failures++ }
    }
    Write-Host ("Verified {0} files: {1} failed." -f $expectedHashes.Count, $failures)
    if (Test-Path (Join-Path $RestoredRoot "live-writer.log")) {
        $restoredLines = Get-Content (Join-Path $RestoredRoot "live-writer.log")
        $tornLines = ($restoredLines | Where-Object { $_ -notmatch '^tick=\d+ timestamp=' }).Count
        Write-Host ("Concurrent live-writer.log: source finished at 120 lines; restored frozen at {0} lines (torn lines={1})." -f $restoredLines.Count, $tornLines)
        if ($tornLines -gt 0) { throw "Detected $tornLines torn line(s) in live-writer.log!" }
    }
    Write-Host "Running cryptographic chunk/sector verification (snapgeist.exe verify)..."
    & $CliExe verify --repo $VaultDir --id $snapId
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe verify failed (exit $LASTEXITCODE)" }
    if ($failures -gt 0) { throw "$failures file hash mismatches!" }
    Write-Host "SUCCESS: Stress VHDX VSS backup & restore verified!" -ForegroundColor Green
} finally {
    if ($writerJob) { try { Stop-Job $writerJob; Remove-Job $writerJob } catch {} }
    if (Test-Path $SrcVhdx) { try { Run-Diskpart "select vdisk file=`"$SrcVhdx`"`ndetach vdisk" } catch {} }
    if (Test-Path $DstVhdx) { try { Run-Diskpart "select vdisk file=`"$DstVhdx`"`ndetach vdisk" } catch {} }
    vssadmin list shadows
}
