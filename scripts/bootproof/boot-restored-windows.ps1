<#
Snapgeist restore-and-boot proof: boot the RESTORED disk in its own VirtualBox VM. NON-ELEVATED.

Creates an owned VM (Snapgeist-BootProof-Restored-<id>) with the same settings as the source VM, attaches
only restored.vhd, starts it headless and takes a screenshot every 15 s while Windows boots and signs in
automatically. Then presses the ACPI power button and waits for a clean power-off (forced off after the
grace period, recorded as such). The VM is unregistered afterwards; the disk and evidence are kept.

    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bootproof\boot-restored-windows.ps1 -State <...\source-vm.json>

A screenshot is not proof of boot by itself: script B checks Windows' own event log on the restored disk.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$State, [ValidateRange(2, 120)][int]$ObserveMinutes = 8, [ValidateRange(1, 30)][int]$ShutdownMinutes = 5,
    [switch]$NewAttempt,   # boot again; the previous boot.json and screenshots are kept as boot-attempt-<n>
    # AcpiButton: VirtualBox power button (this guest treats it as sleep). GuestCommand: wait for the desktop,
    # then type shutdown.exe /s /t 0 into the Run dialog, as a person would.
    [ValidateSet('AcpiButton', 'GuestCommand')][string]$ShutdownMethod = 'AcpiButton')
$ErrorActionPreference = 'Stop'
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

$srcState = Get-Content -LiteralPath $State -Raw | ConvertFrom-Json
$work = $srcState.WorkDir
$proofPath = Join-Path $work 'proof-data.json'
if (-not (Test-Path -LiteralPath $proofPath)) { throw "proof-data.json not found; run script A first ($proofPath)" }
$proof = Get-Content -LiteralPath $proofPath -Raw | ConvertFrom-Json
$restored = $proof.RestoredVhd
if (-not (Test-Path -LiteralPath $restored)) { throw "Restored disk not found: $restored" }
if ((Get-VmState $srcState.VmName) -ne 'poweroff') { throw "Source VM $($srcState.VmName) must be powered off" }
$prevBoot = Join-Path $work 'boot.json'
if (Test-Path -LiteralPath $prevBoot) {
    if (-not $NewAttempt) { throw 'This restored disk has already been booted (boot.json exists); pass -NewAttempt to keep that record and boot again' }
    $n = 1; while (Test-Path -LiteralPath (Join-Path $work "boot-attempt-$n.json")) { $n++ }
    $prevScreens = Join-Path $work 'boot-screens'
    if (Test-Path -LiteralPath (Join-Path $work "boot-screens-attempt-$n")) { throw "boot-screens-attempt-$n already exists; refusing to nest or overwrite earlier evidence" }
    $old = Get-Content -LiteralPath $prevBoot -Raw | ConvertFrom-Json
    $old | Add-Member -NotePropertyName ScreenshotsMovedTo -NotePropertyValue (Join-Path $work "boot-screens-attempt-$n")
    $old | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $work "boot-attempt-$n.json") -Encoding UTF8
    if (Test-Path -LiteralPath $prevScreens) { Move-Item -LiteralPath $prevScreens -Destination (Join-Path $work "boot-screens-attempt-$n") }
    Remove-Item -LiteralPath $prevBoot   # its content, plus where the screenshots went, is in boot-attempt-<n>.json
    Write-Host "Previous boot record kept as boot-attempt-$n.json and boot-screens-attempt-$n"
}

