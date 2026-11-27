<#
Builds the disposable Windows 11 source VM for the Snapgeist restore-and-boot proof. NON-ELEVATED.
Runs in phases so evidence can be inspected between them:

  -Phase Prepare  -IsoPath <iso> -ExpectedSha256 <hash>   verify ISO, create owned VM + VHD, generate answer file
  -Phase Start    -State <source-vm.json>                 start headless, screenshot after 90 s
  -Phase FirstBoot -State <source-vm.json>                after script 0 applied Windows: remove install media, 1 CPU, start
  -Phase Wait     -State <source-vm.json>                 screenshot every 60 s until the VM powers itself off
  -Phase Baseline -State <source-vm.json>                 clone the clean install to a read-only reusable baseline

Safety: only VMs named Snapgeist-BootProof-<Role>-<8 hex> created here are ever modified or started.
No network, USB, audio, shared clipboard, drag-and-drop, remote display or TPM.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Start', 'FirstBoot', 'Wait', 'Baseline')][string]$Phase,
    [string]$IsoPath,
    [string]$ExpectedSha256,
    [string]$State,
    [string]$ImageName = 'Windows 11 Pro',
    [ValidateRange(1, 4)][int]$Cpus = 2,
    [int]$WaitMinutes = 120
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$VBox = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
Import-Module (Join-Path $PSScriptRoot 'BootProof.psm1') -Force
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'e2e-whole-disk-helpers.ps1')   # Invoke-NativeProcess

function Invoke-VBox([string[]]$Arguments, [switch]$AllowFailure) {
    $r = Invoke-NativeProcess $VBox $Arguments
    if ($r.ExitCode -ne 0 -and -not $AllowFailure) { throw "VBoxManage $($Arguments[0]) failed ($($r.ExitCode)): $($r.StdErr.Trim())" }
    $r
}
function Assert-OwnedVm([string]$Name) { if (-not (Test-BootProofVmName $Name)) { throw "SAFETY: refusing to act on a VM this script does not own: '$Name'" } }
function Get-VmState([string]$Name) {
    Assert-OwnedVm $Name
    $line = ((Invoke-VBox @('showvminfo', $Name, '--machinereadable')).StdOut -split "`r?`n") | Where-Object { $_ -like 'VMState=*' }
    ($line -replace '^VMState="?([^"]*)"?$', '$1')
}
function Save-Screenshot([string]$Name, [string]$Dir, [string]$Tag) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $png = Join-Path $Dir ("{0:yyyyMMddTHHmmss}-{1}.png" -f (Get-Date), $Tag)
    $r = Invoke-VBox @('controlvm', $Name, 'screenshotpng', $png) -AllowFailure
    if ($r.ExitCode -eq 0) { $png } else { $null }
}
function Read-State { if (-not $State -or -not (Test-Path -LiteralPath $State)) { throw "State file not found: '$State'" }; Get-Content -LiteralPath $State -Raw | ConvertFrom-Json }
function Write-State($Object, [string]$Path) { $Object | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding UTF8 }

