<# Runs the Rust workspace tests with workspace-local C tools and Rust's matching GNU linker. #>
[CmdletBinding()]
param([ValidateSet('ad-format','ad-engine','ad-disk','ad-cli','ad-mcp')][string]$Package)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$compilerBin = Join-Path $root '.superpowers/tools/w64devkit-2.11.0/w64devkit/bin'
$rustBin = Join-Path $env:USERPROFILE '.cargo/bin'
$cargo = Join-Path $rustBin 'cargo.exe'
$rustc = Join-Path $rustBin 'rustc.exe'
foreach ($required in @($cargo,$rustc,(Join-Path $compilerBin 'gcc.exe'),(Join-Path $compilerBin 'ar.exe'))) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Missing build tool: $required. See docs/testing/native-build.md." }
}
$sysroot = & $rustc +stable-x86_64-pc-windows-gnu --print sysroot
if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the installed Rust GNU toolchain.' }
$linker = Join-Path $sysroot 'lib/rustlib/x86_64-pc-windows-gnu/bin/self-contained/x86_64-w64-mingw32-gcc.exe'
if (-not (Test-Path -LiteralPath $linker -PathType Leaf)) { throw 'Rust GNU bundled linker not found.' }
$names = @('PATH','CC','AR','CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER')
$previous = @{}
foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name,'Process') }
try {
    $env:PATH = "$compilerBin;$rustBin;$env:PATH"
    $env:CC = Join-Path $compilerBin 'gcc.exe'
    $env:AR = Join-Path $compilerBin 'ar.exe'
    $env:CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER = $linker
    Push-Location -LiteralPath $root
    try {
        $nativePreference = $ErrorActionPreference
        try {
            # Windows PowerShell can turn redirected native stderr warnings into
            # terminating errors under Stop. Judge Cargo by its exit code instead.
            $ErrorActionPreference = 'Continue'
            if ($Package) { & $cargo +stable-x86_64-pc-windows-gnu test -p $Package }
            else { & $cargo +stable-x86_64-pc-windows-gnu test --workspace }
            $nativeExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $nativePreference }
        if ($nativeExit -ne 0) { throw "Rust workspace tests failed (exit $nativeExit)." }
    } finally { Pop-Location }
} finally {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name,$previous[$name],'Process') }
}
