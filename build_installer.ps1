param(
    [string]$InnoCompiler = ""
)
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

if (-not $InnoCompiler) {
    $command = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($command) {
        $InnoCompiler = $command.Source
    } else {
        $candidates = @(
            (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
            (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
            (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
            (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 7\ISCC.exe'),
            (Join-Path $env:ProgramFiles 'Inno Setup 7\ISCC.exe')
        )
        $InnoCompiler = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    }
}
if (-not $InnoCompiler -or -not (Test-Path $InnoCompiler)) {
    throw 'Inno Setup compiler not found. Supply -InnoCompiler with the full ISCC.exe path.'
}
$versionLine = Select-String -Path pubspec.yaml -Pattern '^\s*version:\s*([0-9]+\.[0-9]+\.[0-9]+)' | Select-Object -First 1
if (-not $versionLine) { throw 'Could not read app version from pubspec.yaml.' }
$version = $versionLine.Matches[0].Groups[1].Value

flutter pub get
if ($LASTEXITCODE -ne 0) { throw 'flutter pub get failed.' }
flutter build windows --release
if ($LASTEXITCODE -ne 0) { throw 'Windows release build failed.' }

$release = 'build\windows\x64\runner\Release'
foreach ($file in @('bcn_pos.exe', 'flutter_windows.dll', 'data\app.so', 'data\icudtl.dat')) {
    if (-not (Test-Path (Join-Path $release $file))) { throw "Missing release file: $file" }
}

$deps = Join-Path $PSScriptRoot 'build\installer_deps'
New-Item -ItemType Directory -Path $deps -Force | Out-Null
$runtime = Join-Path $deps 'vc_redist.x64.exe'
Invoke-WebRequest -Uri 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $runtime
$signature = Get-AuthenticodeSignature $runtime
if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') {
    throw 'Microsoft Visual C++ runtime signature could not be verified.'
}

& $InnoCompiler "/DAppVersion=$version" (Join-Path $PSScriptRoot 'installer\bcn_pos.iss')
if ($LASTEXITCODE -ne 0) { throw 'Inno Setup compilation failed.' }
$output = Join-Path $PSScriptRoot 'dist\BCN_POS_Setup.exe'
if (-not (Test-Path $output)) { throw 'Installer output not found.' }
Write-Host "Installer ready: $output" -ForegroundColor Green