switch ($Phase) {
    'Prepare' {
        if (-not (Test-IsoHash $IsoPath $ExpectedSha256)) { throw "ISO SHA-256 does not match the expected value. Not using $IsoPath." }
        $work = Join-Path $Root ('e2e-whole-disk-sandbox\bootproof-' + (Get-Date -Format 'yyyyMMddTHHmmss'))
        New-Item -ItemType Directory -Force -Path $work | Out-Null
        $detect = Invoke-VBox @('unattended', 'detect', "--iso=$IsoPath")
        $images = foreach ($l in (($detect.StdOut + "`n" + $detect.StdErr) -split "`r?`n")) { if ($l -match '^\s*Image #(\d+)\s*=\s*(.+?) \(') { [pscustomobject]@{ Index = [int]$Matches[1]; Name = $Matches[2] } } }
        $image = @($images | Where-Object { $_.Name -ceq $ImageName })
        if ($image.Count -ne 1) { throw "Edition '$ImageName' not found exactly once in the ISO. Available: $(($images | ForEach-Object Name) -join ', ')" }
        $vm = New-BootProofVmName 'Source'
        try {
        $vhd = Join-Path $work 'source.vhd'
        $unattendDir = Join-Path $work 'unattended'
        New-Item -ItemType Directory -Force -Path $unattendDir | Out-Null
        Invoke-VBox @('createvm', '--name', $vm, '--ostype', 'Windows11_64', '--basefolder', (Join-Path $work 'vm'), '--register') | Out-Null
        Invoke-VBox @('modifyvm', $vm, '--firmware', 'efi', '--tpm-type', 'none', '--cpus', "$Cpus", '--memory', '6144', '--vram', '128',
            '--graphicscontroller', 'vboxsvga', '--nic1', 'none', '--usb-ohci', 'off', '--usb-ehci', 'off', '--usb-xhci', 'off',
            '--audio-enabled', 'off', '--clipboard-mode', 'disabled', '--drag-and-drop', 'disabled', '--vrde', 'off') | Out-Null
        Invoke-VBox @('storagectl', $vm, '--name', 'SATA', '--add', 'sata', '--controller', 'IntelAhci', '--portcount', '4') | Out-Null
        Invoke-VBox @('createmedium', 'disk', '--filename', $vhd, '--size', '65536', '--format', 'VHD', '--variant', 'Standard') | Out-Null
        Invoke-VBox @('storageattach', $vm, '--storagectl', 'SATA', '--port', '0', '--device', '0', '--type', 'hdd', '--medium', $vhd) | Out-Null
        # Public test credentials for a disposable, network-less VM.
        Invoke-VBox @('unattended', 'install', $vm, "--iso=$IsoPath", '--user=snapgeist', '--user-password=Snapgeist-Test-2026',
            '--full-user-name=Snapgeist Test', "--image-index=$($image[0].Index)", "--script-template=$(Join-Path $PSScriptRoot 'win11-unattended.xml')",
            '--post-install-command=shutdown /s /t 60', '--hostname=snapgeist-src.test', '--locale=en_US', '--country=US', '--time-zone=UTC',
            "--auxiliary-base-path=$unattendDir\") | Out-Null
        $answer = Get-ChildItem -LiteralPath $unattendDir -Recurse -File | Where-Object { $_.Name -ieq 'autounattend.xml' } | Select-Object -First 1
        if (-not $answer) { throw "Generated autounattend.xml not found under $unattendDir" }
        if (-not (Select-String -LiteralPath $answer.FullName -Pattern 'PreventDeviceEncryption' -SimpleMatch -Quiet)) { throw 'Generated answer file lacks PreventDeviceEncryption' }
        $statePath = Join-Path $work 'source-vm.json'
        Write-State ([ordered]@{ VmName = $vm; WorkDir = $work; VhdPath = $vhd; IsoPath = $IsoPath; IsoSha256 = $ExpectedSha256.Trim().ToUpperInvariant()
            ImageIndex = $image[0].Index; ImageName = $ImageName; Cpus = $Cpus; Tpm = 'none'; AnswerFile = $answer.FullName; PreparedUtc = (Get-Date).ToUniversalTime().ToString('o') }) $statePath
        Write-Host "Prepared $vm (image #$($image[0].Index) $ImageName). State: $statePath"
        } catch {
            # Leave nothing half-built: remove only the VM (and its disk) this run created.
            $registered = ((Invoke-VBox @('list', 'vms')).StdOut -split "`r?`n") | Where-Object { $_ -like "`"$vm`" *" }
            if ($registered) { Invoke-VBox @('unregistervm', $vm, '--delete') -AllowFailure | Out-Null }
            throw
        }
    }
    'Start' {
        $s = Read-State; Assert-OwnedVm $s.VmName
        if ((Get-VmState $s.VmName) -ne 'poweroff') { throw "VM $($s.VmName) is not powered off" }
        Invoke-VBox @('startvm', $s.VmName, '--type', 'headless') | Out-Null
        $s | Add-Member -NotePropertyName StartedUtc -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force; Write-State $s $State
        Start-Sleep -Seconds 90
        $png = Save-Screenshot $s.VmName (Join-Path $s.WorkDir 'install-screens') 'setup-90s'
        Write-Host "Started $($s.VmName). Screenshot for inspection: $png"
    }
    'FirstBoot' {
        $s = Read-State; Assert-OwnedVm $s.VmName
        if (-not $s.AppliedUtc) { throw 'Windows has not been applied to the source disk yet (run build-windows-source-disk-elevated.ps1)' }
        if ((Get-VmState $s.VmName) -ne 'poweroff') { throw "VM $($s.VmName) is not powered off" }
        # The VirtualBox installer media carries its own autounattend.xml; detach it so first boot uses only the
        # answer file written into the applied image.
        Invoke-VBox @('storageattach', $s.VmName, '--storagectl', 'SATA', '--port', '1', '--device', '0', '--medium', 'none') -AllowFailure | Out-Null
        $info = (Invoke-VBox @('showvminfo', $s.VmName, '--machinereadable')).StdOut
        if ($info -match '"SATA-1-0"="(?!none)') { throw 'Install media is still attached to SATA port 1' }
        Invoke-VBox @('modifyvm', $s.VmName, '--cpus', '1') | Out-Null
        Invoke-VBox @('startvm', $s.VmName, '--type', 'headless') | Out-Null
        $s | Add-Member -NotePropertyName StartedUtc -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force; Write-State $s $State
        Start-Sleep -Seconds 90
        $png = Save-Screenshot $s.VmName (Join-Path $s.WorkDir 'install-screens') 'firstboot-90s'
        Write-Host "First boot started for $($s.VmName). Screenshot for inspection: $png"
    }
    'Wait' {
        $s = Read-State; Assert-OwnedVm $s.VmName
        $deadline = (Get-Date).AddMinutes($WaitMinutes)
        while ((Get-Date) -lt $deadline) {
            $vmState = Get-VmState $s.VmName
            if ($vmState -eq 'poweroff') {
                # Powering off soon after starting means failure, not completion.
                $ranMinutes = if ($s.StartedUtc) { ((Get-Date).ToUniversalTime() - [datetime]::Parse($s.StartedUtc).ToUniversalTime()).TotalMinutes } else { 0 }
                if ($ranMinutes -lt 3) { throw "VM powered off after only $([math]::Round($ranMinutes, 1)) minutes; treating as a failed install, not completion" }
                $s | Add-Member -NotePropertyName InstalledUtc -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force
                Write-State $s $State
                Write-Host "Install finished: $($s.VmName) powered itself off."
                return
            }
            if ($vmState -ne 'running') { throw "Unexpected VM state '$vmState'" }
            $null = Save-Screenshot $s.VmName (Join-Path $s.WorkDir 'install-screens') 'progress'
            Start-Sleep -Seconds 60
        }
        throw "Install did not finish within $WaitMinutes minutes; VM left running for inspection."
    }
    'Baseline' {
        $s = Read-State; Assert-OwnedVm $s.VmName
        if ((Get-VmState $s.VmName) -ne 'poweroff') { throw "VM $($s.VmName) must be powered off" }
        if (-not $s.InstalledUtc) { throw 'Install has not been confirmed finished (run -Phase Wait first)' }
        $build = ($s.IsoPath | Split-Path -Leaf) -replace '^.*_(\d+)_(\d+)\.iso$', '$1.$2'
        $dir = Join-Path $Root 'e2e-whole-disk-sandbox\baselines'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $base = Join-Path $dir "win11-$build-clean.vhd"
        if (Test-Path -LiteralPath $base) { throw "Baseline already exists, not overwriting: $base" }
        # Clone (new disk identity) rather than copy, so the baseline never collides with working copies.
        Invoke-VBox @('clonemedium', 'disk', $s.VhdPath, $base, '--format', 'VHD', '--variant', 'Standard') | Out-Null
        Invoke-VBox @('closemedium', 'disk', $base) -AllowFailure | Out-Null
        $sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $base).Hash
        Set-ItemProperty -LiteralPath $base -Name IsReadOnly -Value $true
        Write-State ([ordered]@{ BaselineVhd = $base; Sha256 = $sha; Build = $build; ImageName = $s.ImageName; IsoSha256 = $s.IsoSha256
            CreatedFromVm = $s.VmName; Firmware = 'efi'; Tpm = 'none'; Cpus = $s.Cpus; MemoryMB = 6144; User = 'snapgeist'; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o') }) ($base -replace '\.vhd$', '.json')
        Write-Host "Baseline saved (read-only): $base  SHA-256 $sha"
    }
}
