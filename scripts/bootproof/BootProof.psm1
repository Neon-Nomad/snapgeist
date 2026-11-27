# Pure helper functions for the Snapgeist restore-and-boot proof (no elevation, no disks).

function Test-IsoHash([string]$IsoPath, [string]$ExpectedSha256) {
    if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) { throw "ISO not found: $IsoPath" }
    $expected = $ExpectedSha256.Trim()
    if ($expected -notmatch '^[0-9A-Fa-f]{64}$') { throw "Expected SHA-256 must be 64 hexadecimal characters, got '$ExpectedSha256'" }
    (Get-FileHash -Algorithm SHA256 -LiteralPath $IsoPath).Hash -eq $expected.ToUpperInvariant()
}

function New-BootProofVmName([string]$Role) {
    if ($Role -notmatch '^[A-Za-z]+$') { throw "VM role must be a single word of letters: '$Role'" }
    'Snapgeist-BootProof-{0}-{1}' -f $Role, ([guid]::NewGuid().ToString('N').Substring(0, 8))
}

function Test-BootProofVmName([string]$Name) {
    $Name -cmatch '^Snapgeist-BootProof-[A-Za-z]+-[0-9a-f]{8}$'
}

if (-not ('SnapgeistBootProof.Manifest' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;
namespace SnapgeistBootProof {
    // Relative path -> SHA-256 (or REPARSE:<attributes> / UNREADABLE:<reason>) for a whole volume or folder.
    // Never follows reparse points (junctions, symlinks); skips System Volume Information and the Recycle Bin.
    public static class Manifest {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string system, string name, out long luid);
        [StructLayout(LayoutKind.Sequential, Pack = 4)] struct TokenPrivilege { public int Count; public long Luid; public int Attributes; }
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, int length, IntPtr previous, IntPtr returned);
        [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

        // Enables SeBackupPrivilege for this process (an elevated administrator holds it, disabled).
        public static bool EnableBackupPrivilege() {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0028, out token)) return false;
            try {
                long luid;
                if (!LookupPrivilegeValue(null, "SeBackupPrivilege", out luid)) return false;
                var tp = new TokenPrivilege { Count = 1, Luid = luid, Attributes = 2 };
                if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
                return Marshal.GetLastWin32Error() == 0;
            } finally { CloseHandle(token); }
        }

        static string Hash(string path) {
            // GENERIC_READ, share read/write/delete, OPEN_EXISTING, BACKUP_SEMANTICS | SEQUENTIAL_SCAN.
            using (var h = CreateFile(path, 0x80000000, 7, IntPtr.Zero, 3, 0x02000000 | 0x08000000, IntPtr.Zero)) {
                if (h.IsInvalid) return "UNREADABLE:" + Marshal.GetLastWin32Error();
                try {
                    using (var fs = new FileStream(h, FileAccess.Read, 1 << 20))
                    using (var sha = SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(fs)).Replace("-", "");
                } catch (Exception e) { return "UNREADABLE:" + e.GetType().Name; }
            }
        }

        // Copies a file opened with backup semantics (reads files whose ACL would deny a normal open).
        public static void CopyWithBackupSemantics(string source, string destination) {
            using (var h = CreateFile(source, 0x80000000, 7, IntPtr.Zero, 3, 0x02000000 | 0x08000000, IntPtr.Zero)) {
                if (h.IsInvalid) throw new IOException("Cannot open " + source + " (Win32 error " + Marshal.GetLastWin32Error() + ")");
                using (var src = new FileStream(h, FileAccess.Read, 1 << 20))
                using (var dst = new FileStream(destination, FileMode.CreateNew, FileAccess.Write)) src.CopyTo(dst);
            }
        }
        public static Dictionary<string, string> Build(string root) {
            var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            string baseDir = root.TrimEnd('\\') + "\\";
            var stack = new Stack<string>(); stack.Push(baseDir);
            while (stack.Count > 0) {
                string dir = stack.Pop();
                IEnumerable<FileSystemInfo> items;
                try { items = new List<FileSystemInfo>(new DirectoryInfo(dir).EnumerateFileSystemInfos()); }
                catch (Exception e) { result[dir.Substring(baseDir.Length).TrimEnd('\\') + "\\"] = "UNREADABLE:" + e.GetType().Name; continue; }
                foreach (var item in items) {
                    string rel = item.FullName.Substring(baseDir.Length);
                    bool isDir = (item.Attributes & FileAttributes.Directory) != 0;
                    if ((item.Attributes & FileAttributes.ReparsePoint) != 0) { result[rel] = "REPARSE:" + (isDir ? "dir" : "file"); continue; }
                    if (isDir) {
                        if (dir == baseDir && (string.Equals(item.Name, "System Volume Information", StringComparison.OrdinalIgnoreCase) || string.Equals(item.Name, "$RECYCLE.BIN", StringComparison.OrdinalIgnoreCase))) continue;
                        stack.Push(item.FullName + "\\");
                    } else {
                        result[rel] = Hash(item.FullName);
                    }
                }
            }
            return result;
        }
    }
}
'@
}

