Set-StrictMode -Version Latest

function Get-SnapgeistDriveType {
    param([string]$Root)
    return ([IO.DriveInfo]$Root).DriveType
}

function Assert-SnapgeistLocalDrive {
    param([string]$Path)
    if ($Path -notmatch '^[A-Za-z]:[\\/]') { throw 'Only an absolute local filesystem drive is permitted.' }
    $root = [IO.Path]::GetPathRoot($Path)
    if ((Get-SnapgeistDriveType -Root $root) -notin @([IO.DriveType]::Fixed,[IO.DriveType]::Removable)) { throw 'Network, unknown and non-filesystem drives are prohibited.' }
    $drive = Get-PSDrive -Name $root.Substring(0,1) -ErrorAction Stop
    if ($drive.Provider.Name -ne 'FileSystem' -or $drive.Root -like '\\*' -or $drive.DisplayRoot -like '\\*') { throw 'Mapped network and non-filesystem drives are prohibited.' }
}

function Assert-SnapgeistTestDirectory {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Directory)
    Assert-SnapgeistLocalDrive -Path ([IO.Path]::GetFullPath($Directory))
    $cursor = Get-Item -LiteralPath $Directory -Force -ErrorAction Stop
    while ($null -ne $cursor) {
        if ($cursor -isnot [IO.DirectoryInfo] -or ($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Test directory must be local and cannot contain reparse points.' }
        $cursor = $cursor.Parent
    }
}

function Resolve-SnapgeistLocalFile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Extension)
    # Do not pass device namespaces, UNC shares, medium UUIDs, ADS or options to VBoxManage.
    if ($Path -notmatch '^[A-Za-z]:[\\/]' -or $Path.Substring(2).Contains(':') -or $Path -match '[\x00-\x1f"<>|]') {
        throw 'Only a regular absolute local file path is permitted.'
    }
    $full = [IO.Path]::GetFullPath($Path)
    Assert-SnapgeistLocalDrive -Path $full
    if ([IO.Path]::GetExtension($full) -ine $Extension) { throw "Expected a $Extension image file." }
    $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
    if ($item.PSIsContainer) { throw 'An image must be a regular file.' }
    $cursor = $item
    while ($null -ne $cursor) {
        if (($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Reparse points are not permitted in test-media paths.' }
        if ($cursor -is [IO.FileInfo]) { $cursor = $cursor.Directory } else { $cursor = $cursor.Parent }
    }
    return $item.FullName
}

function Assert-SnapgeistVdi {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $full = Resolve-SnapgeistLocalFile -Path $Path -Extension '.vdi'
    $stream = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $header = New-Object byte[] 472
        if ($stream.Read($header, 0, $header.Length) -ne $header.Length) { throw 'Truncated VDI header.' }
        if ([BitConverter]::ToUInt32($header,64) -ne [Convert]::ToUInt32('beda107f',16) -or
            [BitConverter]::ToUInt32($header,68) -ne 0x00010001 -or
            [BitConverter]::ToUInt32($header,72) -ne 400 -or
            [BitConverter]::ToUInt32($header,76) -notin @(1,2)) { throw 'Only standalone VDI 1.1 dynamic/fixed images are permitted.' }
        $banner = [Text.Encoding]::ASCII.GetString($header,0,64)
        if ($banner -notmatch '^<<< (Oracle(?: VM)? VirtualBox|Sun VirtualBox) Disk Image >>>(?:\\n|\r?\n)\x00*$') { throw 'Invalid canonical VDI banner.' }
        # Both linkage UUID and parent modification UUID must be absent.
        foreach ($value in $header[424..455]) { if ($value -ne 0) { throw 'VDI parent references are not permitted.' } }
        $mapOffset = [uint64][BitConverter]::ToUInt32($header,340)
        $dataOffset = [uint64][BitConverter]::ToUInt32($header,344)
        $diskBytes = [BitConverter]::ToUInt64($header,368)
        $blockBytes = [BitConverter]::ToUInt32($header,376)
        $blocks = [BitConverter]::ToUInt32($header,384)
        $allocated = [BitConverter]::ToUInt32($header,388)
        if ([BitConverter]::ToUInt32($header,80) -ne 0 -or [BitConverter]::ToUInt32($header,360) -ne 512 -or
            $diskBytes -eq 0 -or $diskBytes -gt 17592186044416 -or $blockBytes -ne 1048576 -or
            [BitConverter]::ToUInt32($header,380) -ne 0 -or $blocks -ne [Math]::Ceiling($diskBytes / 1048576.0) -or
            $allocated -gt $blocks -or $mapOffset -lt 512 -or ($mapOffset % 4) -ne 0 -or
            $dataOffset -lt ($mapOffset + [uint64]$blocks * 4) -or ($dataOffset % 512) -ne 0 -or
            [uint64]$stream.Length -lt ($dataOffset + [uint64]$allocated * $blockBytes)) { throw 'Invalid or unsupported VDI geometry/allocation bounds.' }
        $null = $stream.Seek([int64]$mapOffset,[IO.SeekOrigin]::Begin)
        $mapReader = New-Object IO.BinaryReader($stream)
        $seen = New-Object 'System.Collections.Generic.HashSet[uint32]'
        for ($i = 0; $i -lt $blocks; $i++) {
            $entry = $mapReader.ReadUInt32()
            if ($entry -ge ([uint32]::MaxValue - 1)) { continue }
            if ($entry -ge $allocated -or -not $seen.Add($entry)) { throw 'VDI block map references invalid or duplicate allocated data.' }
        }
        if ($seen.Count -ne $allocated) { throw 'VDI allocated block count does not match its map.' }
    } finally { $stream.Dispose() }
    return $full
}

