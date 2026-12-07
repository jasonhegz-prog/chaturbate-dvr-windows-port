<#
 Builds a ready-to-run Windows folder + zip for Chaturbate DVR.
 Run from the repository root in PowerShell on Windows with the Swift toolchain installed:
     .\scripts\package-windows.ps1 [-SkipFFmpeg]
 Output: dist\ChaturbateDVR\ (ChaturbateDVR.exe + runtime DLLs + ffmpeg) and dist\ChaturbateDVR-windows-x64.zip
#>
param([switch]$SkipFFmpeg, [string]$Configuration = 'release')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

Write-Host '== Building' -ForegroundColor Cyan
swift build -c $Configuration
if ($LASTEXITCODE -ne 0) { throw 'swift build failed' }
$binDir = (swift build -c $Configuration --show-bin-path).Trim()
$exe = Join-Path $binDir 'ChaturbateDVR.exe'
if (-not (Test-Path $exe)) { throw "ChaturbateDVR.exe not found in $binDir" }

$out = Join-Path $root 'dist\ChaturbateDVR'
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Force -Path $out | Out-Null
Copy-Item $exe (Join-Path $out 'ChaturbateDVR.exe')
Copy-Item (Join-Path $root 'Tools\windows\ChaturbateDVR.ico') $out

# --- Collect runtime DLLs by walking the import tables -------------------------------------------------------------
function Find-Dumpbin {
    $cmd = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vs) { $f = Get-ChildItem "$vs\VC\Tools\MSVC" -Recurse -Filter dumpbin.exe | Where-Object { $_.FullName -match 'Hostx64\\x64' } | Select-Object -First 1; if ($f) { return $f.FullName } }
    }
    return $null
}
$dumpbin = Find-Dumpbin
$searchDirs = @()
foreach ($base in @("$env:ProgramFiles\Swift", "$env:LOCALAPPDATA\Programs\Swift", $env:SDKROOT)) {
    if ($base -and (Test-Path $base)) {
        $searchDirs += Get-ChildItem $base -Recurse -Directory -Filter bin -ErrorAction SilentlyContinue | Where-Object { $_.FullName -match 'usr\\bin$' } | ForEach-Object FullName
    }
}
$searchDirs += ($env:PATH -split ';' | Where-Object { $_ -and (Test-Path $_) })
$systemDir = [Environment]::GetFolderPath('System')
$copied = @{}
function Resolve-Dll([string]$name) {
    foreach ($d in $searchDirs) { $p = Join-Path $d $name; if (Test-Path $p) { return $p } }
    return $null
}
function Copy-Dependencies([string]$file) {
    if (-not $dumpbin) { return }
    $text = & $dumpbin /nologo /dependents $file 2>$null
    foreach ($line in $text) {
        if ($line -match '^\s+(\S+\.dll)\s*$') {
            $dll = $Matches[1]
            if ($copied.ContainsKey($dll.ToLower())) { continue }
            if ($dll -match '^(api-ms-win|ext-ms-win)') { continue }
            if (Test-Path (Join-Path $systemDir $dll)) { continue }        # shipped with Windows
            if ($dll -match '^(VCRUNTIME|MSVCP|CONCRT|ucrtbase)') { }      # redistributable: bundle app-local
            $src = Resolve-Dll $dll
            if (-not $src) { Write-Warning "Dependency not found: $dll"; continue }
            $copied[$dll.ToLower()] = $true
            Copy-Item $src $out -Force
            Copy-Dependencies $src
        }
    }
}
Write-Host '== Collecting runtime DLLs' -ForegroundColor Cyan
Copy-Dependencies $exe
if (-not $dumpbin) {
    Write-Warning 'dumpbin not found: copying all Swift runtime DLLs instead.'
    foreach ($d in $searchDirs | Where-Object { $_ -match 'Swift' }) { Get-ChildItem $d -Filter *.dll | ForEach-Object { Copy-Item $_.FullName $out -Force } }
}
# FoundationNetworking loads libcurl at runtime, which dumpbin on the exe alone may not reveal.
foreach ($extra in @('FoundationNetworking.dll', 'FoundationEssentials.dll', 'Foundation.dll')) {
    $src = Resolve-Dll $extra
    if ($src -and -not (Test-Path (Join-Path $out $extra))) { Copy-Item $src $out -Force; Copy-Dependencies $src }
}

# --- ffmpeg ---------------------------------------------------------------------------------------------------------
if (-not $SkipFFmpeg) {
    Write-Host '== Downloading ffmpeg' -ForegroundColor Cyan
    $zip = Join-Path $env:TEMP 'ffmpeg-win64.zip'
    $url = 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip'
    Invoke-WebRequest -Uri $url -OutFile $zip
    $tmp = Join-Path $env:TEMP 'ffmpeg-extract'
    if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
    Expand-Archive $zip $tmp
    $bin = Get-ChildItem $tmp -Recurse -Filter ffmpeg.exe | Select-Object -First 1
    Copy-Item $bin.FullName $out
    Copy-Item (Join-Path $bin.DirectoryName 'ffprobe.exe') $out
    $lic = Get-ChildItem $tmp -Recurse -Filter LICENSE.txt | Select-Object -First 1
    if ($lic) { Copy-Item $lic.FullName (Join-Path $out 'ffmpeg-LICENSE.txt') }
}

@"
Chaturbate DVR for Windows
==========================
Double-click ChaturbateDVR.exe. A window opens with your channels; the app keeps recording in the
notification area (system tray) when you close the window. Right-click the tray icon to quit.

Settings and recordings database : %LOCALAPPDATA%\ChaturbateDVR  (or %APPDATA%)
Recordings                       : Documents\ChaturbateDVR  (change in Settings)

ffmpeg.exe / ffprobe.exe in this folder are used for recording and thumbnails.
"@ | Set-Content (Join-Path $out 'README.txt') -Encoding UTF8

$zipPath = Join-Path $root 'dist\ChaturbateDVR-windows-x64.zip'
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
Compress-Archive -Path $out -DestinationPath $zipPath
Write-Host "== Done: $zipPath" -ForegroundColor Green
