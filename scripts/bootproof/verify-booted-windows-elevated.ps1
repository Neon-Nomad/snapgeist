<#
Snapgeist restore-and-boot proof, elevated script B: verify the restored Windows AFTER it booted.

Attaches ONLY restored.vhd, READ-ONLY, and checks from the disk itself:
  - the known test files still match their recorded SHA-256 hashes;
  - the source's first-sign-in marker is present (the restored system is the installed one);
  - Windows' own System event log records an OS start (Kernel-General 12) AFTER the restore time,
    a clean shutdown after it (Kernel-General 13), and no NTFS/disk errors since the restore.

Run from an elevated PowerShell prompt:
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootproof\verify-booted-windows-elevated.ps1 -State <...\source-vm.json>
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$State)
$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script from an Administrator PowerShell prompt.' }

if (-not (Test-Path -LiteralPath $State)) { throw "State file not found: $State" }
$srcState = Get-Content -LiteralPath $State -Raw | ConvertFrom-Json
$Sandbox = $srcState.WorkDir
$Evidence = Join-Path $Sandbox ('evidence-B-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null

Import-Module (Join-Path $PSScriptRoot 'BootProof.psm1') -Force
Invoke-PrerequisiteTests @((Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.Tests.ps1'), (Join-Path $PSScriptRoot 'BootProof.Tests.ps1')) (Join-Path $Evidence 'prerequisite-tests.log')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.ps1')

$proof = Get-Content -LiteralPath (Join-Path $Sandbox 'proof-data.json') -Raw | ConvertFrom-Json
$bootPath = Join-Path $Sandbox 'boot.json'
if (-not (Test-Path -LiteralPath $bootPath)) { throw 'boot.json not found; boot the restored disk first (boot-restored-windows.ps1)' }
$boot = Get-Content -LiteralPath $bootPath -Raw | ConvertFrom-Json
$RestoredVhd = Assert-SandboxVirtualDisk $proof.RestoredVhd
$SourceVhd = Assert-SandboxVirtualDisk $srcState.VhdPath
$afterRecordId = [long]$proof.SystemLogLastRecordIdAtRestore
$results = [ordered]@{}

function Get-Sha256([string]$Path) {
    $s = [IO.File]::OpenRead($Path)
    try { [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($s)) -replace '-' } finally { $s.Dispose() }
}

try {
    if (Test-VhdxAttached $SourceVhd) { throw 'The SOURCE disk is attached; refusing to attach the restored disk alongside it (identical GUIDs)' }
    if (-not $proof.SystemLogLastRecordIdAtRestore) { throw 'proof-data.json lacks SystemLogLastRecordIdAtRestore (rerun script A)' }
    $results['restored_vm_shut_down'] = [bool]$boot.ShutdownUtc
    $results['restored_vm_powered_off_by_windows_not_forced'] = ($boot.ShutdownWasForced -eq $false)
    $results['boot_screenshots_info'] = "$(@($boot.Screenshots).Count)"
    $osDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) | Get-Disk).Number

    Mount-TestVhdx $RestoredVhd -ReadOnly
    $disk = Get-TestDisk $RestoredVhd
    if ($disk.Number -eq $osDisk) { throw 'SAFETY: restored disk resolved to the OS disk' }
    $vol = Get-PartitionVolumePath $disk.Number ([int]$proof.CPartitionNumber)

    foreach ($f in $proof.TestFiles) {
        $p = Join-Path $vol $f.Path
        $results["test_file_intact_$(Split-Path -Leaf $f.Path)"] = ([IO.File]::Exists($p) -and (Get-Sha256 $p) -eq $f.Sha256)
    }
    $results['first_sign_in_marker_present'] = [IO.File]::Exists((Join-Path $vol 'SnapgeistFirstLogon.txt'))

    $logCopy = Join-Path $Evidence 'System.evtx'
    $results['backup_privilege_enabled'] = (Enable-BackupPrivilege)
    Copy-FileWithBackupSemantics (Join-Path $vol 'Windows\System32\winevt\Logs\System.evtx') $logCopy
    $events = @(Get-WinEvent -Path $logCopy -ErrorAction Stop | Where-Object { [long]$_.RecordId -gt $afterRecordId })
    $events | Select-Object RecordId, TimeCreated, Id, ProviderName, LevelDisplayName, Message | Export-Csv -NoTypeInformation -LiteralPath (Join-Path $Evidence 'system-events-after-restore.csv')
    $eval = Test-BootEvents $events $afterRecordId
    $results['windows_started_after_restore'] = $eval.Started
    $results['windows_first_start_record_info'] = "$($eval.FirstStartRecordId)"
    $results['windows_last_start_record_info'] = "$($eval.LastStartRecordId)"
    $results['windows_start_count_info'] = "$($eval.StartCount)"
    $results['forced_power_offs_logged_info'] = "$($eval.UnexpectedShutdowns)"
    $results['records_before_first_start_info'] = "$($eval.RecordsBeforeFirstStart)"
    $results['windows_clean_shutdown_after_start'] = $eval.CleanShutdown
    $results['no_filesystem_or_disk_errors_after_restore'] = (@($eval.DiskErrors).Count -eq 0)
} finally {
    try { Dismount-TestVhdx $RestoredVhd } catch { $results['cleanup_detach_restored'] = $false; Add-Content (Join-Path $Evidence 'steps.log') "  cleanup detach failed: $_" }
    $results | ConvertTo-Json | Set-Content (Join-Path $Evidence 'results.json')
    $results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}
$failed = @($results.GetEnumerator() | Where-Object { $_.Value -is [bool] -and -not $_.Value })
if ($failed.Count) { throw "FAILED checks: $($failed.Name -join ', '). Evidence: $Evidence" }
Write-Host "SCRIPT B PASSED: the restored Windows booted, shut down cleanly, and its data verified. Evidence: $Evidence" -ForegroundColor Green