function ConvertTo-SnapgeistScancode {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Bytes)
    if ([string]::IsNullOrWhiteSpace($Bytes)) { throw 'Scancode input is empty.' }
    $parts = @($Bytes.Trim() -split '\s+')
    if ($parts.Count -gt 512) { throw 'At most 512 scancode bytes may be sent at once.' }
    foreach ($part in $parts) {
        if ($part -notmatch '^[0-9a-fA-F]{2}$') { throw 'Scancodes must be two-digit hexadecimal bytes.' }
        $part.ToLowerInvariant()
    }
}

function Assert-SnapgeistIso {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $full = Resolve-SnapgeistLocalFile -Path $Path -Extension '.iso'
    $stream = [IO.File]::OpenRead($full)
    try {
        $header = New-Object byte[] 34816
        if ($stream.Read($header,0,$header.Length) -ne $header.Length -or [Text.Encoding]::ASCII.GetString($header,32769,5) -ne 'CD001') {
            throw 'Expected a plain ISO9660 rescue image; truncated, UDF-only and descriptor images are unsupported.'
        }
        # Strictly support zero-filled ISO system areas, excluding VISO/VMDK
        # and other content-probed descriptors even if they are named .iso.
        foreach ($value in $header[0..32767]) { if ($value -ne 0) { throw 'Only a plain ISO with a zero-filled reserved system area is supported.' } }
    } finally { $stream.Dispose() }
    return $full
}

function Copy-SnapgeistTestVdi {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Source,[Parameter(Mandatory)][string]$Destination)
    $sourcePath = Assert-SnapgeistVdi -Path $Source
    if ($Destination -notmatch '^[A-Za-z]:[\\/]' -or $Destination.Substring(2).Contains(':') -or [IO.Path]::GetExtension($Destination) -ine '.vdi') { throw 'Destination must be a local VDI file.' }
    $destinationPath = [IO.Path]::GetFullPath($Destination)
    Assert-SnapgeistTestDirectory -Directory (Split-Path -Parent $destinationPath)
    [IO.File]::Copy($sourcePath,$destinationPath,$false)
    $attributes = [IO.File]::GetAttributes($destinationPath)
    [IO.File]::SetAttributes($destinationPath,($attributes -band (-bnot [IO.FileAttributes]::ReadOnly)))
    $null = Assert-SnapgeistVdi -Path $destinationPath
    # Only change identity fields on the owned copy. VBoxManage never sees the original.
    $stream = [IO.File]::Open($destinationPath,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $null = $stream.Seek(392,[IO.SeekOrigin]::Begin)
        $bytes = [guid]::NewGuid().ToByteArray() + [guid]::NewGuid().ToByteArray()
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    return (Assert-SnapgeistVdi -Path $destinationPath)
}

