# Non-elevated tests for the whole-disk e2e test infrastructure (Pester 3.4, Windows PowerShell 5.1).
#   Invoke-Pester -Script scripts\e2e-whole-disk-helpers.Tests.ps1
# Nothing here attaches, mounts or writes any disk; DiskPart is never started.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$MainScript = Join-Path $here 'e2e-whole-disk-vhdx.ps1'
$HelpersScript = Join-Path $here 'e2e-whole-disk-helpers.ps1'
$ToolCheckScript = Join-Path $here 'validate-e2e-tools-elevated.ps1'

# A real temporary sandbox (the guards need real, absolute paths).
$Sandbox = Join-Path ([IO.Path]::GetTempPath()) ("snapgeist-e2e-tests-" + [guid]::NewGuid())
$Evidence = Join-Path $Sandbox 'evidence'
$Mnt = Join-Path $Evidence 'mnt'
New-Item -ItemType Directory -Force -Path $Mnt | Out-Null
. $HelpersScript

# Load the main script's functions WITHOUT running the script body.
$mainAst = [Management.Automation.Language.Parser]::ParseFile($MainScript, [ref]$null, [ref]$null)
foreach ($fn in $mainAst.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}

function New-SyntheticVhdx([string]$Path, [switch]$PendingLog, [switch]$Differencing, [switch]$CorruptNewestHeader) {
    # Minimal MS-VHDX v1 file: 4 MiB disk, 1 MiB blocks: present, absent, zero, present.
    $MB = 1MB; $f = New-Object byte[] (5 * $MB)
    [Text.Encoding]::ASCII.GetBytes('vhdxfile').CopyTo($f, 0)
    foreach ($h in @(@{ Off = 64KB; Seq = 1 }, @{ Off = 128KB; Seq = 2 })) {
        $hb = New-Object byte[] 4096; [Text.Encoding]::ASCII.GetBytes('head').CopyTo($hb, 0)
        [BitConverter]::GetBytes([uint64]$h.Seq).CopyTo($hb, 8)
        if ($PendingLog) { [Guid]::NewGuid().ToByteArray().CopyTo($hb, 48) }
        [BitConverter]::GetBytes([uint32]([SnapgeistTest.Vhdx]::Crc32c($hb, 0, 4096))).CopyTo($hb, 4)
        if ($CorruptNewestHeader -and $h.Seq -eq 2) { $hb[100] = 0x55 }
        $hb.CopyTo($f, $h.Off)
    }
    $rt = New-Object byte[] 65536; [Text.Encoding]::ASCII.GetBytes('regi').CopyTo($rt, 0); [BitConverter]::GetBytes([uint32]2).CopyTo($rt, 8)
    ([Guid]'2DC27766-F623-4200-9D64-115E9BFD4A08').ToByteArray().CopyTo($rt, 16); [BitConverter]::GetBytes([uint64](2 * $MB)).CopyTo($rt, 32); [BitConverter]::GetBytes([uint32]$MB).CopyTo($rt, 40)
    ([Guid]'8B7CA206-4790-4B9A-B8FE-575F050F886E').ToByteArray().CopyTo($rt, 48); [BitConverter]::GetBytes([uint64]$MB).CopyTo($rt, 64); [BitConverter]::GetBytes([uint32]$MB).CopyTo($rt, 72)
    [BitConverter]::GetBytes([uint32]([SnapgeistTest.Vhdx]::Crc32c($rt, 0, 65536))).CopyTo($rt, 4); $rt.CopyTo($f, 192KB)
    $m = $MB; [Text.Encoding]::ASCII.GetBytes('metadata').CopyTo($f, $m); [BitConverter]::GetBytes([uint16]3).CopyTo($f, $m + 10)
    $items = @('CAA16737-FA36-4D43-B3B6-33F0AA44E76B', '2FA54224-CD1B-4876-B211-5DBED83BF4B8', '8141BF1D-A96F-4709-BA47-F233A8FAAB5F')
    for ($i = 0; $i -lt 3; $i++) { ([Guid]$items[$i]).ToByteArray().CopyTo($f, $m + 32 + $i * 32); [BitConverter]::GetBytes([uint32](65536 + 8 * $i)).CopyTo($f, $m + 48 + $i * 32); [BitConverter]::GetBytes([uint32]8).CopyTo($f, $m + 52 + $i * 32) }
    [BitConverter]::GetBytes([uint32]$MB).CopyTo($f, $m + 65536); [BitConverter]::GetBytes([uint32]$(if ($Differencing) { 2 } else { 0 })).CopyTo($f, $m + 65540)
    [BitConverter]::GetBytes([uint64](4 * $MB)).CopyTo($f, $m + 65544); [BitConverter]::GetBytes([uint32]512).CopyTo($f, $m + 65552)
    $bat = 2 * $MB
    [BitConverter]::GetBytes([uint64]((3L -shl 20) -bor 6)).CopyTo($f, $bat); [BitConverter]::GetBytes([uint64]2).CopyTo($f, $bat + 16)
    [BitConverter]::GetBytes([uint64]((4L -shl 20) -bor 6)).CopyTo($f, $bat + 24)
    $p0 = New-Object byte[] $MB; $p3 = New-Object byte[] $MB; $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($p0); $rng.GetBytes($p3)
    $p0.CopyTo($f, 3 * $MB); $p3.CopyTo($f, 4 * $MB)
    [IO.File]::WriteAllBytes($Path, $f)
    $virtual = New-Object byte[] (4 * $MB); $p0.CopyTo($virtual, 0); $p3.CopyTo($virtual, 3 * $MB)
    , $virtual
}
function Get-BytesSha([byte[]]$Bytes) { [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($Bytes)) -replace '-' }
$CimDisk = Get-Disk | Select-Object -First 1   # a real CIM disk object, as in the failed run