function Enable-BackupPrivilege { [SnapgeistBootProof.Manifest]::EnableBackupPrivilege() }

function New-FileManifest([string]$Root) {
    if (-not [IO.Directory]::Exists($Root)) { throw "Manifest root not found: $Root" }
    [SnapgeistBootProof.Manifest]::Build($Root)
}

function Convert-FilesNotToSnapshotEntry([string]$Entry) {
    # VSS FilesNotToSnapshot syntax: <path>\<file pattern>[ /s]. Returns $null for entries that
    # cannot be resolved to a volume-relative path (never guesses).
    if (-not $Entry -or -not $Entry.Trim()) { return $null }
    $e = $Entry.Trim(); $recursive = $false
    if ($e -match '\s+/s$') { $recursive = $true; $e = ($e -replace '\s+/s$', '').Trim() }
    $e = $e -replace '^\$UserProfile\$', 'Users\*' -replace '^%(windir|SystemRoot)%', 'Windows' -replace '^[A-Za-z]:\\', '' -replace '^\\', ''
    if ($e -match '[%$]') { return $null }
    $slash = $e.LastIndexOf('\')
    $dir = if ($slash -ge 0) { $e.Substring(0, $slash) } else { '' }
    $glob = if ($slash -ge 0) { $e.Substring($slash + 1) } else { $e }
    if ($glob -eq '*.*') { $glob = '*' }
    [pscustomobject]@{ Entry = $Entry; Directory = $dir; FileGlob = $glob; Recursive = $recursive }
}

function Test-PathExcluded([string]$RelativePath, $Rules) {
    $slash = $RelativePath.LastIndexOf('\')
    $dir = if ($slash -ge 0) { $RelativePath.Substring(0, $slash) } else { '' }
    $name = if ($slash -ge 0) { $RelativePath.Substring($slash + 1) } else { $RelativePath }
    foreach ($r in @($Rules)) {
        if (-not $r) { continue }
        if ($name -notlike $r.FileGlob) { continue }
        if ($dir -like $r.Directory) { return $true }
        if ($r.Recursive -and $r.Directory -and $dir -like ($r.Directory + '\*')) { return $true }
        if ($r.Recursive -and -not $r.Directory) { return $true }
    }
    $false
}

function Get-VssExclusionRules([switch]$BuiltInOnly, [switch]$NonSystemVolume, [string[]]$ExtraEntries) {
    # Files VSS never includes in a shadow copy, plus FilesNotToSnapshot entries from this host (the host's
    # VSS service makes the shadow copy). On a volume that is not the host's system volume, only
    # root-relative entries ("\...") apply; %windir%/$UserProfile$/drive-qualified ones refer to the host.
    $rules = @('\pagefile.sys', '\swapfile.sys', '\hiberfil.sys') | ForEach-Object { Convert-FilesNotToSnapshotEntry $_ }
    $entries = @()
    if (-not $BuiltInOnly) {
        $item = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\BackupRestore\FilesNotToSnapshot' -ErrorAction SilentlyContinue
        if ($item) { foreach ($name in $item.GetValueNames()) { $entries += @($item.GetValue($name)) } }
    }
    $entries += @($ExtraEntries | Where-Object { $_ })
    foreach ($v in $entries) {
        if ($NonSystemVolume -and -not "$v".Trim().StartsWith('\')) { continue }
        $c = Convert-FilesNotToSnapshotEntry $v
        if ($c) { $rules += $c }
    }
    $rules
}

function Compare-FileManifests($Source, $Restored, $Rules) {
    $missing = New-Object Collections.Generic.List[string]; $changed = New-Object Collections.Generic.List[string]
    $extra = New-Object Collections.Generic.List[string]; $excluded = New-Object Collections.Generic.List[string]; $unverified = New-Object Collections.Generic.List[string]
    foreach ($k in $Source.Keys) {
        $sv = $Source[$k]
        if (-not $Restored.ContainsKey($k)) { if (Test-PathExcluded $k $Rules) { $excluded.Add($k) } else { $missing.Add($k) }; continue }
        $rv = $Restored[$k]
        if ($sv -ne $rv) { if (Test-PathExcluded $k $Rules) { $excluded.Add($k) } else { $changed.Add($k) }; continue }
        if ($sv -like 'UNREADABLE:*') { $unverified.Add($k) }
    }
    foreach ($k in $Restored.Keys) { if (-not $Source.ContainsKey($k)) { $extra.Add($k) } }
    [pscustomobject]@{ Missing = @($missing); Changed = @($changed); Extra = @($extra); Excluded = @($excluded); Unverified = @($unverified)
        Pass = ($missing.Count -eq 0 -and $changed.Count -eq 0 -and $extra.Count -eq 0) }
}

function Test-BootEvents($Events, [long]$AfterRecordId) {
    # Only events with a record number above $AfterRecordId were written after the restore: the guest's
    # clock is never compared with the host's. A shutdown counts if it follows the first restored start:
    # Kernel-General 13 (full shutdown) or Kernel-Power 109 (shutdown transition, incl. Fast Startup).
    $after = @($Events | Where-Object { [long]$_.RecordId -gt $AfterRecordId } | Sort-Object { [long]$_.RecordId })
    $starts = @($after | Where-Object { $_.Id -eq 12 -and $_.ProviderName -eq 'Microsoft-Windows-Kernel-General' })
    $first = if ($starts.Count) { [long]$starts[0].RecordId } else { $null }
    $shutdowns = @($after | Where-Object { $first -ne $null -and [long]$_.RecordId -gt $first -and (($_.Id -eq 13 -and $_.ProviderName -eq 'Microsoft-Windows-Kernel-General') -or ($_.Id -eq 109 -and $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power')) })
    $disk = @($after | Where-Object { @('Ntfs', 'Microsoft-Windows-Ntfs', 'disk') -contains $_.ProviderName -and $_.Level -ge 1 -and $_.Level -le 2 })
    [pscustomobject]@{ Started = [bool]$starts.Count; FirstStartRecordId = $first; CleanShutdown = [bool]$shutdowns.Count
        DiskErrors = @($disk); Pass = ([bool]$starts.Count -and [bool]$shutdowns.Count -and $disk.Count -eq 0) }
}

function Export-FileManifest($Manifest, [string]$Path) {
    # One "relative path<TAB>value" line per entry, sorted, so manifests can be diffed and archived.
    $w = New-Object IO.StreamWriter($Path, $false, (New-Object Text.UTF8Encoding $false))
    try { foreach ($k in ($Manifest.Keys | Sort-Object)) { $w.WriteLine("$k`t$($Manifest[$k])") } } finally { $w.Dispose() }
}

function Get-PartitionVolumePath([int]$DiskNumber, [int]$PartitionNumber, [int]$TimeoutSeconds = 30) {
    # Volumes arrive a moment after a disk is attached; wait for the \\?\Volume{GUID}\ path to be usable.
    for ($i = 0; $i -lt $TimeoutSeconds * 2; $i++) {
        $ap = @((Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber).AccessPaths) | Where-Object { $_ -like '\\?\Volume{*' } | Select-Object -First 1
        if ($ap -and [IO.Directory]::Exists($ap)) { return $ap }
        Start-Sleep -Milliseconds 500
    }
    throw "Volume for disk $DiskNumber partition $PartitionNumber did not appear"
}
function New-OfflineUnattend([string]$GeneratedAnswerFile, [string]$OutPath) {
    # Turns the VirtualBox-generated autounattend.xml into the answer file for an image applied with
    # DISM: drops the installer-only windowsPE pass and replaces VirtualBox's post-install step with
    # a completion marker plus shutdown. Keeps the account, auto sign-in and encryption guard.
    $doc = New-Object Xml.XmlDocument; $doc.PreserveWhitespace = $false; $doc.Load($GeneratedAnswerFile)
    $u = 'urn:schemas-microsoft-com:unattend'
    $ns = New-Object Xml.XmlNamespaceManager $doc.NameTable; $ns.AddNamespace('u', $u); $ns.AddNamespace('wcm', 'http://schemas.microsoft.com/WMIConfig/2002/State')
    $guard = $doc.SelectNodes("//u:settings[@pass='specialize']//u:RunSynchronousCommand/u:Path", $ns) | Where-Object { $_.InnerText -match 'PreventDeviceEncryption' }
    if (-not $guard) { throw "Source answer file lacks the PreventDeviceEncryption guard: $GeneratedAnswerFile" }
    foreach ($pe in @($doc.SelectNodes("//u:settings[@pass='windowsPE']", $ns))) { [void]$pe.ParentNode.RemoveChild($pe) }
    $flc = $doc.SelectSingleNode("//u:settings[@pass='oobeSystem']//u:FirstLogonCommands", $ns)
    if (-not $flc) { throw 'Source answer file has no oobeSystem FirstLogonCommands' }
    $flc.RemoveAll()
    $commands = @(
        @{ Line = 'cmd.exe /c echo Snapgeist first logon completed %DATE% %TIME% > C:\SnapgeistFirstLogon.txt'; Description = 'Snapgeist: record completed first sign-in' },
        @{ Line = 'shutdown.exe /s /t 30'; Description = 'Snapgeist: shut down to signal setup is complete' })
    $order = 1
    foreach ($c in $commands) {
        $sc = $doc.CreateElement('SynchronousCommand', $u)
        $attr = $doc.CreateAttribute('wcm', 'action', 'http://schemas.microsoft.com/WMIConfig/2002/State'); $attr.Value = 'add'; [void]$sc.Attributes.Append($attr)
        foreach ($pair in @(@('Order', "$order"), @('CommandLine', $c.Line), @('Description', $c.Description))) {
            $e = $doc.CreateElement($pair[0], $u); $e.InnerText = $pair[1]; [void]$sc.AppendChild($e)
        }
        [void]$flc.AppendChild($sc); $order++
    }
    $settings = New-Object Xml.XmlWriterSettings; $settings.Indent = $true; $settings.Encoding = New-Object Text.UTF8Encoding $false
    $w = [Xml.XmlWriter]::Create($OutPath, $settings); try { $doc.Save($w) } finally { $w.Dispose() }
}
function Invoke-PrerequisiteTests([string[]]$Suites, [string]$LogPath) {
    # Runs each Pester suite in a fresh powershell.exe (Add-Type classes cannot reload in-session).
    # Throws before the caller touches any disk if any suite reports a failure.
    foreach ($suite in $Suites) {
        if (-not (Test-Path -LiteralPath $suite)) { throw "Prerequisite test suite not found: $suite" }
        if ($suite.Contains("'")) { throw "Unsupported character in path: $suite" }
        Write-Host "[$(Get-Date -Format HH:mm:ss)] Prerequisite tests: $(Split-Path -Leaf $suite)"
        $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Invoke-Pester -Script '$suite' -EnableExit" 2>&1 | ForEach-Object { "$_" } | Add-Content -LiteralPath $LogPath
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $previous }
        if ($code -ne 0) { throw "Prerequisite tests failed ($code failing) in $(Split-Path -Leaf $suite). Nothing was attached or written. See $LogPath" }
    }
}
function Copy-FileWithBackupSemantics([string]$Source, [string]$Destination) { [SnapgeistBootProof.Manifest]::CopyWithBackupSemantics($Source, $Destination) }

Export-ModuleMember -Function Test-IsoHash, New-BootProofVmName, Test-BootProofVmName, Enable-BackupPrivilege, New-FileManifest, Convert-FilesNotToSnapshotEntry, Test-PathExcluded, Get-VssExclusionRules, Compare-FileManifests, Test-BootEvents, Export-FileManifest, Get-PartitionVolumePath, New-OfflineUnattend, Invoke-PrerequisiteTests, Copy-FileWithBackupSemantics
