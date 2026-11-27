<#
Snapgeist restore-and-boot proof, elevated script A.

Using the powered-off Windows 11 source VM's disk (source.vhd):
  1. Adds known test files to its C: drive and records the partition layout and boot file.
  2. Hashes every file on C: (source manifest).
  3. Backs up the whole disk with Snapgeist (backup-disk) and verifies every snapshot.
  4. DETACHES THE SOURCE, then restores onto a brand-new blank disk (restored.vhd).
  5. Verifies the restored disk offline: layout, partition/disk GUIDs, every file on C:, EFI boot file.

Run from an elevated PowerShell prompt:
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootproof\backup-restore-windows-elevated.ps1 -State <...\source-vm.json>

Only the two .vhd files inside the proof's work folder are ever selected (select vdisk file=...). The source
and restored disks are never attached at the same time (identical GUIDs would make Windows rewrite one).
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$State)
$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script from an Administrator PowerShell prompt.' }

$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Cli = Join-Path $Root 'target\x86_64-pc-windows-gnu\debug\snapgeist.exe'
$VBox = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
if (-not (Test-Path -LiteralPath $State)) { throw "State file not found: $State" }
$srcState = Get-Content -LiteralPath $State -Raw | ConvertFrom-Json
$Sandbox = $srcState.WorkDir
$Evidence = Join-Path $Sandbox ('evidence-A-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null

# Prerequisite: all non-elevated tests for the harness and the boot proof must pass before any disk is touched.
Import-Module (Join-Path $PSScriptRoot 'BootProof.psm1') -Force
Invoke-PrerequisiteTests @((Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.Tests.ps1'), (Join-Path $PSScriptRoot 'BootProof.Tests.ps1')) (Join-Path $Evidence 'prerequisite-tests.log')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.ps1')
Import-Module (Join-Path $PSScriptRoot 'BootProof.psm1') -Force

$SourceVhd = Assert-SandboxVirtualDisk $srcState.VhdPath
$RestoredVhd = Assert-SandboxVirtualDisk (Join-Path $Sandbox 'restored.vhd')
$Repo = Join-Path $Sandbox 'repo.adimg'
$GuidBasic = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
$GuidEsp = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$results = [ordered]@{}

function Write-Step([string]$Text) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $Text"; Add-Content (Join-Path $Evidence 'steps.log') $Text }
function Invoke-Snapgeist([string]$Name, [string[]]$Arguments, [int]$TimeoutMinutes = 30) {
    $r = Invoke-NativeProcess $Cli $Arguments $TimeoutMinutes
    Set-Content -LiteralPath (Join-Path $Evidence "$Name.log") -Value $r.StdOut
    if ($r.StdErr) { Set-Content -LiteralPath (Join-Path $Evidence "$Name.stderr.log") -Value $r.StdErr }
    Add-Content (Join-Path $Evidence 'steps.log') "  $Name exit $($r.ExitCode)"
    if ($r.ExitCode -ne 0) { throw "snapgeist $Name failed (exit $($r.ExitCode)): $($r.StdErr.Trim())" }
    $r.StdOut
}
function Read-DiskBytes([int]$DiskNumber, [long]$Offset, [int]$Length) {
    $tmp = Join-Path $Evidence ("bytes-{0}.bin" -f [guid]::NewGuid().ToString('N'))
    try { Copy-RangeToFile "\\.\PhysicalDrive$DiskNumber" $Offset $Length $tmp; [IO.File]::ReadAllBytes($tmp) } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
function Get-Layout([int]$DiskNumber) {
    Update-HostStorageCache
    @(Get-Partition -DiskNumber $DiskNumber | Sort-Object Offset | Select-Object PartitionNumber, Offset, Size, GptType, Guid)
}

try {
    if (-not (Test-Path -LiteralPath $Cli)) { throw "Snapgeist CLI not found: $Cli" }
    if (Test-Path -LiteralPath $RestoredVhd) { throw "A restored disk already exists; use a fresh source VM work folder: $RestoredVhd" }
    if (Test-Path -LiteralPath $Repo) { throw "A repository already exists in this work folder: $Repo" }
    # The clean install must be preserved as the reusable baseline BEFORE test data is written into it.
    $baselineJson = @(Get-ChildItem -LiteralPath (Join-Path $Root 'e2e-whole-disk-sandbox\baselines') -Filter '*.json' -ErrorAction SilentlyContinue |
        Where-Object { (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).CreatedFromVm -eq $srcState.VmName })
    if ($baselineJson.Count -ne 1) { throw "No clean baseline recorded for $($srcState.VmName). Run new-windows-source-vm.ps1 -Phase Baseline first." }
    $results['clean_baseline_preserved_first'] = $true
    $vmInfo = Invoke-NativeProcess $VBox @('showvminfo', $srcState.VmName, '--machinereadable')
    if ($vmInfo.StdOut -notmatch 'VMState="poweroff"') { throw "Source VM $($srcState.VmName) must be powered off" }
    $osDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) | Get-Disk).Number
    $env:SNAPGEIST_PASSPHRASE = 'bootproof-public-test-passphrase'

    # 1. Source: layout, C: partition, encryption check, boot file, test data.
    Write-Step 'Attaching source disk'
    Mount-TestVhdx $SourceVhd
    $srcDisk = Get-TestDisk $SourceVhd
    if ($srcDisk.Number -eq $osDisk) { throw 'SAFETY: source resolved to the OS disk' }
    $srcParts = Get-Layout $srcDisk.Number
    $srcParts | ConvertTo-Json | Set-Content (Join-Path $Evidence 'source-partitions.json')
    $cPart = @($srcParts | Where-Object GptType -eq $GuidBasic | Sort-Object Size -Descending)[0]
    $espPart = @($srcParts | Where-Object GptType -eq $GuidEsp)
    if (-not $cPart -or $espPart.Count -ne 1) { throw 'Source layout lacks a basic data (C:) partition or a single ESP' }
    $espPart = $espPart[0]
    $boot = Read-DiskBytes $srcDisk.Number ([long]$cPart.Offset) 512
    $oem = [Text.Encoding]::ASCII.GetString($boot, 3, 8)
    $results['source_c_is_plain_ntfs_not_bitlocker'] = ($oem -eq 'NTFS    ')
    if ($oem -ne 'NTFS    ') { throw "Source C: is not plain NTFS (boot sector OEM '$oem'); it may be BitLocker-encrypted. Nothing was backed up." }
    $srcEsp = Join-Path $Evidence 'source-esp.img'
    Copy-RangeToFile "\\.\PhysicalDrive$($srcDisk.Number)" ([long]$espPart.Offset) ([long]$espPart.Size) $srcEsp
    $srcBootSha = [SnapgeistTest.Fat32Reader]::FileSha256($srcEsp, 'EFI/BOOT/BOOTX64.EFI')

    Write-Step 'Writing known test files to the source C: drive'
    $cDir = New-MountDir 'source-c'
    Add-PartitionAccessPath -DiskNumber $srcDisk.Number -PartitionNumber $cPart.PartitionNumber -AccessPath "$cDir\"
    # The source must be a completed install: the first-boot answer file writes this marker at first sign-in.
    $results['source_first_sign_in_completed'] = (Test-Path -LiteralPath (Join-Path $cDir 'SnapgeistFirstLogon.txt'))
    if (-not $results['source_first_sign_in_completed']) { Remove-TestMount $srcDisk.Number $cPart.PartitionNumber "$cDir\"; throw 'Source Windows has not completed first sign-in (no C:\SnapgeistFirstLogon.txt). Nothing was backed up.' }
    $proofDir = Join-Path $cDir 'SnapgeistProof'
    New-Item -ItemType Directory -Force -Path $proofDir | Out-Null
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $testFiles = foreach ($spec in @(@{ Name = 'small-1MB.bin'; Size = 1MB }, @{ Name = 'medium-50MB.bin'; Size = 50MB }, @{ Name = 'large-200MB.bin'; Size = 200MB })) {
        $bytes = New-Object byte[] $spec.Size; $rng.GetBytes($bytes)
        $f = Join-Path $proofDir $spec.Name; [IO.File]::WriteAllBytes($f, $bytes)
        [pscustomobject]@{ Path = "SnapgeistProof\$($spec.Name)"; Bytes = $spec.Size; Sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $f).Hash }
    }
    $testFiles | ForEach-Object { "$($_.Sha256)  $($_.Path)" } | Set-Content (Join-Path $proofDir 'manifest.txt')
    $results['test_files_written'] = (@($testFiles).Count -eq 3)
    Remove-TestMount $srcDisk.Number $cPart.PartitionNumber "$cDir\"

    Write-Step 'Hashing every file on the source C: drive (this takes several minutes)'
    $results['backup_privilege_enabled'] = (Enable-BackupPrivilege)
    $srcManifest = New-FileManifest (Get-PartitionVolumePath $srcDisk.Number $cPart.PartitionNumber)
    Export-FileManifest $srcManifest (Join-Path $Evidence 'source-c-manifest.tsv')
    $results['source_files_hashed'] = $srcManifest.Count
    $results['source_files_unreadable_info'] = "$(@($srcManifest.Values | Where-Object { $_ -like 'UNREADABLE:*' }).Count)"

    # Free space on the recovery volume, recorded because VSS needs shadow storage there (a nearly full
    # recovery partition is common on real PCs, so a failure here would be a genuine product finding).
    $recPart = @($srcParts | Where-Object GptType -eq '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}')
    if ($recPart.Count -eq 1) { $results['recovery_volume_free_bytes_info'] = "$((Get-Partition -DiskNumber $srcDisk.Number -PartitionNumber $recPart[0].PartitionNumber | Get-Volume).SizeRemaining)" }

    # 2. Back up the whole disk with Snapgeist.
    Write-Step 'Backing up the whole source disk with Snapgeist'
    $info = Invoke-Snapgeist 'disk-info' @('disk-info', '--disk', "$($srcDisk.Number)") | ConvertFrom-Json
    $results['disk_info_real_length'] = ($info.identity.geometry.length_bytes -eq $srcDisk.Size)
    Invoke-Snapgeist 'init' @('init', '--repo', $Repo, '--encrypted') | Out-Null
    Invoke-Snapgeist 'backup-disk' @('backup-disk', '--repo', $Repo, '--disk', "$($srcDisk.Number)") 120 | Out-Null
    $bundles = @((Invoke-Snapgeist 'list-bundles' @('list-bundles', '--repo', $Repo) | ConvertFrom-Json) | ForEach-Object { $_ })
    if ($bundles.Count -ne 1) { throw "Expected exactly one whole-disk bundle, found $($bundles.Count)" }
    $bundle = $bundles[0]
    foreach ($rec in $bundle.partitions) { Invoke-Snapgeist "verify-$($rec.partition_number)" @('verify', '--repo', $Repo, '--id', "$($rec.volume_snapshot_id)") | Out-Null }
    $results['all_snapshots_verified'] = $true
    $sourceSize = [long]$srcDisk.Size; $sourceGuid = $srcDisk.Guid

    # 3. Detach the source BEFORE the destination exists or is attached.
    Write-Step 'Detaching the source disk'
    Dismount-TestVhdx $SourceVhd
    $results['source_detached_before_restore'] = -not (Test-VhdxAttached $SourceVhd)
    if (Test-VhdxAttached $SourceVhd) { throw 'Source disk is still attached; refusing to attach the restored disk' }

    # 4. Restore onto a brand-new blank disk of the same size.
    Write-Step 'Restoring onto a new blank disk'
    Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $RestoredVhd ([long]($sourceSize / 1MB)))))
    Mount-TestVhdx $RestoredVhd
    $dstDisk = Get-TestDisk $RestoredVhd
    if ($dstDisk.Number -eq $osDisk) { throw 'SAFETY: restored disk resolved to the OS disk' }
    $out = Invoke-Snapgeist 'restore-disk' @('restore-disk', '--repo', $Repo, '--id', "$($bundle.id)", '--target', "\\.\PhysicalDrive$($dstDisk.Number)") 120
    $results['restore_read_back_verified'] = [bool]($out -match 'Read-back verified \d+ bytes')
    $restoredUtc = (Get-Date).ToUniversalTime()
    Dismount-TestVhdx $RestoredVhd

    # 5. Verify the restored disk offline, attached read-only (Windows cannot change it).
    Write-Step 'Verifying the restored disk (read-only)'
    Mount-TestVhdx $RestoredVhd -ReadOnly
    $dstDisk = Get-TestDisk $RestoredVhd
    $dstParts = Get-Layout $dstDisk.Number
    $dstParts | ConvertTo-Json | Set-Content (Join-Path $Evidence 'restored-partitions.json')
    $layoutOk = ($dstParts.Count -eq $srcParts.Count)
    for ($i = 0; $layoutOk -and $i -lt $srcParts.Count; $i++) {
        $layoutOk = ($dstParts[$i].Offset -eq $srcParts[$i].Offset) -and ($dstParts[$i].Size -eq $srcParts[$i].Size) -and ($dstParts[$i].GptType -eq $srcParts[$i].GptType) -and ($dstParts[$i].Guid -eq $srcParts[$i].Guid)
    }
    $results['restored_layout_and_partition_guids_match'] = $layoutOk
    $results['restored_disk_guid_preserved'] = ($dstDisk.Guid -eq $sourceGuid)
    $dstEsp = Join-Path $Evidence 'restored-esp.img'
    Copy-RangeToFile "\\.\PhysicalDrive$($dstDisk.Number)" ([long]$espPart.Offset) ([long]$espPart.Size) $dstEsp
    $results['restored_boot_file_matches_source'] = ([SnapgeistTest.Fat32Reader]::FileSha256($dstEsp, 'EFI/BOOT/BOOTX64.EFI') -eq $srcBootSha)

    Write-Step 'Hashing every file on the restored C: drive (this takes several minutes)'
    $dstManifest = New-FileManifest (Get-PartitionVolumePath $dstDisk.Number $cPart.PartitionNumber)
    Export-FileManifest $dstManifest (Join-Path $Evidence 'restored-c-manifest.tsv')
    $cmp = Compare-FileManifests $srcManifest $dstManifest @(Get-VssExclusionRules -NonSystemVolume)
    $cmp | ConvertTo-Json -Depth 3 | Set-Content (Join-Path $Evidence 'c-drive-comparison.json')
    $results['restored_c_files_match'] = $cmp.Pass
    $results['restored_c_missing_info'] = "$(@($cmp.Missing).Count)"
    $results['restored_c_changed_info'] = "$(@($cmp.Changed).Count)"
    $results['restored_c_extra_info'] = "$(@($cmp.Extra).Count)"
    $results['restored_c_vss_excluded_info'] = (@($cmp.Excluded) -join '; ')
    $results['restored_c_unverified_info'] = "$(@($cmp.Unverified).Count)"
    # The restored System event log's last record number: script B counts only newer records, so the
    # restored boot is identified without comparing the guest's clock with the host's.
    $logCopy = Join-Path $Evidence 'restored-System-at-restore.evtx'
    Copy-FileWithBackupSemantics (Join-Path (Get-PartitionVolumePath $dstDisk.Number $cPart.PartitionNumber) 'Windows\System32\winevt\Logs\System.evtx') $logCopy
    $lastRecordId = [long](Get-WinEvent -Path $logCopy -MaxEvents 1 -ErrorAction Stop).RecordId
    $results['restored_system_log_last_record_info'] = "$lastRecordId"
    $results['test_files_restored_intact'] = (@($testFiles | Where-Object { $dstManifest[$_.Path] -ne $_.Sha256 }).Count -eq 0)

    [ordered]@{ SourceVm = $srcState.VmName; SourceVhd = $SourceVhd; RestoredVhd = $RestoredVhd; RestoredUtc = $restoredUtc.ToString('o')
        SystemLogLastRecordIdAtRestore = $lastRecordId; BundleId = "$($bundle.id)"; CPartitionNumber = $cPart.PartitionNumber; EspOffset = [long]$espPart.Offset; EspSize = [long]$espPart.Size
        SourceBootSha256 = $srcBootSha; TestFiles = @($testFiles) } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $Sandbox 'proof-data.json')
} finally {
    foreach ($v in @($SourceVhd, $RestoredVhd)) {
        try { Dismount-TestVhdx $v } catch { $results["cleanup_detach_$(Split-Path -Leaf $v)"] = $false; Add-Content (Join-Path $Evidence 'steps.log') "  cleanup detach failed for ${v}: $_" }
    }
    Remove-Item Env:SNAPGEIST_PASSPHRASE -ErrorAction SilentlyContinue
    $results | ConvertTo-Json | Set-Content (Join-Path $Evidence 'results.json')
    $results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}
$failed = @($results.GetEnumerator() | Where-Object { $_.Value -is [bool] -and -not $_.Value })
if ($failed.Count) { throw "FAILED checks: $($failed.Name -join ', '). Evidence: $Evidence" }
Write-Host "SCRIPT A PASSED. The restored disk is ready to boot: $RestoredVhd. Evidence: $Evidence" -ForegroundColor Green
