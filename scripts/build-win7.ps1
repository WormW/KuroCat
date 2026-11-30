<#
.SYNOPSIS
  Build, PE-audit, and package Windows 7 SP1 (x64 / x86) KuroCat binaries.

.DESCRIPTION
  Automates the complete Windows 7 SP1 compatibility build pipeline:
  1. Compiles the combase.dll -> ole32.dll compatibility shim (C + x86 MASM import pointers).
  2. Downloads/reuses official Chuyu-Team YY-Thunks (Win7) and VC-LTL libraries.
  3. Builds the Vite frontend (unless -SkipFrontend) and Cargo binary with `--features win7`.
  4. Runs a mandatory `dumpbin` PE header & import-table compatibility gate to verify
     SubsystemVersion == 6.01 and ZERO leaked Win8+ DLL/API imports.
  5. Outputs a lightweight ~3MB `KuroCat-v<ver>-win7-<arch>.exe` (for in-app atomic updates)
     and, when `-WebView2Dir` is provided, a self-contained `KuroCat-v<ver>-win7-<arch>-portable.zip`
     bundling WebView2 Fixed Version 109.

.EXAMPLE
  pwsh -File scripts/build-win7.ps1 -Arch all -OutDir release-win7

.EXAMPLE
  pwsh -File scripts/build-win7.ps1 -Arch x64 -WebView2Dir C:\wv2-109-x64 -OutDir release-win7
#>

[CmdletBinding()]
param(
    [ValidateSet("x64", "x86", "all")]
    [string]$Arch = "x64",

    [string]$Version = "",
    [string]$OutDir = ".",
    [string]$CacheDir = ".win7-cache",
    [string]$YyThunksObj = "",
    [string]$VcLtlLib = "",
    [string]$WebView2Dir = "",
    [switch]$RequireWebView2,
    [switch]$SkipFrontend,
    [switch]$SkipPeAudit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$TauriDir = Join-Path $RepoRoot "src-tauri"
$Win7Dir = Join-Path $TauriDir "win7"

if ([string]::IsNullOrWhiteSpace($Version)) {
    $pkg = Get-Content (Join-Path $RepoRoot "package.json") -Raw | ConvertFrom-Json
    $Version = $pkg.version
}
$Version = $Version.TrimStart("v", "V")

$ResolvedCache = if ([System.IO.Path]::IsPathRooted($CacheDir)) { $CacheDir } else { Join-Path $RepoRoot $CacheDir }
$ResolvedOut = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }
New-Item -ItemType Directory -Force -Path $ResolvedCache | Out-Null
New-Item -ItemType Directory -Force -Path $ResolvedOut | Out-Null

function Find-VsInstallPath {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) {
        throw "vswhere.exe not found at '$vswhere'. Please install Visual Studio Build Tools with C++ desktop workload."
    }
    $path = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $path) {
        $path = & $vswhere -latest -products * -property installationPath
    }
    if (-not $path -or -not (Test-Path $path)) {
        throw "Unable to locate Visual Studio installation with MSVC C++ tools."
    }
    return $path.Trim()
}

function Invoke-VsCmd {
    param(
        [string]$VsInstallPath,
        [ValidateSet("x64", "x86")]
        [string]$TargetArch,
        [string]$Command
    )
    $vcvars = if ($TargetArch -eq "x64") {
        Join-Path $VsInstallPath "VC\Auxiliary\Build\vcvars64.bat"
    } else {
        Join-Path $VsInstallPath "VC\Auxiliary\Build\vcvars32.bat"
    }
    if (-not (Test-Path $vcvars)) {
        throw "MSVC environment script not found: $vcvars"
    }
    $full = "`"$vcvars`" >nul && $Command"
    $output = & cmd.exe /d /s /c $full 2>&1
    if ($LASTEXITCODE -ne 0) {
        $text = ($output | Out-String)
        throw "MSVC command failed (exit $LASTEXITCODE): $Command`n$text"
    }
    return $output
}

function Find-SevenZip {
    $cmd = Get-Command "7z" -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    foreach ($candidate in @(
        (Join-Path $env:ProgramFiles "7-Zip\7z.exe"),
        (Join-Path ${env:ProgramFiles(x86)} "7-Zip\7z.exe")
    )) {
        if ($candidate -and (Test-Path $candidate)) {
            return $candidate
        }
    }
    return $null
}

