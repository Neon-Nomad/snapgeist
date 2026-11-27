# Non-elevated tests for the restore-and-boot proof scripts (Pester 3.4, Windows PowerShell 5.1).
#   Invoke-Pester -Script scripts\bootproof\BootProof.Tests.ps1
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here 'BootProof.psm1') -Force
$Temp = Join-Path ([IO.Path]::GetTempPath()) ("snapgeist-bootproof-tests-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force -Path $Temp | Out-Null

try {
Describe 'ISO verification' {
    $iso = Join-Path $Temp 'test.iso'
    [IO.File]::WriteAllBytes($iso, [byte[]](1..200))
    $sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $iso).Hash
    It 'accepts the matching hash in any letter case and with surrounding spaces' {
        Test-IsoHash $iso $sha | Should Be $true
        Test-IsoHash $iso ("  " + $sha.ToLowerInvariant() + " ") | Should Be $true
    }
    It 'rejects a different hash and malformed hashes' {
        Test-IsoHash $iso ('0' * 64) | Should Be $false
        { Test-IsoHash $iso 'abc' } | Should Throw '64 hexadecimal'
    }
    It 'throws for a missing file' {
        { Test-IsoHash (Join-Path $Temp 'missing.iso') $sha } | Should Throw 'not found'
    }
}

Describe 'Owned VM names' {
    It 'follows Snapgeist-BootProof-<Role>-<8 hex>' {
        New-BootProofVmName 'Source' | Should Match '^Snapgeist-BootProof-Source-[0-9a-f]{8}$'
        New-BootProofVmName 'Restored' | Should Match '^Snapgeist-BootProof-Restored-[0-9a-f]{8}$'
    }
    It 'rejects roles that are not simple words' {
        { New-BootProofVmName 'a b' } | Should Throw
        { New-BootProofVmName '' } | Should Throw
    }
    It 'recognizes only its own VM names' {
        Test-BootProofVmName 'Snapgeist-BootProof-Source-0123abcd' | Should Be $true
        Test-BootProofVmName 'Windows 11' | Should Be $false
        Test-BootProofVmName 'Snapgeist-BootProof-Source-0123abcd-x' | Should Be $false
    }
}

Describe 'Unattended answer-file template' {
    $tpl = Join-Path $here 'win11-unattended.xml'
    $text = [IO.File]::ReadAllText($tpl)
    # VirtualBox placeholders (@@VBOX_...@@) are not XML; replace them to check well-formedness.
    $xmlText = [regex]::Replace($text, '@@VBOX_[A-Z0-9_]+@@', 'X')
    It 'is well-formed XML once VirtualBox placeholders are substituted' {
        { [xml]$xmlText } | Should Not Throw
    }
    It 'prevents automatic device encryption synchronously in the specialize pass' {
        $doc = [xml]$xmlText
        $ns = New-Object Xml.XmlNamespaceManager $doc.NameTable
        $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        $paths = $doc.SelectNodes("//u:settings[@pass='specialize']//u:RunSynchronous/u:RunSynchronousCommand/u:Path", $ns) | ForEach-Object { $_.InnerText }
        ($paths -join "`n") | Should Match 'HKLM\\SYSTEM\\CurrentControlSet\\Control\\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1'
    }
    It 'differs from the VirtualBox original only by the added block and header comment' {
        $original = 'C:\Program Files\Oracle\VirtualBox\UnattendedTemplates\win_nt6_unattended.xml'
        if (Test-Path $original) {
            $o = [IO.File]::ReadAllText($original)
            $stripped = [regex]::Replace($text, '(?s)\r?\n\s*<!-- Snapgeist boot proof:.*?</RunSynchronous>', '')
            $stripped = [regex]::Replace($stripped, '\r?\n<!-- Derived from VirtualBox[^\n]*-->', '')
            $stripped | Should BeExactly $o
        }
    }
}
Describe 'File manifests' {
    $tree = Join-Path $Temp 'tree'
    New-Item -ItemType Directory -Force (Join-Path $tree 'a'), (Join-Path $tree 'd\e'), (Join-Path $tree 'System Volume Information'), (Join-Path $tree '$RECYCLE.BIN') | Out-Null
    Set-Content (Join-Path $tree 'a\b.txt') 'hello' -NoNewline
    $bytes = New-Object byte[] (1MB + 7); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes); [IO.File]::WriteAllBytes((Join-Path $tree 'c.bin'), $bytes)
    Set-Content (Join-Path $tree 'd\e\f.txt') 'deep'
    Set-Content (Join-Path $tree 'System Volume Information\skip.txt') 'x'
    Set-Content (Join-Path $tree '$RECYCLE.BIN\skip.txt') 'x'
    New-Item -ItemType Junction -Path (Join-Path $tree 'link') -Target (Join-Path $tree 'a') | Out-Null
    $m = New-FileManifest $tree
    It 'hashes files by relative path' {
        $m['a\b.txt'] | Should Be ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes('hello'))) -replace '-')
        $m['c.bin'] | Should Be ((Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $tree 'c.bin')).Hash)
        $m.ContainsKey('d\e\f.txt') | Should Be $true
    }
    It 'records junctions by reparse tag and never follows them' {
        $m['link'] | Should Match '^REPARSE:'
        $m.ContainsKey('link\b.txt') | Should Be $false
    }
    It 'skips System Volume Information and the Recycle Bin' {
        @($m.Keys | Where-Object { $_ -like 'System Volume Information*' -or $_ -like '$RECYCLE.BIN*' }).Count | Should Be 0
    }
}

