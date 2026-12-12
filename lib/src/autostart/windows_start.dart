/// Startet den Agenten unter Windows ohne Fenster.
///
/// `kasseneck-connect.exe` ist ein Konsolenprogramm: direkt gestartet öffnet
/// Windows ein schwarzes Fenster, und wer es schließt, beendet Connect. Der
/// Autostart ruft darum `kasseneck-connect-start.exe start` – dieselbe
/// Binary, beim Bauen als Fensterprogramm gekennzeichnet (siehe
/// `tool/build_windows.ps1`), also selbst ohne Konsole. Sie legt den Agenten
/// mit `CREATE_NO_WINDOW` an und endet. Der Agent hat so eine unsichtbare
/// Konsole, die auch seine eigenen Hilfsaufrufe erben; nichts blitzt auf.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

/// Name des Agenten und des fensterlosen Starters im Programmordner.
const String windowsAgentExe = 'kasseneck-connect.exe';
const String windowsStarterExe = 'kasseneck-connect-start.exe';

// processthreadsapi.h / WinBase.h
const int _createNewProcessGroup = 0x00000200;
const int _createBreakawayFromJob = 0x01000000;
const int _createNoWindow = 0x08000000;
const int _startupInfoBytes = 104; // STARTUPINFOW, 64 Bit

/// Der Agent zu [eigene]: der Starter ruft seinen Nachbarn, der Agent selbst
/// (ohne Installer, nackte Binary) sich.
String agentNeben(String eigene) {
  final w = p.windows;
  return w.basename(eigene).toLowerCase() == windowsStarterExe
      ? w.join(w.dirname(eigene), windowsAgentExe)
      : eigene;
}

/// Startet `"<agent>" run` ohne Fenster und ohne Bindung an den Aufrufer.
/// Liefert die Prozesskennung; `null`, wenn Windows den Start ablehnt.
int? starteOhneFenster(String agent) {
  // Aus einem Job ausbrechen, damit der Agent nicht mit dem Installer endet;
  // erlaubt der Job das nicht, ohne.
  return _createProcess(agent, _createBreakawayFromJob) ??
      _createProcess(agent, 0);
}

int? _createProcess(String agent, int zusatz) => using((arena) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final create = kernel32
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Void>,
          Pointer<Void>,
          Int32,
          Uint32,
          Pointer<Void>,
          Pointer<Utf16>,
          Pointer<Uint8>,
          Pointer<Uint8>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Void>,
          Pointer<Void>,
          int,
          int,
          Pointer<Void>,
          Pointer<Utf16>,
          Pointer<Uint8>,
          Pointer<Uint8>,
        )
      >('CreateProcessW');
  final close = kernel32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  final start = arena<Uint8>(_startupInfoBytes);
  start.asTypedList(_startupInfoBytes).fillRange(0, _startupInfoBytes, 0);
  start.cast<Uint32>().value = _startupInfoBytes; // cb
  // PROCESS_INFORMATION: zwei Griffe, Prozess- und Thread-Kennung.
  final info = arena<Uint8>(24);
  info.asTypedList(24).fillRange(0, 24, 0);

  final ok = create(
    agent.toNativeUtf16(allocator: arena),
    '"$agent" run'.toNativeUtf16(allocator: arena),
    nullptr,
    nullptr,
    0, // keine Griffe vererben: sonst hielte der Agent die des Installers
    _createNoWindow | _createNewProcessGroup | zusatz,
    nullptr,
    p.windows.dirname(agent).toNativeUtf16(allocator: arena),
    start,
    info,
  );
  if (ok == 0) return null;
  close((info + 8).cast<IntPtr>().value);
  close(info.cast<IntPtr>().value);
  return (info + 16).cast<Uint32>().value;
});