try {
Describe 'Path guards' {
    It 'accepts and normalizes a .vhdx inside the sandbox' {
        Assert-SandboxVhdx (Join-Path $Sandbox 'a.vhdx') | Should Be (Join-Path $Sandbox 'a.vhdx')
    }
    It 'rejects a CIM disk object (the failure in the 20th run) with a clear message' {
        { Assert-SandboxVhdx $CimDisk } | Should Throw 'CimInstance'
    }
    It 'rejects null, relative, outside-sandbox, quoted, unnormalized and wrong-extension paths' {
        { Assert-SandboxVhdx $null } | Should Throw 'null'
        { Assert-SandboxVhdx 'a.vhdx' } | Should Throw 'not absolute'
        { Assert-SandboxVhdx 'C:\Windows\a.vhdx' } | Should Throw 'outside'
        { Assert-SandboxVhdx (Join-Path $Sandbox 'a".vhdx') } | Should Throw 'characters'
        { Assert-SandboxVhdx "$Sandbox\x\..\a.vhdx" } | Should Throw 'not normalized'
        { Assert-SandboxVhdx (Join-Path $Sandbox 'a.vhd') } | Should Throw '.vhdx'
        { Assert-SandboxVhdx "$Sandbox-evil\a.vhdx" } | Should Throw 'outside'
    }
    It 'requires mount folders to be inside the mount root and not .vhdx files' {
        Assert-SandboxPath (Join-Path $Mnt 'data') $Mnt '' | Should Be (Join-Path $Mnt 'data')
        { Assert-SandboxPath (Join-Path $Sandbox 'data') $Mnt '' } | Should Throw 'outside'
        { Assert-SandboxPath (Join-Path $Mnt 'x.vhdx') $Mnt '' } | Should Throw 'folder'
    }
    It 'refuses objects for device and file paths too' {
        { Get-RangeSha $CimDisk 0 512 } | Should Throw 'CimInstance'
        { Copy-RangeToFile '\\.\PhysicalDrive0' 0 512 $CimDisk } | Should Throw 'CimInstance'
        { Get-TreeHashes $CimDisk } | Should Throw 'CimInstance'
    }
}

Describe 'VHD support (boot proof uses VirtualBox-writable .vhd disks)' {
    $vhd = Join-Path $Sandbox 'source.vhd'
    It 'accepts .vhd and .vhdx inside the sandbox' {
        Assert-SandboxVirtualDisk $vhd | Should Be $vhd
        Assert-SandboxVirtualDisk (Join-Path $Sandbox 'x.vhdx') | Should Be (Join-Path $Sandbox 'x.vhdx')
    }
    It 'refuses other extensions and lookalikes' {
        foreach ($bad in @('a.iso', 'a.vdi', 'a.vhd ', 'a.vhdxx', 'a.vmdk')) { { Assert-SandboxVirtualDisk (Join-Path $Sandbox $bad) } | Should Throw }
    }
    It 'keeps Assert-SandboxVhdx strictly .vhdx for the existing e2e script' {
        { Assert-SandboxVhdx $vhd } | Should Throw '.vhdx'
    }
    It 'builds and allows DiskPart lines for .vhd' {
        Format-DpSelectVdisk $vhd | Should BeExactly ('select vdisk file="' + $vhd + '"')
        Format-DpCreateVdisk $vhd 65536 | Should BeExactly ('create vdisk file="' + $vhd + '" maximum=65536 type=expandable')
        { New-DpScript @((Format-DpSelectVdisk $vhd), 'attach vdisk readonly') } | Should Not Throw
        { New-DpScript @((Format-DpCreateVdisk $vhd 64)) } | Should Not Throw
    }
    It 'allows exactly the extra line forms the Windows image build needs' {
        foreach ($ok in @('create partition efi size=100', 'assign letter=Z', 'assign letter=N', 'remove letter=Z', 'format fs=fat32 quick label="System"', 'format fs=ntfs quick label="Windows"')) {
            { New-DpScript @((Format-DpSelectVdisk $vhd), $ok) } | Should Not Throw
        }
        foreach ($bad in @('assign letter=C', 'assign letter=c', 'remove letter=C', 'assign letter=A', 'assign letter=ZZ', 'shrink minimum=1024', 'shrink desired=1024 minimum=1024', 'create partition efi')) {
            { New-DpScript @((Format-DpSelectVdisk $vhd), $bad) } | Should Throw 'allow-list'
        }
    }
    It 'attach/detach/disk helpers accept .vhd and still refuse objects' {
        { Dismount-TestVhdx (Join-Path $Sandbox 'never.vhd') } | Should Not Throw
        { Get-TestDisk $CimDisk } | Should Throw 'CimInstance'
    }
}
Describe 'DiskPart command construction' {
    $vhdx = Join-Path $Sandbox 'dst probe.vhdx'
    It 'quotes paths (including spaces) exactly' {
        Format-DpSelectVdisk $vhdx | Should BeExactly ('select vdisk file="' + $vhdx + '"')
        Format-DpCreateVdisk $vhdx 2048 | Should BeExactly ('create vdisk file="' + $vhdx + '" maximum=2048 type=expandable')
        Format-DpAssignMount (Join-Path $Mnt 'src-esp') | Should BeExactly ('assign mount="' + (Join-Path $Mnt 'src-esp') + '"')
        Format-DpSelectPartition 4 | Should BeExactly 'select partition 4'
    }
    It 'accepts the numeric forms the e2e script produces' {
        Format-DpCreateVdisk $vhdx ([math]::Floor(1589658112 / 1MB) - 1) | Should Match 'maximum=1515 '
        Format-DpCreateVdisk $vhdx ([math]::Ceiling(1589658112 / 1MB)) | Should Match 'maximum=1517 '
        Format-DpCreateVdisk $vhdx ([long](2147483648 / 1MB)) | Should Match 'maximum=2048 '
        Format-DpSelectPartition ([uint32]5) | Should BeExactly 'select partition 5'
    }
    It 'rejects bad sizes and partition numbers' {
        { Format-DpCreateVdisk $vhdx 3.5 } | Should Throw 'whole number'
        { Format-DpCreateVdisk $vhdx 0 } | Should Throw 'at least 8'
        { Format-DpCreateVdisk $vhdx '2048' } | Should Throw 'number'
        { Format-DpSelectPartition 0 } | Should Throw 'range'
        { Format-DpSelectPartition '3' } | Should Throw 'integer'
    }
    It 'rejects the disk object from the failed run before DiskPart is started' {
        { Format-DpSelectVdisk $CimDisk } | Should Throw 'CimInstance'
        { Mount-TestVhdx $CimDisk } | Should Throw 'CimInstance'
        { Dismount-TestVhdx $CimDisk } | Should Throw 'CimInstance'
        { Get-TestDisk $CimDisk } | Should Throw 'CimInstance'
    }
    It 'joins allowed lines with CRLF' {
        New-DpScript @((Format-DpSelectVdisk $vhdx), 'attach vdisk') | Should BeExactly ((Format-DpSelectVdisk $vhdx) + "`r`nattach vdisk`r`n")
    }
    It 'refuses every line not on the allow-list, including abbreviations' {
        foreach ($bad in @('select disk 0', 'sel dis 0', 'SELECT DISK 0', 'select volume 1', 'clean', 'delete partition override', 'attach vdisk; clean', 'format fs=ntfs label="x"', 'list disk')) {
            { New-DpScript @((Format-DpSelectVdisk $vhdx), $bad) } | Should Throw 'allow-list'
        }
        { New-DpScript @('attach vdisk') } | Should Throw 'virtual disk by file'
    }
    It 'accepts every DiskPart line literally present in the e2e scripts' {
        $literals = foreach ($f in @($MainScript, $ToolCheckScript)) {
            $ast = [Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
            $ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'New-DpScript' }, $true) |
                ForEach-Object { $_.FindAll({ $args[0] -is [Management.Automation.Language.StringConstantExpressionAst] -and $args[0].StringConstantType -ne 'BareWord' }, $true) } |
                ForEach-Object { $_.Value }
        }
        @($literals).Count | Should BeGreaterThan 10
        foreach ($line in $literals) { { New-DpScript @((Format-DpSelectVdisk $vhdx), $line) } | Should Not Throw }
    }
    It 'Invoke-Diskpart refuses a script that does not select a virtual disk by file' {
        { Invoke-Diskpart "list disk`r`n" } | Should Throw 'SAFETY'
    }
    It 'Dismount-TestVhdx does nothing for a VHDX that does not exist' {
        { Dismount-TestVhdx (Join-Path $Sandbox 'never-created.vhdx') } | Should Not Throw
    }
}