function Write-SnapgeistTestManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)]$Manifest)
    if ([IO.Path]::GetFileName($Path) -cne 'session.json') { throw 'Unexpected session manifest name.' }
    Assert-SnapgeistTestDirectory -Directory (Split-Path -Parent $Path)
    if (Test-Path -LiteralPath $Path) { $null = Resolve-SnapgeistLocalFile -Path $Path -Extension '.json' }
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Manifest | ConvertTo-Json -Depth 5))
        $stream = [IO.File]::Open($temporary,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary,$Path,[NullString]::Value) } else { [IO.File]::Move($temporary,$Path) }
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Assert-SnapgeistMediumFormat {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Info, [Parameter(Mandatory)][ValidateSet('VDI','RAW')][string]$Expected)
    $formats = @([regex]::Matches($Info,'(?m)^Storage format:\s*(\S+)\s*$'))
    if ($formats.Count -ne 1 -or $formats[0].Groups[1].Value -cne $Expected) { throw "VirtualBox medium must use the $Expected backend." }
}

function Assert-SnapgeistVmConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$XmlPath,
        [Parameter(Mandatory)][string]$ExpectedUuid,
        [Parameter(Mandatory)][string[]]$DiskPaths,
        [AllowEmptyString()][string]$IsoPath = ''
    )
    $null = Resolve-SnapgeistLocalFile -Path $XmlPath -Extension '.vbox'
    $settings = New-Object Xml.XmlReaderSettings
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create($XmlPath, $settings)
    $doc = New-Object Xml.XmlDocument
    $doc.XmlResolver = $null
    try { $doc.Load($reader) } finally { $reader.Dispose() }
    $machines = @($doc.SelectNodes('//*[local-name()="Machine"]'))
    if ($machines.Count -ne 1 -or $machines[0].GetAttribute('uuid').Trim('{}') -ine $ExpectedUuid) { throw 'Unexpected test VM identity.' }
    $machine = $machines[0]
    foreach ($element in @('HostDrive','HostPci','SharedFolder','Snapshot','ExtraDataItem')) {
        if ($machine.SelectNodes(".//*[local-name()='$element']").Count) { throw "Disallowed VM configuration: $element." }
    }
    foreach ($adapter in $machine.SelectNodes('.//*[local-name()="Network"]/*[local-name()="Adapter"]')) {
        if ($adapter.GetAttribute('enabled') -notin @('','false')) { throw 'All network adapters must be disabled.' }
    }
    if ($machine.SelectNodes('.//*[local-name()="USB"]/*[local-name()="Controllers"]/*').Count -or
        $machine.SelectNodes('.//*[local-name()="USBDeviceFilters"]/*').Count) { throw 'USB controllers and passthrough filters are prohibited.' }
    foreach ($name in @('Clipboard','DragAndDrop')) {
        foreach ($element in $machine.SelectNodes(".//*[local-name()='$name']")) {
            if ($element.GetAttribute('mode') -notin @('','Disabled')) { throw "$name must be disabled." }
        }
    }
    foreach ($name in @('VRDE','AudioAdapter','Port')) {
        foreach ($element in $machine.SelectNodes(".//*[local-name()='$name']")) {
            if ($element.GetAttribute('enabled') -eq 'true') { throw "Host integration $name is prohibited." }
        }
    }
    $expectedDisks = @($DiskPaths | ForEach-Object { Assert-SnapgeistVdi -Path $_ })
    $disks = @($machine.SelectNodes('.//*[local-name()="MediaRegistry"]/*[local-name()="HardDisks"]//*[local-name()="HardDisk"]'))
    if ($disks.Count -ne $expectedDisks.Count) { throw 'Unexpected number of VM disk images.' }
    $known = @{}
    $pathsById = @{}
    $seenPaths = @{}
    foreach ($disk in $disks) {
        if ($disk.GetAttribute('format') -ne 'VDI' -or $disk.SelectNodes('*').Count) { throw 'Only standalone VDI registry entries are permitted.' }
        $location = $disk.GetAttribute('location')
        if (-not [IO.Path]::IsPathRooted($location)) { $location = Join-Path (Split-Path -Parent $XmlPath) $location }
        $path = Assert-SnapgeistVdi -Path $location
        if ($path -notin $expectedDisks -or $seenPaths.ContainsKey($path)) { throw 'Disk image is outside the session allowlist or duplicated.' }
        $seenPaths[$path] = $true
        $id = $disk.GetAttribute('uuid')
        if (-not $id -or $known.ContainsKey($id)) { throw 'Invalid or duplicate disk UUID.' }
        $known[$id] = 'HardDisk'
        $pathsById[$id] = $path
    }
    $dvds = @($machine.SelectNodes('.//*[local-name()="MediaRegistry"]/*[local-name()="DVDImages"]/*'))
    if ($dvds.Count -ne $(if ($IsoPath) { 1 } else { 0 })) { throw 'Unexpected rescue ISO count.' }
    foreach ($dvd in $dvds) {
        $location = $dvd.GetAttribute('location')
        if (-not [IO.Path]::IsPathRooted($location)) { $location = Join-Path (Split-Path -Parent $XmlPath) $location }
        $path = Assert-SnapgeistIso -Path $location
        if ($path -ine $IsoPath) { throw 'DVD image is outside the session allowlist.' }
        $id = $dvd.GetAttribute('uuid')
        if (-not $id -or $known.ContainsKey($id)) { throw 'Invalid DVD UUID.' }
        $known[$id] = 'DVD'
        $pathsById[$id] = $path
    }
    $controllers = @($machine.SelectNodes('.//*[local-name()="StorageController"]'))
    if ($controllers.Count -ne 1 -or $controllers[0].GetAttribute('name') -ne 'SATA') { throw 'Only the fixed SATA controller is permitted.' }
    $attached = @($controllers[0].SelectNodes('*[local-name()="AttachedDevice"]'))
    if ($attached.Count -ne $known.Count) { throw 'Unexpected attached devices.' }
    $usedIds = @{}
    $usedSlots = @{}
    foreach ($device in $attached) {
        $images = @($device.SelectNodes('*[local-name()="Image"]'))
        if ($images.Count -ne 1) { throw 'Attachment must reference one image.' }
        $id = $images[0].GetAttribute('uuid')
        if (-not $known.ContainsKey($id) -or $usedIds.ContainsKey($id) -or $device.GetAttribute('type') -ne $known[$id]) { throw 'Unknown or duplicated attached image.' }
        if ($device.GetAttribute('device') -ne '0' -or $device.GetAttribute('port') -notin @('0','1','2')) { throw 'Unexpected storage slot.' }
        $port = $device.GetAttribute('port')
        $expectedPort = if ($known[$id] -eq 'DVD') { '2' } elseif ($expectedDisks.Count -eq 2 -and $pathsById[$id] -ieq $expectedDisks[0]) { '1' } else { '0' }
        if ($port -cne $expectedPort -or $usedSlots.ContainsKey($port)) { throw 'Source/target/optical storage slots do not match the test plan.' }
        $usedSlots[$port] = $true
        if ($device.GetAttribute('passthrough') -eq 'true') { throw 'Device passthrough is prohibited.' }
        $usedIds[$id] = $true
    }
}

