# Installiert Connect wie beim Kunden: als gewöhnlicher Benutzer ohne
# Administratorrechte. Läuft nur in der CI (legt ein Benutzerkonto an).
#
#   powershell -File tool\ci\windows_installer_test.ps1 -Installer build\KasseneckConnect-….exe
#
# Geprüft wird, was beim ersten Kunden gefehlt hat: nach dem Installer läuft
# der Agent, er startet bei der nächsten Anmeldung wieder, und ein zweiter
# Start stört den ersten nicht.
param([Parameter(Mandatory = $true)][string]$Installer)

$ErrorActionPreference = 'Stop'
$fehler = New-Object System.Collections.Generic.List[string]
function Pruefe([string]$was, [bool]$ok, [string]$mehr = '') {
  if ($ok) { Write-Host "  ok      $was" }
  else { Write-Host "  FEHLER  $was  $mehr"; $fehler.Add($was) }
}

# --- Benutzer ohne Administratorrechte ---------------------------------------
$name = 'kassentest'
$kennwort = 'K!' + [guid]::NewGuid().ToString('N').Substring(0, 20)
$sicher = ConvertTo-SecureString $kennwort -AsPlainText -Force
Remove-LocalUser -Name $name -ErrorAction SilentlyContinue
New-LocalUser -Name $name -Password $sicher -PasswordNeverExpires | Out-Null
$benutzerGruppe = Get-LocalGroup -SID 'S-1-5-32-545'
Add-LocalGroupMember -Group $benutzerGruppe -Member $name -ErrorAction SilentlyContinue
$anmeldung = New-Object System.Management.Automation.PSCredential("$env:COMPUTERNAME\$name", $sicher)

$ordner = 'C:\kassentest'
New-Item -ItemType Directory -Force -Path $ordner | Out-Null
icacls $ordner /grant "${name}:(OI)(CI)F" | Out-Null
Copy-Item $Installer "$ordner\installer.exe" -Force

# Führt einen Befehl als dieser Benutzer aus; liefert Code und Ausgabe.
$zaehler = 0
function Als-Benutzer([string]$befehl, [int]$sekunden = 120) {
  $script:zaehler++
  $cmd = "$ordner\schritt$($script:zaehler).cmd"
  $aus = "$ordner\schritt$($script:zaehler).txt"
  Set-Content -Path $cmd -Encoding ascii -Value "@echo off`r`n$befehl > `"$aus`" 2>&1`r`nexit /b %errorlevel%"
  $p = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList "/c `"$cmd`"" `
    -Credential $anmeldung -LoadUserProfile -WorkingDirectory $ordner -WindowStyle Hidden -PassThru
  $null = $p.Handle
  if (-not $p.WaitForExit($sekunden * 1000)) { $p.Kill(); return @{ Code = -999; Text = "Zeit um ($sekunden s)" } }
  $text = if (Test-Path $aus) { (Get-Content $aus -Raw) } else { '' }
  return @{ Code = $p.ExitCode; Text = "$text".Trim() }
}

# Ports, auf denen ein Connect antwortet.
function Agenten {
  $da = @()
  foreach ($port in 27182..27189) {
    try {
      $s = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/status" -TimeoutSec 2
      if ($s) { $da += $port }
    } catch { }
  }
  return , $da
}
function Warte-Auf-Agent([int]$sekunden = 30) {
  $ende = (Get-Date).AddSeconds($sekunden)
  do { $a = Agenten; if ($a.Count -gt 0) { return , $a }; Start-Sleep -Milliseconds 500 } while ((Get-Date) -lt $ende)
  return , @()
}
function Beende-Agenten { Get-Process -Name 'kasseneck-connect*' -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep 1 }

Write-Host '== Vorbedingung'
$wer = Als-Benutzer 'whoami /groups'
Pruefe 'der Benutzer hat keine Administratorrechte' (($wer.Code -eq 0) -and ($wer.Text -notmatch 'S-1-5-32-544')) $wer.Text

Write-Host '== Was die Aufgabenplanung diesem Benutzer erlaubt (nur Auskunft)'
$aufgabe = Als-Benutzer 'schtasks /Create /F /SC ONLOGON /TN KassentestProbe /TR notepad.exe /RL LIMITED'
Write-Host "  schtasks /SC ONLOGON: Code $($aufgabe.Code)  $($aufgabe.Text)"

Write-Host '== Installieren'
$inst = Als-Benutzer "start /wait `"`" `"$ordner\installer.exe`" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=`"$ordner\installer.log`"" 300
Pruefe 'der Installer endet ohne Fehler' ($inst.Code -eq 0) "Code $($inst.Code) $($inst.Text)"
$app = "C:\Users\$name\AppData\Local\KasseneckConnect"
Pruefe 'die Dateien liegen beim Benutzer' (Test-Path "$app\kasseneck-connect.exe") $app

$a = Warte-Auf-Agent
Pruefe 'nach dem Installer läuft genau ein Agent' ($a.Count -eq 1) "Ports: $($a -join ', ')"