Describe 'Native process invocation (stdout/stderr separated, Windows argument quoting)' {
    It 'quotes arguments by the Windows command-line rules' {
        ConvertTo-ProcessArgument 'plain' | Should BeExactly 'plain'
        ConvertTo-ProcessArgument '' | Should BeExactly '""'
        ConvertTo-ProcessArgument 'C:\a b\c' | Should BeExactly '"C:\a b\c"'
        ConvertTo-ProcessArgument 'C:\a b\' | Should BeExactly '"C:\a b\\"'
        ConvertTo-ProcessArgument 'say "hi"' | Should BeExactly '"say \"hi\""'
        ConvertTo-ProcessArgument '\\.\PhysicalDrive3' | Should BeExactly '\\.\PhysicalDrive3'
    }
    $cli = Join-Path (Split-Path -Parent $here) 'target\x86_64-pc-windows-gnu\debug\snapgeist.exe'
    It 'passes a path with spaces intact to the Snapgeist CLI and keeps stderr out of stdout' -Skip:(-not (Test-Path $cli)) {
        $missing = Join-Path $Sandbox 'no such repo dir'
        $r = Invoke-NativeProcess $cli @('list', '--repo', $missing)
        $r.ExitCode | Should Not Be 0
        $r.StdOut.Trim() | Should Be ''
        $r.StdErr | Should Match ([regex]::Escape($missing))
    }
    It 'Invoke-Cli returns stdout only and logs both streams' -Skip:(-not (Test-Path $cli)) {
        $Cli = $cli
        $out = Invoke-Cli 'help-check' @('--help')
        ($out -join "`n") | Should Match 'restore-disk'
        Test-Path (Join-Path $Evidence 'help-check.log') | Should Be $true
        { Invoke-Cli 'bad-check' @('list', '--repo', (Join-Path $Sandbox 'none')) } | Should Throw 'failed'
        Test-Path (Join-Path $Evidence 'bad-check.stderr.log') | Should Be $true
    }
}
Describe 'Range hashing and copying (files)' {
    $file = Join-Path $Sandbox 'range.bin'
    $bytes = New-Object byte[] (9MB + 512); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes); [IO.File]::WriteAllBytes($file, $bytes)
    It 'hashes whole and partial ranges correctly' {
        Get-RangeSha $file 0 $bytes.Length | Should Be (Get-BytesSha $bytes)
        $slice = New-Object byte[] (5MB); [Array]::Copy($bytes, 1024, $slice, 0, $slice.Length)
        Get-RangeSha $file 1024 (5MB) | Should Be (Get-BytesSha $slice)
    }
    It 'copies a range, refuses to overwrite, detects short reads, and releases handles' {
        $out = Join-Path $Sandbox 'range-out.bin'
        Copy-RangeToFile $file 4096 (2MB) $out
        $exp = New-Object byte[] (2MB); [Array]::Copy($bytes, 4096, $exp, 0, $exp.Length)
        (Get-FileHash $out).Hash | Should Be (Get-BytesSha $exp)
        { Copy-RangeToFile $file 0 512 $out } | Should Throw
        { Copy-RangeToFile $file 0 ($bytes.Length + 512) (Join-Path $Sandbox 'short.bin') } | Should Throw 'Short read'
        { $s = [IO.File]::Open($file, 'Open', 'ReadWrite', 'None'); $s.Dispose() } | Should Not Throw
    }
}

