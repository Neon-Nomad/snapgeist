<#
Targeted elevated check of the e2e TEST TOOLS only (not Snapgeist). One 64 MB VHDX, about a minute.

Validates, against real Windows behaviour:
  1. DiskPart command builders: create, attach, attach readonly, detach, assign mount.
  2. Folder-mount creation and removal (Remove-TestMounts).
  3. The offline VHDX reader returns exactly the bytes Windows returns for the attached disk.
  4. Attaching read-only does not change the disk.
  5. Guards reject a disk object before DiskPart runs; detaching a detached disk is a no-op.

Run from an elevated PowerShell prompt:
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\validate-e2e-tools-elevated.ps1
Only the VHDX created here is ever selected (select vdisk file=...). It is detached and deleted at the end.
#>
$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this check from an Administrator PowerShell prompt.' }

$Root = Split-Path -Parent $PSScriptRoot
$Sandbox = Join-Path $Root ('e2e-whole-disk-sandbox\tool-check-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
$Evidence = Join-Path $Sandbox 'evidence'
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null
. (Join-Path $PSScriptRoot 'e2e-whole-disk-helpers.ps1')

$Vhdx = Join-Path $Sandbox 'tool-check.vhdx'
$checks = [ordered]@{}
function Test-Step([string]$Name, [scriptblock]$Body) {
    try { $r = & $Body; $checks[$Name] = [bool]$r; if (-not $r) { Write-Host "  FAIL $Name" -ForegroundColor Red } }
    catch { $checks[$Name] = $false; $checks["$Name (error)"] = "$_"; Write-Host "  FAIL $Name : $_" -ForegroundColor Red }
}
function Get-OfflineDiskSha([string]$Tag) {
    $tmp = Join-Path $Sandbox "offline-$Tag.bin"
    [SnapgeistTest.Vhdx]::CopyRange((Assert-SandboxVhdx $Vhdx), 0, [SnapgeistTest.Vhdx]::VirtualSize($Vhdx), $tmp)
    try { (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

try {
    Write-Host 'Checking e2e test tools on a 64 MB VHDX...'
    Test-Step 'create vdisk' { Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $Vhdx 64))); Test-Path -LiteralPath $Vhdx }
    Test-Step 'attach vdisk' { Mount-TestVhdx $Vhdx; Test-VhdxAttached $Vhdx }
    Test-Step 'attached disk is a file-backed virtual disk' { $d = Get-TestDisk $Vhdx; $d.BusType -eq 'File Backed Virtual' -and $d.Size -eq 64MB }
    $dir = New-MountDir 'check'
    Test-Step 'partition, format and folder mount' {
        Invoke-Diskpart (New-DpScript @((Format-DpSelectVdisk $Vhdx), 'convert gpt', 'create partition primary', 'format fs=fat32 quick label="CHECK"', (Format-DpAssignMount $dir)))
        Set-Content -LiteralPath (Join-Path $dir 'marker.txt') 'tool check'
        Test-Path -LiteralPath (Join-Path $dir 'marker.txt')
    }
    Test-Step 'folder mounts removed before detach' {
        Remove-TestMounts $Vhdx
        $disk = Get-TestDisk $Vhdx
        -not (@(Get-Partition -DiskNumber $disk.Number | ForEach-Object { $_.AccessPaths }) | Where-Object { $_ -and $_.StartsWith($Mnt, [StringComparison]::OrdinalIgnoreCase) })
    }
    Test-Step 'detach vdisk' { Dismount-TestVhdx $Vhdx; -not (Test-VhdxAttached $Vhdx) }
    Test-Step 'detaching an already detached VHDX is a no-op' { Dismount-TestVhdx $Vhdx; $true }
    $offline1 = $null; Test-Step 'offline reader opens the detached VHDX' { $script:offline1 = Get-OfflineDiskSha 'one'; [bool]$script:offline1 }
    Test-Step 'attach vdisk readonly' { Mount-TestVhdx $Vhdx -ReadOnly; (Get-TestDisk $Vhdx).IsReadOnly }
    Test-Step 'offline reader equals Windows raw read of the whole disk' {
        $disk = Get-TestDisk $Vhdx
        (Get-RangeSha "\\.\PhysicalDrive$($disk.Number)" 0 $disk.Size) -eq $offline1
    }
    Test-Step 'detach after readonly attach' { Dismount-TestVhdx $Vhdx; -not (Test-VhdxAttached $Vhdx) }
    Test-Step 'readonly attach left the disk unchanged (offline before == after)' { (Get-OfflineDiskSha 'two') -eq $offline1 }
    Test-Step 'guards reject a disk object before DiskPart runs' {
        $obj = Get-Disk | Select-Object -First 1
        $refused = 0
        foreach ($action in @({ Mount-TestVhdx $obj }, { Dismount-TestVhdx $obj }, { Format-DpSelectVdisk $obj })) { try { & $action } catch { if ("$_" -match 'CimInstance') { $refused++ } } }
        $refused -eq 3
    }
} finally {
    try { Dismount-TestVhdx $Vhdx } catch { Write-Host "cleanup detach failed: $_" -ForegroundColor Red }
    if (-not (Test-VhdxAttached $Vhdx)) { Remove-Item -LiteralPath $Vhdx -Force -ErrorAction SilentlyContinue }
    $checks | ConvertTo-Json | Set-Content (Join-Path $Evidence 'tool-check-results.json')
    $checks | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}
$failed = @($checks.GetEnumerator() | Where-Object { $_.Value -is [bool] -and -not $_.Value })
if ($failed.Count) { Write-Host "TOOL CHECK FAILED: $($failed.Name -join ', '). Evidence: $Evidence" -ForegroundColor Red; exit 1 }
Write-Host "TOOL CHECK PASSED ($($checks.Count) checks). Evidence: $Evidence" -ForegroundColor Green
