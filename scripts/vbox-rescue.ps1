<#
Image-only VirtualBox test harness. See docs/testing/winpe-virtualbox.md.
No arbitrary VBoxManage arguments, existing VM names, device paths or medium UUID inputs.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('New','Start','Screenshot','Keys','Stop','Info','Unregister')][string]$Action,
    [string]$SessionId,
    [string]$RescueIsoPath,
    [string]$SourceImagePath,
    [ValidateRange(512,1048576)][int]$TargetSizeMB = 16384,
    [string]$Scancodes
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'virtualbox/Snapgeist.VmTest.psm1')

$workspace = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path $workspace '.superpowers/vbox-tests'
$vbox = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'

function Invoke-TestVBox {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = & $vbox @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previousPreference }
    $output = ($lines | ForEach-Object { $_.ToString() }) -join "`n"
    if ($code -ne 0) { throw "VBoxManage $($Arguments[0]) failed (exit $code): $output" }
    return $output
}

# Reject unsafe input before creating directories or invoking VirtualBox.
if ($Action -eq 'New') {
    if ($SessionId) { throw 'New sessions generate their own ID.' }
    if (-not $RescueIsoPath -and -not $SourceImagePath) { throw 'Supply a rescue ISO or standalone VDI before creating a test VM.' }
    if ($SourceImagePath) { $SourceImagePath = Assert-SnapgeistVdi -Path $SourceImagePath }
    if ($RescueIsoPath) { $RescueIsoPath = Assert-SnapgeistIso -Path $RescueIsoPath }
    $SessionId = [guid]::NewGuid().ToString()
} else {
    if ($SessionId -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { throw 'Invalid test session ID.' }
    if ($RescueIsoPath -or $SourceImagePath) { throw 'Media can only be supplied when creating a new session.' }
}
if ($Action -eq 'Keys') { $keyBytes = @(ConvertTo-SnapgeistScancode -Bytes $Scancodes) }
if (-not (Test-Path -LiteralPath $vbox -PathType Leaf)) { throw "VBoxManage not installed at $vbox" }
Assert-SnapgeistTestDirectory -Directory $workspace
if (-not (Test-Path -LiteralPath $testRoot)) { New-Item -ItemType Directory -Path $testRoot -Force | Out-Null }
Assert-SnapgeistTestDirectory -Directory $testRoot
$run = Join-Path $testRoot $SessionId
$manifestPath = Join-Path $run 'session.json'
if ($Action -ne 'New' -and -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'Unknown test session.' }
if ($Action -eq 'New') { New-Item -ItemType Directory -Path $run | Out-Null }
Assert-SnapgeistTestDirectory -Directory $run

$lockPath = Join-Path $run 'operation.lock'
if (Test-Path -LiteralPath $lockPath) { $null = Resolve-SnapgeistLocalFile -Path $lockPath -Extension '.lock' }
$lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
try {
    $vmName = 'Snapgeist-Test-' + $SessionId
    $vmDir = Join-Path (Join-Path $run 'vm') $vmName
    $cfgPath = Join-Path $vmDir ($vmName + '.vbox')
    $target = Join-Path $run 'target.vdi'
    $source = Join-Path $run 'source.vdi'
    $iso = Join-Path $run 'rescue.iso'

    if ($Action -eq 'New') {
        $manifest = [ordered]@{ version=1; sessionId=$SessionId; vmName=$vmName; sourcePresent=[bool]$SourceImagePath; isoPresent=[bool]$RescueIsoPath; state='preparing'; createdAt=[DateTime]::UtcNow.ToString('o'); bootVerified=$false; lastError='' }
        # Durable ownership exists before staging files or registering a VM.
        Write-SnapgeistTestManifest -Path $manifestPath -Manifest $manifest
        $diskPaths = @($target)
        $targetPort = '0'
        if ($SourceImagePath) {
            $null = Copy-SnapgeistTestVdi -Source $SourceImagePath -Destination $source
            Assert-SnapgeistMediumFormat -Info (Invoke-TestVBox -Arguments @('showmediuminfo','disk',$source)) -Expected 'VDI'
            $diskPaths += $source
            $targetPort = '1'
        }
        if ($RescueIsoPath) {
            [IO.File]::Copy($RescueIsoPath,$iso,$false)
            $null = Assert-SnapgeistIso -Path $iso
            Assert-SnapgeistMediumFormat -Info (Invoke-TestVBox -Arguments @('showmediuminfo','dvd',$iso)) -Expected 'RAW'
        }
        $null = Invoke-TestVBox -Arguments @('createmedium','disk','--filename',$target,'--size',"$TargetSizeMB",'--format','VDI')
        $null = Assert-SnapgeistVdi -Path $target
        $null = Invoke-TestVBox -Arguments @('createvm','--name',$vmName,'--uuid',$SessionId,'--ostype','Windows11_64','--basefolder',(Join-Path $run 'vm'),'--register')
        $settings = @('modifyvm',$SessionId,'--firmware','efi','--memory','4096','--cpus','1','--vram','32','--graphicscontroller','vboxsvga','--boot1',$(if ($RescueIsoPath) { 'dvd' } else { 'disk' }),'--boot2','none','--boot3','none','--boot4','none','--audio-enabled','off','--clipboard-mode','disabled','--clipboard-file-transfers','disabled','--drag-and-drop','disabled','--usb-ohci','off','--usb-ehci','off','--usb-xhci','off','--vrde','off')
        foreach ($i in 1..8) { $settings += @("--nic$i",'none') }
        foreach ($i in 1..4) { $settings += @("--uart$i",'off') }
        $null = Invoke-TestVBox -Arguments $settings
        $null = Invoke-TestVBox -Arguments @('storagectl',$SessionId,'--name','SATA','--add','sata','--controller','IntelAhci','--portcount','3')
        if ($SourceImagePath) {
            $null = Invoke-TestVBox -Arguments @('storageattach',$SessionId,'--storagectl','SATA','--port','0','--device','0','--type','hdd','--medium',$source)
        }
        $null = Invoke-TestVBox -Arguments @('storageattach',$SessionId,'--storagectl','SATA','--port',$targetPort,'--device','0','--type','hdd','--medium',$target)
        if ($RescueIsoPath) {
            $null = Invoke-TestVBox -Arguments @('storageattach',$SessionId,'--storagectl','SATA','--port','2','--device','0','--type','dvddrive','--medium',$iso)
        }
        Assert-SnapgeistVmConfig -XmlPath $cfgPath -ExpectedUuid $SessionId -DiskPaths $diskPaths -IsoPath $(if ($RescueIsoPath) { $iso } else { '' })
        $manifest.state = 'created'
        Write-SnapgeistTestManifest -Path $manifestPath -Manifest $manifest
    } else {
        $null = Resolve-SnapgeistLocalFile -Path $manifestPath -Extension '.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ($manifest.version -ne 1 -or $manifest.sessionId -cne $SessionId -or $manifest.vmName -cne $vmName -or $manifest.sourcePresent -isnot [bool] -or $manifest.isoPresent -isnot [bool]) { throw 'Invalid test session manifest.' }
        $diskPaths = @($target)
        if ($manifest.sourcePresent) { $diskPaths += $source }
        if ($Action -notin @('Stop','Unregister')) { Assert-SnapgeistVmConfig -XmlPath $cfgPath -ExpectedUuid $SessionId -DiskPaths $diskPaths -IsoPath $(if ($manifest.isoPresent) { $iso } else { '' }) }
    }

    # VirtualBox may share the running user service. Restrict operations by generated
    # UUID, saved XML and effective settings; VBOX_USER_HOME is not a sandbox.
    $vmInfo = Invoke-TestVBox -Arguments @('showvminfo',$SessionId,'--machinereadable')
    $null = Resolve-SnapgeistLocalFile -Path $cfgPath -Extension '.vbox'
    $currentState = Assert-SnapgeistOwnedVmIdentity -Info $vmInfo -ExpectedUuid $SessionId -ConfigPath $cfgPath
    if ($Action -notin @('Stop','Unregister')) {
        Assert-SnapgeistRuntimeConfig -Info $vmInfo -ExpectedUuid $SessionId -ConfigPath $cfgPath -DiskPaths $diskPaths -IsoPath $(if ($manifest.isoPresent) { $iso } else { '' })
        foreach ($diskPath in $diskPaths) { Assert-SnapgeistMediumFormat -Info (Invoke-TestVBox -Arguments @('showmediuminfo','disk',$diskPath)) -Expected 'VDI' }
        if ($manifest.isoPresent) { Assert-SnapgeistMediumFormat -Info (Invoke-TestVBox -Arguments @('showmediuminfo','dvd',$iso)) -Expected 'RAW' }
    }

    $result = [ordered]@{ sessionId=$SessionId; action=$Action; runDirectory=$run; bootVerified=$false }
    switch ($Action) {
        'Start' { $null = Invoke-TestVBox -Arguments @('startvm',$SessionId,'--type','headless'); $manifest.state = 'running' }
        'Stop' {
            if ($currentState -in @('running','paused','stuck')) { $null = Invoke-TestVBox -Arguments @('controlvm',$SessionId,'poweroff') }
            $deadline = [DateTime]::UtcNow.AddSeconds(15)
            do {
                $currentState = Assert-SnapgeistOwnedVmIdentity -Info (Invoke-TestVBox -Arguments @('showvminfo',$SessionId,'--machinereadable')) -ExpectedUuid $SessionId -ConfigPath $cfgPath
                if ($currentState -eq 'poweroff') { break }
                Start-Sleep -Milliseconds 250
            } while ([DateTime]::UtcNow -lt $deadline)
            if ($currentState -ne 'poweroff') { throw "Test VM has not powered off; actual state: $currentState" }
            $manifest.state = 'stopped'
            $result.vmState = $currentState
        }
        'Unregister' {
            if ($currentState -ne 'poweroff') { throw 'Stop the owned test VM before unregistering it.' }
            $null = Invoke-TestVBox -Arguments @('unregistervm',$SessionId)
            $manifest.state = 'unregistered'
            $result.filesRetained = $true
        }
        'Keys' { $null = Invoke-TestVBox -Arguments (@('controlvm',$SessionId,'keyboardputscancode') + $keyBytes); $result.bytesSent = $keyBytes.Count }
        'Screenshot' {
            $imagePath = Join-Path $run ('screen-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff') + '-' + [guid]::NewGuid().ToString('N') + '.png')
            $null = Invoke-TestVBox -Arguments @('controlvm',$SessionId,'screenshotpng',$imagePath)
            $null = Resolve-SnapgeistLocalFile -Path $imagePath -Extension '.png'
            $image = [IO.File]::OpenRead($imagePath)
            try {
                $signature = New-Object byte[] 8
                if ($image.Read($signature,0,8) -ne 8 -or [BitConverter]::ToString($signature) -ne '89-50-4E-47-0D-0A-1A-0A') { throw 'VBoxManage did not produce a PNG screenshot.' }
            } finally { $image.Dispose() }
            $result.screenshot = $imagePath
            $result.sha256 = (Get-FileHash -LiteralPath $imagePath -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        'Info' { $result.machineInfo = $vmInfo }
    }
    if ($Action -in @('Start','Stop','Unregister')) { Write-SnapgeistTestManifest -Path $manifestPath -Manifest $manifest }
    $result | ConvertTo-Json -Depth 4
} catch {
    $failure = $_
    if ($Action -eq 'New' -and (Test-Path -LiteralPath $manifestPath)) {
        $manifest.state = 'failed'
        $manifest.lastError = $failure.Exception.Message
        try { Write-SnapgeistTestManifest -Path $manifestPath -Manifest $manifest } catch { Write-Warning 'Could not update the existing ownership record after setup failed.' }
    }
    throw "Test session ${SessionId}: $($failure.Exception.Message)"
} finally {
    $lock.Dispose()
}