Write-Host '== Autostart'
$doctor = Als-Benutzer "`"$app\kasseneck-connect.exe`" doctor"
Pruefe 'doctor meldet den Autostart als eingerichtet' ($doctor.Text -match '(?s)Autostart\s+eingerichtet') $doctor.Text

Write-Host '== Nächste Anmeldung (der eingetragene Befehl noch einmal)'
Beende-Agenten
$eintrag = Als-Benutzer 'reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" /v "Kasseneck Connect"'
$befehl = if ($eintrag.Text -match 'REG_SZ\s+(.+)$') { $Matches[1].Trim() } else { $null }
Pruefe 'der Eintrag steht beim Benutzer (Run)' ($null -ne $befehl) $eintrag.Text
if ($befehl) {
  $null = Als-Benutzer $befehl 30
  $a = Warte-Auf-Agent
  Pruefe 'der eingetragene Befehl startet den Agenten' ($a.Count -eq 1) "Ports: $($a -join ', ')"
  $vorher = @(Get-Process -Name 'kasseneck-connect' -ErrorAction SilentlyContinue).Count
  $null = Als-Benutzer $befehl 30
  Start-Sleep 5
  $a = Agenten
  $nachher = @(Get-Process -Name 'kasseneck-connect' -ErrorAction SilentlyContinue).Count
  Pruefe 'ein zweiter Start ergibt keinen zweiten Agenten' (($a.Count -eq 1) -and ($nachher -eq $vorher)) "Ports: $($a -join ', '), Prozesse $vorher -> $nachher"
}

Write-Host '== Update, dazu die Aufgabe einer älteren Fassung (als Administrator angelegt)'
schtasks /Create /F /SC ONLOGON /TN 'Kasseneck Connect' /TR "`"$app\kasseneck-connect.exe`" run" /RL LIMITED | Out-Null
$inst = Als-Benutzer "start /wait `"`" `"$ordner\installer.exe`" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /LOG=`"$ordner\update.log`"" 300
$a = Warte-Auf-Agent
Pruefe 'nach dem Update läuft genau ein Agent' (($inst.Code -eq 0) -and ($a.Count -eq 1)) "Code $($inst.Code), Ports: $($a -join ', ')"

# Startet an diesem PC auch noch die alte Aufgabe, bleibt es bei einem Agenten.
$zweiter = Als-Benutzer "`"$app\kasseneck-connect.exe`" run" 30
Pruefe 'der Start über die alte Aufgabe endet von selbst' (($zweiter.Code -eq 0) -and ((Agenten).Count -eq 1)) "Code $($zweiter.Code) $($zweiter.Text)"
schtasks /Delete /F /TN 'Kasseneck Connect' | Out-Null

Copy-Item $app "$ordner\fenster" -Recurse -Force

Write-Host '== Deinstallieren'
$null = Als-Benutzer "start /wait `"`" `"$app\unins000.exe`" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART" 120
Start-Sleep 3
Pruefe 'danach läuft kein Agent' ((Agenten).Count -eq 0)
$eintrag = Als-Benutzer 'reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Run" /v "Kasseneck Connect"'
Pruefe 'der Autostart-Eintrag ist weg' ($eintrag.Code -ne 0) $eintrag.Text

Write-Host '== Schwarzes Fenster'
Add-Type -TypeDefinition @'
using System; using System.Text; using System.Runtime.InteropServices;
public static class Fenster {
  delegate bool Rueckruf(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(Rueckruf r, IntPtr l);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  public static int Konsolen() {
    int zahl = 0;
    EnumWindows((h, l) => {
      var name = new StringBuilder(256); GetClassName(h, name, 256);
      var k = name.ToString();
      if (IsWindowVisible(h) && (k == "ConsoleWindowClass" || k == "CASCADIA_HOSTING_WINDOW_CLASS")) zahl++;
      return true;
    }, IntPtr.Zero);
    return zahl;
  }
}
'@
Beende-Agenten
$vorher = [Fenster]::Konsolen()
Start-Process "$ordner\fenster\kasseneck-connect-start.exe" -ArgumentList 'start'
$a = Warte-Auf-Agent
Start-Sleep 2
$mitStarter = [Fenster]::Konsolen() - $vorher
Pruefe 'über den Starter läuft der Agent ohne sichtbares Fenster' (($a.Count -eq 1) -and ($mitStarter -eq 0)) "Fenster: $mitStarter, Ports: $($a -join ', ')"
Beende-Agenten
# Gegenprobe: direkt gestartet (so machte es die Aufgabe) erscheint eines.
$vorher = [Fenster]::Konsolen()
Start-Process "$ordner\fenster\kasseneck-connect.exe" -ArgumentList 'run'
$a = Warte-Auf-Agent
Start-Sleep 2
$direkt = [Fenster]::Konsolen() - $vorher
Pruefe 'Gegenprobe: direkt gestartet wird ein Fenster gesehen' (($a.Count -eq 1) -and ($direkt -ge 1)) "Fenster: $direkt, Ports: $($a -join ', ')"
Beende-Agenten

Write-Host ''
if ($fehler.Count -gt 0) {
  foreach ($log in 'installer.log', 'update.log') {
    if (Test-Path "$ordner\$log") { Write-Host "--- $log"; Get-Content "$ordner\$log" -Tail 40 }
  }
  Get-ChildItem "$app\logs" -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "--- $($_.Name)"; Get-Content $_.FullName -Tail 30 }
  Write-Host "$($fehler.Count) Prüfung(en) gescheitert."
}
Beende-Agenten
Remove-LocalUser -Name $name -ErrorAction SilentlyContinue
if ($fehler.Count -gt 0) { exit 1 }
Write-Host 'Alles in Ordnung.'
