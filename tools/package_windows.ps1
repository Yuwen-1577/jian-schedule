<#
.SYNOPSIS
  构建简课表 V3 Windows x64 Release，并打包便携 .zip 与（若已安装 Inno Setup 6）Setup.exe 安装向导，输出 SHA-256 校验文件。
.EXAMPLE
  pwsh -File tools/package_windows.ps1
  pwsh -File tools/package_windows.ps1 -SupabaseUrl "https://xxx.supabase.co" -SupabaseAnonKey "eyJ..."
#>
param(
  [string]$SupabaseUrl = "",
  [string]$SupabaseAnonKey = "",
  [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $RepoRoot

$pubspec = Get-Content -Raw -Path (Join-Path $RepoRoot "pubspec.yaml")
if ($pubspec -match '(?m)^version:\s*([^\+\r\n]+)') {
  $AppVersion = $Matches[1].Trim()
} else {
  $AppVersion = "3.0.0"
}

Write-Host "==> Packaging SimpleSchedule v$AppVersion (Windows x64)" -ForegroundColor Cyan

if (-not $SkipBuild) {
  # Clear stale flutter_assets (e.g., Debug kernel_blob.bin) before Release assemble
  foreach ($dir in @(
    (Join-Path $RepoRoot "build\flutter_assets"),
    (Join-Path $RepoRoot "build\windows\x64\runner\Release\data\flutter_assets")
  )) {
    if (Test-Path $dir) {
      Remove-Item -Recurse -Force $dir
    }
  }
  $buildArgs = @("build", "windows", "--release")
  if ($SupabaseUrl.Trim() -ne "") {
    $buildArgs += "--dart-define=SUPABASE_URL=$($SupabaseUrl.Trim())"
  }
  if ($SupabaseAnonKey.Trim() -ne "") {
    $buildArgs += "--dart-define=SUPABASE_ANON_KEY=$($SupabaseAnonKey.Trim())"
  }
  Write-Host "Running: flutter $($buildArgs -join ' ')"
  & flutter @buildArgs
  if ($LASTEXITCODE -ne 0) {
    throw "flutter build windows --release failed with exit code $LASTEXITCODE"
  }
}

$ReleaseDir = Join-Path $RepoRoot "build\windows\x64\runner\Release"
$DistDir = Join-Path $RepoRoot "build\windows\dist"
if (-not (Test-Path (Join-Path $ReleaseDir "class_schedule.exe"))) {
  throw "Release binary not found at $ReleaseDir\class_schedule.exe"
}

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

# 1. Portable ZIP
$ZipPath = Join-Path $DistDir "SimpleSchedule-$AppVersion-windows-x64-portable.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path (Join-Path $ReleaseDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal
Write-Host "Created portable zip: $ZipPath" -ForegroundColor Green

# 2. Optional Inno Setup Installer (if ISCC.exe is installed)
$IsccCmd = Get-Command iscc -ErrorAction SilentlyContinue
$Iscc = if ($IsccCmd) { $IsccCmd.Source } else { $null }
if (-not $Iscc) {
  $CandidatePaths = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
    "${env:LOCALAPPDATA}\Programs\Inno Setup 6\ISCC.exe"
  )
  $Iscc = $CandidatePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
}
$InstallerPath = $null
if ($Iscc) {
  $IssPath = Join-Path $RepoRoot "windows\installer\simple_schedule.iss"
  & $Iscc "/DAppVersion=$AppVersion" $IssPath
  if ($LASTEXITCODE -ne 0) {
    throw "ISCC failed with exit code $LASTEXITCODE"
  }
  $BuiltSetup = Join-Path $RepoRoot "build\windows\installer\SimpleSchedule-$AppVersion-windows-x64-setup.exe"
  if (Test-Path $BuiltSetup) {
    $InstallerPath = Join-Path $DistDir (Split-Path -Leaf $BuiltSetup)
    Copy-Item -Force $BuiltSetup $InstallerPath
    Write-Host "Created installer: $InstallerPath" -ForegroundColor Green
  }
} else {
  Write-Host "Inno Setup 6 (ISCC.exe) not found; skipped Setup.exe (portable .zip ready)." -ForegroundColor Yellow
}

# 3. SHA-256 checksum manifest
$Artifacts = @($ZipPath)
if ($InstallerPath) { $Artifacts += $InstallerPath }
$ChecksumLines = foreach ($f in $Artifacts) {
  $hash = (Get-FileHash -Algorithm SHA256 -Path $f).Hash.ToLowerInvariant()
  "$hash  $(Split-Path -Leaf $f)"
}
$ChecksumPath = Join-Path $DistDir "SHA256SUMS-$AppVersion.txt"
Set-Content -Path $ChecksumPath -Value ($ChecksumLines -join "`n") -Encoding UTF8
Write-Host "Wrote checksums: $ChecksumPath" -ForegroundColor Green
Get-Content $ChecksumPath