function Expand-ArchiveFile {
    param(
        [string]$ArchivePath,
        [string]$DestDir
    )
    $ext = [System.IO.Path]::GetExtension($ArchivePath).ToLowerInvariant()
    if ($ext -eq ".zip") {
        Expand-Archive -Path $ArchivePath -DestinationPath $DestDir -Force
        return
    }
    if ($ext -eq ".7z") {
        $sevenZip = Find-SevenZip
        if ($sevenZip) {
            $out = & $sevenZip x "-o$DestDir" -y $ArchivePath 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "7z extraction failed (exit $LASTEXITCODE) for $ArchivePath`n$($out | Out-String)"
            }
            return
        }
        $tar = Get-Command "tar.exe" -ErrorAction SilentlyContinue
        if ($tar) {
            $out = & $tar.Source -xf $ArchivePath -C $DestDir 2>&1
            if ($LASTEXITCODE -eq 0) {
                return
            }
        }
        throw "Cannot extract '$ArchivePath': 7z.exe not found (install 7-Zip or pass -VcLtlLib / -YyThunksObj explicitly)."
    }
    throw "Unsupported archive format '$ext' for $ArchivePath"
}

function Ensure-GithubArchiveTool {
    param(
        [string]$Repo,
        [string[]]$AssetPatterns,
        [string]$DestDir
    )
    $marker = Join-Path $DestDir ".extracted"
    if (Test-Path $marker) {
        return
    }
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    $headers = @{
        "User-Agent" = "KuroCat-Win7-Builder"
        "Accept"     = "application/vnd.github+json"
    }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $($env:GITHUB_TOKEN)"
    }
    Write-Host "Fetching latest release metadata for $Repo ..." -ForegroundColor Cyan
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $headers
    $asset = $null
    foreach ($pat in $AssetPatterns) {
        $asset = $rel.assets | Where-Object { $_.name -like $pat } | Select-Object -First 1
        if ($asset) { break }
    }
    if (-not $asset) {
        $names = ($rel.assets | ForEach-Object { $_.name }) -join ", "
        throw "No release asset matching [$($AssetPatterns -join ', ')] found in $Repo ($($rel.tag_name)). Available: $names"
    }
    $archivePath = Join-Path $DestDir $asset.name
    Write-Host "Downloading $($asset.name) ($($rel.tag_name)) ..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $archivePath -Headers $headers
    Expand-ArchiveFile -ArchivePath $archivePath -DestDir $DestDir
    Remove-Item -Force $archivePath -ErrorAction SilentlyContinue
    Set-Content -Path $marker -Value $rel.tag_name
}

function Resolve-YyThunksObj {
    param([ValidateSet("x64", "x86")][string]$TargetArch)
    if (-not [string]::IsNullOrWhiteSpace($YyThunksObj)) {
        if (-not (Test-Path $YyThunksObj)) {
            throw "Specified -YyThunksObj not found: $YyThunksObj"
        }
        return (Resolve-Path $YyThunksObj).Path
    }
    $dir = Join-Path $ResolvedCache "yy-thunks"
    Ensure-GithubArchiveTool -Repo "Chuyu-Team/YY-Thunks" -AssetPatterns @("*Objs*.zip", "*Objs*.7z") -DestDir $dir
    $archRegex = if ($TargetArch -eq "x64") { "[\\/]x64[\\/]" } else { "[\\/](x86|Win32)[\\/]" }
    $candidates = Get-ChildItem -Path $dir -Recurse -File -Filter "YY_Thunks_for_Win7.obj" |
        Where-Object { $_.FullName -match $archRegex }
    $obj = $candidates | Select-Object -First 1
    if (-not $obj) {
        throw "YY_Thunks_for_Win7.obj for $TargetArch not found inside $dir"
    }
    return $obj.FullName
}

