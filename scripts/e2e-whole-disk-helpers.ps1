# Helpers for e2e-whole-disk-vhdx.ps1 that need no elevation, so they can be tested on ordinary files.

if (-not ('SnapgeistTest.RawDisk' -as [type])) {
    Add-Type -Namespace SnapgeistTest -Name RawDisk -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(string name, int access, int share, IntPtr sa, int disposition, int flags, IntPtr template);
'@
}

# Streaming, read-only SHA-256 of a byte range of a device (\\.\PhysicalDriveN) or file.
# Offsets and lengths used against disks are whole 512-byte sectors.
function Assert-DevicePath($Path) {
    # A device (\\.\PhysicalDriveN) or file path; refuse objects that would silently become text.
    if ($null -eq $Path -or $Path -isnot [string] -or $Path.Length -eq 0 -or $Path.IndexOf('"') -ge 0) { throw "Expected a device or file path string but got [$(if ($null -eq $Path) { 'null' } else { $Path.GetType().FullName })] '$Path'" }
    $Path
}
function Get-RangeSha($Path, [long]$Offset, [long]$Length) {
    $Path = Assert-DevicePath $Path
    # GENERIC_READ (0x80000000 as a signed int), FILE_SHARE_READ|WRITE, OPEN_EXISTING.
    $h = [SnapgeistTest.RawDisk]::CreateFile($Path, [int]-2147483648, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
    if ($h.IsInvalid) { throw "Cannot open $Path for reading (Win32 error $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))" }
    $fs = New-Object IO.FileStream($h, [IO.FileAccess]::Read, 4096)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs.Position = $Offset
        $buf = New-Object byte[] (4MB)
        $remaining = $Length
        while ($remaining -gt 0) {
            $want = [int][Math]::Min([long]$buf.Length, $remaining)
            $n = $fs.Read($buf, 0, $want)
            if ($n -le 0) { throw "Short read from $Path at offset $($Offset + $Length - $remaining)" }
            [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
            $remaining -= $n
        }
        [void]$sha.TransformFinalBlock($buf, 0, 0)
        [BitConverter]::ToString($sha.Hash) -replace '-'
    } finally { $fs.Dispose(); $sha.Dispose() }
}

# Streaming, read-only copy of a byte range of a device or file into a new file.
function Copy-RangeToFile($Path, [long]$Offset, [long]$Length, $OutFile) {
    $Path = Assert-DevicePath $Path; $OutFile = Assert-DevicePath $OutFile
    $h = [SnapgeistTest.RawDisk]::CreateFile($Path, [int]-2147483648, 3, [IntPtr]::Zero, 3, 0, [IntPtr]::Zero)
    if ($h.IsInvalid) { throw "Cannot open $Path for reading (Win32 error $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))" }
    $fs = New-Object IO.FileStream($h, [IO.FileAccess]::Read, 4096)
    $out = $null
    try {
        $out = [IO.File]::Open($OutFile, 'CreateNew', 'Write', 'None')
        $fs.Position = $Offset
        $buf = New-Object byte[] (4MB)
        $remaining = $Length
        while ($remaining -gt 0) {
            $n = $fs.Read($buf, 0, [int][Math]::Min([long]$buf.Length, $remaining))
            if ($n -le 0) { throw "Short read from $Path" }
            $out.Write($buf, 0, $n); $remaining -= $n
        }
    } finally { $fs.Dispose(); if ($out) { $out.Dispose() } }
}

if (-not ('SnapgeistTest.Diff' -as [type])) {
    Add-Type -TypeDefinition @'
namespace SnapgeistTest {
    public static class Diff {
        // Compares two files byte by byte; returns "<count> differing bytes" plus the first offsets
        // grouped into 512-byte sectors, or "identical". Length differences are reported too.
        public static string Summary(string a, string b, int maxSectors) {
            var x = System.IO.File.ReadAllBytes(a); var y = System.IO.File.ReadAllBytes(b);
            long count = 0; var sectors = new System.Collections.Generic.List<long>();
            int n = System.Math.Min(x.Length, y.Length);
            for (int i = 0; i < n; i++) {
                if (x[i] != y[i]) {
                    count++;
                    long s = i / 512;
                    if ((sectors.Count == 0 || sectors[sectors.Count - 1] != s) && sectors.Count < maxSectors) sectors.Add(s);
                }
            }
            if (count == 0 && x.Length == y.Length) return "identical";
            return count + " differing bytes" + (x.Length != y.Length ? " (lengths " + x.Length + " vs " + y.Length + ")" : "")
                + "; first differing sectors: " + string.Join(",", sectors);
        }
    }
}
'@
}

if (-not ('SnapgeistTest.Fat32Diff' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
namespace SnapgeistTest {
    // Attributes every byte that differs between two images of the same FAT32 volume.
    // "Windows metadata" means: FSInfo (and its backup), FAT entry 1 (volume dirty flag) or FAT
    // entries of System Volume Information clusters, the root-directory entries of System Volume
    // Information (short entry and its long-name entries), and System Volume Information clusters.
    // Anything else is "unexplained".
    public static class Fat32Diff {
        static uint U32(byte[] b, long o) { return BitConverter.ToUInt32(b, (int)o); }
        static ushort U16(byte[] b, long o) { return BitConverter.ToUInt16(b, (int)o); }
        class Vol {
            public byte[] B; public int Bps, Spc, Rsvd, NFats; public long FatSz, DataStart; public uint Root; public int FsInfo, BackupBoot;
            public Vol(byte[] b) {
                B = b; Bps = U16(b, 11); Spc = b[13]; Rsvd = U16(b, 14); NFats = b[16]; FatSz = U32(b, 36); Root = U32(b, 44);
                FsInfo = U16(b, 48); BackupBoot = U16(b, 50);
                if (Bps != 512 || Spc == 0 || FatSz == 0 || b[82] != (byte)'F') throw new Exception("Not a FAT32 volume with 512-byte sectors");
                DataStart = Rsvd + NFats * FatSz;
            }
            public uint Fat(uint c) { long o = (long)Rsvd * Bps + (long)c * 4; return o + 4 <= B.Length ? U32(B, o) & 0x0FFFFFFF : 0x0FFFFFFF; }
            public List<uint> Chain(uint c) {
                var r = new List<uint>(); var seen = new HashSet<uint>();
                while (c >= 2 && c < 0x0FFFFFF7 && seen.Add(c) && r.Count < 1000000) { r.Add(c); c = Fat(c); }
                return r;
            }
            public long ClusterOffset(uint c) { return (DataStart + (long)(c - 2) * Spc) * Bps; }
            public int ClusterBytes { get { return Spc * Bps; } }
        }
        // Walks a directory chain; yields (absolute entry offset, entry first cluster, attr, isSviShort).
        static IEnumerable<long[]> Entries(Vol v, uint dirCluster) {
            foreach (uint c in v.Chain(dirCluster)) {
                long baseOff = v.ClusterOffset(c);
                for (long o = baseOff; o + 32 <= baseOff + v.ClusterBytes && o + 32 <= v.B.Length; o += 32) {
                    if (v.B[o] == 0) yield break;
                    yield return new long[] { o, ((long)U16(v.B, o + 20) << 16) | U16(v.B, o + 26), v.B[o + 11] };
                }
            }
        }
        static bool IsSvi(Vol v, long o, long attr) {
            if (v.B[o] == 0xE5 || (attr & 0x0F) == 0x0F || (attr & 0x10) == 0) return false;
            string name = System.Text.Encoding.ASCII.GetString(v.B, (int)o, 8);
            return name.StartsWith("SYSTEM~");
        }
        static void Collect(Vol v, uint dir, HashSet<uint> clusters, int depth) {
            if (depth > 16) return;
            foreach (var e in Entries(v, dir)) {
                long o = e[0]; uint first = (uint)e[1]; long attr = e[2];
                if (v.B[o] == 0xE5 || (attr & 0x0F) == 0x0F || v.B[o] == (byte)'.') continue;
                foreach (uint c in v.Chain(first)) clusters.Add(c);
                if ((attr & 0x10) != 0 && first >= 2) Collect(v, first, clusters, depth + 1);
            }
        }
        // Root-directory byte ranges [start,end) of the SVI short entry plus its preceding long-name entries.
        static List<long[]> SviRootSlots(Vol v, HashSet<uint> sviClusters) {
            var slots = new List<long[]>(); var prev = new List<long>();
            foreach (var e in Entries(v, v.Root)) {
                long o = e[0]; long attr = e[2];
                if (v.B[o] != 0xE5 && (attr & 0x0F) == 0x0F) { prev.Add(o); continue; }
                if (IsSvi(v, o, attr)) {
                    foreach (long p in prev) slots.Add(new long[] { p, p + 32 });
                    slots.Add(new long[] { o, o + 32 });
                    foreach (uint c in v.Chain((uint)e[1])) sviClusters.Add(c);
                    Collect(v, (uint)e[1], sviClusters, 0);
                }
                prev.Clear();
            }
            return slots;
        }
        public static string Classify(string capturedPath, string restoredPath, out long unexplained) {
            var a = new Vol(System.IO.File.ReadAllBytes(capturedPath));
            var b = new Vol(System.IO.File.ReadAllBytes(restoredPath));
            if (a.B.Length != b.B.Length) throw new Exception("Image lengths differ");
            if (a.Rsvd != b.Rsvd || a.FatSz != b.FatSz || a.Spc != b.Spc || a.Root != b.Root) throw new Exception("FAT32 geometry differs");
            var svi = new HashSet<uint>();
            var slots = SviRootSlots(a, svi); slots.AddRange(SviRootSlots(b, svi));
            long fatStart = (long)a.Rsvd * 512, fatEnd = (a.Rsvd + a.NFats * a.FatSz) * 512, fatBytes = a.FatSz * 512;
            long fsinfo = 0, fat = 0, rootSvi = 0, sviData = 0; unexplained = 0; var firstUnexplained = new List<long>();
            for (long i = 0; i < a.B.Length; i++) {
                if (a.B[i] == b.B[i]) continue;
                long sector = i / 512; bool ok = false;
                if (sector == a.FsInfo || sector == a.BackupBoot + a.FsInfo) { fsinfo++; ok = true; }
                else if (i >= fatStart && i < fatEnd) {
                    uint entry = (uint)(((i - fatStart) % fatBytes) / 4);
                    if (entry == 1 || svi.Contains(entry)) { fat++; ok = true; }
                } else if (sector >= a.DataStart) {
                    uint c = (uint)((sector - a.DataStart) / a.Spc + 2);
                    if (svi.Contains(c)) { sviData++; ok = true; }
                    else foreach (var s in slots) if (i >= s[0] && i < s[1]) { rootSvi++; ok = true; break; }
                }
                if (!ok) { unexplained++; if (firstUnexplained.Count < 8) firstUnexplained.Add(i); }
            }
            return string.Format("fsinfo={0} fat(dirty/SVI)={1} root SVI entry={2} SVI clusters={3} UNEXPLAINED={4}{5}",
                fsinfo, fat, rootSvi, sviData, unexplained, unexplained > 0 ? " at byte offsets " + string.Join(",", firstUnexplained) : "");
        }
    }
}
'@
}

if (-not ('SnapgeistTest.Fat32Reader' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
namespace SnapgeistTest {
    // Minimal, independent FAT32 reader over a raw partition image: no Windows file-system driver.
    // Resolves 8.3 short-name paths (e.g. "EFI/BOOT/BOOTX64.EFI") and hashes the file contents.
    public static class Fat32Reader {
        static uint U32(byte[] b, long o) { return BitConverter.ToUInt32(b, (int)o); }
        static ushort U16(byte[] b, long o) { return BitConverter.ToUInt16(b, (int)o); }
        static string ShortName(string part) {
            string n = part.ToUpperInvariant(), ext = "";
            int dot = n.LastIndexOf('.');
            if (dot >= 0) { ext = n.Substring(dot + 1); n = n.Substring(0, dot); }
            if (n.Length > 8 || ext.Length > 3) throw new Exception("Not an 8.3 name: " + part);
            return n.PadRight(8) + ext.PadRight(3);
        }
        public static string FileSha256(string imagePath, string path) {
            byte[] b = System.IO.File.ReadAllBytes(imagePath);
            int bps = U16(b, 11), spc = b[13], rsvd = U16(b, 14), nfats = b[16]; long fatsz = U32(b, 36); uint root = U32(b, 44);
            if (bps != 512 || spc == 0 || fatsz == 0) throw new Exception("Not a FAT32 image");
            long dataStart = rsvd + nfats * fatsz, cluster = spc * bps;
            Func<uint, uint> fat = c => U32(b, (long)rsvd * bps + (long)c * 4) & 0x0FFFFFFF;
            Func<uint, List<uint>> chain = c => { var r = new List<uint>(); var seen = new HashSet<uint>(); while (c >= 2 && c < 0x0FFFFFF7 && seen.Add(c)) { r.Add(c); c = fat(c); } return r; };
            Func<uint, long> off = c => (dataStart + (long)(c - 2) * spc) * bps;
            uint dir = root; uint first = 0; long size = 0; bool isDir = true;
            foreach (string part in path.Split('/')) {
                if (!isDir) throw new Exception("Not a directory in path " + path);
                string want = ShortName(part); bool found = false;
                foreach (uint c in chain(dir)) {
                    for (long o = off(c); o < off(c) + cluster; o += 32) {
                        if (b[o] == 0) break;
                        byte attr = b[o + 11];
                        if (b[o] == 0xE5 || (attr & 0x0F) == 0x0F || (attr & 0x08) != 0) continue;
                        if (System.Text.Encoding.ASCII.GetString(b, (int)o, 11) != want) continue;
                        first = ((uint)U16(b, o + 20) << 16) | U16(b, o + 26); size = U32(b, o + 28); isDir = (attr & 0x10) != 0; found = true; break;
                    }
                    if (found) break;
                }
                if (!found) throw new Exception("Not found in FAT32 image: " + path);
                dir = first;
            }
            if (isDir) throw new Exception(path + " is a directory");
            var data = new System.IO.MemoryStream(); long left = size;
            foreach (uint c in chain(first)) { if (left <= 0) break; int n = (int)Math.Min(cluster, left); data.Write(b, (int)off(c), n); left -= n; }
            if (left > 0) throw new Exception("Cluster chain shorter than file size for " + path);
            return BitConverter.ToString(System.Security.Cryptography.SHA256.Create().ComputeHash(data.ToArray())).Replace("-", "");
        }
    }
    public static class DiffList {
        // Writes every differing byte as "offset sector captured restored" (hex values); returns the count.
        public static long ListAll(string a, string b, string outFile) {
            var x = System.IO.File.ReadAllBytes(a); var y = System.IO.File.ReadAllBytes(b);
            if (x.Length != y.Length) throw new Exception("Lengths differ: " + x.Length + " vs " + y.Length);
            long count = 0;
            using (var w = new System.IO.StreamWriter(outFile)) {
                w.WriteLine("offset\tsector\tcaptured\trestored");
                for (long i = 0; i < x.Length; i++) if (x[i] != y[i]) { count++; w.WriteLine(i + "\t" + (i / 512) + "\t" + x[i].ToString("X2") + "\t" + y[i].ToString("X2")); }
            }
            return count;
        }
    }
}
'@
}

if (-not ('SnapgeistTest.Vhdx' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace SnapgeistTest {
    // Offline reader for a detached, non-differencing VHDX file (MS-VHDX v1): reads virtual-disk
    // bytes straight from the container without Windows attaching or mounting anything.
    // Validates both header and region-table CRC-32C checksums and refuses a file with a pending log.
    public static class Vhdx {
        static readonly Guid BatGuid = new Guid("2DC27766-F623-4200-9D64-115E9BFD4A08");
        static readonly Guid MetaGuid = new Guid("8B7CA206-4790-4B9A-B8FE-575F050F886E");
        static readonly Guid FileParams = new Guid("CAA16737-FA36-4D43-B3B6-33F0AA44E76B");
        static readonly Guid DiskSize = new Guid("2FA54224-CD1B-4876-B211-5DBED83BF4B8");
        static readonly Guid LogicalSector = new Guid("8141BF1D-A96F-4709-BA47-F233A8FAAB5F");
        static uint[] table;
        public static uint Crc32c(byte[] b, int off, int len) {
            if (table == null) { table = new uint[256]; for (uint i = 0; i < 256; i++) { uint c = i; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0x82F63B78u ^ (c >> 1) : c >> 1; table[i] = c; } }
            uint crc = 0xFFFFFFFF; for (int i = off; i < off + len; i++) crc = table[(crc ^ b[i]) & 0xFF] ^ (crc >> 8); return ~crc;
        }
        static byte[] Read(FileStream fs, long off, int len) {
            var b = new byte[len]; fs.Position = off; int got = 0;
            while (got < len) { int n = fs.Read(b, got, len - got); if (n <= 0) throw new Exception("VHDX truncated at " + (off + got)); got += n; }
            return b;
        }
        static bool ChecksumOk(byte[] b, int sumAt) { uint sum = BitConverter.ToUInt32(b, sumAt); var c = (byte[])b.Clone(); Array.Clear(c, sumAt, 4); return Crc32c(c, 0, c.Length) == sum; }
        static Guid G(byte[] b, int o) { var x = new byte[16]; Array.Copy(b, o, x, 0, 16); return new Guid(x); }
        static string A(byte[] b, int o, int n) { return System.Text.Encoding.ASCII.GetString(b, o, n); }
        class Disk { public long Size; public long Block; public long ChunkRatio; public ulong[] Bat; }
        static Disk Open(FileStream fs) {
            if (A(Read(fs, 0, 8), 0, 8) != "vhdxfile") throw new Exception("Not a VHDX file");
            byte[] best = null; ulong bestSeq = 0;
            foreach (long ho in new long[] { 65536, 131072 }) {
                var h = Read(fs, ho, 4096);
                if (A(h, 0, 4) != "head" || !ChecksumOk(h, 4)) continue;
                ulong seq = BitConverter.ToUInt64(h, 8);
                if (best == null || seq > bestSeq) { best = h; bestSeq = seq; }
            }
            if (best == null) throw new Exception("No valid VHDX header");
            if (G(best, 48) != Guid.Empty) throw new Exception("VHDX has a pending log; it was not detached cleanly");
            byte[] rt = null;
            foreach (long ro in new long[] { 196608, 262144 }) { var r = Read(fs, ro, 65536); if (A(r, 0, 4) == "regi" && ChecksumOk(r, 4)) { rt = r; break; } }
            if (rt == null) throw new Exception("No valid VHDX region table");
            long batOff = -1, metaOff = -1; uint batLen = 0, metaLen = 0;
            for (int i = 0; i < BitConverter.ToUInt32(rt, 8); i++) {
                int o = 16 + i * 32; var g = G(rt, o);
                if (g == BatGuid) { batOff = (long)BitConverter.ToUInt64(rt, o + 16); batLen = BitConverter.ToUInt32(rt, o + 24); }
                if (g == MetaGuid) { metaOff = (long)BitConverter.ToUInt64(rt, o + 16); metaLen = BitConverter.ToUInt32(rt, o + 24); }
            }
            if (batOff < 0 || metaOff < 0) throw new Exception("VHDX lacks BAT or metadata region");
            var meta = Read(fs, metaOff, (int)metaLen);
            if (A(meta, 0, 8) != "metadata") throw new Exception("Bad VHDX metadata table");
            var d = new Disk(); long lss = 0; bool parent = false;
            for (int i = 0; i < BitConverter.ToUInt16(meta, 10); i++) {
                int o = 32 + i * 32; var g = G(meta, o); int at = (int)BitConverter.ToUInt32(meta, o + 16);
                if (g == FileParams) { d.Block = BitConverter.ToUInt32(meta, at); parent = (BitConverter.ToUInt32(meta, at + 4) & 2) != 0; }
                if (g == DiskSize) d.Size = (long)BitConverter.ToUInt64(meta, at);
                if (g == LogicalSector) lss = BitConverter.ToUInt32(meta, at);
            }
            if (parent) throw new Exception("Differencing VHDX is not supported by this reader");
            if (d.Block == 0 || d.Size == 0 || lss == 0) throw new Exception("Incomplete VHDX metadata");
            d.ChunkRatio = ((1L << 23) * lss) / d.Block;
            var bat = Read(fs, batOff, (int)batLen); d.Bat = new ulong[bat.Length / 8];
            for (int i = 0; i < d.Bat.Length; i++) d.Bat[i] = BitConverter.ToUInt64(bat, i * 8);
            return d;
        }
        public static long VirtualSize(string path) { using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) return Open(fs).Size; }
        // Copies virtual-disk bytes [offset, offset+length) into outFile (created new).
        public static void CopyRange(string path, long offset, long length, string outFile) {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var outp = new FileStream(outFile, FileMode.CreateNew, FileAccess.Write)) {
                var d = Open(fs);
                if (offset < 0 || length < 0 || offset + length > d.Size) throw new Exception("Range beyond virtual disk");
                long pos = offset, end = offset + length;
                while (pos < end) {
                    long block = pos / d.Block, within = pos % d.Block;
                    int n = (int)Math.Min(Math.Min(d.Block - within, end - pos), 4 << 20);
                    long idx = block + block / d.ChunkRatio;
                    if (idx >= d.Bat.Length) throw new Exception("BAT index out of range");
                    ulong e = d.Bat[idx]; int state = (int)(e & 7);
                    if (state == 6) outp.Write(Read(fs, (long)(e >> 20) * 1048576L + within, n), 0, n);
                    else if (state <= 3) outp.Write(new byte[n], 0, n);
                    else throw new Exception("Unsupported VHDX block state " + state);
                    pos += n;
                }
            }
        }
    }

    public static class FatTimes {
        // Creation and last-write time (FAT local time) of an entry resolved by 8.3 path.
        public static string Created(string imagePath, string path) { return Fields(imagePath, path, true); }
        public static string Written(string imagePath, string path) { return Fields(imagePath, path, false); }
        static string Fields(string imagePath, string path, bool created) {
            byte[] b = File.ReadAllBytes(imagePath);
            long o = Fat32Locate.Entry(b, path);
            int t = BitConverter.ToUInt16(b, (int)o + (created ? 14 : 22)), d = BitConverter.ToUInt16(b, (int)o + (created ? 16 : 24));
            double sec = (t & 31) * 2 + (created ? b[o + 13] / 100.0 : 0);
            return string.Format(System.Globalization.CultureInfo.InvariantCulture, "{0:0000}-{1:00}-{2:00} {3:00}:{4:00}:{5:00.00}", 1980 + (d >> 9), (d >> 5) & 15, d & 31, t >> 11, (t >> 5) & 63, sec);
        }
    }
    public static class Fat32Locate {
        // Absolute offset of the directory entry for an 8.3 path in a raw FAT32 image.
        public static long Entry(byte[] b, string path) {
            int bps = BitConverter.ToUInt16(b, 11), spc = b[13], rsvd = BitConverter.ToUInt16(b, 14), nfats = b[16];
            long fatsz = BitConverter.ToUInt32(b, 36); uint dir = BitConverter.ToUInt32(b, 44);
            long dataStart = rsvd + nfats * fatsz, cluster = spc * bps; long found = -1;
            foreach (string part in path.Split('/')) {
                string n = part.ToUpperInvariant(), ext = ""; int dot = n.LastIndexOf('.');
                if (dot >= 0) { ext = n.Substring(dot + 1); n = n.Substring(0, dot); }
                string want = n.PadRight(8) + ext.PadRight(3); found = -1;
                var seen = new System.Collections.Generic.HashSet<uint>();
                for (uint c = dir; c >= 2 && c < 0x0FFFFFF7 && seen.Add(c) && found < 0; c = BitConverter.ToUInt32(b, (int)((long)rsvd * bps + c * 4)) & 0x0FFFFFFF) {
                    long start = (dataStart + (long)(c - 2) * spc) * bps;
                    for (long o = start; o < start + cluster; o += 32) {
                        if (b[o] == 0) break;
                        byte attr = b[o + 11];
                        if (b[o] == 0xE5 || (attr & 0x0F) == 0x0F) continue;
                        if (System.Text.Encoding.ASCII.GetString(b, (int)o, 11) == want) { found = o; break; }
                    }
                }
                if (found < 0) throw new Exception("Not found: " + path);
                dir = ((uint)BitConverter.ToUInt16(b, (int)found + 20) << 16) | BitConverter.ToUInt16(b, (int)found + 26);
            }
            return found;
        }
    }

    public static class FatChangeRule {
        // Validates that every byte differing between a captured FAT32 image and a later copy is part
        // of a NEW "System Volume Information" tree created in previously free space:
        //  - data clusters of that tree that were free (FAT entry 0) in the capture;
        //  - root-directory slots of its entries that were unused (0x00 or 0xE5) in the capture;
        //  - FAT entries that were 0 in the capture and now belong to that tree;
        //  - FSInfo free-cluster count / next-free hint (bytes 488..495) and its backup.
        // Returns "ok: ..." or "VIOLATION: ..." with the first offending offset.
        public static string Validate(string capturedPath, string laterPath) {
            byte[] a = File.ReadAllBytes(capturedPath), b = File.ReadAllBytes(laterPath);
            if (a.Length != b.Length) return "VIOLATION: lengths differ";
            int bps = BitConverter.ToUInt16(a, 11), spc = a[13], rsvd = BitConverter.ToUInt16(a, 14), nfats = a[16];
            long fatsz = BitConverter.ToUInt32(a, 36); uint root = BitConverter.ToUInt32(a, 44);
            int fsinfo = BitConverter.ToUInt16(a, 48), backup = BitConverter.ToUInt16(a, 50);
            for (int i = 0; i < 90; i++) if (a[i] != b[i]) return "VIOLATION: boot sector byte " + i + " changed";
            long dataStart = rsvd + nfats * fatsz, fatStart = (long)rsvd * bps, fatBytes = fatsz * bps, fatEnd = fatStart + nfats * fatBytes;
            if (bps != 512 || spc == 0 || fatsz == 0 || dataStart * bps >= a.Length) return "VIOLATION: not a FAT32 image this rule understands";
            // Highest valid cluster: limited by both the data area and the FAT size.
            long maxCluster = Math.Min((a.Length / bps - dataStart) / spc + 1, fatBytes / 4 - 1);
            Func<byte[], uint, uint> fat = (img, c) => c <= maxCluster ? BitConverter.ToUInt32(img, (int)(fatStart + (long)c * 4)) & 0x0FFFFFFF : 0x0FFFFFFFu;
            // Clusters of the SVI tree in the later image, and its root slots.
            var svi = new System.Collections.Generic.HashSet<uint>(); var slots = new System.Collections.Generic.List<long[]>();
            long sviEntry;
            try { sviEntry = Fat32Locate.Entry(b, "SYSTEM~1"); } catch { sviEntry = -1; }
            if (sviEntry >= 0) {
                slots.Add(new long[] { sviEntry, sviEntry + 32 });
                for (long p = sviEntry - 32; p >= 0 && (b[p + 11] & 0x0F) == 0x0F && b[p] != 0xE5; p -= 32) slots.Add(new long[] { p, p + 32 });
                var stack = new System.Collections.Generic.Stack<uint>();
                stack.Push(((uint)BitConverter.ToUInt16(b, (int)sviEntry + 20) << 16) | BitConverter.ToUInt16(b, (int)sviEntry + 26));
                while (stack.Count > 0) {
                    uint first = stack.Pop();
                    for (uint c = first; c >= 2 && c <= maxCluster && svi.Add(c); c = fat(b, c)) {
                        long start = (dataStart + (long)(c - 2) * spc) * bps;
                        for (long o = start; o < start + spc * bps; o += 32) {
                            if (b[o] == 0) break;
                            byte at = b[o + 11];
                            if (b[o] == 0xE5 || (at & 0x0F) == 0x0F || b[o] == (byte)'.') continue;
                            uint fc = ((uint)BitConverter.ToUInt16(b, (int)o + 20) << 16) | BitConverter.ToUInt16(b, (int)o + 26);
                            if (fc >= 2) stack.Push(fc);
                        }
                    }
                }
            }
            long count = 0;
            for (long i = 0; i < a.Length; i++) {
                if (a[i] == b[i]) continue;
                count++; long sector = i / bps, inSector = i % bps;
                if (sector == fsinfo || sector == backup + fsinfo) { if (inSector >= 488 && inSector < 496) continue; return "VIOLATION: FSInfo byte " + inSector + " changed at offset " + i; }
                if (i >= fatStart && i < fatEnd) {
                    uint e = (uint)(((i - fatStart) % fatBytes) / 4);
                    if (fat(a, e) == 0 && svi.Contains(e)) continue;
                    return "VIOLATION: FAT entry " + e + " changed (captured " + fat(a, e) + ", in new SVI tree: " + svi.Contains(e) + ") at offset " + i;
                }
                if (sector >= dataStart) {
                    uint c = (uint)((sector - dataStart) / spc + 2);
                    if (svi.Contains(c) && fat(a, c) == 0) continue;
                    bool inSlot = false;
                    foreach (var s in slots) if (i >= s[0] && i < s[1]) { inSlot = (a[s[0]] == 0x00 || a[s[0]] == 0xE5); break; }
                    if (inSlot) continue;
                    return "VIOLATION: data cluster " + c + " changed (free in capture: " + (fat(a, c) == 0) + ", new SVI: " + svi.Contains(c) + ") at offset " + i;
                }
                return "VIOLATION: reserved-area byte changed at offset " + i;
            }
            return "ok: " + count + " bytes, all in a new System Volume Information tree (" + svi.Count + " clusters) in previously free space plus FSInfo counters";
        }
    }
}
'@
}

# Relative path -> SHA-256 for every file under a folder or a \\?\Volume{GUID}\ root, using .NET
# APIs (which accept volume GUID paths). Skips NTFS system folders that deny access.
function Get-TreeHashes($RootPath) {
    $RootPath = Assert-DevicePath $RootPath
    $root = $RootPath.TrimEnd('\') + '\'
    $files = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        foreach ($f in [IO.Directory]::GetFiles($dir)) { $files.Add($f) }
        foreach ($d in [IO.Directory]::GetDirectories($dir)) {
            $name = [IO.Path]::GetFileName($d)
            if ($name -ne 'System Volume Information' -and $name -ne '$RECYCLE.BIN') { $stack.Push($d) }
        }
    }
    $map = [ordered]@{}
    foreach ($rel in ($files | ForEach-Object { $_.Substring($root.Length) } | Sort-Object)) {
        $s = [IO.File]::OpenRead($root + $rel)
        try { $map[$rel] = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($s)) -replace '-' } finally { $s.Dispose() }
    }
    $map
}

# ---------------------------------------------------------------------------------------------
# Test infrastructure: path guards, DiskPart command builders, attach/detach/mount helpers.
# Callers set $Sandbox, $Evidence and $Mnt before dot-sourcing this file.
# Parameters that receive paths are deliberately UNTYPED: a [string] parameter would silently
# turn a wrong object (for example a CIM disk object) into text. The guards check the real type.
# ---------------------------------------------------------------------------------------------

function Assert-SandboxPath($Path, [string]$Root, $Extension) {
    if ($null -eq $Path -or $Path -isnot [string]) {
        $type = if ($null -eq $Path) { 'null' } else { $Path.GetType().FullName }
        throw "Expected a path string inside '$Root' but got [$type] '$Path'"
    }
    if ($Path.Length -eq 0 -or $Path.IndexOfAny([char[]]'"<>|*?') -ge 0 -or $Path.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0) { throw "Path contains characters DiskPart/.NET cannot accept: '$Path'" }
    if (-not [IO.Path]::IsPathRooted($Path)) { throw "Path is not absolute: '$Path'" }
    $full = [IO.Path]::GetFullPath($Path)
    if ($full -ne $Path) { throw "Path is not normalized: '$Path' (normalizes to '$full')" }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    if (-not $full.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) { throw "SAFETY: path is outside '$Root': '$Path'" }
    # $Extension: one extension, a set of allowed extensions, or empty for a folder.
    $allowed = @($Extension | Where-Object { $_ })
    $ext = [IO.Path]::GetExtension($full)
    if ($allowed.Count -and $allowed -notcontains $ext) { throw "Expected a '$($allowed -join "' or '")' file: '$Path'" }
    if (-not $allowed.Count -and @('.vhd', '.vhdx') -contains $ext) { throw "Expected a folder, not a virtual disk file: '$Path'" }
    $full
}
function Assert-SandboxVhdx($Path) { Assert-SandboxPath $Path $Sandbox '.vhdx' }
function Assert-SandboxVirtualDisk($Path) { Assert-SandboxPath $Path $Sandbox @('.vhd', '.vhdx') }

# DiskPart lines. Every path is validated; every value is formatted explicitly.
function Format-DpSelectVdisk($Path) { 'select vdisk file="{0}"' -f (Assert-SandboxVirtualDisk $Path) }
function Format-DpCreateVdisk($Path, $MaximumMB) {
    if ($MaximumMB -isnot [int] -and $MaximumMB -isnot [long] -and $MaximumMB -isnot [double] -and $MaximumMB -isnot [decimal]) { throw "MaximumMB must be a number, got [$($MaximumMB.GetType().FullName)]" }
    $mb = [long]$MaximumMB
    if ($mb -ne $MaximumMB -or $mb -lt 8) { throw "MaximumMB must be a whole number of at least 8, got '$MaximumMB'" }
    'create vdisk file="{0}" maximum={1} type=expandable' -f (Assert-SandboxVirtualDisk $Path), $mb
}
function Format-DpAssignMount($Dir) { 'assign mount="{0}"' -f (Assert-SandboxPath $Dir $Mnt '') }
function Format-DpSelectPartition($Number) {
    if ($Number -isnot [int] -and $Number -isnot [uint32] -and $Number -isnot [long]) { throw "Partition number must be an integer, got [$($Number.GetType().FullName)]" }
    if ($Number -lt 1 -or $Number -gt 128) { throw "Partition number out of range: $Number" }
    'select partition {0}' -f [int]$Number
}
# Allow-list of the exact DiskPart line forms this harness uses. Anything else (including any
# abbreviation such as "sel dis", "select volume", "clean") is refused before DiskPart runs.
$DpAllowedLines = @(
    '^select vdisk file="[^"]+\.vhdx?"$',
    '^create vdisk file="[^"]+\.vhdx?" maximum=\d+ type=expandable$',
    '^attach vdisk( readonly)?$',
    '^detach vdisk$',
    '^convert gpt$',
    '^create partition primary( size=\d+)?$',
    '^create partition efi size=\d+$',
    '^(assign|remove) letter=[D-Z]$',
    '^format fs=(fat32|ntfs) quick label="[A-Za-z0-9]+"$',
    '^assign mount="[^"]+"$',
    '^select partition \d+$',
    '^set id="[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"$',
    '^gpt attributes=0x[0-9A-Fa-f]{16}$'
)
function New-DpScript([string[]]$Lines) {
    foreach ($l in $Lines) {
        if (-not ($DpAllowedLines | Where-Object { $l -cmatch $_ })) { throw "SAFETY: DiskPart line is not on the allow-list: '$l'" }
    }
    if (-not ($Lines | Where-Object { $_ -cmatch '^(select|create) vdisk file=' })) { throw 'SAFETY: DiskPart script does not select a virtual disk by file' }
    ($Lines -join "`r`n") + "`r`n"
}

function Invoke-Diskpart([string]$Script) {
    if ($Script -notmatch 'select vdisk file=|create vdisk file=') { throw 'SAFETY: DiskPart script does not select a virtual disk by file' }
    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, $Script, [Text.Encoding]::ASCII)
    try {
        Add-Content (Join-Path $Evidence 'diskpart.log') "----- script -----`r`n$Script----- output -----"
        $out = & diskpart /s $tmp
        $code = $LASTEXITCODE
        $out | Add-Content (Join-Path $Evidence 'diskpart.log')
        if ($code -ne 0) { throw "diskpart failed ($code): $($out -join ' ')" }
    } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
function Mount-TestVhdx($Path, [switch]$ReadOnly) {
    $attach = if ($ReadOnly) { 'attach vdisk readonly' } else { 'attach vdisk' }
    Invoke-Diskpart (New-DpScript @((Format-DpSelectVdisk $Path), $attach))
}
function New-MountDir([string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9-]+$') { throw "Mount folder name must be simple: '$Name'" }
    $d = Join-Path $Mnt $Name
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    Assert-SandboxPath $d $Mnt ''
}
function Get-TestDisk($Path) {
    $p = Assert-SandboxVirtualDisk $Path
    $disk = Get-DiskImage -ImagePath $p | Get-Disk
    if (-not $disk) { throw "VHDX $p is not attached" }
    if ($disk.BusType -ne 'File Backed Virtual') { throw "SAFETY: disk for $p has bus type $($disk.BusType), not File Backed Virtual" }
    if ($disk.IsBoot -or $disk.IsSystem) { throw "SAFETY: disk for $p reports boot/system" }
    $disk
}
function Remove-TestMount([int]$DiskNumber, [int]$PartitionNumber, $AccessPath) {
    # Partition objects go stale when anything on the disk changes, so address the partition by
    # number at the moment of removal; fall back to the mount manager; then confirm it is gone.
    $dir = Assert-SandboxPath ([string]$AccessPath).TrimEnd('\') $Mnt ''
    $ap = "$dir\"
    try { Remove-PartitionAccessPath -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber -AccessPath $ap -ErrorAction Stop }
    catch {
        # Windows PowerShell 5.1 mangles a quoted argument ending in a backslash; mountvol needs one.
        if ($ap.Contains(' ')) { throw "Cannot pass a mount path containing spaces to mountvol: $ap" }
        & mountvol $ap /D | Out-Null
    }
    if (@((Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartitionNumber).AccessPaths) -contains $ap) { throw "Could not remove mount point $ap" }
}
function Remove-TestMounts($Path) {
    # Remove this test disk's folder mount points (inside our sandbox only) before detaching.
    $p = Assert-SandboxVirtualDisk $Path
    $disk = Get-DiskImage -ImagePath $p -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue
    if (-not $disk) { return }
    foreach ($number in @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | ForEach-Object { $_.PartitionNumber })) {
        foreach ($ap in @((Get-Partition -DiskNumber $disk.Number -PartitionNumber $number -ErrorAction SilentlyContinue).AccessPaths)) {
            if ($ap -and $ap.StartsWith($Mnt, [StringComparison]::OrdinalIgnoreCase)) {
                try { Remove-TestMount $disk.Number $number $ap } catch { Add-Content (Join-Path $Evidence 'steps.log') "  cleanup: $_" }
            }
        }
    }
}
function Test-VhdxAttached($Path) {
    $image = Get-DiskImage -ImagePath (Assert-SandboxVirtualDisk $Path) -ErrorAction SilentlyContinue
    [bool]($image -and $image.Attached)
}
function Dismount-TestVhdx($Path) {
    # Only detaches what is attached, and reports a real detach failure instead of hiding it.
    $p = Assert-SandboxVirtualDisk $Path
    if (-not (Test-Path -LiteralPath $p) -or -not (Test-VhdxAttached $p)) { return }
    Remove-TestMounts $p
    Invoke-Diskpart (New-DpScript @((Format-DpSelectVdisk $p), 'detach vdisk'))
    if (Test-VhdxAttached $p) { throw "VHDX is still attached after detach: $p" }
}

# Runs a native program with stdout and stderr captured separately (never mixed into parsed output)
# and arguments quoted by the Windows command-line rules (CommandLineToArgvW).
function ConvertTo-ProcessArgument([string]$Value) {
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object Text.StringBuilder; [void]$sb.Append('"'); $slashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $slashes++; continue }
        if ($ch -eq '"') { [void]$sb.Append('\' * (2 * $slashes + 1)).Append('"'); $slashes = 0; continue }
        [void]$sb.Append('\' * $slashes).Append($ch); $slashes = 0
    }
    [void]$sb.Append('\' * (2 * $slashes)).Append('"')
    $sb.ToString()
}
function Invoke-NativeProcess($Exe, [string[]]$Arguments, [ValidateRange(1, 600)][int]$TimeoutMinutes = 30) {
    if ($Exe -isnot [string] -or -not (Test-Path -LiteralPath $Exe)) { throw "Executable not found: '$Exe'" }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-ProcessArgument $_ }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        # Generous limit: a hung program fails the run instead of blocking it forever.
        if (-not $p.WaitForExit($TimeoutMinutes * 60 * 1000)) { try { $p.Kill() } catch { }; throw "Timed out after $TimeoutMinutes minutes: $Exe $($psi.Arguments)" }
        $p.WaitForExit()
        [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $out.Result; StdErr = $err.Result; CommandLine = $psi.Arguments }
    } finally { $p.Dispose() }
}