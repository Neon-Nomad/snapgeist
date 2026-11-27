# Snapgeist Real 2 GB VHDX + Windows VSS End-to-End Test
# Must be run from an Administrator PowerShell prompt.
# NEVER touches C: or any physical disk — every diskpart selection uses `select vdisk file=...`.

$ErrorActionPreference = "Stop"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Error "This test requires Administrator privileges for diskpart and Windows VSS. Please run in an Administrator PowerShell."
    exit 1
}

if ((Test-Path "V:\") -or (Test-Path "W:\")) {
    throw "Drive letter V: or W: is already in use. Free V: and W: before running this test."
}

$Root = Split-Path -Parent $PSScriptRoot
$TestDir = Join-Path $Root "e2e-vhdx-sandbox"
$SrcVhdx = Join-Path $TestDir "src.vhdx"
$DstVhdx = Join-Path $TestDir "dst.vhdx"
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

try {
    Write-Host "1. Creating and formatting 2 GB src.vhdx (GPT + NTFS on V:)..."
    Run-Diskpart @"
create vdisk file="$SrcVhdx" maximum=2048 type=expandable
select vdisk file="$SrcVhdx"
attach vdisk
convert gpt
create partition primary
format fs=ntfs quick label="AnchorSrc"
assign letter=V
"@

    Write-Host "2. Writing test files to V:\ and recording SHA-256 hashes..."
    New-Item -ItemType Directory -Force -Path "V:\Photos", "V:\Docs" | Out-Null
    Set-Content -Path "V:\Docs\plan.txt" -Value ("Snapgeist VSS E2E test payload`n" * 200)
    [IO.File]::WriteAllBytes("V:\Photos\sample.bin", (1..65536 | ForEach-Object { $_ % 251 }))

    $expectedHashes = @{}
    Get-ChildItem "V:\" -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring(3)
        $expectedHashes[$rel] = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
    }
    $expectedHashes.GetEnumerator() | Format-Table -AutoSize

    Write-Host "3. Initializing .adimg vault with Argon2id passphrase and running snapgeist.exe backup-volume (VSS) on V:\..."
    $env:SNAPGEIST_PASSPHRASE = "e2e-vhdx-passphrase-2026"
    & $CliExe init --repo $VaultDir --encrypted
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe init failed (exit $LASTEXITCODE)" }

    $backupOut = & $CliExe backup-volume --repo $VaultDir --volume "V:\"
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe backup-volume failed (exit $LASTEXITCODE)" }
    $backupOut | ForEach-Object { Write-Host $_ }

    $snapsJson = (& $CliExe list --repo $VaultDir) | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe list failed (exit $LASTEXITCODE)" }
    $snapId = $snapsJson[0].id
    Write-Host "Captured snapshot ID: $snapId"

    Write-Host "4. Detaching src.vhdx and creating 2 GB dst.vhdx (GPT + unformatted partition, no drive letter)..."
    Run-Diskpart @"
select vdisk file="$SrcVhdx"
detach vdisk
create vdisk file="$DstVhdx" maximum=2048 type=expandable
select vdisk file="$DstVhdx"
attach vdisk
convert gpt
create partition primary
"@

    $dstDisk = Get-DiskImage -ImagePath $DstVhdx | Get-Disk
    $dstPart = $dstDisk | Get-Partition | Where-Object Type -eq 'Basic'
    $volGuidPath = $dstPart.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1
    if ($volGuidPath) {
        $restoreTarget = $volGuidPath.TrimEnd('\')
    } else {
        $restoreTarget = "\\?\GLOBALROOT\Device\Harddisk$($dstDisk.Number)\Partition$($dstPart.PartitionNumber)"
    }
    Write-Host "5. Restoring VSS snapshot $snapId into unmounted partition $restoreTarget ..."
    & $CliExe restore-volume --repo $VaultDir --id $snapId --target $restoreTarget
    if ($LASTEXITCODE -ne 0) { throw "snapgeist.exe restore-volume failed (exit $LASTEXITCODE)" }

    Write-Host "6. Re-attaching dst.vhdx, resolving drive letter, and comparing SHA-256 hashes..."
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
    Write-Host "Restored volume mounted at $RestoredRoot"

    $allMatch = $true
    foreach ($entry in $expectedHashes.GetEnumerator()) {
        $restoredFile = Join-Path $RestoredRoot $entry.Key
        $actual = (Get-FileHash $restoredFile -Algorithm SHA256).Hash
        $ok = ($actual -eq $entry.Value)
        if (-not $ok) { $allMatch = $false }
        Write-Host ("{0}: expected={1} actual={2} match={3}" -f $entry.Key, $entry.Value, $actual, $ok)
    }

    if (-not $allMatch) { throw "HASH MISMATCH DETECTED!" }
    Write-Host "SUCCESS: All VHDX VSS backup & restore SHA-256 hashes matched!" -ForegroundColor Green
} finally {
    if (Test-Path $SrcVhdx) {
        try { Run-Diskpart "select vdisk file=`"$SrcVhdx`"`ndetach vdisk" } catch {}
    }
    if (Test-Path $DstVhdx) {
        try { Run-Diskpart "select vdisk file=`"$DstVhdx`"`ndetach vdisk" } catch {}
    }
    Write-Host "7. Checking vssadmin list shadows for any leftover snapshots..."
    vssadmin list shadows
}
