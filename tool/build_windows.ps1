# Baut die Windows-Binary und, falls Inno Setup vorhanden ist, den Installer.
#
#   powershell -ExecutionPolicy Bypass -File tool\build_windows.ps1
#
# Ergebnis:
#   build\kasseneck-connect-windows-x64.exe
#   build\kasseneck-connect-start.exe                       (Starter ohne Fenster)
#   build\KasseneckConnect-<version>-windows-x64.exe        (nur mit Inno Setup)
#
# Die erste Datei ist die nackte Binary (Eingang der Paketierung), die zweite
# der Installer — und nur dessen Name folgt der Auslieferungsregel aus
# tool/_common.sh bzw. lib/src/downloads.dart.

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $root

$dart = if ($env:DART) { $env:DART } else { 'dart' }
$out = 'build\kasseneck-connect-windows-x64.exe'

New-Item -ItemType Directory -Force -Path 'build' | Out-Null
& $dart pub get
& $dart compile exe bin\kasseneck_connect.dart -o $out
if ($LASTEXITCODE -ne 0) { throw "dart compile exe ist fehlgeschlagen." }

Write-Host "Fertig: $out"

# Der Starter ohne Fenster: dieselbe Binary, im PE-Kopf als Fensterprogramm
# (Subsystem 2) statt Konsolenprogramm (3) gekennzeichnet. Der Autostart ruft
# ihn, er startet den Agenten unsichtbar (lib/src/autostart/windows_start.dart).
$starter = 'build\kasseneck-connect-start.exe'
$bytes = [IO.File]::ReadAllBytes((Resolve-Path $out))
$pe = [BitConverter]::ToInt32($bytes, 0x3C)
if ([BitConverter]::ToUInt32($bytes, $pe) -ne 0x00004550) { throw 'Kein PE-Kopf gefunden.' }
$subsystem = $pe + 24 + 68
if ([BitConverter]::ToUInt16($bytes, $subsystem) -ne 3) { throw 'Unerwartetes Subsystem im PE-Kopf.' }
$bytes[$subsystem] = 2
[IO.File]::WriteAllBytes((Join-Path $root $starter), $bytes)
Write-Host "Fertig: $starter"

# Version aus der pubspec.yaml lesen — sie steht auch im Installer.
$version = (Select-String -Path 'pubspec.yaml' -Pattern '^version:\s*(.+)$').Matches[0].Groups[1].Value.Trim()

# Inno Setup ist optional: ohne ihn bleibt es bei der nackten Binary.
$iscc = @(
  "$env:ProgramFiles\Inno Setup 6\ISCC.exe",
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $iscc) {
  Write-Warning 'Inno Setup (ISCC.exe) nicht gefunden — der Installer wird nicht gebaut.'
  exit 0
}

# `ArchitecturesInstallIn64BitMode=x64` braucht mindestens Inno Setup 6.0.
# Manche ISCC.exe tragen keine Dateiversion (GitHub-Runner meldet 0.0.0.0) —
# dann entscheidet der Fundort ("Inno Setup 6"-Ordner), nicht die Zahl.
$isccVersion = (Get-Item $iscc).VersionInfo.FileVersion
Write-Host "Inno Setup gefunden: $iscc ($isccVersion)"
$parsed = $null
if ($isccVersion) { [void][version]::TryParse(($isccVersion -replace '[^0-9.].*$',''), [ref]$parsed) }
if ($parsed -and $parsed -ge [version]'1.0' -and $parsed -lt [version]'6.0') {
  throw "Inno Setup 6.0 oder neuer wird gebraucht, gefunden: $isccVersion"
}

& $iscc "/DAppVersion=$version" 'tool\installer\windows\KasseneckConnect.iss'
if ($LASTEXITCODE -ne 0) { throw "Inno Setup ist fehlgeschlagen." }

Write-Host "Fertig: build\KasseneckConnect-$version-windows-x64.exe"
