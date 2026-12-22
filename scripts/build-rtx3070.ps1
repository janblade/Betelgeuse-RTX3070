# Build Betelgeuse on Windows for the RTX 3070 (CUDA compute capability 8.6).
#
#   powershell -ExecutionPolicy Bypass -File scripts\build-rtx3070.ps1
#
# Needs Visual Studio 2022 with the "Desktop development with C++" workload and Git.
# The CUDA 13.5 toolkit is taken from CUDA_PATH; with -FetchCuda the NVIDIA
# redistributable archives are unpacked into .cuda\13.5 in the source tree, so
# nothing is installed system-wide. No administrator rights are required.

param(
    [switch]$FetchCuda,
    [int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount - 2),
    [string]$OutputDir
)

$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Preset = "x64-windows-cuda-rtx3070"
$BuildDir = Join-Path $Root "build-$Preset"
if (-not $OutputDir) { $OutputDir = Join-Path $Root "dist-rtx3070" }

function Die($Text) { Write-Error "build-rtx3070: $Text"; exit 1 }

# Visual Studio
$VsWhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $VsWhere)) { Die "Visual Studio 2022 was not found (vswhere.exe is missing)." }
$VsPath = & $VsWhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1
if (-not $VsPath) { Die "Visual Studio has no C++ x64 build tools; add the Desktop development with C++ workload." }
$VsPath = $VsPath.Trim()
$VcVars = Join-Path $VsPath "VC\Auxiliary\Build\vcvars64.bat"
$VsCMake = Join-Path $VsPath "Common7\IDE\CommonExtensions\Microsoft\CMake"

# CUDA toolkit
$CudaFiles = @(
    "cuda_crt/windows-x86_64/cuda_crt-windows-x86_64-13.5.37-archive.zip",
    "cuda_cudart/windows-x86_64/cuda_cudart-windows-x86_64-13.5.37-archive.zip",
    "cuda_nvcc/windows-x86_64/cuda_nvcc-windows-x86_64-13.5.37-archive.zip",
    "cuda_nvrtc/windows-x86_64/cuda_nvrtc-windows-x86_64-13.5.37-archive.zip",
    "libcublas/windows-x86_64/libcublas-windows-x86_64-13.10.0.20-archive.zip",
    "libnvvm/windows-x86_64/libnvvm-windows-x86_64-13.5.37-archive.zip",
    "cuda_nvtx/windows-x86_64/cuda_nvtx-windows-x86_64-13.5.25-archive.zip",
    "cuda_profiler_api/windows-x86_64/cuda_profiler_api-windows-x86_64-13.5.25-archive.zip",
    "cccl/windows-x86_64/cccl-windows-x86_64-13.3.5.0.6-archive.zip",
    "cuda_nvml_dev/windows-x86_64/cuda_nvml_dev-windows-x86_64-13.5.37-archive.zip"
)
$LocalCuda = Join-Path $Root ".cuda\13.5"
if ($FetchCuda -and -not (Test-Path (Join-Path $LocalCuda "bin\nvcc.exe"))) {
    $Downloads = Join-Path $Root ".cuda\download"
    $Unpacked = Join-Path $Downloads "unpacked"
    New-Item -ItemType Directory -Force -Path $Downloads, $Unpacked, $LocalCuda | Out-Null
    foreach ($File in $CudaFiles) {
        $Archive = Join-Path $Downloads (Split-Path $File -Leaf)
        if (-not (Test-Path $Archive)) {
            Write-Host "Fetching $(Split-Path $File -Leaf)"
            & curl.exe -sSfL -o $Archive "https://developer.download.nvidia.com/compute/cuda/redist/$File"
            if ($LASTEXITCODE -ne 0) { Die "download failed: $File" }
        }
        & tar.exe -xf $Archive -C $Unpacked
        if ($LASTEXITCODE -ne 0) { Die "could not unpack $Archive" }
    }
    Get-ChildItem $Unpacked -Directory | ForEach-Object { Copy-Item -Path (Join-Path $_.FullName "*") -Destination $LocalCuda -Recurse -Force }
    Remove-Item -Recurse -Force $Unpacked
}
if (Test-Path (Join-Path $LocalCuda "bin\nvcc.exe")) { $env:CUDA_PATH = $LocalCuda }
if (-not $env:CUDA_PATH -or -not (Test-Path (Join-Path $env:CUDA_PATH "bin\nvcc.exe"))) {
    Die "CUDA toolkit not found. Install CUDA 13.5 or run this script again with -FetchCuda."
}
$CudaPath = $env:CUDA_PATH
Write-Host "Visual Studio: $VsPath"
Write-Host "CUDA toolkit:  $CudaPath"

# Configure and build inside the MSVC x64 environment
$Targets = "bel-server bel-cli bel-monitor test-arg-parser"
# PATH is extended here, not inside cmd.exe: %PATH% in a one-line command is expanded
# before vcvars64.bat runs and would discard the compiler directories it adds.
$env:PATH = "$CudaPath\bin;$CudaPath\bin\x64;$VsCMake\CMake\bin;$VsCMake\Ninja;$env:PATH"
$env:CUDAToolkit_ROOT = $CudaPath
$Commands = @(
    "call `"$VcVars`" >nul",
    "cmake -S `"$Root`" --preset $Preset -DCUDAToolkit_ROOT=`"$CudaPath`"",
    "cmake --build `"$BuildDir`" --parallel $Jobs --target $Targets"
) -join " && "
& cmd.exe /d /c $Commands
if ($LASTEXITCODE -ne 0) { Die "build failed" }

# Stage a self-contained folder: binaries, MSVC runtime and CUDA runtime libraries.
# nvcuda.dll belongs to the display driver and is never copied.
$OutBin = Join-Path $OutputDir "bin"
New-Item -ItemType Directory -Force -Path $OutBin | Out-Null
$BuildBin = Join-Path $BuildDir "bin"
foreach ($Name in @("bel-server.exe", "bel-cli.exe", "bel-monitor.exe")) { Copy-Item (Join-Path $BuildBin $Name) $OutBin -Force }
Get-ChildItem $BuildBin -Filter "*.dll" -File | Where-Object { $_.Name -ine "nvcuda.dll" } | Copy-Item -Destination $OutBin -Force

$Redist = Get-ChildItem (Join-Path $VsPath "VC\Redist\MSVC") -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending
foreach ($Runtime in $Redist) {
    $Dlls = Get-ChildItem (Join-Path $Runtime.FullName "x64") -Directory -Filter "Microsoft.VC*.CRT" -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ChildItem $_.FullName -Filter "*.dll" -File }
    $OpenMP = Get-ChildItem (Join-Path $Runtime.FullName "x64") -Directory -Filter "Microsoft.VC*.OpenMP" -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ChildItem $_.FullName -Filter "*.dll" -File }
    if ($Dlls) { @($Dlls) + @($OpenMP) | Where-Object { $_ } | Copy-Item -Destination $OutBin -Force; break }
}
foreach ($Pattern in @("cudart64_*.dll", "cublas64_*.dll", "cublasLt64_*.dll")) {
    $Dll = Get-ChildItem $CudaPath -Recurse -Filter $Pattern -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $Dll) { Die "CUDA runtime library $Pattern was not found under $CudaPath" }
    Copy-Item $Dll.FullName $OutBin -Force
}
Copy-Item (Join-Path $Root "LICENSE") $OutputDir -Force
Write-Host "Done: $OutBin"
Write-Host "Try:  `"$OutBin\bel-server.exe`" --list-devices"
