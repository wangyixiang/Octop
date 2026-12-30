<#
.SYNOPSIS
  Local one-shot build script for the Octop Windows Desktop NSIS installer (.exe).

.DESCRIPTION
  Runs the same pipeline as .github/workflows/octop-desktop.yml on a native Windows host:
    1. Build React dashboard -> src/octop/dashboard/
    2. Bootstrap portable CPython + assemble Octop-portable-windows-<arch>-<ver>.zip (via Git Bash)
    3. Stage zip + portable-version.json into desktop/src/resources/portable/
       (Optionally stage -CollectorExeDir into desktop/src/resources/collector/ and
        -DefaultEnvFile into desktop/src/resources/default-env.json as UTF-8 without BOM)
    4. Build Electron shell and package NSIS installer into desktop/src/release/

.EXAMPLE
  .\vcarbuild\build-windows-desktop.ps1
  .\vcarbuild\build-windows-desktop.ps1 -SkipFrontend -SkipPortable
  .\vcarbuild\build-windows-desktop.ps1 -DefaultEnvFile .\vcarbuild\default-env.private-market.json
  .\vcarbuild\build-windows-desktop.ps1 -CollectorExeDir ..\octop-collector\dist\octop-collector -DefaultEnvFile .\vcarbuild\default-env.private-market.json
  .\vcarbuild\build-windows-desktop.ps1 -DirOnly
#>

[CmdletBinding()]
param(
    [ValidateSet("amd64", "arm64")]
    [string]$Arch = $(if ($env:PROCESSOR_ARCHITECTURE -match "ARM64") { "arm64" } else { "amd64" }),

    [switch]$SkipFrontend,
    [switch]$SkipPortable,
    [switch]$SkipTests,
    [switch]$DirOnly,

    [string]$GitBash = "",
    [string]$CollectorExeDir = "",
    [string]$DefaultEnvFile = "",
    [string]$BuildTag = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$Plat = "windows-$Arch"
$BuilderArch = if ($Arch -eq "arm64") { "--arm64" } else { "--x64" }

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
    }
}

function Resolve-GitBash([string]$Override) {
    if ($Override) {
        if (-not (Test-Path -LiteralPath $Override)) {
            throw "Specified -GitBash not found: $Override"
        }
        return $Override
    }
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($gitCmd) {
        $gitDir = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
        foreach ($rel in @("bin\bash.exe", "usr\bin\bash.exe")) {
            $cand = Join-Path $gitDir $rel
            if (Test-Path -LiteralPath $cand) { return $cand }
        }
    }
    foreach ($cand in @(
        "C:\Program Files\Git\bin\bash.exe",
        "C:\Program Files (x86)\Git\bin\bash.exe"
    )) {
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    throw "Git Bash not found (do not use WSL bash.exe). Pass -GitBash <path-to-git-bash.exe>."
}

function Assert-Tool([string]$Name, [string]$Hint = "") {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        $msg = "Required tool not found in PATH: $Name"
        if ($Hint) { $msg += "`n$Hint" }
        throw $msg
    }
}

# 0. Preflight checks
Write-Step "Checking prerequisites (platform=$Plat)"
Assert-Tool "node"
Assert-Tool "npm"
Assert-Tool "pnpm" "Run: corepack enable; corepack prepare pnpm@12.15.0 --activate (or: npm install -g pnpm@12.15.0)"
Assert-Tool "uv"
Assert-Tool "python"
$BashExe = Resolve-GitBash $GitBash
Write-Host "RepoRoot : $RepoRoot"
Write-Host "GitBash  : $BashExe"