Describe 'Offline VHDX reader' {
    It 'matches the standard CRC-32C check value' {
        [SnapgeistTest.Vhdx]::Crc32c([Text.Encoding]::ASCII.GetBytes('123456789'), 0, 9) | Should Be ([uint32]'0xE3069283')
    }
    It 'reads present, absent and zero blocks, and ranges that span blocks' {
        $v = Join-Path $Sandbox 'syn.vhdx'; $virtual = New-SyntheticVhdx $v
        [SnapgeistTest.Vhdx]::VirtualSize($v) | Should Be (4MB)
        $all = Join-Path $Sandbox 'syn-all.bin'; [SnapgeistTest.Vhdx]::CopyRange($v, 0, 4MB, $all)
        (Get-FileHash $all).Hash | Should Be (Get-BytesSha $virtual)
        $span = Join-Path $Sandbox 'syn-span.bin'; [SnapgeistTest.Vhdx]::CopyRange($v, 1MB - 512, 2MB + 1024, $span)
        $exp = New-Object byte[] (2MB + 1024); [Array]::Copy($virtual, 1MB - 512, $exp, 0, $exp.Length)
        (Get-FileHash $span).Hash | Should Be (Get-BytesSha $exp)
    }
    It 'falls back past a corrupt header and refuses pending logs, differencing disks and out-of-range reads' {
        $c = Join-Path $Sandbox 'syn-c.vhdx'; $null = New-SyntheticVhdx $c -CorruptNewestHeader
        $out = Join-Path $Sandbox 'syn-c.bin'; [SnapgeistTest.Vhdx]::CopyRange($c, 0, 4MB, $out); (Get-Item $out).Length | Should Be (4MB)
        $l = Join-Path $Sandbox 'syn-l.vhdx'; $null = New-SyntheticVhdx $l -PendingLog
        { [SnapgeistTest.Vhdx]::CopyRange($l, 0, 512, (Join-Path $Sandbox 'syn-l.bin')) } | Should Throw 'pending log'
        $d = Join-Path $Sandbox 'syn-d.vhdx'; $null = New-SyntheticVhdx $d -Differencing
        { [SnapgeistTest.Vhdx]::CopyRange($d, 0, 512, (Join-Path $Sandbox 'syn-d.bin')) } | Should Throw 'Differencing'
        { [SnapgeistTest.Vhdx]::CopyRange((Join-Path $Sandbox 'syn.vhdx'), 4MB - 512, 1024, (Join-Path $Sandbox 'syn-x.bin')) } | Should Throw 'beyond'
    }
    It 'is reached through the guarded wrapper, which rejects a disk object (the 20th-run failure)' {
        $v = Join-Path $Sandbox 'syn2.vhdx'; $virtual = New-SyntheticVhdx $v
        $first = New-Object byte[] (34 * 512); [Array]::Copy($virtual, 0, $first, 0, $first.Length)
        Get-OfflineSha $v 0 (34 * 512) 'gpt' | Should Be (Get-BytesSha $first)
        { Get-OfflineSha $CimDisk 0 512 'x' } | Should Throw 'CimInstance'
        Test-Path (Join-Path $Sandbox 'offline-gpt.bin') | Should Be $false
    }
}

