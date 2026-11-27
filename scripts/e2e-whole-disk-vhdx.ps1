<#
Snapgeist whole-disk correctness and safety acceptance test on VHDX virtual disks.

Exercises the real Windows paths: IOCTL geometry/identity, volume-extent mapping, per-volume VSS,
raw ESP/MSR capture, destination capacity checks, identity revalidation, volume locking, GPT
relocation and post-write read-back verification. It never selects a physical disk: every diskpart
selection is `select vdisk file=...`, and every restore target is verified to be the PhysicalDrive
backed by this script's own VHDX file. No drive letters are used.

Byte-exact checks run while each restored disk is attached READ-ONLY, so Windows cannot modify it
first. The disk is then attached read-write only to record (not excuse) any changes Windows makes.

Run from an elevated PowerShell prompt:
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\e2e-whole-disk-vhdx.ps1

Evidence (JSON, logs, byte-level diffs) is written to e2e-whole-disk-sandbox\evidence-<timestamp>.
This proves disk-level restore correctness on virtual disks. It does NOT prove that a restored
Windows installation boots; that needs a separate boot test of a restored Windows system.
#>
[CmdletBinding()]
param([switch]$KeepSandbox)
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this test from an Administrator PowerShell prompt (diskpart, VSS and raw disk access require it).' }

$Root = Split-Path -Parent $PSScriptRoot
$Cli = Join-Path $Root 'target\x86_64-pc-windows-gnu\debug\snapgeist.exe'
if (-not (Test-Path $Cli)) { throw "CLI not found at $Cli. Build it: cargo +stable-x86_64-pc-windows-gnu build -p ad-cli --target x86_64-pc-windows-gnu" }
$BootFile = Join-Path $env:windir 'Boot\EFI\bootmgfw.efi'
if (-not (Test-Path $BootFile)) { throw "Windows boot manager not found at $BootFile" }
$Sandbox = Join-Path $Root 'e2e-whole-disk-sandbox'
$Evidence = Join-Path $Sandbox ("evidence-" + (Get-Date -Format 'yyyyMMddTHHmmss'))
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null
# Prerequisite: every non-elevated harness test must pass before any disk is touched. They run in a
# fresh PowerShell process (Add-Type classes cannot be reloaded within one session).
$testsFile = Join-Path $PSScriptRoot 'e2e-whole-disk-helpers.Tests.ps1'
$prereqLog = Join-Path $Evidence 'prerequisite-tests.log'
if (-not (Test-Path -LiteralPath $testsFile)) { throw "Prerequisite tests not found: $testsFile" }
if ($testsFile.Contains("'")) { throw "Unsupported character in path: $testsFile" }
Write-Host "[$(Get-Date -Format HH:mm:ss)] Running prerequisite harness tests (no disks are touched)"
$ErrorActionPreference = 'Continue'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Script '$testsFile' -EnableExit" 2>&1 | ForEach-Object { "$_" } | Set-Content -LiteralPath $prereqLog
$prereqExit = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($prereqExit -ne 0) { throw "Prerequisite harness tests failed ($prereqExit failing). Nothing was attached or written. See $prereqLog" }
$Repo = Join-Path $Sandbox 'repo.adimg'
$Src = Join-Path $Sandbox 'src.vhdx'
$Small = Join-Path $Sandbox 'dst-small.vhdx'
$Fit = Join-Path $Sandbox 'dst-fit.vhdx'
$Large = Join-Path $Sandbox 'dst-large.vhdx'
$Probe = Join-Path $Sandbox 'dst-probe.vhdx'
$AllVhdx = @($Src, $Small, $Probe, $Fit, $Large)
$results = [ordered]@{}
$KeepEspImages = $false
$env:SNAPGEIST_PASSPHRASE = 'e2e-whole-disk-public-test-passphrase'
$GuidEsp = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$GuidMsr = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
$GuidData = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
$GuidRecovery = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$BootPaths = @('EFI/BOOT/BOOTX64.EFI', 'EFI/SNAPTEST/BOOTMGFW.EFI')

. (Join-Path $PSScriptRoot 'e2e-whole-disk-helpers.ps1')

