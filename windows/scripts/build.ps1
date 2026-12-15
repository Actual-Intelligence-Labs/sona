[CmdletBinding()]
param([string]$OutputDirectory = (Join-Path $PSScriptRoot '..\artifacts'), [switch]$SkipTests)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$windows = Join-Path $root 'windows'
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
# Full path, because MSBuild resolves TranscribeNativeDirectory against the project folder, not this shell's location.
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$publish = Join-Path $OutputDirectory 'publish'
if (-not $SkipTests) {
    & dotnet run --project (Join-Path $windows 'tests\Sona.Core.Tests\Sona.Core.Tests.csproj') -c Release
    if ($LASTEXITCODE -ne 0) { throw 'Core tests failed.' }
}

# transcribe.cpp, the engine library of the Handy dictation app: its official Windows build, pinned by SHA-256.
$engineName = 'transcribe-native-0.6.0-windows-x86_64-cpu-vulkan.tar.gz'
$engineUrl = "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/$engineName"
$engineSha256 = 'd30604227513b5b6545544940806379b5d4e2349efd47265d4db6611cdab453f'
$engineCache = Join-Path $OutputDirectory 'transcribe-native'
$engineArchive = Join-Path $engineCache $engineName
New-Item -ItemType Directory -Force -Path $engineCache | Out-Null
if (-not (Test-Path -LiteralPath $engineArchive -PathType Leaf) -or (Get-FileHash -LiteralPath $engineArchive -Algorithm SHA256).Hash -ne $engineSha256) {
    Invoke-WebRequest -Uri $engineUrl -OutFile $engineArchive -UseBasicParsing
    if ((Get-FileHash -LiteralPath $engineArchive -Algorithm SHA256).Hash -ne $engineSha256) { throw "$engineName does not match its pinned SHA-256." }
}
$engineNative = Join-Path $engineCache 'transcribe-native-windows-x86_64-cpu-vulkan'
if (Test-Path -LiteralPath $engineNative) { Remove-Item -LiteralPath $engineNative -Recurse -Force }
# Run from the cache folder with a plain name: some tar builds read the colon in C:\ as a remote host.
Push-Location $engineCache
try { & tar -xzf $engineName } finally { Pop-Location }
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $engineNative 'transcribe.dll'))) { throw "Could not extract $engineName." }

& dotnet publish (Join-Path $windows 'src\Sona.Windows\Sona.Windows.csproj') -c Release -r win-x64 --self-contained true -p:EnableWindowsTargeting=true "-p:TranscribeNativeDirectory=$engineNative" -o $publish
if ($LASTEXITCODE -ne 0) { throw 'Windows publish failed.' }
if (-not (Test-Path -LiteralPath (Join-Path $publish 'transcribe\transcribe.dll'))) { throw 'The published app is missing its English speech engine.' }
# Native Whisper libraries stay beside the single-file managed app by design.
Copy-Item (Join-Path $windows 'README.md') (Join-Path $publish 'README-Windows.md')
Copy-Item (Join-Path $windows 'docs\THIRD-PARTY.md') (Join-Path $publish 'THIRD-PARTY.md')
Copy-Item (Join-Path $windows 'scripts\install.ps1') (Join-Path $OutputDirectory 'install-windows.ps1')
$zip = Join-Path $OutputDirectory 'Sona-windows-x64.zip'
Compress-Archive -Path (Join-Path $publish '*') -DestinationPath $zip -Force
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText((Join-Path $OutputDirectory 'SHA256SUMS.txt'), "$hash  Sona-windows-x64.zip`n", (New-Object Text.UTF8Encoding $false))
Write-Host $zip