function ConvertFrom-SnapgeistVmInfo {
    param([string]$Info)
    $values = @{}
    foreach ($line in ($Info -split "`n")) {
        $pair = $line.Trim() -split '=',2
        if ($pair.Count -ne 2) { continue }
        $key = $pair[0].Trim('"')
        if ($values.ContainsKey($key)) { throw 'Duplicate effective VM setting.' }
        $values[$key] = $pair[1].Trim('"').Replace('\\','\')
    }
    return $values
}

function Assert-SnapgeistOwnedVmIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Info, [Parameter(Mandatory)][string]$ExpectedUuid, [Parameter(Mandatory)][string]$ConfigPath)
    $values = ConvertFrom-SnapgeistVmInfo -Info $Info
    if ($values['UUID'] -ine $ExpectedUuid -or $values['CfgFile'] -ine $ConfigPath) { throw 'Effective VM identity/configuration differs from this test session.' }
    return $values['VMState']
}

function Assert-SnapgeistRuntimeConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Info, [Parameter(Mandatory)][string]$ExpectedUuid,
          [Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string[]]$DiskPaths,
          [AllowEmptyString()][string]$IsoPath = '')
    $values = ConvertFrom-SnapgeistVmInfo -Info $Info
    $null = Assert-SnapgeistOwnedVmIdentity -Info $Info -ExpectedUuid $ExpectedUuid -ConfigPath $ConfigPath
    $disabled = @{ clipboard='disabled'; clipboard_file_transfers='off'; draganddrop='disabled'; vrde='off'; usb='off'; ehci='off'; xhci='off' }
    foreach ($i in 1..8) { $disabled["nic$i"] = 'none' }
    foreach ($i in 1..4) { $disabled["uart$i"] = 'off' }
    foreach ($key in $disabled.Keys) { if ($values[$key] -cne $disabled[$key]) { throw "Effective VM integration must be disabled: $key." } }
    if (@($values.Keys | Where-Object { $_ -like 'SharedFolder*' }).Count) { throw 'Effective shared folders are prohibited.' }
    $controllers = @($values.Keys | Where-Object { $_ -match '^storagecontrollername\d+$' })
    if ($controllers.Count -ne 1 -or $values[$controllers[0]] -ne 'SATA') { throw 'Unexpected effective storage controllers.' }
    $expected = @($DiskPaths)
    if ($IsoPath) { $expected += $IsoPath }
    $found = @($values.Keys | Where-Object { $_ -match '^SATA-\d+-\d+$' -and $values[$_] -notin @('none','emptydrive') } | ForEach-Object { $values[$_] })
    if ($found.Count -ne $expected.Count -or @($found | Select-Object -Unique).Count -ne $expected.Count) { throw 'Unexpected effective storage attachments.' }
    foreach ($path in $found) { if ($path -notin $expected) { throw 'Effective storage references a foreign image.' } }
    $targetSlot = if ($DiskPaths.Count -eq 2) { 'SATA-1-0' } else { 'SATA-0-0' }
    if ($values[$targetSlot] -ine $DiskPaths[0] -or ($DiskPaths.Count -eq 2 -and $values['SATA-0-0'] -ine $DiskPaths[1]) -or ($IsoPath -and $values['SATA-2-0'] -ine $IsoPath)) { throw 'Effective source/target/optical slots differ from the test plan.' }
}

Export-ModuleMember -Function Assert-SnapgeistTestDirectory,Resolve-SnapgeistLocalFile,Assert-SnapgeistVdi,Assert-SnapgeistIso,Copy-SnapgeistTestVdi,Write-SnapgeistTestManifest,Assert-SnapgeistMediumFormat,ConvertTo-SnapgeistScancode,Assert-SnapgeistVmConfig,Assert-SnapgeistOwnedVmIdentity,Assert-SnapgeistRuntimeConfig
