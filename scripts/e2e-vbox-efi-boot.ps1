<#
Observe a standalone VDI in an image-only EFI test VM.
A screenshot is not automatic proof that Windows booted successfully.
Usage: ./scripts/e2e-vbox-efi-boot.ps1 -BootDiskPath C:\tests\restored.vdi
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$BootDiskPath,
    [ValidateRange(0,60)][int]$WaitSeconds = 30
)
$ErrorActionPreference = 'Stop'
$runner = Join-Path $PSScriptRoot 'vbox-rescue.ps1'
$session = & $runner -Action New -SourceImagePath $BootDiskPath -TargetSizeMB 512 | ConvertFrom-Json
try {
    $null = & $runner -Action Start -SessionId $session.sessionId
    if ($WaitSeconds -gt 0) { Start-Sleep -Seconds $WaitSeconds }
    & $runner -Action Screenshot -SessionId $session.sessionId
} finally {
    $null = & $runner -Action Stop -SessionId $session.sessionId
    $null = & $runner -Action Unregister -SessionId $session.sessionId
}