Describe 'FAT32 tools on a synthetic image' {
    function PutU16($a, $o, $v) { $a[$o] = [byte]($v -band 0xFF); $a[$o + 1] = [byte](($v -shr 8) -band 0xFF) }
    function PutU32($a, $o, $v) { for ($k = 0; $k -lt 4; $k++) { $a[$o + $k] = [byte](($v -shr (8 * $k)) -band 0xFF) } }
    function Clus($c) { (48 + ($c - 2)) * 512 }
    function Ent($a, $o, $name, $attr, $clus, $size) { [Text.Encoding]::ASCII.GetBytes($name).CopyTo($a, $o); $a[$o + 11] = $attr; PutU16 $a ($o + 20) (($clus -shr 16) -band 0xFFFF); PutU16 $a ($o + 26) ($clus -band 0xFFFF); PutU32 $a ($o + 28) $size }
    function Fat($a, $c, $v) { PutU32 $a (32 * 512 + $c * 4) $v; PutU32 $a ((32 + 8) * 512 + $c * 4) $v }
    $img = New-Object byte[] (200 * 512)
    PutU16 $img 11 512; $img[13] = 1; PutU16 $img 14 32; $img[16] = 2; PutU32 $img 36 8; PutU32 $img 44 2; PutU16 $img 48 1; PutU16 $img 50 6
    [Text.Encoding]::ASCII.GetBytes('FAT32   ').CopyTo($img, 82)
    Fat $img 2 0x0FFFFFFF; Fat $img 3 0x0FFFFFFF; Fat $img 4 0x0FFFFFFF; Fat $img 5 6; Fat $img 6 0x0FFFFFFF
    Ent $img (Clus 2) 'EFI        ' 0x10 3 0; Ent $img (Clus 3) 'BOOT       ' 0x10 4 0
    $content = New-Object byte[] 700; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($content)
    Ent $img (Clus 4) 'BOOTX64 EFI' 0x20 5 700
    [Array]::Copy($content, 0, $img, (Clus 5), 512); [Array]::Copy($content, 512, $img, (Clus 6), 188)
    PutU32 $img (512 + 488) 100; PutU32 $img (512 + 492) 7
    $captured = Join-Path $Sandbox 'fat-captured.img'; [IO.File]::WriteAllBytes($captured, $img)
    function New-Later {
        $b = $img.Clone()
        Ent $b ((Clus 2) + 32) 'SYSTEM~1   ' 0x16 7 0; PutU16 $b ((Clus 2) + 32 + 14) 0x5A23; PutU16 $b ((Clus 2) + 32 + 16) 0x5B7A; $b[(Clus 2) + 32 + 13] = 150
        Ent $b (Clus 7) '.          ' 0x10 7 0; Ent $b ((Clus 7) + 32) '..         ' 0x10 0 0; Ent $b ((Clus 7) + 64) 'SUB        ' 0x10 8 0
        Ent $b (Clus 8) '.          ' 0x10 8 0
        Fat $b 7 0x0FFFFFFF; Fat $b 8 0x0FFFFFFF; PutU32 $b (512 + 488) 98; PutU32 $b (512 + 492) 9
        , $b
    }
    It 'extracts a two-cluster file by 8.3 path and detects corruption' {
        [SnapgeistTest.Fat32Reader]::FileSha256($captured, 'EFI/BOOT/BOOTX64.EFI') | Should Be (Get-BytesSha $content)
        { [SnapgeistTest.Fat32Reader]::FileSha256($captured, 'EFI/BOOT/NONE.EFI') } | Should Throw 'Not found'
    }
    It 'accepts a new System Volume Information tree in free space and decodes its timestamp' {
        $later = Join-Path $Sandbox 'fat-later.img'; [IO.File]::WriteAllBytes($later, (New-Later))
        [SnapgeistTest.FatChangeRule]::Validate($captured, $later) | Should Match '^ok: '
        [SnapgeistTest.FatTimes]::Created($later, 'SYSTEM~1') | Should Match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d\d$'
    }
    It 'reports every other kind of change as a violation' {
        $cases = @(
            { param($b) $b[(Clus 5)] = $b[(Clus 5)] -bxor 1 },          # boot file data
            { param($b) PutU32 $b (32 * 512 + 5 * 4) 9 },               # existing FAT chain
            { param($b) $b[512] = 0x99 },                                # FSInfo signature
            { param($b) $b[13] = 2 },                                    # boot sector
            { param($b) Ent $b ((Clus 2) + 32) 'SYSTEM~1   ' 0x16 5 0; $b[(Clus 5) + 1] = $b[(Clus 5) + 1] -bxor 1 }  # SVI over allocated data
        )
        $i = 0
        foreach ($c in $cases) {
            $b = New-Later; & $c $b; $bad = Join-Path $Sandbox "fat-bad-$i.img"; [IO.File]::WriteAllBytes($bad, $b); $i++
            [SnapgeistTest.FatChangeRule]::Validate($captured, $bad) | Should Match '^VIOLATION'
        }
    }
    It 'lists every differing byte with offset, sector and both values' {
        $b = $img.Clone(); $b[(Clus 6) + 10] = $b[(Clus 6) + 10] -bxor 0xFF; $bad = Join-Path $Sandbox 'fat-one.img'; [IO.File]::WriteAllBytes($bad, $b)
        $tsv = Join-Path $Sandbox 'fat-one.tsv'
        [SnapgeistTest.DiffList]::ListAll($captured, $bad, $tsv) | Should Be 1
        (Get-Content $tsv)[1] | Should Match ("^$((Clus 6) + 10)\t$([math]::Floor(((Clus 6) + 10) / 512))\t")
    }
}

