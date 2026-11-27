<#
Snapgeist restore-and-boot proof, elevated script 0: build the Windows 11 source disk by applying the image.

VirtualBox on this host cannot run multi-CPU VMs (no VT-x; it runs on Hyper-V's layer and hangs starting
the second CPU), and Windows 11 Setup refuses one CPU. So instead of Setup, this applies Windows directly
with Microsoft's own tools, then Windows completes its normal first-boot setup in the VM on one CPU.

  1. Verifies the ISO hash again and that image #<n> is the expected edition.
  2. On the VM's BLANK disk (source.vhd): GPT with ESP (FAT32), MSR, C: (NTFS), Recovery (NTFS, WinRE).
  3. dism /Apply-Image of the edition onto C:, bcdboot onto the ESP (documented drive-letter form; image bcdboot, host fallback).
  4. Copies WinRE to the recovery partition; writes C:\Windows\Panther\unattend.xml (local account, auto
     sign-in, no device encryption, then a completion marker and shutdown on first sign-in).

Run from an elevated PowerShell prompt:
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootproof\build-windows-source-disk-elevated.ps1 -State <...\source-vm.json>

Only source.vhd in the proof's work folder is selected (select vdisk file=...). The ESP briefly gets a free
drive letter (bcdboot requires one); it is removed before the disk is detached.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$State)
$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script from an Administrator PowerShell prompt.' }