function Write-Step([string]$Text) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $Text"; Add-Content (Join-Path $Evidence 'steps.log') $Text }
function Get-OnePartition($Parts, [string]$Type, [string]$Where) {
    $found = @($Parts | Where-Object GptType -eq $Type)
    if ($found.Count -ne 1) { throw "Expected exactly one partition of type $Type on the $Where disk, found $($found.Count). See *-partitions.json in the evidence folder." }
    $found[0]
}
function Get-PartitionByMount([int]$DiskNumber, [string]$Dir) {
    $p = Get-Partition -DiskNumber $DiskNumber | Where-Object { @($_.AccessPaths) -contains "$Dir\" }
    if (@($p).Count -ne 1) { throw "Could not find the partition mounted at $Dir" }
    $p
}
function Get-VolumePath([int]$DiskNumber, [int]$PartitionNumber) {
    # Volumes arrive a moment after a disk is attached; wait up to 30 s for the GUID path.
    for ($i = 0; $i -lt 60; $i++) {
        $ap = @((Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber).AccessPaths) | Where-Object { $_ -like '\\?\Volume{*' } | Select-Object -First 1
        if ($ap -and [IO.Directory]::Exists($ap)) { return $ap }
        Start-Sleep -Milliseconds 500
    }
    throw "Volume for disk $DiskNumber partition $PartitionNumber did not appear"
}
function Invoke-Cli([string]$Name, [string[]]$Arguments, [switch]$ExpectFailure) {
    # stdout and stderr are captured separately, so parsed output (JSON) never contains diagnostics.
    $r = Invoke-NativeProcess $Cli $Arguments
    Set-Content -LiteralPath (Join-Path $Evidence "$Name.log") -Value $r.StdOut
    if ($r.StdErr) { Set-Content -LiteralPath (Join-Path $Evidence "$Name.stderr.log") -Value $r.StdErr }
    Add-Content (Join-Path $Evidence 'steps.log') "  $Name exit $($r.ExitCode)"
    if ($ExpectFailure) {
        if ($r.ExitCode -eq 0) { throw "$Name unexpectedly succeeded" }
        return @(($r.StdOut + "`n" + $r.StdErr) -split "`r?`n")
    }
    if ($r.ExitCode -ne 0) { throw "$Name failed (exit $($r.ExitCode)): $($r.StdErr)" }
    @($r.StdOut -split "`r?`n")
}
function Get-DiskRangeSha([int]$DiskNumber, [long]$Offset, [long]$Length) { Get-RangeSha "\\.\PhysicalDrive$DiskNumber" $Offset $Length }
function Test-BootFiles($Image) {
    $Image = Assert-DevicePath $Image
    # Boot files read from raw FAT32 sectors by an independent reader, compared with Windows' original.
    foreach ($p in $BootPaths) { if ([SnapgeistTest.Fat32Reader]::FileSha256($Image, $p) -ne $BootSha) { return $false } }
    $true
}
function Test-VolumeClean([int]$DiskNumber, [int]$PartitionNumber, [string]$Name) {
    # Read-only online scan; no repair is attempted. A scan error counts as a failed check.
    try {
        $r = "$(Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber | Get-Volume | Repair-Volume -Scan)"
        Add-Content (Join-Path $Evidence 'volume-scans.log') "$Name : $r"
        $r -eq 'NoErrorsFound'
    } catch { Add-Content (Join-Path $Evidence 'volume-scans.log') "$Name : ERROR $_"; $false }
}
function Get-OfflineSha($Vhdx, [long]$Offset, [long]$Length, [string]$Tag) {
    # Reads virtual-disk bytes straight from a detached VHDX file (nothing attached or mounted).
    $tmp = Join-Path $Sandbox "offline-$Tag.bin"
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    try { [SnapgeistTest.Vhdx]::CopyRange((Assert-SandboxVhdx $Vhdx), $Offset, $Length, $tmp); (Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
function Measure-WindowsChange([string]$Name, $Vhdx, [datetime]$From, [datetime]$To) {
    # Offline view of the ESP after Windows has had the disk: list every byte changed since the
    # capture, validate the change against the established rule, and date it from the disk itself.
    try {
        $img = Join-Path $Sandbox "esp-$Name-offline.img"
        Remove-Item $img -Force -ErrorAction SilentlyContinue
        [SnapgeistTest.Vhdx]::CopyRange((Assert-SandboxVhdx $Vhdx), $espOffset, $espLength, $img)
        $count = [SnapgeistTest.DiffList]::ListAll($EspCaptured, $img, (Join-Path $Evidence "esp-$Name-windows-changes.tsv"))
        $results["${Name}_offline_esp_bytes_changed_since_capture"] = $count
        $rule = [SnapgeistTest.FatChangeRule]::Validate($EspCaptured, $img)
        $results["${Name}_windows_change_rule"] = $rule
        $results["${Name}_windows_changes_only_new_svi_in_free_space"] = $rule.StartsWith('ok')
        $results["${Name}_offline_boot_files_match_windows"] = Test-BootFiles $img
        $sviPresent = $true
        try { $null = [SnapgeistTest.Fat32Locate]::Entry([IO.File]::ReadAllBytes($img), 'SYSTEM~1') } catch { $sviPresent = $false }
        $results["${Name}_svi_present"] = "$sviPresent"
        if ($count -gt 0 -and $sviPresent) {
            $created = [SnapgeistTest.FatTimes]::Created($img, 'SYSTEM~1')
            $at = [datetime]::ParseExact($created, 'yyyy-MM-dd HH:mm:ss.ff', [Globalization.CultureInfo]::InvariantCulture)
            $results["${Name}_svi_created_local_time"] = $created
            $results["${Name}_window"] = "{0:HH:mm:ss.ff} .. {1:HH:mm:ss.ff}" -f $From, $To
            # FAT times have 10 ms resolution here but come from a separate clock read; allow 2 s.
            $results["${Name}_svi_created_inside_window"] = (($at -ge $From.AddSeconds(-2)) -and ($at -le $To.AddSeconds(2)))
        }
        return $img
    } catch {
        $results["${Name}_offline_inspection"] = $false
        $results["${Name}_offline_inspection_error"] = "$_"
        return $null
    }
}
function Compare-WindowsChanges([string]$A, [string]$B) {
    # Same changed offsets and captured values on both disks; restored values may differ only in
    # FAT directory-entry timestamp fields (entry bytes 13..19 and 22..25).
    if (-not (Test-Path $A) -or -not (Test-Path $B)) { return @{ SameOffsets = $false; OnlyTimestamps = $false; Detail = 'change lists missing' } }
    $ra = @(Get-Content $A | Select-Object -Skip 1 | ForEach-Object { , ($_.TrimEnd("`r").Split("`t")) })
    $rb = @(Get-Content $B | Select-Object -Skip 1 | ForEach-Object { , ($_.TrimEnd("`r").Split("`t")) })
    if ($ra.Count -ne $rb.Count) { return @{ SameOffsets = $false; OnlyTimestamps = $false; Detail = "$($ra.Count) vs $($rb.Count) changed bytes" } }
    $timestampFields = @(13, 14, 15, 16, 17, 18, 19, 22, 23, 24, 25)
    $same = $true; $onlyTs = $true; $differ = 0; $fields = @{}
    for ($i = 0; $i -lt $ra.Count; $i++) {
        if ($ra[$i][0] -ne $rb[$i][0] -or $ra[$i][2] -ne $rb[$i][2]) { $same = $false; break }
        if ($ra[$i][3] -ne $rb[$i][3]) {
            $differ++; $f = [int]([int64]$ra[$i][0] % 32); $fields[$f] = 1 + [int]$fields[$f]
            if ($timestampFields -notcontains $f) { $onlyTs = $false }
        }
    }
    $detail = "$($ra.Count) changed bytes per disk; $differ differ between disks, at directory-entry field offsets " + (($fields.Keys | Sort-Object | ForEach-Object { "$_ (x$($fields[$_]))" }) -join ', ')
    @{ SameOffsets = $same; OnlyTimestamps = ($same -and $onlyTs); Detail = $detail }
}

try {
    foreach ($v in $AllVhdx) { if (Test-Path $v) { Dismount-TestVhdx $v } }
    Remove-Item $AllVhdx -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $Sandbox 'esp-*') -Force -ErrorAction SilentlyContinue
    if (Test-Path $Repo) { Remove-Item $Repo -Recurse -Force }
    $BootSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $BootFile).Hash

    # 1. Source: Windows-made MSR, ESP (FAT32 with real boot files), NTFS data, NTFS recovery,
    #    ~530 MB trailing unallocated. ESP and recovery are created as data partitions so their files
    #    can be written through folder mounts (Windows refuses mounts on ESP/recovery types), then
    #    unmounted and converted to their real types with the usual attributes.
    Write-Step 'Creating source virtual disk'
    $srcEspDir = New-MountDir 'src-esp'
    $srcDataDir = New-MountDir 'src-data'
    $srcRecDir = New-MountDir 'src-recovery'
    Invoke-Diskpart (New-DpScript @(
        (Format-DpCreateVdisk $Src 2048),
        (Format-DpSelectVdisk $Src),
        'attach vdisk',
        'convert gpt',
        'create partition primary size=100',
        'format fs=fat32 quick label="ESP"',
        (Format-DpAssignMount $srcEspDir),
        'create partition primary size=800',
        'format fs=ntfs quick label="Data"',
        (Format-DpAssignMount $srcDataDir),
        'create partition primary size=600',
        'format fs=ntfs quick label="Recovery"',
        (Format-DpAssignMount $srcRecDir)))
    New-Item -ItemType Directory -Force (Join-Path $srcEspDir 'EFI\BOOT'), (Join-Path $srcEspDir 'EFI\SNAPTEST') | Out-Null
    Copy-Item -LiteralPath $BootFile -Destination (Join-Path $srcEspDir 'EFI\BOOT\BOOTX64.EFI')
    Copy-Item -LiteralPath $BootFile -Destination (Join-Path $srcEspDir 'EFI\SNAPTEST\BOOTMGFW.EFI')
    New-Item -ItemType Directory -Force (Join-Path $srcDataDir 'Docs'), (Join-Path $srcDataDir 'Photos') | Out-Null
    Set-Content (Join-Path $srcDataDir 'Docs\plan.txt') ("Snapgeist whole-disk acceptance payload`n" * 500)
    $random = New-Object byte[] 2MB; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($random)
    [IO.File]::WriteAllBytes((Join-Path $srcDataDir 'Photos\random.bin'), $random)
    Set-Content (Join-Path $srcRecDir 'recovery-marker.txt') "recovery partition marker $(New-Guid)"
    $srcData = Get-TreeHashes $srcDataDir
    $srcRecovery = Get-TreeHashes $srcRecDir
    $srcDisk = Get-TestDisk $Src
    $espPart = Get-PartitionByMount $srcDisk.Number $srcEspDir
    $recPart = Get-PartitionByMount $srcDisk.Number $srcRecDir
    Remove-TestMount $srcDisk.Number $espPart.PartitionNumber "$srcEspDir\"
    Remove-TestMount $srcDisk.Number $recPart.PartitionNumber "$srcRecDir\"
    Invoke-Diskpart (New-DpScript @(
        (Format-DpSelectVdisk $Src),
        (Format-DpSelectPartition $espPart.PartitionNumber),
        'set id="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"',
        'gpt attributes=0x8000000000000001',
        (Format-DpSelectPartition $recPart.PartitionNumber),
        'set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"',
        'gpt attributes=0x8000000000000001'))
    Update-HostStorageCache   # make Get-Partition see the partition types just set by DiskPart
    $srcParts = @(Get-Partition -DiskNumber $srcDisk.Number | Sort-Object Offset | Select-Object PartitionNumber, Offset, Size, GptType, Guid)
    $srcParts | ConvertTo-Json | Set-Content (Join-Path $Evidence 'source-partitions.json')
    foreach ($t in @($GuidEsp, $GuidMsr, $GuidData, $GuidRecovery)) { $null = Get-OnePartition $srcParts $t 'source' }
    $lastEnd = ($srcParts | ForEach-Object { $_.Offset + $_.Size } | Measure-Object -Maximum).Maximum
    $results['source_trailing_unallocated_bytes'] = $srcDisk.Size - $lastEnd
    if ($results['source_trailing_unallocated_bytes'] -le 34 * 512) { throw 'Source fixture lacks trailing unallocated space' }

    $espSrc = Get-OnePartition $srcParts $GuidEsp 'source'
    $msrSrc = Get-OnePartition $srcParts $GuidMsr 'source'
    $srcRaw = @{ msr = Get-DiskRangeSha $srcDisk.Number $msrSrc.Offset $msrSrc.Size }
    $EspBefore = Join-Path $Sandbox 'esp-before-backup.bin'
    $EspCaptured = Join-Path $Sandbox 'esp-captured.img'
    Copy-RangeToFile "\\.\PhysicalDrive$($srcDisk.Number)" $espSrc.Offset $espSrc.Size $EspBefore
    $results['source_esp_boot_files_match_windows'] = Test-BootFiles $EspBefore

    # 2. Inspect (read-only), then back up the whole source disk.
    Write-Step 'Inspecting and backing up the source disk'
    $info = Invoke-Cli 'disk-info' @('disk-info', '--disk', "$($srcDisk.Number)") | Out-String | ConvertFrom-Json
    $results['disk_info_real_length'] = ($info.identity.geometry.length_bytes -eq $srcDisk.Size)
    $planRec = @($info.backup_plan) | Where-Object gpt_type_guid -eq $GuidRecovery.Trim('{}')
    $planData = @($info.backup_plan) | Where-Object gpt_type_guid -eq $GuidData.Trim('{}')
    $results['recovery_planned_as_own_shadow_copy'] = [bool]("$($planRec.method)" -match 'ShadowCopy') -and ("$($planRec.method)" -ne "$($planData.method)")
    $results['esp_msr_planned_raw'] = (@(@($info.backup_plan) | Where-Object { "$($_.method)" -match 'RawCopy' }).Count -eq 2)
    Invoke-Cli 'init' @('init', '--repo', $Repo, '--encrypted') | Out-Null
    Invoke-Cli 'backup-disk' @('backup-disk', '--repo', $Repo, '--disk', "$($srcDisk.Number)") | Out-Null
    # ConvertFrom-Json in PS 5.1 returns a JSON array as one object; unroll it, then require exactly one.
    $bundles = @((Invoke-Cli 'list-bundles' @('list-bundles', '--repo', $Repo) | Out-String | ConvertFrom-Json) | ForEach-Object { $_ })
    if ($bundles.Count -ne 1) { throw "Expected exactly one whole-disk bundle, found $($bundles.Count)" }
    $bundle = $bundles[0]
    $results['bundle_disk_size_equals_real_size'] = ($bundle.disk_size_bytes -eq $srcDisk.Size)
    $results['required_destination_bytes'] = $bundle.required_destination_bytes
    foreach ($p in $bundle.partitions) { Invoke-Cli "verify-$($p.partition_number)" @('verify', '--repo', $Repo, '--id', $p.volume_snapshot_id) | Out-Null }
    # Recover the ESP exactly as backed up (restore its snapshot to a file, not a device).
    $espRecord = @($bundle.partitions) | Where-Object gpt_type_guid -eq $GuidEsp.Trim('{}')
    if (@($espRecord).Count -ne 1) { throw 'Bundle does not contain exactly one ESP record' }
    Invoke-Cli 'restore-esp-to-file' @('restore-volume', '--repo', $Repo, '--id', $espRecord.volume_snapshot_id, '--target', $EspCaptured) | Out-Null
    $results['esp_captured_is_full_partition'] = ((Get-Item $EspCaptured).Length -eq $espSrc.Size)
    $results['esp_source_identical_to_captured'] = ([SnapgeistTest.Diff]::Summary($EspBefore, $EspCaptured, 16) -eq 'identical')
    $results['captured_esp_boot_files_match_windows'] = Test-BootFiles $EspCaptured
    $capturedEspSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $EspCaptured).Hash
    # Source GPT sectors, for the byte-exact check of the same-size probe destination.
    $srcGptFirst = Get-DiskRangeSha $srcDisk.Number 0 (34 * 512)
    $srcGptLast = Get-DiskRangeSha $srcDisk.Number ($srcDisk.Size - 33 * 512) (33 * 512)
    Dismount-TestVhdx $Src

    # 3. Destinations: undersized (uninitialized), probe (same size as source, fresh), smallest
    #    whole-MB size >= required (used disk), and larger than the source.
    Write-Step 'Creating destination virtual disks'
    $required = [long]$bundle.required_destination_bytes
    Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $Small ([math]::Floor($required / 1MB) - 1))))
    Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $Probe ([long]($srcDisk.Size / 1MB)))))
    Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $Fit ([math]::Ceiling($required / 1MB)))))
    Invoke-Diskpart (New-DpScript @((Format-DpCreateVdisk $Large 3072)))
    # The fitting destination is a used disk: a mounted NTFS volume full of stale data, so the
    # restore must lock/dismount it, revalidate identity, and overwrite every captured byte.
    $staleDir = New-MountDir 'fit-stale'
    Invoke-Diskpart (New-DpScript @(
        (Format-DpSelectVdisk $Fit),
        'attach vdisk',
        'convert gpt',
        'create partition primary',
        'format fs=ntfs quick label="Stale"',
        (Format-DpAssignMount $staleDir)))
    $stale = New-Object byte[] 64MB; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($stale)
    [IO.File]::WriteAllBytes((Join-Path $staleDir 'stale.bin'), $stale)
    # Let any on-access scan of the new file finish so the later restore can lock the volume.
    for ($i = 0; $i -lt 30; $i++) {
        try { $s = [IO.File]::Open((Join-Path $staleDir 'stale.bin'), 'Open', 'Read', 'None'); $s.Dispose(); break } catch { Start-Sleep -Seconds 1 }
    }
    $null = Get-TestDisk $Fit
    Dismount-TestVhdx $Fit
    $osDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) | Get-Disk).Number
    $espOffset = [long]$espSrc.Offset; $espLength = [long]$espSrc.Size

    # 3a. Undersized: rejected; every sector of the destination is unchanged.
    Write-Step 'Undersized destination'
    Mount-TestVhdx $Small
    $smallDisk = Get-TestDisk $Small
    if ($smallDisk.Number -eq $osDisk) { throw 'SAFETY: undersized destination resolved to the OS disk' }
    $before = Get-DiskRangeSha $smallDisk.Number 0 $smallDisk.Size
    $out = Invoke-Cli 'restore-undersized' @('restore-disk', '--repo', $Repo, '--id', $bundle.id, '--target', "\\.\PhysicalDrive$($smallDisk.Number)") -ExpectFailure
    $results['undersized_rejected_as_too_small'] = [bool]("$out" -match 'too small')
    $results['undersized_unchanged'] = ($before -eq (Get-DiskRangeSha $smallDisk.Number 0 $smallDisk.Size))
    Dismount-TestVhdx $Small

    # 3b. Probe: same size as the source and fresh, restored WITHOUT publishing the new layout to
    #     Windows, then detached and read straight from the VHDX file. No file system has ever been
    #     mounted on it, so this is the byte-exact check of what Snapgeist wrote, before any OS action.
    Write-Step 'Restore to probe destination (layout not published)'
    Mount-TestVhdx $Probe
    $probeDisk = Get-TestDisk $Probe
    if ($probeDisk.Number -eq $osDisk) { throw 'SAFETY: probe destination resolved to the OS disk' }
    $out = Invoke-Cli 'restore-probe' @('restore-disk', '--repo', $Repo, '--id', $bundle.id, '--target', "\\.\PhysicalDrive$($probeDisk.Number)", '--diagnostic-skip-layout-refresh')
    $results['probe_engine_read_back_verified'] = [bool]("$out" -match 'Read-back verified \d+ bytes')
    Dismount-TestVhdx $Probe
    Write-Step 'Inspecting probe VHDX offline (never mounted)'
    try {
        $results['probe_offline_gpt_primary_exact'] = ((Get-OfflineSha $Probe 0 (34 * 512) 'probe-gpt-first') -eq $srcGptFirst)
        $results['probe_offline_gpt_backup_exact'] = ((Get-OfflineSha $Probe ($srcDisk.Size - 33 * 512) (33 * 512) 'probe-gpt-last') -eq $srcGptLast)
        $results['probe_offline_msr_exact'] = ((Get-OfflineSha $Probe $msrSrc.Offset $msrSrc.Size 'probe-msr') -eq $srcRaw.msr)
        $probeEsp = Join-Path $Sandbox 'esp-probe-offline.img'
        [SnapgeistTest.Vhdx]::CopyRange((Assert-SandboxVhdx $Probe), $espOffset, $espLength, $probeEsp)
        $probeExact = ((Get-FileHash -Algorithm SHA256 -LiteralPath $probeEsp).Hash -eq $capturedEspSha)
        $results['probe_offline_esp_byte_exact'] = $probeExact
        if (-not $probeExact) { $KeepEspImages = $true; $results['probe_offline_esp_differing_bytes'] = [SnapgeistTest.DiffList]::ListAll($EspCaptured, $probeEsp, (Join-Path $Evidence 'esp-probe-offline-diff.tsv')) }
        $results['probe_offline_boot_files_match_windows'] = Test-BootFiles $probeEsp
    } catch { $results['probe_offline_inspection'] = $false; $results['probe_offline_inspection_error'] = "$_" }
    # Read-only attach must not change anything either.
    Mount-TestVhdx $Probe -ReadOnly
    $probeDisk = Get-TestDisk $Probe
    $results['probe_readonly_esp_byte_exact'] = ((Get-DiskRangeSha $probeDisk.Number $espOffset $espLength) -eq $capturedEspSha)
    Dismount-TestVhdx $Probe
    # Read-write attach: now Windows sees the restored volumes; record and validate what it changes.
    Write-Step 'Observing probe destination attached read-write'
    $t0 = Get-Date
    Mount-TestVhdx $Probe
    $probeDisk = Get-TestDisk $Probe
    $probeData = Get-OnePartition @(Get-Partition -DiskNumber $probeDisk.Number | Select-Object PartitionNumber, GptType) $GuidData 'probe'
    $null = Get-VolumePath $probeDisk.Number $probeData.PartitionNumber
    Start-Sleep -Seconds 10
    Dismount-TestVhdx $Probe
    $null = Measure-WindowsChange 'probe' $Probe $t0 (Get-Date)

    # 3c/3d. Fitting (used) and larger destinations: normal restore (layout published to Windows).
    foreach ($case in @(@{ Name = 'fit'; Path = $Fit }, @{ Name = 'large'; Path = $Large })) {
        $n = $case.Name
        Write-Step "Restore to $n destination"
        Mount-TestVhdx $case.Path
        $dst = Get-TestDisk $case.Path
        if ($dst.Number -eq $osDisk) { throw "SAFETY: $n destination resolved to the OS disk" }
        $restoreStart = Get-Date
        $out = Invoke-Cli "restore-$n" @('restore-disk', '--repo', $Repo, '--id', $bundle.id, '--target', "\\.\PhysicalDrive$($dst.Number)")
        $restoreEnd = Get-Date
        $results["${n}_engine_read_back_verified"] = [bool]("$out" -match 'Read-back verified \d+ bytes')
        # Let Windows finish reacting to the published layout (as for the probe) before detaching,
        # so the offline view is a settled state rather than a timing-dependent partial write.
        Update-HostStorageCache
        # Select by the source data partition's exact offset and type, so a stale cached layout of the
        # old destination can never be mistaken for the restored one.
        $srcDataOffset = (Get-OnePartition $srcParts $GuidData 'source').Offset
        $pubData = @(Get-Partition -DiskNumber $dst.Number | Where-Object { $_.Offset -eq $srcDataOffset -and $_.GptType -eq $GuidData })
        if ($pubData.Count -ne 1) { throw "Restored layout not visible on $n after publication (no data partition at offset $srcDataOffset)" }
        $null = Get-VolumePath $dst.Number $pubData[0].PartitionNumber
        Start-Sleep -Seconds 10
        Dismount-TestVhdx $case.Path
        $detached = Get-Date
        Add-Content (Join-Path $Evidence 'timeline.log') ("{0}: restore started {1:HH:mm:ss.ff}, restore finished {2:HH:mm:ss.ff}, detached {3:HH:mm:ss.ff}" -f $n, $restoreStart, $restoreEnd, $detached)

        # Offline, straight from the detached VHDX: what is on the disk after publication + detach.
        Write-Step "Inspecting $n VHDX offline after detach"
        $offlineEsp = Measure-WindowsChange $n $case.Path $restoreStart $detached

        # Read-only attach: Windows cannot write, so this must equal the offline view exactly.
        Write-Step "Verifying $n destination attached read-only"
        Mount-TestVhdx $case.Path -ReadOnly
        $dst = Get-TestDisk $case.Path
        $parts = @(Get-Partition -DiskNumber $dst.Number | Sort-Object Offset | Select-Object PartitionNumber, Offset, Size, GptType, Guid)
        $parts | ConvertTo-Json | Set-Content (Join-Path $Evidence "$n-partitions.json")
        $layoutOk = ($parts.Count -eq $srcParts.Count)
        for ($i = 0; $layoutOk -and $i -lt $srcParts.Count; $i++) {
            $layoutOk = ($parts[$i].Offset -eq $srcParts[$i].Offset) -and ($parts[$i].Size -eq $srcParts[$i].Size) -and ($parts[$i].GptType -eq $srcParts[$i].GptType) -and ($parts[$i].Guid -eq $srcParts[$i].Guid)
        }
        $results["${n}_layout_matches"] = $layoutOk
        $results["${n}_disk_guid_preserved"] = ($dst.Guid -eq $srcDisk.Guid)
        $espDst = Get-OnePartition $parts $GuidEsp $n
        $msrDst = Get-OnePartition $parts $GuidMsr $n
        $espRo = Join-Path $Sandbox "esp-$n-readonly.img"
        Copy-RangeToFile "\\.\PhysicalDrive$($dst.Number)" $espDst.Offset $espDst.Size $espRo
        if ($offlineEsp) { $results["${n}_readonly_esp_equals_offline_after_detach"] = ((Get-FileHash -LiteralPath $espRo).Hash -eq (Get-FileHash -LiteralPath $offlineEsp).Hash) }
        $results["${n}_esp_byte_exact_after_publication_info"] = "$((Get-FileHash -Algorithm SHA256 -LiteralPath $espRo).Hash -eq $capturedEspSha)"
        $results["${n}_efi_boot_files_match_windows"] = Test-BootFiles $espRo
        $results["${n}_msr_bytes_match"] = ($srcRaw.msr -eq (Get-DiskRangeSha $dst.Number $msrDst.Offset $msrDst.Size))
        $data = Get-OnePartition $parts $GuidData $n
        $rec = Get-OnePartition $parts $GuidRecovery $n
        $results["${n}_data_files_match"] = ((Get-TreeHashes (Get-VolumePath $dst.Number $data.PartitionNumber) | ConvertTo-Json) -eq ($srcData | ConvertTo-Json))
        $results["${n}_recovery_files_match"] = ((Get-TreeHashes (Get-VolumePath $dst.Number $rec.PartitionNumber) | ConvertTo-Json) -eq ($srcRecovery | ConvertTo-Json))
        Dismount-TestVhdx $case.Path

        # Read-write attach: file-system integrity scans.
        Write-Step "Scanning $n destination volumes"
        Mount-TestVhdx $case.Path
        $dst = Get-TestDisk $case.Path
        $null = Get-VolumePath $dst.Number $data.PartitionNumber
        $results["${n}_data_volume_scan_clean"] = Test-VolumeClean $dst.Number $data.PartitionNumber "$n-data"
        $results["${n}_recovery_volume_scan_clean"] = Test-VolumeClean $dst.Number $rec.PartitionNumber "$n-recovery"
        Dismount-TestVhdx $case.Path
    }
    $cmp = Compare-WindowsChanges (Join-Path $Evidence 'esp-fit-windows-changes.tsv') (Join-Path $Evidence 'esp-large-windows-changes.tsv')
    $results['windows_changes_same_offsets_on_both_disks'] = $cmp.SameOffsets
    $results['windows_changes_differ_between_disks_only_in_timestamps'] = $cmp.OnlyTimestamps
    $results['windows_changes_cross_disk_detail'] = $cmp.Detail
} finally {
    # Every cleanup step runs even if an earlier one fails; failures are recorded, never hidden.
    foreach ($v in $AllVhdx) {
        try { Dismount-TestVhdx $v }
        catch { $results["cleanup_detach_$(Split-Path -Leaf $v)"] = $false; Add-Content (Join-Path $Evidence 'steps.log') "  cleanup detach failed for ${v}: $_" }
    }
    Remove-Item Env:SNAPGEIST_PASSPHRASE -ErrorAction SilentlyContinue
    try { & vssadmin list shadows 2>&1 | ForEach-Object { "$_" } | Set-Content (Join-Path $Evidence 'vss-after.log') } catch { }
    $results | ConvertTo-Json | Set-Content (Join-Path $Evidence 'results.json')
    $results | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    if (-not $KeepSandbox) {
        foreach ($v in $AllVhdx) { if (-not (Test-VhdxAttached $v)) { Remove-Item -LiteralPath $v -Force -ErrorAction SilentlyContinue } }
        if (-not $KeepEspImages) { Remove-Item (Join-Path $Sandbox 'esp-*') -Force -ErrorAction SilentlyContinue }
    }
}
$failed = @($results.GetEnumerator() | Where-Object { $_.Value -is [bool] -and -not $_.Value })
if ($failed.Count) { throw "FAILED checks: $($failed.Name -join ', '). Evidence: $Evidence" }
Write-Host "PASS: whole-disk VHDX acceptance. Evidence: $Evidence" -ForegroundColor Green