Describe 'Manifest comparison with VSS exclusions' {
    $rules = @(Get-VssExclusionRules -BuiltInOnly)
    function New-M([hashtable]$h) { $d = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase); foreach ($k in $h.Keys) { $d[$k] = $h[$k] }; , $d }
    $src = New-M @{ 'Windows\explorer.exe' = 'AA'; 'pagefile.sys' = 'BB'; 'Users\u\a.txt' = 'CC' }
    It 'passes when identical' {
        (Compare-FileManifests $src (New-M @{ 'Windows\explorer.exe' = 'AA'; 'pagefile.sys' = 'BB'; 'Users\u\a.txt' = 'CC' }) $rules).Pass | Should Be $true
    }
    It 'classifies a missing pagefile.sys as a VSS exclusion' {
        $r = Compare-FileManifests $src (New-M @{ 'Windows\explorer.exe' = 'AA'; 'Users\u\a.txt' = 'CC' }) $rules
        $r.Pass | Should Be $true; @($r.Excluded) -contains 'pagefile.sys' | Should Be $true
    }
    It 'fails on a changed, an unexplained missing, or an extra file' {
        (Compare-FileManifests $src (New-M @{ 'Windows\explorer.exe' = 'XX'; 'pagefile.sys' = 'BB'; 'Users\u\a.txt' = 'CC' }) $rules).Changed | Should Be 'Windows\explorer.exe'
        (Compare-FileManifests $src (New-M @{ 'Windows\explorer.exe' = 'AA'; 'pagefile.sys' = 'BB' }) $rules).Pass | Should Be $false
        (Compare-FileManifests $src (New-M @{ 'Windows\explorer.exe' = 'AA'; 'pagefile.sys' = 'BB'; 'Users\u\a.txt' = 'CC'; 'new.txt' = 'DD' }) $rules).Extra | Should Be 'new.txt'
    }
    It 'treats files unreadable identically on both sides as unverified, not as matches' {
        $a = New-M @{ 'x' = 'UNREADABLE:5' }; $r = Compare-FileManifests $a (New-M @{ 'x' = 'UNREADABLE:5' }) $rules
        $r.Pass | Should Be $true; @($r.Unverified) -contains 'x' | Should Be $true
        (Compare-FileManifests $a (New-M @{ 'x' = 'AB' }) $rules).Pass | Should Be $false
    }
}

