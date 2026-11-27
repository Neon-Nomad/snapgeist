$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot 'Snapgeist.VmTest.psm1'
if (Test-Path -LiteralPath $modulePath) { Import-Module $modulePath -Force }

function New-SnapgeistVdiFixture {
    param([string]$Path)
    $bytes = New-Object byte[] 1024
    [Text.Encoding]::ASCII.GetBytes("<<< Oracle VirtualBox Disk Image >>>`n").CopyTo($bytes,0)
    [BitConverter]::GetBytes([Convert]::ToUInt32('beda107f',16)).CopyTo($bytes,64)
    foreach ($pair in @(@(68,65537),@(72,400),@(76,1),@(340,512),@(344,1024),@(360,512),@(376,1048576),@(384,1))) {
        [BitConverter]::GetBytes([uint32]$pair[1]).CopyTo($bytes,[int]$pair[0])
    }
    [BitConverter]::GetBytes([uint64]1048576).CopyTo($bytes,368)
    [BitConverter]::GetBytes([uint32]::MaxValue).CopyTo($bytes,512)
    [IO.File]::WriteAllBytes($Path,$bytes)
    return ,$bytes
}

Describe 'Image-only VirtualBox test boundary' {
    BeforeEach {
        Mock -CommandName Get-SnapgeistDriveType -ModuleName Snapgeist.VmTest -MockWith { param($Root) ([IO.DriveInfo]$Root).DriveType }
        $disk = Join-Path $TestDrive 'disk.vdi'
        $header = New-SnapgeistVdiFixture -Path $disk
        $iso = Join-Path $TestDrive 'rescue.iso'
        $opticalBytes = New-Object byte[] 34816
        [Text.Encoding]::ASCII.GetBytes('CD001').CopyTo($opticalBytes,32769)
        [IO.File]::WriteAllBytes($iso,$opticalBytes)
        $uuid = '11111111-2222-4333-8444-555555555555'
        $xmlPath = Join-Path $TestDrive 'machine.vbox'
        $safeXml = @"
<VirtualBox><Machine uuid="{$uuid}"><Hardware><Network><Adapter slot="0" enabled="false" /></Network><USB><Controllers /></USB><Clipboard mode="Disabled"/><DragAndDrop mode="Disabled"/><SharedFolders /></Hardware><StorageControllers><StorageController name="SATA"><AttachedDevice type="HardDisk" port="0" device="0"><Image uuid="{aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee}"/></AttachedDevice><AttachedDevice type="DVD" port="2" device="0"><Image uuid="{bbbbbbbb-cccc-4ddd-8eee-ffffffffffff}"/></AttachedDevice></StorageController></StorageControllers><MediaRegistry><HardDisks><HardDisk uuid="{aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee}" location="$disk" format="VDI" type="Normal"/></HardDisks><DVDImages><Image uuid="{bbbbbbbb-cccc-4ddd-8eee-ffffffffffff}" location="$iso"/></DVDImages></MediaRegistry></Machine></VirtualBox>
"@
        [IO.File]::WriteAllText($xmlPath, $safeXml)
    }

    It 'accepts a regular standalone VDI header' {
        (Assert-SnapgeistVdi -Path $disk) | Should Be ([IO.Path]::GetFullPath($disk))
    }
    It 'can inspect an image while VirtualBox holds its writable handle' {
        $writer = [IO.File]::Open($disk,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::ReadWrite)
        try { { Assert-SnapgeistVdi -Path $disk } | Should Not Throw } finally { $writer.Dispose() }
    }
    It 'stages a separate VDI with a new UUID without modifying the source' {
        $before = (Get-FileHash -LiteralPath $disk).Hash
        $copy = Join-Path $TestDrive 'owned-copy.vdi'
        $null = Copy-SnapgeistTestVdi -Source $disk -Destination $copy
        (Assert-SnapgeistVdi -Path $copy) | Should Be $copy
        (Get-FileHash -LiteralPath $disk).Hash | Should Be $before
        (Get-FileHash -LiteralPath $copy).Hash | Should Not Be $before
        { Copy-SnapgeistTestVdi -Source $disk -Destination $copy } | Should Throw
    }
    It 'stages a read-only source while preserving its contents and attributes' {
        $before = (Get-FileHash -LiteralPath $disk).Hash
        $attributes = [IO.File]::GetAttributes($disk)
        [IO.File]::SetAttributes($disk,($attributes -bor [IO.FileAttributes]::ReadOnly))
        $copy = Join-Path $TestDrive 'read-only-source-copy.vdi'
        try {
            $null = Copy-SnapgeistTestVdi -Source $disk -Destination $copy
            ([IO.File]::GetAttributes($disk) -band [IO.FileAttributes]::ReadOnly) -ne 0 | Should Be $true
            ([IO.File]::GetAttributes($copy) -band [IO.FileAttributes]::ReadOnly) -eq 0 | Should Be $true
            (Get-FileHash -LiteralPath $disk).Hash | Should Be $before
        } finally { [IO.File]::SetAttributes($disk,$attributes) }
    }
    It 'atomically preserves ownership while replacing the session state' {
        $journal = Join-Path $TestDrive 'session.json'
        Write-SnapgeistTestManifest -Path $journal -Manifest @{ sessionId='owned'; state='preparing' }
        (Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json).state | Should Be 'preparing'
        Write-SnapgeistTestManifest -Path $journal -Manifest @{ sessionId='owned'; state='failed' }
        $saved = Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json
        $saved.sessionId | Should Be 'owned'
        $saved.state | Should Be 'failed'
    }
    It 'validates directory ancestors returned as plain .NET directory objects' {
        { Assert-SnapgeistTestDirectory -Directory $TestDrive } | Should Not Throw
    }
    It 'rejects a raw-disk descriptor renamed as a VDI' {
        $disguised = New-Object byte[] 1024
        [Text.Encoding]::ASCII.GetBytes('# Disk DescriptorFile: FLAT "\\.\PhysicalDrive0"').CopyTo($disguised,0)
        [IO.File]::WriteAllBytes($disk,$disguised)
        { Assert-SnapgeistVdi -Path $disk } | Should Throw
    }
    It 'rejects an existing VMDK file as a VM hard disk input' {
        $vmdk = Join-Path $TestDrive 'physical-descriptor.vmdk'
        [IO.File]::WriteAllText($vmdk,'# Disk DescriptorFile: FLAT "\\.\PhysicalDrive0"')
        Test-Path -LiteralPath $vmdk -PathType Leaf | Should Be $true
        try { Assert-SnapgeistVdi -Path $vmdk; throw 'Expected format rejection' }
        catch { $_.Exception.Message | Should Match 'Expected a \.vdi image file' }
    }
    It 'rejects differencing VDI image types' {
        [BitConverter]::GetBytes([uint32]4).CopyTo($header, 76)
        [IO.File]::WriteAllBytes($disk, $header)
        { Assert-SnapgeistVdi -Path $disk } | Should Throw
    }
    It 'rejects a parent linkage even if type says standalone' {
        $header[440] = 1
        [IO.File]::WriteAllBytes($disk, $header)
        { Assert-SnapgeistVdi -Path $disk } | Should Throw
    }
    It 'rejects unsupported VDI versions' {
        $header[70] = 2
        [IO.File]::WriteAllBytes($disk, $header)
        { Assert-SnapgeistVdi -Path $disk } | Should Throw
    }
    It 'rejects forged banners and invalid VDI geometry or allocation maps' {
        foreach ($offset in @(0,340,344,368,376,384,388,512)) {
            $bad = [byte[]]$header.Clone()
            [BitConverter]::GetBytes([uint32]0).CopyTo($bad,$offset)
            if ($offset -eq 388) { [BitConverter]::GetBytes([uint32]2).CopyTo($bad,$offset) }
            [IO.File]::WriteAllBytes($disk,$bad)
            { Assert-SnapgeistVdi -Path $disk } | Should Throw
        }
    }
    It 'rejects a drive letter classified as a network drive' {
        Mock -CommandName Get-SnapgeistDriveType -ModuleName Snapgeist.VmTest -MockWith { [IO.DriveType]::Network }
        { Resolve-SnapgeistLocalFile -Path $disk -Extension '.vdi' } | Should Throw
        { Assert-SnapgeistTestDirectory -Directory $TestDrive } | Should Throw
    }
    It 'rejects device paths, UNC paths, UUIDs, VMDK and alternate streams' {
        foreach ($unsafe in @('\\.\PhysicalDrive0','\\?\GLOBALROOT\Device\Harddisk0\Partition0','\\server\share\disk.vdi','aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee','C:\disk.vmdk',($disk + ':stream.vdi'))) {
            { Resolve-SnapgeistLocalFile -Path $unsafe -Extension '.vdi' } | Should Throw
        }
    }
    It 'rejects an image beneath a directory junction' {
        $outside = Join-Path $TestDrive 'junction-target'
        $junction = Join-Path $TestDrive 'junction'
        New-Item -ItemType Directory -Path $outside | Out-Null
        Copy-Item -LiteralPath $disk -Destination (Join-Path $outside 'disk.vdi')
        New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
        try { { Assert-SnapgeistVdi -Path (Join-Path $junction 'disk.vdi') } | Should Throw }
        finally { [IO.Directory]::Delete($junction) }
    }
    It 'accepts only hexadecimal scancode bytes and caps batches' {
        (ConvertTo-SnapgeistScancode -Bytes '1c 9C') -join ' ' | Should Be '1c 9c'
        { ConvertTo-SnapgeistScancode -Bytes '1c --medium host:E:' } | Should Throw
        { ConvertTo-SnapgeistScancode -Bytes '' } | Should Throw
        { ConvertTo-SnapgeistScancode -Bytes (('1c ' * 513).Trim()) } | Should Throw
    }
    It 'accepts a confined storage configuration' {
        { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Not Throw
    }
    It 'rejects a valid VDI attached from outside the test-session folder allowlist' {
        $sessionFolder = Join-Path $TestDrive 'session-owned'
        New-Item -ItemType Directory -Path $sessionFolder | Out-Null
        $sessionDisk = Join-Path $sessionFolder 'target.vdi'
        $sessionIso = Join-Path $sessionFolder 'rescue.iso'
        $sessionXml = Join-Path $sessionFolder 'machine.vbox'
        Copy-Item -LiteralPath $disk -Destination $sessionDisk
        Copy-Item -LiteralPath $iso -Destination $sessionIso
        $ownedXml = $safeXml.Replace($disk,$sessionDisk).Replace($iso,$sessionIso)
        [IO.File]::WriteAllText($sessionXml,$ownedXml)
        { Assert-SnapgeistVmConfig -XmlPath $sessionXml -ExpectedUuid $uuid -DiskPaths @($sessionDisk) -IsoPath $sessionIso } | Should Not Throw
        $outsideFolder = Join-Path $TestDrive 'outside-session'
        New-Item -ItemType Directory -Path $outsideFolder | Out-Null
        $outsideDisk = Join-Path $outsideFolder 'valid-but-foreign.vdi'
        Copy-Item -LiteralPath $disk -Destination $outsideDisk
        # Prove rejection is due to attachment identity, not invalid content or a missing file.
        (Assert-SnapgeistVdi -Path $outsideDisk) | Should Be $outsideDisk
        [IO.File]::WriteAllText($sessionXml,$ownedXml.Replace($sessionDisk,$outsideDisk))
        { Assert-SnapgeistVmConfig -XmlPath $sessionXml -ExpectedUuid $uuid -DiskPaths @($sessionDisk) -IsoPath $sessionIso } | Should Throw
    }
    It 'accepts omitted XML disabled defaults when effective settings are checked separately' {
        [IO.File]::WriteAllText($xmlPath, $safeXml.Replace(' enabled="false"','').Replace(' mode="Disabled"',''))
        { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Not Throw
    }
    It 'rejects a saved configuration that moves the target to an unexpected port' {
        [IO.File]::WriteAllText($xmlPath,$safeXml.Replace('port="0"','port="1"'))
        { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Throw
    }
    It 'rejects changed VM identity, VMDK format and host drives' {
        foreach ($bad in @($safeXml.Replace($uuid,'99999999-2222-4333-8444-555555555555'), $safeXml.Replace('format="VDI"','format="VMDK"'), $safeXml.Replace('<Image uuid="{aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee}"/>','<HostDrive src="D:"/>'))) {
            [IO.File]::WriteAllText($xmlPath, $bad)
            { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Throw
        }
    }
    It 'rejects extra images, nested parent images and host integration' {
        foreach ($bad in @($safeXml.Replace('enabled="false"','enabled="true"'), $safeXml.Replace('<SharedFolders />','<SharedFolders><SharedFolder name="host" hostPath="C:\"/></SharedFolders>'), $safeXml.Replace('<Controllers />','<Controllers><Controller name="OHCI" type="OHCI"/></Controllers>'), $safeXml.Replace('mode="Disabled"','mode="Bidirectional"'), $safeXml.Replace('</HardDisks>','<HardDisk uuid="{cccccccc-dddd-4eee-8fff-000000000000}" location="C:\foreign.vdi" format="VDI"/></HardDisks>'))) {
            [IO.File]::WriteAllText($xmlPath, $bad)
            { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Throw
        }
        [xml]$nested = $safeXml
        $parent = $nested.CreateElement('HardDisk')
        $parent.SetAttribute('location','C:\outside.vdi')
        $parent.SetAttribute('format','VDI')
        $null = $nested.SelectSingleNode('//HardDisk').AppendChild($parent)
        $nested.Save($xmlPath)
        { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Throw
    }
    It 'rejects XML external entity declarations' {
        [IO.File]::WriteAllText($xmlPath, '<!DOCTYPE VirtualBox [<!ENTITY x SYSTEM "file:///C:/Windows/win.ini">]>' + $safeXml)
        { Assert-SnapgeistVmConfig -XmlPath $xmlPath -ExpectedUuid $uuid -DiskPaths @($disk) -IsoPath $iso } | Should Throw
    }
    It 'accepts ISO9660 optical images and rejects disguised descriptors' {
        $isoBytes = New-Object byte[] 34816
        [Text.Encoding]::ASCII.GetBytes('CD001').CopyTo($isoBytes,32769)
        [IO.File]::WriteAllBytes($iso,$isoBytes)
        (Assert-SnapgeistIso -Path $iso) | Should Be $iso
        [Text.Encoding]::ASCII.GetBytes('# Disk DescriptorFile').CopyTo($isoBytes,0)
        [IO.File]::WriteAllBytes($iso,$isoBytes)
        { Assert-SnapgeistIso -Path $iso } | Should Throw
        [IO.File]::WriteAllText($iso,'VISO host path descriptor')
        { Assert-SnapgeistIso -Path $iso } | Should Throw
    }
    It 'requires the native RAW optical backend and VDI hard disk backend' {
        { Assert-SnapgeistMediumFormat -Info 'Storage format: RAW' -Expected 'RAW' } | Should Not Throw
        { Assert-SnapgeistMediumFormat -Info 'Storage format: VDI' -Expected 'VDI' } | Should Not Throw
        { Assert-SnapgeistMediumFormat -Info 'Storage format: VBoxIsoMaker' -Expected 'RAW' } | Should Throw
        { Assert-SnapgeistMediumFormat -Info 'Storage format: VMDK' -Expected 'VDI' } | Should Throw
    }
}

Describe 'Effective running VirtualBox settings' {
    BeforeEach {
        $runtime = "UUID=`"11111111-2222-4333-8444-555555555555`"`nCfgFile=`"C:\test\machine.vbox`"`nclipboard=`"disabled`"`nclipboard_file_transfers=`"off`"`ndraganddrop=`"disabled`"`nvrde=`"off`"`nusb=`"off`"`nehci=`"off`"`nxhci=`"off`"`nstoragecontrollername0=`"SATA`"`n`"SATA-0-0`"=`"C:\test\target.vdi`""
        foreach ($i in 1..8) { $runtime += "`nnic$i=`"none`"" }
        foreach ($i in 1..4) { $runtime += "`nuart$i=`"off`"" }
    }
    It 'accepts the precise generated VM and attachment allowlist' {
        { Assert-SnapgeistRuntimeConfig -Info $runtime -ExpectedUuid '11111111-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox' -DiskPaths @('C:\test\target.vdi') } | Should Not Throw
    }
    It 'rejects effective networking, foreign config, host integrations and foreign disks' {
        foreach ($bad in @($runtime.Replace('nic1="none"','nic1="nat"'),$runtime.Replace('usb="off"','usb="on"'),$runtime.Replace('target.vdi','raw.vmdk'),$runtime.Replace('machine.vbox','outside.vbox'),($runtime + "`nSharedFolderPathMachineMapping1=`"C:\`""),$runtime.Replace('uart1="off"','uart1="0x03f8,4"'))) {
            { Assert-SnapgeistRuntimeConfig -Info $bad -ExpectedUuid '11111111-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox' -DiskPaths @('C:\test\target.vdi') } | Should Throw
        }
    }
    It 'checks only ownership when stopping a VM with damaged or unsafe media' {
        (Assert-SnapgeistOwnedVmIdentity -Info ($runtime + "`nVMState=`"running`"") -ExpectedUuid '11111111-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox') | Should Be 'running'
        { Assert-SnapgeistOwnedVmIdentity -Info $runtime -ExpectedUuid '99999999-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox' } | Should Throw
    }
    It 'enforces source, target and optical ports in the two-disk layout' {
        $twoDisk = $runtime.Replace('SATA-0-0"="C:\test\target.vdi','SATA-0-0"="C:\test\source.vdi') + "`n`"SATA-1-0`"=`"C:\test\target.vdi`"`n`"SATA-2-0`"=`"C:\test\rescue.iso`""
        { Assert-SnapgeistRuntimeConfig -Info $twoDisk -ExpectedUuid '11111111-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox' -DiskPaths @('C:\test\target.vdi','C:\test\source.vdi') -IsoPath 'C:\test\rescue.iso' } | Should Not Throw
        $swapped = $twoDisk.Replace('source.vdi','temporary.vdi').Replace('target.vdi','source.vdi').Replace('temporary.vdi','target.vdi')
        { Assert-SnapgeistRuntimeConfig -Info $swapped -ExpectedUuid '11111111-2222-4333-8444-555555555555' -ConfigPath 'C:\test\machine.vbox' -DiskPaths @('C:\test\target.vdi','C:\test\source.vdi') -IsoPath 'C:\test\rescue.iso' } | Should Throw
    }
}

Describe 'Restricted VM script inputs' {
    $runner = Join-Path (Split-Path -Parent $PSScriptRoot) 'vbox-rescue.ps1'
    It 'provides the constrained action interface' {
        (Get-Command -Name $runner -ErrorAction Stop).Parameters.Keys -contains 'Action' | Should Be $true
    }
    It 'rejects foreign session IDs before VirtualBox runs' {
        try { & $runner -Action Info -SessionId '../outside'; throw 'Expected rejection' }
        catch { $_.Exception.Message | Should Match 'Invalid test session' }
    }
    It 'requires source media before creating a VM' {
        try { & $runner -Action New; throw 'Expected rejection' }
        catch { $_.Exception.Message | Should Match 'Supply a rescue ISO or standalone VDI' }
    }
    It 'rejects a physical disk as source before creating a VM' {
        try { & $runner -Action New -SourceImagePath '\\.\PhysicalDrive0'; throw 'Expected rejection' }
        catch { $_.Exception.Message | Should Match 'regular absolute local file' }
    }
    It 'retains a failed ownership journal when media staging fails before VirtualBox is invoked' {
        $fixture = Join-Path $TestDrive 'staging.vdi'
        $null = New-SnapgeistVdiFixture -Path $fixture
        Mock -CommandName Copy-SnapgeistTestVdi -MockWith { throw 'Injected media staging failure' }
        $message = ''
        try { & $runner -Action New -SourceImagePath $fixture; throw 'Expected staging failure' }
        catch { $message = $_.Exception.Message }
        $message | Should Match 'Injected media staging failure'
        $id = [regex]::Match($message,'Test session ([0-9a-f-]{36}):').Groups[1].Value
        $id | Should Not Be ''
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $saved = Get-Content -LiteralPath (Join-Path $root ".superpowers/vbox-tests/$id/session.json") -Raw | ConvertFrom-Json
        $saved.sessionId | Should Be $id
        $saved.state | Should Be 'failed'
        $saved.lastError | Should Match 'Injected media staging failure'
    }
}
