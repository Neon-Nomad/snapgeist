import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

/**
 * Queries real Windows physical disks and partitions via PowerShell Storage module.
 * Falls back cleanly if PowerShell Storage cmdlets are unavailable.
 */
export async function getWindowsDisks() {
  const psScript = `
    $disks = Get-Disk | Sort-Object Number | ForEach-Object {
      $d = $_
      $parts = Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | ForEach-Object {
        $p = $_
        $vol = Get-Volume -Partition $p -ErrorAction SilentlyContinue
        [PSCustomObject]@{
          index = $p.PartitionNumber
          driveLetter = if ($p.DriveLetter) { "$($p.DriveLetter):" } else { $null }
          label = if ($vol -and $vol.FileSystemLabel) { $vol.FileSystemLabel } else { $p.Type }
          filesystem = if ($vol -and $vol.FileSystem) { $vol.FileSystem } else { $p.Type }
          offsetBytes = [int64]$p.Offset
          totalBytes = [int64]$p.Size
          usedBytes = if ($vol -and $vol.Size) { [int64]($vol.Size - $vol.SizeRemaining) } else { 0 }
          isBoot = [bool]$p.IsBoot
          isSystem = [bool]$p.IsSystem
        }
      }
      [PSCustomObject]@{
        id = "\\\\.\\PhysicalDrive$($d.Number)"
        number = $d.Number
        model = $d.FriendlyName
        serial = $d.SerialNumber
        sizeBytes = [int64]$d.Size
        table = $d.PartitionStyle.ToString()
        healthStatus = $d.HealthStatus.ToString()
        operationalStatus = $d.OperationalStatus.ToString()
        partitions = @($parts)
      }
    }
    $disks | ConvertTo-Json -Depth 5 -Compress
  `;

  try {
    const { stdout } = await execFileAsync(
      "powershell.exe",
      ["-NoProfile", "-NonInteractive", "-Command", psScript],
      { timeout: 8000 }
    );
    const trimmed = stdout.trim();
    if (!trimmed) return [];
    const parsed = JSON.parse(trimmed);
    return Array.isArray(parsed) ? parsed : [parsed];
  } catch (err) {
    return [
      {
        id: "\\\\.\\PhysicalDrive0",
        number: 0,
        model: "Local System Disk (Fallback View)",
        serial: null,
        sizeBytes: 512_000_000_000,
        table: "GPT",
        healthStatus: "Healthy",
        operationalStatus: "Online",
        error: err.message,
        partitions: [],
      },
    ];
  }
}