if (-not (Test-Path -LiteralPath $State)) { throw "State file not found: $State" }
$StatePath = (Resolve-Path -LiteralPath $State).Path
$srcState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
$VBox = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
$Sandbox = $srcState.WorkDir
$Evidence = Join-Path $Sandbox ('evidence-0-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null

# Prerequisite: all non-elevated tests must pass before any disk or image is touched.
Import-Module (Join-Path $PSScriptRoot 'BootProof.psm1') -Force
Invoke-PrerequisiteTests @((Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.Tests.ps1'), (Join-Path $PSScriptRoot 'BootProof.Tests.ps1')) (Join-Path $Evidence 'prerequisite-tests.log')

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.ps1')
$SourceVhd = Assert-SandboxVirtualDisk $srcState.VhdPath
$GuidEsp = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$results = [ordered]@{}
$isoAttached = $false
$espLetter = $null
$winLetter = $null

function Write-Step([string]$Text) { Write-Host "[$(Get-Date -Format HH:mm:ss)] $Text"; Add-Content (Join-Path $Evidence 'steps.log') $Text }
function Add-TempDriveLetter([int]$PartitionNumber) {
    # Tries free letters Z..N; DiskPart refuses a letter that is in use, so the next one is tried.
    foreach ($l in [char[]]'ZYXWVUTSRQPON') {
        if (Test-Path "${l}:\") { continue }
        try { Invoke-Diskpart (New-DpScript @((Format-DpSelectVdisk $SourceVhd), (Format-DpSelectPartition $PartitionNumber), "assign letter=$l")); return [string]$l }
        catch { Add-Content (Join-Path $Evidence 'steps.log') "  letter $l not assignable: $_" }
    }
    throw "No free drive letter could be assigned to partition $PartitionNumber"
}
function Remove-TempDriveLetter([int]$PartitionNumber, [string]$Letter) {
    Invoke-Diskpart (New-DpScript @((Format-DpSelectVdisk $SourceVhd), (Format-DpSelectPartition $PartitionNumber), "remove letter=$Letter"))
}function Invoke-Tool([string]$Name, [string]$Exe, [string[]]$Arguments, [int]$TimeoutMinutes = 30) {
    $r = Invoke-NativeProcess $Exe $Arguments $TimeoutMinutes
    Set-Content -LiteralPath (Join-Path $Evidence "$Name.log") -Value ($r.CommandLine + "`r`n" + $r.StdOut + "`r`n" + $r.StdErr)
    Add-Content (Join-Path $Evidence 'steps.log') "  $Name exit $($r.ExitCode)"
    $r
}

try {
    $vmInfo = Invoke-NativeProcess $VBox @('showvminfo', $srcState.VmName, '--machinereadable')
    if ($vmInfo.StdOut -notmatch 'VMState="poweroff"') { throw "Source VM $($srcState.VmName) must be powered off" }
    if ($srcState.AppliedUtc) { throw 'Windows has already been applied to this source disk' }
    $osDisk = (Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) | Get-Disk).Number

    # 1. ISO and edition.
    Write-Step 'Verifying the Windows ISO and edition'
    $results['iso_hash_matches_microsoft'] = (Test-IsoHash $srcState.IsoPath $srcState.IsoSha256)
    if (-not $results['iso_hash_matches_microsoft']) { throw 'ISO hash does not match' }
    $iso = Mount-DiskImage -ImagePath $srcState.IsoPath -Access ReadOnly -PassThru; $isoAttached = $true
    $isoLetter = ($iso | Get-Volume).DriveLetter
    $wim = "${isoLetter}:\sources\install.wim"
    if (-not (Test-Path -LiteralPath $wim)) { throw "install.wim not found on the ISO ($wim)" }
    $image = Get-WindowsImage -ImagePath $wim -Index ([int]$srcState.ImageIndex)
    $results['image_is_expected_edition'] = ($image.ImageName -ceq $srcState.ImageName)
    if (-not $results['image_is_expected_edition']) { throw "Image #$($srcState.ImageIndex) is '$($image.ImageName)', expected '$($srcState.ImageName)'" }

    # 2. Partition the blank source disk.
    Write-Step 'Partitioning the blank source disk'
    Mount-TestVhdx $SourceVhd
    $disk = Get-TestDisk $SourceVhd
    if ($disk.Number -eq $osDisk) { throw 'SAFETY: source resolved to the OS disk' }
    $results['source_disk_was_blank'] = ($disk.PartitionStyle -eq 'RAW')
    if (-not $results['source_disk_was_blank']) { throw "Source disk is not blank (partition style $($disk.PartitionStyle)); refusing to overwrite" }
    $cDir = New-MountDir 'win-c'
    $rDir = New-MountDir 'win-recovery'
    # C: gets an explicit size leaving ~1 GB at the end for the recovery partition
    # (convert gpt creates the 16 MB MSR first on disks this size; 100 MB ESP; alignment margin).
    $cSizeMB = [long][math]::Floor($disk.Size / 1MB) - 128 - 100 - 1024 - 8
    Invoke-Diskpart (New-DpScript @(
        (Format-DpSelectVdisk $SourceVhd),
        'convert gpt',
        'create partition efi size=100',
        'format fs=fat32 quick label="System"',
        "create partition primary size=$cSizeMB",
        'format fs=ntfs quick label="Windows"',
        (Format-DpAssignMount $cDir),
        'create partition primary',
        'format fs=ntfs quick label="Recovery"',
        (Format-DpAssignMount $rDir)))
    Update-HostStorageCache
    $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object Offset)
    $esp = @($parts | Where-Object GptType -eq $GuidEsp)
    $cPart = @($parts | Where-Object { @($_.AccessPaths) -contains "$cDir\" })
    $rPart = @($parts | Where-Object { @($_.AccessPaths) -contains "$rDir\" })
    $results['layout_created'] = ($esp.Count -eq 1 -and $cPart.Count -eq 1 -and $rPart.Count -eq 1 -and @($parts | Where-Object GptType -eq '{e3c9e316-0b5c-4db8-817d-f92df00215ae}').Count -eq 1)
    if (-not $results['layout_created']) { throw 'Unexpected partition layout after DiskPart (need exactly one ESP, MSR, C: and recovery)' }

    # 3. Apply Windows and make the disk bootable.
    Write-Step "Applying $($srcState.ImageName) to C: (DISM, several minutes)"
    $apply = Invoke-Tool 'dism-apply' "$env:windir\System32\dism.exe" @('/Apply-Image', "/ImageFile:$wim", "/Index:$($srcState.ImageIndex)", "/ApplyDir:$cDir\") 120
    $results['dism_apply_succeeded'] = ($apply.ExitCode -eq 0)
    if ($apply.ExitCode -ne 0) { throw "DISM apply failed ($($apply.ExitCode)); see dism-apply.log" }

    Write-Step 'Writing boot files to the ESP (bcdboot, documented drive-letter form)'
    # Microsoft's documented form is "bcdboot W:\Windows /s S: /f UEFI": both the Windows volume and the
    # ESP by drive letter. Temporary letters are assigned here and always removed again.
    $espLetter = Add-TempDriveLetter $esp[0].PartitionNumber
    $winLetter = Add-TempDriveLetter $cPart[0].PartitionNumber
    $bcdArgs = @("${winLetter}:\Windows", '/s', "${espLetter}:", '/f', 'UEFI', '/nofirmwaresync', '/v')
    $bcd = Invoke-Tool 'bcdboot-image' "${winLetter}:\Windows\System32\bcdboot.exe" $bcdArgs
    $results['bcdboot_image_exit_info'] = "$($bcd.ExitCode)"
    if ($bcd.ExitCode -ne 0) {
        # Same Windows build on this host: fall back to the host's bcdboot.
        $bcd = Invoke-Tool 'bcdboot-host' "$env:windir\System32\bcdboot.exe" $bcdArgs
        $results['bcdboot_host_exit_info'] = "$($bcd.ExitCode)"
    }
    $results['bcdboot_succeeded'] = ($bcd.ExitCode -eq 0)
    $results['esp_has_windows_boot_manager'] = (Test-Path "${espLetter}:\EFI\Microsoft\Boot\bootmgfw.efi") -and (Test-Path "${espLetter}:\EFI\Boot\bootx64.efi") -and (Test-Path "${espLetter}:\EFI\Microsoft\Boot\BCD")
    Remove-TempDriveLetter $esp[0].PartitionNumber $espLetter; $espLetter = $null
    Remove-TempDriveLetter $cPart[0].PartitionNumber $winLetter; $winLetter = $null
    if (-not $results['bcdboot_succeeded']) { throw "bcdboot failed ($($bcd.ExitCode)); see bcdboot-*.log" }
    # 4. WinRE on the recovery partition; first-boot answer file.
    Write-Step 'Placing WinRE on the recovery partition and writing the first-boot answer file'
    $winre = "$cDir\Windows\System32\Recovery\Winre.wim"
    $reDir = Join-Path $rDir 'Recovery\WindowsRE'
    New-Item -ItemType Directory -Force -Path $reDir | Out-Null
    if (Test-Path -LiteralPath $winre) { Copy-Item -LiteralPath $winre -Destination (Join-Path $reDir 'Winre.wim'); $results['winre_on_recovery_partition'] = $true }
    else { $results['winre_on_recovery_partition'] = $false }
    $re = Invoke-Tool 'reagentc' "$cDir\Windows\System32\reagentc.exe" @('/setreimage', '/path', $reDir, '/target', "$cDir\Windows")
    $results['reagentc_setreimage_succeeded'] = ($re.ExitCode -eq 0)
    New-Item -ItemType Directory -Force -Path "$cDir\Windows\Panther" | Out-Null
    New-OfflineUnattend $srcState.AnswerFile "$cDir\Windows\Panther\unattend.xml"
    $results['first_boot_answer_file_written'] = (Select-String -LiteralPath "$cDir\Windows\Panther\unattend.xml" -Pattern 'SnapgeistFirstLogon' -SimpleMatch -Quiet)

    Remove-TestMount $disk.Number $rPart[0].PartitionNumber "$rDir\"
    Remove-TestMount $disk.Number $cPart[0].PartitionNumber "$cDir\"
    Invoke-Diskpart (New-DpScript @(
        (Format-DpSelectVdisk $SourceVhd),
        (Format-DpSelectPartition $rPart[0].PartitionNumber),
        'set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"',
        'gpt attributes=0x8000000000000001'))
    Update-HostStorageCache
    $final = @(Get-Partition -DiskNumber $disk.Number | Sort-Object Offset | Select-Object PartitionNumber, Offset, Size, GptType, Guid)
    $final | ConvertTo-Json | Set-Content (Join-Path $Evidence 'source-partitions.json')
    $results['recovery_partition_typed'] = (@($final | Where-Object GptType -eq '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}').Count -eq 1)

    $srcState | Add-Member -NotePropertyName AppliedUtc -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force
    $srcState | Add-Member -NotePropertyName InstallMethod -NotePropertyValue 'dism-apply + bcdboot + first-boot unattend' -Force
    $srcState | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatePath -Encoding UTF8
} finally {
    if ($espLetter) { try { Remove-TempDriveLetter $esp[0].PartitionNumber $espLetter } catch { Add-Content (Join-Path $Evidence 'steps.log') "  cleanup: could not remove ESP letter ${espLetter}: $_" } }
    if ($winLetter) { try { Remove-TempDriveLetter $cPart[0].PartitionNumber $winLetter } catch { Add-Content (Join-Path $Evidence 'steps.log') "  cleanup: could not remove C: letter ${winLetter}: $_" } }
    try { Dismount-TestVhdx $SourceVhd } catch { $results['cleanup_detach_source'] = $false; Add-Content (Join-Path $Evidence 'steps.log') "  cleanup detach failed: $_" }
    if ($isoAttached) { try { Dismount-DiskImage -ImagePath $srcState.IsoPath | Out-Null } catch { Add-Content (Join-Path $Evidence 'steps.log') "  cleanup: ISO dismount failed: $_" } }
    $results | ConvertTo-Json | Set-Content (Join-Path $Evidence 'results.json')
    $results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}
$failed = @($results.GetEnumerator() | Where-Object { $_.Value -is [bool] -and -not $_.Value })
if ($failed.Count) { throw "FAILED checks: $($failed.Name -join ', '). Evidence: $Evidence" }
Write-Host "SCRIPT 0 PASSED. Windows is applied to $SourceVhd; the VM can now complete first-boot setup. Evidence: $Evidence" -ForegroundColor Green