function Resolve-VcLtlLib {
    param([ValidateSet("x64", "x86")][string]$TargetArch)
    if (-not [string]::IsNullOrWhiteSpace($VcLtlLib)) {
        if (-not (Test-Path $VcLtlLib)) {
            throw "Specified -VcLtlLib not found: $VcLtlLib"
        }
        return (Resolve-Path $VcLtlLib).Path
    }
    $dir = Join-Path $ResolvedCache "vc-ltl"
    Ensure-GithubArchiveTool -Repo "Chuyu-Team/VC-LTL5" -AssetPatterns @("*Binary*.7z", "*Binary*.zip", "*VC-LTL*.7z") -DestDir $dir
    $archFolders = if ($TargetArch -eq "x64") { @("x64") } else { @("Win32", "x86") }
    # Prefer Windows 7 (6.1.*) or Vista/Win7 baseline (6.0.*) lib directory containing .lib files
    $allLibs = Get-ChildItem -Path $dir -Recurse -Directory |
        Where-Object {
            ($archFolders -contains $_.Name) -and
            ($_.FullName -match "TargetPlatform[\\/]6\.(1|0)") -and
            ($null -ne (Get-ChildItem -Path $_.FullName -Filter "*.lib" -File -ErrorAction SilentlyContinue | Select-Object -First 1))
        }
    $preferred = $allLibs | Where-Object { $_.FullName -match "6\.1\." } | Select-Object -First 1
    if (-not $preferred) {
        $preferred = $allLibs | Select-Object -First 1
    }
    if (-not $preferred) {
        $sampleDirs = (Get-ChildItem -Path $dir -Recurse -Directory -Depth 4 | Select-Object -First 30 -ExpandProperty FullName) -join "`n  "
        throw "VC-LTL TargetPlatform 6.1/6.0 lib directory for [$($archFolders -join '/')] not found inside $dir.`nFound directories:`n  $sampleDirs"
    }
    return $preferred.FullName
}

function Assert-Win7PeCompatibility {
    param(
        [string]$VsInstallPath,
        [ValidateSet("x64", "x86")][string]$TargetArch,
        [string]$ExePath
    )
    Write-Host "Running Windows 7 PE compatibility audit on $ExePath ..." -ForegroundColor Cyan

    $headersOut = (Invoke-VsCmd -VsInstallPath $VsInstallPath -TargetArch $TargetArch -Command "dumpbin /nologo /headers `"$ExePath`"") | Out-String
    if ($headersOut -notmatch "6\.01\s+subsystem version") {
        throw "PE audit failed: expected subsystem version 6.01 in $ExePath."
    }

    $importsOut = (Invoke-VsCmd -VsInstallPath $VsInstallPath -TargetArch $TargetArch -Command "dumpbin /nologo /imports `"$ExePath`"") | Out-String
    $importedDlls = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($importsOut -split "`r?`n")) {
        if ($line -match "^\s{2,4}([A-Za-z0-9_.\-]+\.dll)\s*$") {
            $importedDlls.Add($Matches[1].ToLowerInvariant())
        }
    }

    Write-Host ("  Subsystem Version : 6.01 (Windows 7 SP1)") -ForegroundColor Green
    Write-Host ("  Imported DLLs ({0}): {1}" -f $importedDlls.Count, ($importedDlls -join ", ")) -ForegroundColor Gray

    $forbiddenDllPatterns = @(
        "^combase\.dll$",
        "^dcomp\.dll$",
        "^shcore\.dll$",
        "^api-ms-win-crt-.*\.dll$",
        "^api-ms-win-core-winrt.*\.dll$",
        "^api-ms-win-core-synch-l1-2-0\.dll$",
        "^api-ms-win-core-path-l1-1-0\.dll$",
        "^ext-ms-win-.*\.dll$"
    )
    $badDlls = @()
    foreach ($dll in $importedDlls) {
        foreach ($pat in $forbiddenDllPatterns) {
            if ($dll -match $pat) {
                $badDlls += $dll
            }
        }
    }
    if ($badDlls.Count -gt 0) {
        Write-Host "  Offending DLL import sections:" -ForegroundColor Red
        foreach ($badDll in ($badDlls | Select-Object -Unique)) {
            $esc = [regex]::Escape($badDll)
            if ($importsOut -match "(?ims)^(\s{2,4}$esc\r?\n.*?)(?=^\s{2,4}[A-Za-z0-9_.\-]+\.dll\r?$|\r?\n\s*Summary\b|\z)") {
                Write-Host $Matches[1] -ForegroundColor DarkRed
            }
        }
        throw "PE audit failed: forbidden Win8+/UCRT DLL imports found: $($badDlls -join ', ')"
    }

    $forbiddenSymbols = @(
        "ProcessPrng",
        "GetPackagesByPackageFamily",
        "WaitOnAddress",
        "WakeByAddressSingle",
        "WakeByAddressAll",
        "GetSystemTimePreciseAsFileTime",
        "GetDpiForWindow",
        "GetDpiForMonitor",
        "SetThreadDescription",
        "CoIncrementMTAUsage",
        "RoGetAgileReference"
    )
    $badSymbols = @()
    foreach ($sym in $forbiddenSymbols) {
        if ($importsOut -match "(?m)\b$([regex]::Escape($sym))\b") {
            $badSymbols += $sym
        }
    }
    if ($badSymbols.Count -gt 0) {
        Write-Host "  Offending symbol matches:" -ForegroundColor Red
        foreach ($sym in $badSymbols) {
            $lines = ($importsOut -split "`r?`n") | Where-Object { $_ -match "\b$([regex]::Escape($sym))\b" }
            foreach ($l in $lines) { Write-Host "    $l" -ForegroundColor DarkRed }
        }
        throw "PE audit failed: forbidden Win8+ API imports found (un-thunked): $($badSymbols -join ', ')"
    }

    Write-Host "  PE Win7 import gate PASSED (zero Win8+ static dependencies)." -ForegroundColor Green
}

