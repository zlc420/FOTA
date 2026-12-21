<#
.SYNOPSIS
  FOTA 本地一键双端打包脚本（Windows x64 便携版 ZIP + Android ARM64 签名 APK）
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\build_local_release.ps1
  powershell -ExecutionPolicy Bypass -File .\scripts\build_local_release.ps1 -SkipAndroid
  powershell -ExecutionPolicy Bypass -File .\scripts\build_local_release.ps1 -SkipWindows
#>
param(
    [switch]$SkipWindows,
    [switch]$SkipAndroid
)

$ErrorActionPreference = "Stop"

$RepoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$AppDir   = Join-Path $RepoRoot "app"
$DistDir  = Join-Path $RepoRoot "dist"

# 从 pubspec.yaml 自动读取版本号
$PubspecText = Get-Content (Join-Path $AppDir "pubspec.yaml") -Raw
if ($PubspecText -match "(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)") {
    $Version = "v$($Matches[1])"
} else {
    $Version = "v0.4.10"
}

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  FOTA 本地一键打包 ($Version)" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
    throw "未检测到 flutter 命令！请先安装 Flutter SDK 并加入 PATH（参考 https://docs.flutter.dev/get-started/install/windows）。"
}

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

Push-Location $AppDir
try {
    Write-Host "`n[1/3] 拉取 Flutter 依赖..." -ForegroundColor Yellow
    flutter pub get

    if (-not $SkipWindows) {
        Write-Host "`n[2/3] 编译 Windows x64 Release..." -ForegroundColor Yellow
        flutter build windows --release
        $WinReleaseDir = Join-Path $AppDir "build\windows\x64\runner\Release"
        $WinZipPath    = Join-Path $DistDir "fota-$Version-windows-x64.zip"
        if (Test-Path $WinZipPath) { Remove-Item $WinZipPath -Force }
        Compress-Archive -Path (Join-Path $WinReleaseDir "*") -DestinationPath $WinZipPath -Force
        Write-Host "Windows 便携版已生成: $WinZipPath" -ForegroundColor Green
    }

    if (-not $SkipAndroid) {
        Write-Host "`n[3/3] 编译 Android ARM64 签名 APK..." -ForegroundColor Yellow
        $AndroidDir = Join-Path $AppDir "android"
        $KeyProps   = Join-Path $AndroidDir "key.properties"
        $Keystore   = Join-Path $AndroidDir "fota-local-release.jks"

        if (-not (Test-Path $KeyProps)) {
            if (-not (Get-Command keytool -ErrorAction SilentlyContinue)) {
                throw "未检测到 keytool（JDK 17）。请安装 JDK 17 或通过 Android Studio 安装后重试，或加 -SkipAndroid 仅打包 Windows。"
            }
            $StorePass = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 20 | ForEach-Object { [char]$_ })
            if (-not (Test-Path $Keystore)) {
                Write-Host "首次打包：正在本地生成固定签名证书 fota-local-release.jks（已加入 .gitignore，不会上传）..." -ForegroundColor Cyan
                & keytool -genkeypair -v `
                    -keystore $Keystore `
                    -storetype PKCS12 `
                    -keyalg RSA -keysize 2048 -validity 10000 `
                    -alias fota `
                    -storepass $StorePass -keypass $StorePass `
                    -dname "CN=FOTA Local Release, OU=FOTA, O=FOTA, L=Local, ST=Local, C=CN"
            }
            @(
                "storePassword=$StorePass"
                "keyPassword=$StorePass"
                "keyAlias=fota"
                "storeFile=fota-local-release.jks"
            ) | Set-Content -Encoding ASCII $KeyProps
            Write-Host "已生成本地签名配置 android/key.properties（今后覆盖安装无需卸载旧版）" -ForegroundColor Green
        }

        flutter build apk --release --target-platform android-arm64
        $BuiltApk = Join-Path $AppDir "build\app\outputs\flutter-apk\app-release.apk"
        $DestApk  = Join-Path $DistDir "fota-$Version-android-arm64-v8a.apk"
        Copy-Item $BuiltApk $DestApk -Force
        Write-Host "Android APK 已生成: $DestApk" -ForegroundColor Green
    }

    Write-Host "`n========================================" -ForegroundColor Green
    Write-Host "  全部打包完成！产物目录: $DistDir" -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Green
    Start-Process explorer.exe $DistDir
} finally {
    Pop-Location
}
