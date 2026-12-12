import 'dart:io';

import 'package:path/path.dart' as p;

import '../process_runner.dart';
import 'autostart.dart';
import 'windows_start.dart';

/// Schlüssel der Programme, die Windows bei der Anmeldung dieses Benutzers
/// startet. Er gehört dem Benutzer; Schreiben braucht keine
/// Administratorrechte.
const String windowsRunKey =
    r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';

/// Der Befehl im Run-Schlüssel. [starter] in Anführungszeichen: im
/// Benutzerordner kann ein Leerzeichen stehen.
String windowsStartbefehl(String starter) => '"$starter" start';

/// Argumente für `reg add` (`/f` überschreibt einen vorhandenen Eintrag).
List<String> regAddArguments(String starter) => <String>[
  'add',
  windowsRunKey,
  '/v',
  autostartTaskName,
  '/t',
  'REG_SZ',
  '/d',
  windowsStartbefehl(starter),
  '/f',
];

/// Argumente für `reg query` (Zustandsabfrage).
List<String> regQueryArguments() => <String>[
  'query',
  windowsRunKey,
  '/v',
  autostartTaskName,
];

/// Argumente für `reg delete`.
List<String> regDeleteArguments() => <String>[
  'delete',
  windowsRunKey,
  '/v',
  autostartTaskName,
  '/f',
];

/// Argumente für `schtasks /Delete` (Aufgabe bis 1.6.0).
List<String> schtasksDeleteArguments() => <String>[
  '/Delete',
  '/F',
  '/TN',
  autostartTaskName,
];

/// Argumente für `schtasks /Query` (Aufgabe bis 1.6.0).
List<String> schtasksQueryArguments() => <String>[
  '/Query',
  '/TN',
  autostartTaskName,
];

/// Argumente für `taskkill`: alle Agenten außer dem eigenen Prozess.
List<String> taskkillArguments(int eigenePid) => <String>[
  '/F',
  '/IM',
  windowsAgentExe,
  '/FI',
  'PID ne $eigenePid',
];

/// Autostart über den Run-Schlüssel des angemeldeten Benutzers.
///
/// Bis 1.6.0 war es eine Aufgabe „Bei Anmeldung“ (`schtasks /SC ONLOGON`).
/// Die darf nur ein Administrator anlegen: ohne diese Rechte startete Connect
/// nach der Installation nicht. Eine vorhandene Aufgabe wird entfernt, sonst
/// starteten beide.
///
/// Ein echter Dienst wäre robuster, bräuchte aber ebenfalls
/// Administratorrechte und hätte keine Benutzersitzung — der Agent gehört zur
/// angemeldeten Kassenkraft.
class WindowsAutostart implements Autostart {
  WindowsAutostart({
    required this.executable,
    required ProcessRunner runProcess,
    Future<bool> Function()? agentAntwortet,
    bool Function(String pfad)? dateiDa,
    int? eigenePid,
  }) : _runProcess = runProcess,
       _agentAntwortet = agentAntwortet,
       _dateiDa = dateiDa ?? ((pfad) => File(pfad).existsSync()),
       _pid = eigenePid ?? pid;

  final String executable;
  final ProcessRunner _runProcess;

  /// Wartet, bis der gestartete Agent antwortet; ohne Angabe ungeprüft.
  final Future<bool> Function()? _agentAntwortet;
  final bool Function(String pfad) _dateiDa;
  final int _pid;

  /// Der fensterlose Starter neben der Binary; fehlt er (nackte Binary ohne
  /// Installer), die Binary selbst.
  String get starter {
    final pfad = p.windows.join(
      p.windows.dirname(executable),
      windowsStarterExe,
    );
    return _dateiDa(pfad) ? pfad : executable;
  }

  @override
  String get target => 'Anmeldung bei Windows: $autostartTaskName';

  @override
  Future<bool> isInstalled() async {
    final eintrag = await _rufe('reg', regQueryArguments());
    return eintrag?.exitCode == 0 || await _alteAufgabeDa();
  }

  @override
  Future<AutostartResult> install() async {
    final eintrag = await _rufe('reg', regAddArguments(starter));
    if (eintrag == null) {
      return const AutostartResult.failure('reg ließ sich nicht starten.');
    }
    if (eintrag.exitCode != 0) {
      return AutostartResult.failure(
        'Der Autostart ließ sich nicht eintragen.',
        detail: _detailOf(eintrag),
      );
    }
    final aufgabeBleibt = !await _alteAufgabeWeg();

    // Ohne diesen Start liefe der Agent erst nach der nächsten Anmeldung.
    final gestartet = await _rufe(starter, const <String>['start']);
    if (gestartet == null || gestartet.exitCode != 0) {
      return AutostartResult.failure(
        'Connect ließ sich nicht starten.',
        detail: gestartet == null ? null : _detailOf(gestartet),
      );
    }
    final antwortet = _agentAntwortet;
    if (antwortet != null && !await antwortet()) {
      return const AutostartResult.failure(
        'Connect wurde gestartet, antwortet aber nicht.',
      );
    }
    return AutostartResult.success(
      aufgabeBleibt
          ? 'Autostart eingerichtet ($target). Die alte Aufgabe in der '
                'Aufgabenplanung ließ sich ohne Administratorrechte nicht '
                'entfernen.'
          : 'Autostart eingerichtet ($target).',
    );
  }

  @override
  Future<AutostartResult> uninstall() async {
    final aufgabeWeg = await _alteAufgabeWeg();
    var fehler = aufgabeWeg
        ? null
        : 'Die alte Aufgabe in der Aufgabenplanung ließ sich ohne '
              'Administratorrechte nicht entfernen.';
    if ((await _rufe('reg', regQueryArguments()))?.exitCode == 0) {
      final geloescht = await _rufe('reg', regDeleteArguments());
      if (geloescht == null || geloescht.exitCode != 0) {
        fehler = 'Der Autostart-Eintrag ließ sich nicht entfernen.';
      }
    }
    await _rufe('taskkill', taskkillArguments(_pid));
    return fehler == null
        ? const AutostartResult.success('Autostart entfernt.')
        : AutostartResult.failure(fehler);
  }

  Future<bool> _alteAufgabeDa() async =>
      (await _rufe('schtasks', schtasksQueryArguments()))?.exitCode == 0;

  /// Entfernt die Aufgabe bis 1.6.0. `true`, wenn danach keine mehr da ist.
  Future<bool> _alteAufgabeWeg() async {
    if (!await _alteAufgabeDa()) return true;
    await _rufe('schtasks', schtasksDeleteArguments());
    return !await _alteAufgabeDa();
  }

  Future<ProcessResult?> _rufe(String programm, List<String> arguments) async {
    try {
      return await _runProcess(programm, arguments);
    } on ProcessException {
      return null;
    }
  }

  static String? _detailOf(ProcessResult result) {
    final text = '${result.stderr}'.trim();
    return text.isEmpty ? null : text;
  }
}