Describe 'FilesNotToSnapshot rules' {
    It 'converts root-relative, environment and drive-qualified entries' {
        $r = Convert-FilesNotToSnapshotEntry '\hiberfil.sys'
        Test-PathExcluded 'hiberfil.sys' @($r) | Should Be $true
        Test-PathExcluded 'Windows\hiberfil.sys' @($r) | Should Be $false
        $u = Convert-FilesNotToSnapshotEntry '$UserProfile$\AppData\Local\Temp\* /s'
        Test-PathExcluded 'Users\snapgeist\AppData\Local\Temp\x\y.tmp' @($u) | Should Be $true
        Test-PathExcluded 'Users\snapgeist\Documents\y.tmp' @($u) | Should Be $false
        $w = Convert-FilesNotToSnapshotEntry '%windir%\softwaredistribution\*.* /s'
        Test-PathExcluded 'Windows\SoftwareDistribution\Download\a.cab' @($w) | Should Be $true
        $c = Convert-FilesNotToSnapshotEntry 'C:\Windows\system32\MSDtc\MSDTC.LOG'
        Test-PathExcluded 'Windows\System32\MSDtc\MSDTC.LOG' @($c) | Should Be $true
        Test-PathExcluded 'Windows\System32\MSDtc\x\MSDTC.LOG' @($c) | Should Be $false
    }
    It 'ignores entries it cannot resolve rather than guessing' {
        Convert-FilesNotToSnapshotEntry '%TEMP%\* /s' | Should Be $null
        Convert-FilesNotToSnapshotEntry '' | Should Be $null
    }
    It 'always includes pagefile, swapfile and hiberfil at the volume root' {
        $b = @(Get-VssExclusionRules -BuiltInOnly)
        foreach ($f in 'pagefile.sys', 'swapfile.sys', 'hiberfil.sys') { Test-PathExcluded $f $b | Should Be $true }
    }
}

Describe 'Boot event evaluation (by event record number, never by clock)' {
    # Records up to 1000 were already on the disk when it was restored; only newer ones are the restored boot.
    function E($rid, $id, $prov, $level = 4) { [pscustomobject]@{ RecordId = [long]$rid; Id = $id; ProviderName = $prov; Level = $level; TimeCreated = (Get-Date) } }
    $kg = 'Microsoft-Windows-Kernel-General'; $kp = 'Microsoft-Windows-Kernel-Power'
    It 'passes on a start newer than the restore followed by a full shutdown' {
        $r = Test-BootEvents @((E 990 12 $kg), (E 1001 12 $kg), (E 1050 13 $kg)) 1000
        $r.Started | Should Be $true; $r.CleanShutdown | Should Be $true; $r.Pass | Should Be $true
    }
    It 'accepts a Fast Startup (hybrid) shutdown, logged as Kernel-Power 109' {
        (Test-BootEvents @((E 1001 12 $kg), (E 1060 109 $kp)) 1000).Pass | Should Be $true
    }
    It 'fails when the only start was already on the disk at restore time' {
        (Test-BootEvents @((E 900 12 $kg), (E 950 13 $kg)) 1000).Pass | Should Be $false
    }
    It 'ignores a shutdown that precedes the restored start' {
        (Test-BootEvents @((E 1001 13 $kg), (E 1002 12 $kg)) 1000).CleanShutdown | Should Be $false
    }
    It 'fails and lists NTFS or disk errors after the restore' {
        $r = Test-BootEvents @((E 1001 12 $kg), (E 1002 55 'Ntfs' 2), (E 1003 13 $kg)) 1000
        $r.Pass | Should Be $false; @($r.DiskErrors).Count | Should Be 1
    }
    It 'requires the LAST restored session to end in a clean shutdown' {
        $r = Test-BootEvents @((E 1001 12 $kg), (E 1050 13 $kg), (E 1060 12 $kg)) 1000
        $r.CleanShutdown | Should Be $false; $r.Pass | Should Be $false; $r.StartCount | Should Be 2
    }
    It 'passes a clean second boot after a forced-off first boot, and reports the forced power-off' {
        $r = Test-BootEvents @((E 1001 12 $kg), (E 1060 12 $kg), (E 1061 41 $kp 1), (E 1090 13 $kg)) 1000
        $r.Pass | Should Be $true; $r.LastStartRecordId | Should Be 1060; $r.UnexpectedShutdowns | Should Be 1
    }
    It 'counts records written before the first restored start (e.g. the source session''s deferred shutdown events)' {
        $r = Test-BootEvents @((E 1001 109 $kp), (E 1002 13 $kg), (E 1003 12 $kg), (E 1010 13 $kg)) 1000
        $r.Pass | Should Be $true; $r.RecordsBeforeFirstStart | Should Be 2; $r.FirstStartRecordId | Should Be 1003
    }
    It 'accepts EventLog 6006, written live during an orderly shutdown (13/109 only reach the log on the next boot)' {
        $r = Test-BootEvents @((E 1001 12 $kg), (E 1100 6006 'EventLog')) 1000
        $r.CleanShutdown | Should Be $true; $r.Pass | Should Be $true
    }
    It 'ignores an EventLog 6006 that precedes the last start' {
        (Test-BootEvents @((E 1001 12 $kg), (E 1100 6006 'EventLog'), (E 1101 12 $kg)) 1000).CleanShutdown | Should Be $false
    }
    It 'ignores a 6006 followed by a later event log service start (service restarted, not a shutdown)' {
        (Test-BootEvents @((E 1001 6005 'EventLog'), (E 1002 12 $kg), (E 1050 6006 'EventLog'), (E 1060 6005 'EventLog')) 1000).CleanShutdown | Should Be $false
    }
    It 'accepts a 6006 that follows the session''s own service start' {
        (Test-BootEvents @((E 1001 6005 'EventLog'), (E 1002 12 $kg), (E 1050 6006 'EventLog')) 1000).Pass | Should Be $true
    }
    It 'does not accept 6006 from another provider' {
        (Test-BootEvents @((E 1001 12 $kg), (E 1100 6006 'SomethingElse')) 1000).CleanShutdown | Should Be $false
    }
}

