; Inno-Setup-Skript für Kasseneck Connect (Windows).
;
;   ISCC.exe /DAppVersion=1.0.0 tool\installer\windows\KasseneckConnect.iss
;   -> build\KasseneckConnect-<version>-windows-x64.exe
;
; Installiert ohne Administratorrechte nach %LocalAppData%\KasseneckConnect,
; trägt danach den Autostart beim angemeldeten Benutzer ein und startet den
; Agenten ohne Fenster. Klappt das nicht, sagt es der Assistent. Das Paket ist **unsigniert** (v1.0) — SmartScreen meldet sich beim
; ersten Start; die Anleitung dazu steht in der README.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

#define AppName "Kasseneck Connect"
#define AppExe "kasseneck-connect.exe"
#define StartExe "kasseneck-connect-start.exe"
#define TaskName "Kasseneck Connect"
#define AppPublisher "Kreiseck – Software Solutions"

[Setup]
AppId={{9C6E5F1A-2B4D-4F0E-9C21-7E5A3D8B14C7}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL=https://kasseneck.at
DefaultDirName={localappdata}\KasseneckConnect
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
; Ohne Administratorrechte: der Agent gehört zur angemeldeten Kassenkraft.
PrivilegesRequired=lowest
; `x64` statt `x64compatible`: das versteht auch Inno Setup 6.0. Neuere
; Fassungen halten es für veraltet, bauen damit aber weiterhin.
ArchitecturesInstallIn64BitMode=x64
OutputDir=..\..\..\build
; Der Name muss zur Regel in tool/_common.sh passen — er wird beim Release zu
; KasseneckConnect-windows-x64.exe unter connect/latest/.
OutputBaseFilename=KasseneckConnect-{#AppVersion}-windows-x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName={#AppName}
UninstallDisplayIcon={app}\{#AppExe}

[Languages]
Name: "german"; MessagesFile: "compiler:Languages\German.isl"

[Messages]
german.FinishedLabel=Kasseneck Connect läuft jetzt im Hintergrund und startet mit Windows. Weiter geht es in der Kasse unter Einstellungen, Drucker.

[Files]
Source: "..\..\..\build\kasseneck-connect-windows-x64.exe"; DestDir: "{app}"; DestName: "{#AppExe}"; Flags: ignoreversion
Source: "..\..\..\build\kasseneck-connect-start.exe"; DestDir: "{app}"; DestName: "{#StartExe}"; Flags: ignoreversion

[Icons]
; Über cmd /k: sonst ginge das Fenster zu, bevor man es lesen kann.
Name: "{group}\{#AppName} — Kopplungscode"; Filename: "{cmd}"; Parameters: "/k """"{app}\{#AppExe}"" pair"""; IconFilename: "{app}\{#AppExe}"
Name: "{group}\{#AppName} — Diagnose"; Filename: "{cmd}"; Parameters: "/k """"{app}\{#AppExe}"" doctor"""; IconFilename: "{app}\{#AppExe}"

[UninstallRun]
; Vor dem Löschen der Dateien: Autostart entfernen und Agenten anhalten.
Filename: "{app}\{#AppExe}"; Parameters: "uninstall-autostart"; RunOnceId: "UninstallAutostart"; Flags: runhidden waituntilterminated

[Code]
function AlteAufgabeDa: Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{sys}\schtasks.exe'), '/Query /TN "{#TaskName}"', '',
    SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

// Wer 1.6.0 oder älter „Als Administrator“ installiert hat, hat noch eine
// Aufgabe in der Aufgabenplanung, die nur ein Administrator löschen darf. Sie
// würde Connect weiter mit schwarzem Fenster starten. Windows fragt dafür
// einmal; wer ablehnt, behält das Fenster, Connect läuft trotzdem.
procedure EntferneAlteAufgabe;
var
  ResultCode: Integer;
begin
  if (not WizardSilent) and AlteAufgabeDa then
    ShellExec('runas', ExpandConstant('{sys}\schtasks.exe'), '/Delete /F /TN "{#TaskName}"', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

// Beim Update läuft der alte Agent noch und hält seine eigene .exe offen —
// [Files] käme dann an der gesperrten Datei nicht vorbei. `PrepareToInstall`
// ist der einzige Haken, der **vor** dem Kopieren greift: er nimmt den
// Autostart-Eintrag heraus und hält den laufenden Agenten an.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ExistingExe: String;
  ResultCode: Integer;
begin
  Result := '';
  NeedsRestart := False;
  ExistingExe := ExpandConstant('{app}\{#AppExe}');

  if FileExists(ExistingExe) then
  begin
    // Erst hart beenden: `uninstall-autostart` nimmt die Aufgabe aus der
    // Aufgabenplanung und hält den von ihr gestarteten Agenten an — einen von
    // Hand gestarteten oder einen hängenden Prozess erwischt es nicht, und
    // genau der hält weiter seine .exe gesperrt. taskkill räumt beide ab.
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/IM {#AppExe} /F', '', SW_HIDE,
      ewWaitUntilTerminated, ResultCode);
    Exec(ExistingExe, 'uninstall-autostart', '', SW_HIDE,
      ewWaitUntilTerminated, ResultCode);
    EntferneAlteAufgabe;
    // Fehlschläge beider Aufrufe sind erwartbar (kein Prozess, keine Aufgabe)
    // und dürfen das Update nicht aufhalten: schlimmstenfalls meldet [Files]
    // gleich darauf eine gesperrte Datei, und der Assistent bietet seinen
    // eigenen Ausweg an.
  end;
end;

// Autostart eintragen und Agenten starten. `install-autostart` endet erst mit
// 0, wenn der Agent antwortet. Bis 1.6.0 sah der Assistent nicht nach: Connect
// lief nicht, und niemand erfuhr es.
procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
begin
  if CurStep <> ssPostInstall then
    Exit;
  WizardForm.StatusLabel.Caption := 'Connect wird gestartet …';
  if (not Exec(ExpandConstant('{app}\{#AppExe}'), 'install-autostart', '', SW_HIDE,
      ewWaitUntilTerminated, ResultCode)) or (ResultCode <> 0) then
  begin
    Log('install-autostart: Code ' + IntToStr(ResultCode));
    SuppressibleMsgBox('Kasseneck Connect ist installiert, konnte aber nicht starten.' + #13#10 + #13#10 +
      'Bitte den PC neu starten. Findet die Kasse Connect danach nicht, ein Foto dieser Meldung an Kasseneck schicken.',
      mbError, MB_OK, IDOK);
  end;
end;