$vm = New-BootProofVmName 'Restored'
$screens = Join-Path $work 'boot-screens'
New-Item -ItemType Directory -Force -Path $screens | Out-Null
$shots = New-Object Collections.Generic.List[string]
$record = [ordered]@{ VmName = $vm; RestoredVhd = $restored }
$registered = $false
try {
    Invoke-VBox @('createvm', '--name', $vm, '--ostype', 'Windows11_64', '--basefolder', (Join-Path $work 'vm'), '--register') | Out-Null; $registered = $true
    Invoke-VBox @('modifyvm', $vm, '--firmware', 'efi', '--tpm-type', 'none', '--cpus', '1', '--memory', '6144', '--vram', '128',
        '--graphicscontroller', 'vboxsvga', '--nic1', 'none', '--usb-ohci', 'off', '--usb-ehci', 'off', '--usb-xhci', 'off',
        '--audio-enabled', 'off', '--clipboard-mode', 'disabled', '--drag-and-drop', 'disabled', '--vrde', 'off') | Out-Null
    Invoke-VBox @('storagectl', $vm, '--name', 'SATA', '--add', 'sata', '--controller', 'IntelAhci', '--portcount', '2') | Out-Null
    Invoke-VBox @('storageattach', $vm, '--storagectl', 'SATA', '--port', '0', '--device', '0', '--type', 'hdd', '--medium', $restored) | Out-Null

    Assert-OwnedVm $vm
    Invoke-VBox @('startvm', $vm, '--type', 'headless') | Out-Null
    $record.StartedUtc = (Get-Date).ToUniversalTime().ToString('o')
    Write-Host "[$(Get-Date -Format HH:mm:ss)] Booting the restored disk in $vm; screenshots every 15 s for $ObserveMinutes minutes"
    $deadline = (Get-Date).AddMinutes($ObserveMinutes)
    $sizes = New-Object Collections.Generic.List[long]
    $record.ShutdownMethod = $ShutdownMethod
    $record.DesktopDetected = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 15
        if ((Get-VmState $vm) -ne 'running') { $record.UnexpectedStop = (Get-Date).ToUniversalTime().ToString('o'); break }
        $png = Join-Path $screens ("{0:yyyyMMddTHHmmss}.png" -f (Get-Date))
        if ((Invoke-VBox @('controlvm', $vm, 'screenshotpng', $png) -AllowFailure).ExitCode -eq 0) { $shots.Add($png); $sizes.Add((Get-Item -LiteralPath $png).Length) }
        if ($ShutdownMethod -eq 'GuestCommand' -and (Test-DesktopVisible $sizes.ToArray())) {
            $record.DesktopDetected = $true; $record.DesktopDetectedUtc = (Get-Date).ToUniversalTime().ToString('o')
            Write-Host "[$(Get-Date -Format HH:mm:ss)] Desktop is up; letting it settle for 60 s"
            Start-Sleep -Seconds 60
            break
        }
    }

    if ((Get-VmState $vm) -eq 'running') {
        $record.ShutdownRequestedUtc = (Get-Date).ToUniversalTime().ToString('o')
        if ($ShutdownMethod -eq 'AcpiButton') {
            Write-Host "[$(Get-Date -Format HH:mm:ss)] Pressing the ACPI power button"
            Invoke-VBox @('controlvm', $vm, 'acpipowerbutton') | Out-Null
        } else {
            Write-Host "[$(Get-Date -Format HH:mm:ss)] Typing shutdown.exe /s /t 0 into the Windows Run dialog"
            foreach ($step in (Get-GuestShutdownKeystrokes)) {
                Assert-OwnedVm $vm
                Invoke-VBox (@('controlvm', $vm) + $step.Args) | Out-Null
                Start-Sleep -Seconds $step.PauseSeconds
                $png = Join-Path $screens ("{0:yyyyMMddTHHmmss}-{1}.png" -f (Get-Date), $step.Name)
                if ((Invoke-VBox @('controlvm', $vm, 'screenshotpng', $png) -AllowFailure).ExitCode -eq 0) { $shots.Add($png) }
            }
        }
    }
    $stopBy = (Get-Date).AddMinutes($ShutdownMinutes)
    while ((Get-Date) -lt $stopBy -and (Get-VmState $vm) -ne 'poweroff') { Start-Sleep -Seconds 5 }
    if ((Get-VmState $vm) -ne 'poweroff') {
        Invoke-VBox @('controlvm', $vm, 'poweroff') -AllowFailure | Out-Null
        $record.ShutdownWasForced = $true
    } else { $record.ShutdownWasForced = $false }
    $record.ShutdownUtc = (Get-Date).ToUniversalTime().ToString('o')
} finally {
    if ($registered) {
        try { if ((Get-VmState $vm) -ne 'poweroff') { Invoke-VBox @('controlvm', $vm, 'poweroff') -AllowFailure | Out-Null; Start-Sleep -Seconds 5 } } catch { }
        Invoke-VBox @('unregistervm', $vm) -AllowFailure | Out-Null          # keeps the disk and VM files
        Invoke-VBox @('closemedium', 'disk', $restored) -AllowFailure | Out-Null
    }
    $record.Screenshots = @($shots)
    $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $work 'boot.json') -Encoding UTF8
}
Write-Host "Restored boot finished ($($shots.Count) screenshots, forced shutdown: $($record.ShutdownWasForced)). Inspect: $screens"