function Build-Win7Arch {
    param(
        [string]$VsInstallPath,
        [ValidateSet("x64", "x86")][string]$TargetArch
    )
    $rustTarget = if ($TargetArch -eq "x64") { "x86_64-pc-windows-msvc" } else { "i686-pc-windows-msvc" }
    Write-Host "`n=== Building KuroCat v$Version for Windows 7 SP1 ($TargetArch / $rustTarget) ===" -ForegroundColor Yellow

    $shimOutDir = Join-Path $ResolvedCache "shim-$TargetArch"
    New-Item -ItemType Directory -Force -Path $shimOutDir | Out-Null
    $shimC = Join-Path $Win7Dir "combase_ole32_shim.c"
    $shimCObj = Join-Path $shimOutDir "combase_ole32_shim.obj"

    Invoke-VsCmd -VsInstallPath $VsInstallPath -TargetArch $TargetArch `
        -Command "cl /nologo /c /O2 /GS- /Zl /Fo:`"$shimCObj`" `"$shimC`"" | Out-Null

    $shimEnv = $shimCObj
    if ($TargetArch -eq "x86") {
        $shimAsm = Join-Path $Win7Dir "combase_ole32_shim_x86.asm"
        $shimAsmObj = Join-Path $shimOutDir "combase_ole32_shim_x86.obj"
        Invoke-VsCmd -VsInstallPath $VsInstallPath -TargetArch x86 `
            -Command "ml /nologo /c /coff /safeseh /Fo`"$shimAsmObj`" `"$shimAsm`"" | Out-Null
        $shimEnv = "$shimCObj;$shimAsmObj"
    }

    $yyObj = Resolve-YyThunksObj -TargetArch $TargetArch
    $ltlLib = Resolve-VcLtlLib -TargetArch $TargetArch

    Write-Host "  YY-Thunks : $yyObj"
    Write-Host "  VC-LTL    : $ltlLib"
    Write-Host "  OLE32 Shim: $shimEnv"

    $env:KUROCAT_YY_THUNKS_OBJ = $yyObj
    $env:KUROCAT_VC_LTL_LIB = $ltlLib
    $env:KUROCAT_WIN7_OLE32_SHIM_OBJ = $shimEnv

    Push-Location $RepoRoot
    try {
        & cargo build --manifest-path (Join-Path $TauriDir "Cargo.toml") `
            --release --target $rustTarget --features win7
        if ($LASTEXITCODE -ne 0) {
            throw "cargo build failed for $rustTarget (exit $LASTEXITCODE)"
        }
    } finally {
        Pop-Location
    }

    $builtExe = Join-Path $TauriDir "target\$rustTarget\release\KuroCat.exe"
    if (-not (Test-Path $builtExe)) {
        throw "Built binary not found: $builtExe"
    }

    if (-not $SkipPeAudit) {
        Assert-Win7PeCompatibility -VsInstallPath $VsInstallPath -TargetArch $TargetArch -ExePath $builtExe
    }

    # 1) Lightweight standalone exe (~3MB) for in-app SHA-256 atomic auto-updates on Win7
    $exeAssetName = "KuroCat-v$Version-win7-$TargetArch.exe"
    $exeAssetPath = Join-Path $ResolvedOut $exeAssetName
    Copy-Item -Path $builtExe -Destination $exeAssetPath -Force
    $exeHash = (Get-FileHash -Path $exeAssetPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Host "  Output EXE: $exeAssetPath (SHA-256: $exeHash)" -ForegroundColor Green

    # 2) Full portable zip bundling WebView2 Fixed Version 109 (when -WebView2Dir is provided)
    $wv2Path = $WebView2Dir
    if (-not [string]::IsNullOrWhiteSpace($wv2Path) -and (Test-Path (Join-Path $wv2Path $TargetArch))) {
        $wv2Path = Join-Path $wv2Path $TargetArch
    }
    if (-not [string]::IsNullOrWhiteSpace($wv2Path) -and (Test-Path (Join-Path $wv2Path "msedgewebview2.exe"))) {
        $stageDir = Join-Path $ResolvedCache "stage-win7-$TargetArch"
        if (Test-Path $stageDir) {
            Remove-Item -Recurse -Force $stageDir
        }
        New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
        Copy-Item -Path $builtExe -Destination (Join-Path $stageDir "KuroCat.exe") -Force
        Copy-Item -Path $wv2Path -Destination (Join-Path $stageDir "WebView2Runtime") -Recurse -Force
        if (-not (Test-Path (Join-Path $stageDir "WebView2Runtime\msedgewebview2.exe"))) {
            throw "Staged WebView2Runtime is missing msedgewebview2.exe under $stageDir\WebView2Runtime"
        }

        $readmeText = @"
KuroCat v$Version - Windows 7 SP1 ($TargetArch) Portable Edition
================================================================
1. Extract ALL files from this ZIP archive before running.
2. Keep `KuroCat.exe` and the `WebView2Runtime` folder in the same directory.
3. Double-click `KuroCat.exe` to launch (works with both Aero and Win7 Basic themes).
4. Supports 256-level per-pixel transparency, 3D/2D modes (with automatic 2D fallback on
   older GPUs), clickable keyboard, petting/tapping, treat feeding, OBS overlay, and MCP.
5. Future updates can be installed in-app (~3 MB executable update) without re-downloading
   the full WebView2 109 runtime bundle.
"@
        Set-Content -Path (Join-Path $stageDir "README-Win7.txt") -Value $readmeText -Encoding UTF8

        $zipAssetName = "KuroCat-v$Version-win7-$TargetArch-portable.zip"
        $zipAssetPath = Join-Path $ResolvedOut $zipAssetName
        if (Test-Path $zipAssetPath) {
            Remove-Item -Force $zipAssetPath
        }
        $sevenZip = Find-SevenZip
        if ($sevenZip) {
            Push-Location $stageDir
            try {
                $zipOut = & $sevenZip a -tzip -mx=5 $zipAssetPath * 2>&1
                if ($LASTEXITCODE -ne 0) {
                    throw "7z archive creation failed (exit $LASTEXITCODE):`n$($zipOut | Out-String)"
                }
            } finally {
                Pop-Location
            }
        } else {
            Compress-Archive -Path (Join-Path $stageDir "*") -DestinationPath $zipAssetPath -CompressionLevel Optimal
        }
        Remove-Item -Recurse -Force $stageDir -ErrorAction SilentlyContinue
        $zipSizeMb = [math]::Round((Get-Item $zipAssetPath).Length / 1MB, 2)
        $zipHash = (Get-FileHash -Path $zipAssetPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Host "  Output ZIP: $zipAssetPath ($zipSizeMb MB, SHA-256: $zipHash)" -ForegroundColor Green
    } elseif ($RequireWebView2) {
        throw "Portable WebView2 bundle requested (-RequireWebView2), but -WebView2Dir '$WebView2Dir' does not contain msedgewebview2.exe."
    } else {
        Write-Host "  Note: -WebView2Dir not provided (or missing msedgewebview2.exe); skipped portable ZIP." -ForegroundColor DarkYellow
    }
}

$vsPath = Find-VsInstallPath
Write-Host "Using Visual Studio at: $vsPath" -ForegroundColor Cyan

if (-not $SkipFrontend) {
    Push-Location $RepoRoot
    try {
        Write-Host "Building frontend dist/ ..." -ForegroundColor Cyan
        & npm run build
        if ($LASTEXITCODE -ne 0) {
            throw "npm run build failed (exit $LASTEXITCODE)"
        }
    } finally {
        Pop-Location
    }
}

$arches = if ($Arch -eq "all") { @("x64", "x86") } else { @($Arch) }
foreach ($a in $arches) {
    Build-Win7Arch -VsInstallPath $vsPath -TargetArch $a
}

Write-Host "`nWindows 7 SP1 build complete." -ForegroundColor Green