$pyprojectPath = Join-Path $RepoRoot "pyproject.toml"
$verMatch = Select-String -Path $pyprojectPath -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1
if (-not $verMatch) {
    throw "Could not read version from $pyprojectPath"
}
$Version = $verMatch.Matches[0].Groups[1].Value
if (-not $BuildTag) {
    $buildVersionFile = Join-Path $PSScriptRoot "BUILD_VERSION"
    if (Test-Path -LiteralPath $buildVersionFile) {
        $BuildTag = ((Get-Content -LiteralPath $buildVersionFile -Encoding UTF8) | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -First 1)
    }
}
if ($BuildTag -and ($BuildTag -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$')) {
    throw "Invalid BuildTag '$BuildTag': use letters, digits, dots, or hyphens (e.g. vc.8)."
}
$DisplayVersion = if ($BuildTag) { "$Version-$BuildTag" } else { $Version }
Write-Host "Version  : $Version$(if ($BuildTag) { " (display: $DisplayVersion)" })"

# Optional brand asset overlay from vcarbuild/assets/ (restored in finally so upstream files stay clean)
$brandOverlayBackup = Join-Path ([System.IO.Path]::GetTempPath()) ("octop-brand-backup-" + [guid]::NewGuid().ToString("N"))
$brandOverlayFiles = @()
function Restore-BrandAssets {
    foreach ($entry in $script:brandOverlayFiles) {
        if (Test-Path -LiteralPath $entry.Backup) {
            Copy-Item -Force -LiteralPath $entry.Backup -Destination $entry.Dest
        }
    }
    if (Test-Path -LiteralPath $script:brandOverlayBackup) {
        Remove-Item -Recurse -Force -LiteralPath $script:brandOverlayBackup -ErrorAction SilentlyContinue
    }
}

try {
$brandAssetsDir = Join-Path $PSScriptRoot "assets"
if (Test-Path -LiteralPath $brandAssetsDir) {
    $brandMap = @(
        @{ Name = "logo_horizontal_dark.png";  Dests = @("dashboard\public\logo_horizontal_dark.png", "desktop\src\renderer\src\assets\logo_horizontal_dark.png") }
        @{ Name = "logo_horizontal_white.png"; Dests = @("dashboard\public\logo_horizontal_white.png", "desktop\src\renderer\src\assets\logo_horizontal_white.png") }
        @{ Name = "octop-mascot-empty.png";    Dests = @("dashboard\public\octop-mascot-empty.png") }
        @{ Name = "octop-mascot-peek.webp";    Dests = @("dashboard\public\octop-mascot-peek.webp") }
        @{ Name = "octop-mascot-type.webp";    Dests = @("dashboard\public\octop-mascot-type.webp") }
    )
    if ($SkipFrontend) {
        $brandMap += @(
            @{ Name = "logo_horizontal_dark.png";  Dests = @("src\octop\dashboard\logo_horizontal_dark.png") }
            @{ Name = "logo_horizontal_white.png"; Dests = @("src\octop\dashboard\logo_horizontal_white.png") }
            @{ Name = "octop-mascot-empty.png";    Dests = @("src\octop\dashboard\octop-mascot-empty.png") }
            @{ Name = "octop-mascot-peek.webp";    Dests = @("src\octop\dashboard\octop-mascot-peek.webp") }
            @{ Name = "octop-mascot-type.webp";    Dests = @("src\octop\dashboard\octop-mascot-type.webp") }
        )
    }
    New-Item -ItemType Directory -Force -Path $brandOverlayBackup | Out-Null
    $overlayIdx = 0
    foreach ($item in $brandMap) {
        $srcFile = Join-Path $brandAssetsDir $item.Name
        if (-not (Test-Path -LiteralPath $srcFile)) { continue }
        foreach ($relDest in $item.Dests) {
            $destFile = Join-Path $RepoRoot $relDest
            if (Test-Path -LiteralPath $destFile) {
                $bakFile = Join-Path $brandOverlayBackup ("bak-" + ($overlayIdx++) + "-" + $item.Name)
                Copy-Item -Force -LiteralPath $destFile -Destination $bakFile
                $brandOverlayFiles += @{ Backup = $bakFile; Dest = $destFile }
                Copy-Item -Force -LiteralPath $srcFile -Destination $destFile
            }
        }
    }
    if ($brandOverlayFiles.Count -gt 0) {
        Write-Host "Brand    : overlaid $($brandOverlayFiles.Count) asset(s) from $brandAssetsDir"
    }
}

# 1. Build frontend Dashboard
$dashboardIndex = Join-Path $RepoRoot "src\octop\dashboard\index.html"
if ($SkipFrontend) {
    if (-not (Test-Path -LiteralPath $dashboardIndex)) {
        throw "-SkipFrontend was set, but $dashboardIndex does not exist."
    }
    Write-Step "Skipping frontend build (reusing $dashboardIndex)"
} else {
    Write-Step "Building frontend dashboard -> src/octop/dashboard"
    Push-Location (Join-Path $RepoRoot "dashboard")
    try {
        Invoke-Checked "npm" @("ci")
        $prevNodeEnv = $env:NODE_ENV
        $prevNodeOpts = $env:NODE_OPTIONS
        try {
            $env:NODE_ENV = "production"
            $env:NODE_OPTIONS = "--max-old-space-size=4096"
            Invoke-Checked "npm" @("run", "build")
        } finally {
            $env:NODE_ENV = $prevNodeEnv
            $env:NODE_OPTIONS = $prevNodeOpts
        }
    } finally {
        Pop-Location
    }
}

# 2. Build portable Python runtime zip
$zipRel = "desktop/portable/release/Octop-portable-$Plat-$Version.zip"
$zipPath = Join-Path $RepoRoot ($zipRel -replace "/", "\")
$stagingDir = Join-Path $RepoRoot "desktop\portable\release\Octop-$Plat"

function Ensure-PortableRuntime([string]$Plat, [string]$BashExe) {
    $runtimeDir = Join-Path $RepoRoot "desktop\portable\runtimes\$Plat"
    $runtimePy = Join-Path $runtimeDir "python.exe"
    if (Test-Path -LiteralPath $runtimePy) {
        Write-Host "Portable runtime already present: $runtimePy"
        return
    }

    # Try upstream bootstrap-runtime.sh first (downloads + caches the PBS tarball).
    # On Windows, antivirus/Defender often locks freshly extracted .exe/.dll files
    # for a moment, causing `mv extract.XXXXXX/python runtimes/<plat>` to fail with
    # Permission denied. When that happens, extract the cached tarball directly with
    # Windows tar.exe --strip-components=1 (no directory rename needed).
    & $BashExe "desktop/portable/bootstrap-runtime.sh" $Plat
    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $runtimePy)) {
        return
    }

    $cacheDir = Join-Path $RepoRoot "desktop\portable\.cache"
    $archToken = if ($Plat -eq "windows-arm64") { "aarch64" } else { "x86_64" }
    $tarball = Get-ChildItem -Path $cacheDir -Filter "cpython-*$archToken*windows*.tar.gz" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if (-not $tarball) {
        throw "bootstrap-runtime.sh failed (exit $LASTEXITCODE) and no cached Windows PBS tarball was found under $cacheDir"
    }

    Write-Host "bootstrap-runtime.sh failed after download (likely Defender file lock on mv); extracting $($tarball.Name) directly with tar.exe..." -ForegroundColor Yellow
    Get-ChildItem -Path $cacheDir -Directory -Filter "extract.*" -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

    if (Test-Path -LiteralPath $runtimeDir) {
        Remove-Item -Recurse -Force $runtimeDir
    }
    New-Item -ItemType Directory -Force $runtimeDir | Out-Null
    Invoke-Checked "tar.exe" @("-xzf", $tarball.FullName, "-C", $runtimeDir, "--strip-components=1")

    if (-not (Test-Path -LiteralPath $runtimePy)) {
        throw "python.exe missing after direct extraction: $runtimePy"
    }
}

if ($SkipPortable) {
    if (-not (Test-Path -LiteralPath $zipPath)) {
        throw "-SkipPortable was set, but $zipPath does not exist."
    }
    Write-Step "Skipping portable runtime build (reusing $zipPath)"
} else {
    Write-Step "Bootstrapping portable CPython & assembling $Plat zip"
    Push-Location $RepoRoot
    $prevHostPlat = $env:GREEN_HOST_PLAT
    $prevPath = $env:PATH
    $prevUvLink = $env:UV_LINK_MODE
    try {
        $env:GREEN_HOST_PLAT = $Plat
        $env:UV_LINK_MODE = "copy"
        # Strip WindowsApps so Git Bash does not pick the Microsoft Store python3 stub (exit 49).
        $env:PATH = (($env:PATH -split ";") | Where-Object { $_ -and ($_ -notmatch '(?i)\\Microsoft\\WindowsApps\\?$') }) -join ";"
        Ensure-PortableRuntime -Plat $Plat -BashExe $BashExe
        Invoke-Checked $BashExe @("desktop/portable/package.sh", $Plat)
    } finally {
        $env:GREEN_HOST_PLAT = $prevHostPlat
        $env:PATH = $prevPath
        $env:UV_LINK_MODE = $prevUvLink
        Pop-Location
    }

    if (-not $SkipTests) {
        Write-Step "Running portable runtime import smoke test"
        $pyExe = Join-Path $stagingDir "runtime\python.exe"
        $reqFile = Join-Path $RepoRoot "desktop\portable\requirements-$Plat.txt"
        $overrideFile = Join-Path $RepoRoot "desktop\portable\overrides-$Plat.txt"
        $verifyArgs = @(
            (Join-Path $RepoRoot "desktop\portable\verify_imports.py"),
            "--packages", (Join-Path $stagingDir "packages"),
            "--requirements", $reqFile
        )
        if (Test-Path -LiteralPath $overrideFile) {
            $verifyArgs += @("--overrides", $overrideFile)
        }
        $prevNoUserSite = $env:PYTHONNOUSERSITE
        try {
            $env:PYTHONNOUSERSITE = "1"
            Invoke-Checked $pyExe $verifyArgs
        } finally {
            $env:PYTHONNOUSERSITE = $prevNoUserSite
        }
    }
}

if (-not (Test-Path -LiteralPath $zipPath)) {
    throw "Expected portable zip not found: $zipPath"
}

# 3. Stage portable zip + manifest into desktop/src/resources/portable
Write-Step "Staging portable runtime into desktop/src/resources/portable"
$stageDest = Join-Path $RepoRoot "desktop\src\resources\portable"
if (Test-Path -LiteralPath $stageDest) {
    Remove-Item -Recurse -Force $stageDest
}
New-Item -ItemType Directory -Force $stageDest | Out-Null
Copy-Item -LiteralPath $zipPath -Destination $stageDest

$sha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
$manifestObj = [ordered]@{ version = $Version; sha256 = $sha256 }
if ($BuildTag) {
    $manifestObj["buildTag"] = $BuildTag
}
$manifest = ($manifestObj | ConvertTo-Json -Compress) + "`n"
$manifestPath = Join-Path $stageDest "portable-version.json"
[System.IO.File]::WriteAllText($manifestPath, $manifest, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Staged $(Split-Path -Leaf $zipPath) (SHA-256: $sha256)"

# 3b. Optionally stage bundled octop-collector into desktop/src/resources/collector
$collectorStageDest = Join-Path $RepoRoot "desktop\src\resources\collector"
if (Test-Path -LiteralPath $collectorStageDest) {
    Remove-Item -Recurse -Force -LiteralPath $collectorStageDest
}
if ($CollectorExeDir) {
    $resolvedCollectorDir = (Resolve-Path -LiteralPath $CollectorExeDir).Path
    $collectorExe = Join-Path $resolvedCollectorDir "octop-collector.exe"
    if (-not (Test-Path -LiteralPath $collectorExe)) {
        throw "-CollectorExeDir does not contain octop-collector.exe: $resolvedCollectorDir"
    }
    Write-Step "Staging optional octop-collector into desktop/src/resources/collector"
    New-Item -ItemType Directory -Force $collectorStageDest | Out-Null
    Copy-Item -Path (Join-Path $resolvedCollectorDir "*") -Destination $collectorStageDest -Recurse -Force
    Write-Host "Staged octop-collector from $resolvedCollectorDir"
}

# 3c. Optionally stage bundled default-env.json (e.g. private market origins)
$defaultEnvStageDest = Join-Path $RepoRoot "desktop\src\resources\default-env.json"
if (Test-Path -LiteralPath $defaultEnvStageDest) {
    Remove-Item -Force -LiteralPath $defaultEnvStageDest
}
if ($DefaultEnvFile) {
    $resolvedDefaultEnv = (Resolve-Path -LiteralPath $DefaultEnvFile).Path
    $parsedEnv = Get-Content -LiteralPath $resolvedDefaultEnv -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $parsedEnv -or -not ($parsedEnv -is [System.Management.Automation.PSCustomObject])) {
        throw "-DefaultEnvFile must contain a top-level JSON object of string key/value pairs: $resolvedDefaultEnv"
    }
    $normalizedEnv = [ordered]@{}
    foreach ($prop in $parsedEnv.PSObject.Properties) {
        $k = [string]$prop.Name
        if ([string]::IsNullOrWhiteSpace($k)) {
            throw "-DefaultEnvFile contains an empty environment variable key: $resolvedDefaultEnv"
        }
        if ($null -eq $prop.Value -or -not ($prop.Value -is [string])) {
            $valType = if ($null -eq $prop.Value) { "null" } else { $prop.Value.GetType().Name }
            throw "-DefaultEnvFile value for '$($k.Trim())' must be a string (got $valType): $resolvedDefaultEnv"
        }
        $normalizedEnv[$k.Trim()] = $prop.Value
    }
    Write-Step "Staging optional default-env.json into desktop/src/resources/default-env.json (UTF-8 no BOM)"
    $normalizedJson = ($normalizedEnv | ConvertTo-Json -Depth 2) + "`n"
    [System.IO.File]::WriteAllText($defaultEnvStageDest, $normalizedJson, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Staged default-env.json from $resolvedDefaultEnv ($($normalizedEnv.Count) entries)"
}

# 4. Build Electron shell and NSIS installer
Write-Step "Building Electron shell and packaging Windows installer"
Push-Location (Join-Path $RepoRoot "desktop\src")
$savedEnv = @{
    PATH                 = $env:PATH
    OCTOP_VERSION        = $env:OCTOP_VERSION
    OCTOP_PLATFORM       = $env:OCTOP_PLATFORM
    CSC_LINK             = $env:CSC_LINK
    CSC_KEY_PASSWORD     = $env:CSC_KEY_PASSWORD
    WIN_CSC_LINK         = $env:WIN_CSC_LINK
    WIN_CSC_KEY_PASSWORD = $env:WIN_CSC_KEY_PASSWORD
}
try {
    # Put Git Bash ahead of C:\Windows\System32 so `pnpm run test` (dev-process.test.mjs)
    # spawns Git Bash rather than WSL's /bin/bash.
    $gitBashDir = Split-Path -Parent $BashExe
    $env:PATH = "$gitBashDir;$env:PATH"
    $env:OCTOP_VERSION = $Version
    $env:OCTOP_PLATFORM = $Plat
    $env:CSC_LINK = ""
    $env:CSC_KEY_PASSWORD = ""
    $env:WIN_CSC_LINK = ""
    $env:WIN_CSC_KEY_PASSWORD = ""

    Invoke-Checked "pnpm" @("install", "--frozen-lockfile")
    if (-not $SkipTests) {
        Invoke-Checked "pnpm" @("run", "typecheck")
        Invoke-Checked "pnpm" @("run", "test")
    }
    Invoke-Checked "pnpm" @("run", "build")

    $ebArgs = @("exec", "electron-builder", "--config", "electron-builder.config.ts", "--win", $BuilderArch, "--publish", "never")
    if ($DirOnly) {
        $ebArgs += "--dir"
    }
    Invoke-Checked "pnpm" $ebArgs
} finally {
    foreach ($k in $savedEnv.Keys) {
        if ($null -eq $savedEnv[$k]) {
            Remove-Item "Env:$k" -ErrorAction SilentlyContinue
        } else {
            Set-Item "Env:$k" $savedEnv[$k]
        }
    }
    if (Test-Path -LiteralPath $defaultEnvStageDest) {
        Remove-Item -Force -LiteralPath $defaultEnvStageDest -ErrorAction SilentlyContinue
    }
    Pop-Location
}

Write-Step "Done"
if ($DirOnly) {
    Write-Host "Unpacked output: $(Join-Path $RepoRoot 'desktop\src\release')" -ForegroundColor Green
} else {
    $rawExePath = Join-Path $RepoRoot "desktop\src\release\Octop-desktop-$Plat-$Version.exe"
    $exePath = $rawExePath
    if ($BuildTag -and (Test-Path -LiteralPath $rawExePath)) {
        $exePath = Join-Path $RepoRoot "desktop\src\release\Octop-desktop-$Plat-$DisplayVersion.exe"
        Move-Item -Force -LiteralPath $rawExePath -Destination $exePath
    }
    Write-Host "Installer: $exePath" -ForegroundColor Green
}
} finally {
    Restore-BrandAssets
}