Describe 'Cross-disk comparison of Windows changes' {
    $a = Join-Path $Sandbox 'ca.tsv'; $b = Join-Path $Sandbox 'cb.tsv'
    It 'accepts differences only in directory-entry timestamp fields' {
        Set-Content $a "offset`tsector`tcaptured`trestored", "4205`t8`t00`t11", "4224`t8`t00`t53"
        Set-Content $b "offset`tsector`tcaptured`trestored", "4205`t8`t00`t22", "4224`t8`t00`t53"
        $r = Compare-WindowsChanges $a $b; $r.SameOffsets | Should Be $true; $r.OnlyTimestamps | Should Be $true
    }
    It 'rejects differences outside timestamp fields and differing offsets' {
        Set-Content $b "offset`tsector`tcaptured`trestored", "4205`t8`t00`t11", "4224`t8`t00`t54"
        (Compare-WindowsChanges $a $b).OnlyTimestamps | Should Be $false
        Set-Content $b "offset`tsector`tcaptured`trestored", "4206`t8`t00`t11", "4224`t8`t00`t53"
        (Compare-WindowsChanges $a $b).SameOffsets | Should Be $false
    }
}

Describe 'Real Windows ESP changes (fixed test data, never the live sandbox)' {
    $data = Join-Path $here 'testdata\windows-esp-changes-20261126'
    $fit = Join-Path $data 'esp-fit-windows-changes.tsv'; $large = Join-Path $data 'esp-large-windows-changes.tsv'
    It 'test data is present' { (Test-Path $fit) -and (Test-Path $large) | Should Be $true }
    It 'both disks changed the same 600 bytes, differing only in directory-entry timestamps' {
        $r = Compare-WindowsChanges $fit $large
        $r.SameOffsets | Should Be $true
        $r.OnlyTimestamps | Should Be $true
        $r.Detail | Should Match '^600 changed bytes per disk; 45 differ'
    }
    It 'the changed sectors are FSInfo, the two FAT copies, the root directory and new directory clusters' {
        $sectors = Get-Content $fit | Select-Object -Skip 1 | ForEach-Object { [int64]($_.TrimEnd("`r").Split("`t")[1]) } | Sort-Object -Unique
        ($sectors -join ',') | Should Be '1,6701,7470,8192,20260,20262,20264,20266,20268'
    }
}
Describe 'Static analysis of the e2e scripts' {
    $files = @($MainScript, $HelpersScript) + @(if (Test-Path $ToolCheckScript) { $ToolCheckScript })
    $automatic = 'args', 'input', 'error', 'host', 'matches', 'psitem', 'this', 'pid', 'pwd', 'home', 'profile', 'ofs', 'event', 'sender', 'stacktrace', 'lastexitcode', 'myinvocation', 'psscriptroot', 'pscmdlet'
    foreach ($file in $files) {
        $name = Split-Path -Leaf $file
        $errs = $null; $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errs)
        It "$name parses" { @($errs).Count | Should Be 0 }
        It "$name is pure ASCII" { @([IO.File]::ReadAllBytes($file) | Where-Object { $_ -gt 127 }).Count | Should Be 0 }
        It "$name does not assign automatic variables" {
            $bad = $ast.FindAll({ $args[0] -is [Management.Automation.Language.AssignmentStatementAst] }, $true) |
                ForEach-Object { $_.Left } | Where-Object { $_ -is [Management.Automation.Language.VariableExpressionAst] } |
                Where-Object { $automatic -contains $_.VariablePath.UserPath.ToLowerInvariant() } | ForEach-Object { $_.Extent.Text }
            @($bad) -join ',' | Should Be ''
        }
        It "$name has no hand-written DiskPart vdisk selection" -Skip:($name -eq 'e2e-whole-disk-helpers.ps1') {
            @(Select-String -Path $file -Pattern '^\s*(select|create) vdisk|@"').Count | Should Be 0
        }
    }
    # Main script and helpers share one scope: check them together.
    $shared = @($MainScript, $HelpersScript) + @(if (Test-Path $ToolCheckScript) { $ToolCheckScript })
    # Group variable uses by scope: each function body is its own scope; everything outside
    # functions in the dot-sourced files shares the one script scope (where $Small/$small collided).
    $vars = foreach ($f in $shared) {
        $ast = [Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
        $ast.FindAll({ $args[0] -is [Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object {
            $scope = '<script>'; $p = $_.Parent
            while ($p) { if ($p -is [Management.Automation.Language.FunctionDefinitionAst]) { $scope = "$(Split-Path -Leaf $f)::$($p.Name)"; break }; $p = $p.Parent }
            [pscustomobject]@{ Scope = $scope; Name = $_.VariablePath.UserPath }
        }
    }
    It 'no variable name is used in two different capitalizations within one scope (PowerShell names are case-insensitive)' {
        $clashes = $vars | Where-Object { $_.Name -notmatch ':' } | Group-Object { "$($_.Scope)|$($_.Name.ToLowerInvariant())" } |
            Where-Object { @($_.Group.Name | Sort-Object -Unique -CaseSensitive).Count -gt 1 } |
            ForEach-Object { "$($_.Group[0].Scope): " + (($_.Group.Name | Sort-Object -Unique -CaseSensitive) -join '/') }
        @($clashes) -join '; ' | Should Be ''
    }
    It 'the collision check detects the exact 20th-run defect' {
        $probeAst = [Management.Automation.Language.Parser]::ParseInput('$Small = "a"; $small = Get-Disk; Dismount-TestVhdx $Small', [ref]$null, [ref]$null)
        $names = $probeAst.FindAll({ $args[0] -is [Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath }
        @($names | Group-Object { $_.ToLowerInvariant() } | Where-Object { @($_.Group | Sort-Object -Unique -CaseSensitive).Count -gt 1 }).Count | Should Be 1
    }
    It 'the integration script runs these tests as a prerequisite before touching any disk' {
        $main = [IO.File]::ReadAllText($MainScript)
        $prereq = $main.IndexOf("Invoke-Pester -Script '`$testsFile' -EnableExit")
        $firstDisk = (@('Invoke-Diskpart (', 'Mount-TestVhdx ', 'Dismount-TestVhdx ', 'Invoke-Cli ') | ForEach-Object { $main.IndexOf("    $_") } | Where-Object { $_ -ge 0 } | Measure-Object -Minimum).Minimum
        $prereq | Should BeGreaterThan 0
        $prereq | Should BeLessThan $firstDisk
        $main.Substring($prereq, 400) | Should Match 'prereqExit -ne 0\) \{ throw'
    }
    It 'every command called is defined or available' {
        $defined = @{}; $calls = @()
        foreach ($f in $shared) {
            $ast = [Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)
            $ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $defined[$_.Name] = $true }
            $calls += $ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ }
        }
        @($calls | Sort-Object -Unique | Where-Object { -not $defined[$_] -and -not (Get-Command $_ -ErrorAction SilentlyContinue) }) -join ',' | Should Be ''
    }
    It 'no path or image parameter is declared [string] (it would silently stringify objects)' {
        @(Select-String -Path $shared -Pattern '\[string\]\$(Path|Vhdx|OutFile|RootPath|Image)\b').Count | Should Be 0
    }
}
} finally {
    Remove-Item -LiteralPath $Sandbox -Recurse -Force -ErrorAction SilentlyContinue
}