Describe 'VSS exclusions on a non-system volume' {
    It 'keeps only root-relative entries (and built-ins) for a volume that is not the host system volume' {
        $rules = @(Get-VssExclusionRules -NonSystemVolume -ExtraEntries @('\FooCache\* /s', '%windir%\softwaredistribution\*.* /s', '$UserProfile$\AppData\Local\Temp\* /s', 'C:\Windows\x.log'))
        Test-PathExcluded 'FooCache\a\b.bin' $rules | Should Be $true
        Test-PathExcluded 'pagefile.sys' $rules | Should Be $true
        Test-PathExcluded 'Windows\SoftwareDistribution\Download\a.cab' $rules | Should Be $false
        Test-PathExcluded 'Users\u\AppData\Local\Temp\t.tmp' $rules | Should Be $false
        Test-PathExcluded 'Windows\x.log' $rules | Should Be $false
    }
}

Describe 'Copying protected files with backup semantics' {
    It 'copies a file byte for byte and refuses to overwrite' {
        $src = Join-Path $Temp 'evtx-src.bin'; $dst = Join-Path $Temp 'evtx-dst.bin'
        $b = New-Object byte[] 300000; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b); [IO.File]::WriteAllBytes($src, $b)
        Copy-FileWithBackupSemantics $src $dst
        (Get-FileHash $dst).Hash | Should Be (Get-FileHash $src).Hash
        { Copy-FileWithBackupSemantics $src $dst } | Should Throw
    }
}
Describe 'First-boot answer file for the applied image' {
    $generated = Get-ChildItem (Join-Path (Split-Path -Parent (Split-Path -Parent $here)) 'e2e-whole-disk-sandbox') -Recurse -Filter autounattend.xml -ErrorAction SilentlyContinue | Select-Object -First 1
    $out = Join-Path $Temp 'unattend.xml'
    It 'derives a specialize + oobeSystem answer file from the VirtualBox-generated one' -Skip:(-not $generated) {
        New-OfflineUnattend $generated.FullName $out
        $doc = [xml](Get-Content -LiteralPath $out -Raw)
        $ns = New-Object Xml.XmlNamespaceManager $doc.NameTable; $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        @($doc.SelectNodes("//u:settings[@pass='windowsPE']", $ns)).Count | Should Be 0
        @($doc.SelectNodes("//u:settings[@pass='specialize']", $ns)).Count | Should Be 1
        @($doc.SelectNodes("//u:settings[@pass='oobeSystem']", $ns)).Count | Should Be 1
        ($doc.SelectNodes("//u:settings[@pass='specialize']//u:RunSynchronousCommand/u:Path", $ns) | ForEach-Object InnerText) -join ' ' | Should Match 'PreventDeviceEncryption'
        $cmds = @($doc.SelectNodes("//u:FirstLogonCommands/u:SynchronousCommand/u:CommandLine", $ns) | ForEach-Object InnerText)
        $cmds.Count | Should Be 2
        $cmds[0] | Should Match 'SnapgeistFirstLogon\.txt'
        $cmds[1] | Should Match '^shutdown(\.exe)? /s /t \d+$'
        (Get-Content -LiteralPath $out -Raw) | Should Not Match 'VBOXPOST'
        ($doc.SelectNodes("//u:AutoLogon/u:Username", $ns) | ForEach-Object InnerText) | Should Be 'snapgeist'
    }
    It 'refuses a source answer file without the encryption guard' {
        $bad = Join-Path $Temp 'bad-autounattend.xml'
        Set-Content -LiteralPath $bad '<?xml version="1.0"?><unattend xmlns="urn:schemas-microsoft-com:unattend"><settings pass="specialize"/><settings pass="oobeSystem"/></unattend>'
        { New-OfflineUnattend $bad (Join-Path $Temp 'x.xml') } | Should Throw 'PreventDeviceEncryption'
    }
}
Describe 'Prerequisite gate' {
    $pass = Join-Path $Temp 'pass.Tests.ps1'; Set-Content $pass "Describe 'p' { It 'ok' { 1 | Should Be 1 } }"
    $fail = Join-Path $Temp 'fail.Tests.ps1'; Set-Content $fail "Describe 'f' { It 'bad' { 1 | Should Be 2 } }"
    $log = Join-Path $Temp 'gate.log'
    It 'passes when every suite passes' { { Invoke-PrerequisiteTests @($pass) $log } | Should Not Throw }
    It 'throws when any suite fails, naming it' { { Invoke-PrerequisiteTests @($pass, $fail) $log } | Should Throw 'fail.Tests.ps1' }
    It 'throws for a missing suite' { { Invoke-PrerequisiteTests @((Join-Path $Temp 'none.Tests.ps1')) $log } | Should Throw 'not found' }
    It 'is called by every elevated script before any disk operation' {
        foreach ($f in @(Get-ChildItem -Path (Join-Path $here '*-elevated.ps1'))) {
            $text = [IO.File]::ReadAllText($f.FullName)
            $gate = $text.IndexOf('Invoke-PrerequisiteTests @(')
            $disk = (@('Mount-TestVhdx ', 'Invoke-Diskpart ', 'Mount-DiskImage ') | ForEach-Object { $text.IndexOf($_) } | Where-Object { $_ -ge 0 } | Measure-Object -Minimum).Minimum
            $gate | Should BeGreaterThan 0
            $gate | Should BeLessThan $disk
        }
    }
}
Describe 'Static analysis of the boot-proof scripts' {
    $scripts = @(Get-ChildItem -LiteralPath $here -Filter *.ps1 | Where-Object { $_.Name -notlike '*.Tests.ps1' }) + @(Get-Item (Join-Path $here 'BootProof.psm1'))
    $helpers = Join-Path (Split-Path -Parent $here) 'e2e-whole-disk-helpers.ps1'
    foreach ($s in $scripts) {
        $errs = $null; $ast = [Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$null, [ref]$errs)
        It "$($s.Name) parses and is pure ASCII" {
            @($errs).Count | Should Be 0
            @([IO.File]::ReadAllBytes($s.FullName) | Where-Object { $_ -gt 127 }).Count | Should Be 0
        }
        It "$($s.Name) has no variable used in two capitalizations within one scope" {
            $vars = $ast.FindAll({ $args[0] -is [Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object {
                $scope = '<script>'; $p = $_.Parent
                while ($p) { if ($p -is [Management.Automation.Language.FunctionDefinitionAst]) { $scope = $p.Name; break }; $p = $p.Parent }
                [pscustomobject]@{ Scope = $scope; Name = $_.VariablePath.UserPath }
            }
            $clash = $vars | Where-Object { $_.Name -notmatch ':' } | Group-Object { "$($_.Scope)|$($_.Name.ToLowerInvariant())" } |
                Where-Object { @($_.Group.Name | Sort-Object -Unique -CaseSensitive).Count -gt 1 } | ForEach-Object { $_.Name }
            @($clash) -join '; ' | Should Be ''
        }
        It "$($s.Name) calls only defined or available commands" {
            $defined = @{}
            foreach ($f in @($s.FullName, $helpers, (Join-Path $here 'BootProof.psm1'))) {
                ([Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$null)).FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $defined[$_.Name] = $true }
            }
            $calls = $ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ }
            @($calls | Sort-Object -Unique | Where-Object { -not $defined[$_] -and -not (Get-Command $_ -ErrorAction SilentlyContinue) }) -join ',' | Should Be ''
        }
    }
    It 'embeds C# only in single-quoted here-strings (PowerShell would expand $names inside double quotes)' {
        $files = @(Get-ChildItem -Path (Join-Path $here '*') -Include *.ps1, *.psm1 | Where-Object { $_.Name -notlike '*.Tests.ps1' }) + @(Get-Item (Join-Path (Split-Path -Parent $here) 'e2e-whole-disk-helpers.ps1'))
        @($files | Select-String -Pattern 'TypeDefinition @"' -SimpleMatch).Count | Should Be 0
    }
    It 'every VM-changing VBoxManage call in the source-VM builder follows an owned-name check' {
        $text = [IO.File]::ReadAllText((Join-Path $here 'new-windows-source-vm.ps1'))
        foreach ($verb in 'startvm', 'controlvm', 'clonemedium') {
            $at = $text.IndexOf("'$verb'"); $at | Should BeGreaterThan 0
            $text.LastIndexOf('Assert-OwnedVm', $at) | Should BeGreaterThan 0
        }
    }
}
} finally {
    Remove-Item -LiteralPath $Temp -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Guest shutdown by keystrokes (VirtualBox ACPI button means sleep on this guest)' {
    $plan = @(Get-GuestShutdownKeystrokes)
    It 'opens the Run dialog with Win+R (make and break codes, Win released last)' {
        $winR = $plan | Where-Object { $_.Name -eq 'open-run-dialog' }
        ($winR.Args -join ' ') | Should Be 'keyboardputscancode e0 5b 13 93 e0 db'
    }
    It 'types exactly shutdown.exe /s /t 0' {
        $typed = $plan | Where-Object { $_.Name -eq 'type-command' }
        $typed.Args[0] | Should Be 'keyboardputstring'; $typed.Args[1] | Should Be 'shutdown.exe /s /t 0'
    }
    It 'wakes the display first and presses Enter last' {
        $plan[0].Name | Should Be 'wake-display'; $plan[$plan.Count - 1].Name | Should Be 'press-enter'
        ($plan[$plan.Count - 1].Args -join ' ') | Should Be 'keyboardputscancode 1c 9c'
    }
    It 'pauses after every step so the guest can react' {
        @($plan | Where-Object { $_.PauseSeconds -lt 1 }).Count | Should Be 0
    }
}

Describe 'Desktop detection from screenshot sizes' {
    It 'needs two consecutive large (detailed) screenshots' {
        Test-DesktopVisible @(2367, 1298990) | Should Be $false
        Test-DesktopVisible @(1298990, 1184233) | Should Be $true
    }
    It 'treats the sign-in screen (about 340 KB) and black screens as not the desktop' {
        Test-DesktopVisible @(347352, 347309) | Should Be $false
        Test-DesktopVisible @(4023, 2367) | Should Be $false
    }
    It 'returns false with fewer than two screenshots' {
        Test-DesktopVisible @(1298990) | Should Be $false
        Test-DesktopVisible @() | Should Be $false
    }
}