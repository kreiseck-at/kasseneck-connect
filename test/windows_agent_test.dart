@TestOn('windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/agent_klient.dart';
import 'support/fake_process_runner.dart';

/// Der ganze Weg der Kasse unter Windows, gegen den echten Spooler: Liste der
/// Drucker am PC, anlegen, drucken über `POST /v1/print`. Dieselbe
/// Einrichtung wie `windows_spooler_test.dart` (CI-Job „Windows-Spooler“,
/// „Generic / Text Only“ an einem Datei-Anschluss); ohne sie übersprungen.
/// Läuft in der CI in einem eigenen Schritt, nie gleichzeitig mit den anderen
/// Tests an derselben Warteschlange.
final String? _drucker = Platform.environment['KASSENECK_SPOOLER_DRUCKER'];
final String? _datei = Platform.environment['KASSENECK_SPOOLER_DATEI'];

bool _endetMit(List<int> text, List<int> ende) {
  if (text.length < ende.length) return false;
  final start = text.length - ende.length;
  for (var i = 0; i < ende.length; i++) {
    if (text[start + i] != ende[i]) return false;
  }
  return true;
}

void main() {
  final ohne = _drucker == null || _datei == null
      ? 'Testdrucker nicht eingerichtet (KASSENECK_SPOOLER_DRUCKER/-DATEI)'
      : null;

  late Directory temp;
  late Agent agent;
  late String token;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('connect-windows-agent-');
    agent = Agent(
      store: ConfigStore.forDirectory(temp),
      log: AgentLog(Directory(p.join(temp.path, 'logs'))),
      preferredPort: 0,
      openBrowser: false,
      environment: const <String, String>{},
      runProcess: FakeProcessRunner().runner,
      betriebssystem: 'windows',
      spooler: windowsSpooler,
    );
    await agent.start();
    token = await agent.context.pairing.issueToken();
  });

  tearDown(() async {
    await agent.stop();
    temp.deleteSync(recursive: true);
  });

  test(
    'Liste, anlegen, Bon drucken: die Bytes kommen unverändert an',
    () async {
      final status = await anAgent(agent.port, 'GET', '/v1/status');
      expect(status.json['features'], contains('system_printers'));

      final liste = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(liste.ok, isTrue, reason: liste.text);
      final drucker = (liste.json['printers']! as List)
          .cast<Map<String, Object?>>()
          .firstWhere((d) => d['queue'] == _drucker);
      expect(drucker['raw'], 'ok');

      final angelegt = await anAgent(
        agent.port,
        'PUT',
        '/v1/printers',
        token: token,
        rumpf: <String, Object?>{
          'name': 'Kasse vorne',
          'kind': 'system',
          'queue': _drucker,
        },
      );
      expect(angelegt.ok, isTrue, reason: angelegt.text);
      final id =
          (angelegt.json['printer']! as Map<String, Object?>)['id']! as String;

      // Eindeutig je Lauf: ein Rest aus einem früheren Test zählt nicht.
      final bon = Uint8List.fromList(<int>[
        ...utf8.encode(
          'Bäckerei Kornblum\nBon ${DateTime.now().microsecondsSinceEpoch}\n',
        ),
        0x1b, 0x70, 0x00, 0x19, 0xfa, // Lade: ESC p
        0x1d, 0x56, 0x42, 0x00, // Schnitt: GS V
      ]);
      final gedruckt = await anAgent(
        agent.port,
        'POST',
        '/v1/print',
        token: token,
        rumpf: <String, Object?>{
          'printerId': id,
          'jobId': 'bon-windows-1',
          'bytes': base64Encode(bon),
        },
      );
      expect(gedruckt.ok, isTrue, reason: gedruckt.text);

      final bis = DateTime.now().add(const Duration(seconds: 10));
      var inhalt = <int>[];
      while (DateTime.now().isBefore(bis)) {
        try {
          inhalt = await File(_datei!).readAsBytes();
          if (_endetMit(inhalt, bon)) break;
        } on FileSystemException {
          // Der Spooler schreibt noch.
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(_endetMit(inhalt, bon), isTrue, reason: 'Bon in der Datei');

      final stand = await anAgent(
        agent.port,
        'GET',
        '/v1/printers',
        token: token,
      );
      final eintrag = (stand.json['printers']! as List)
          .cast<Map<String, Object?>>()
          .firstWhere((d) => d['id'] == id);
      expect(eintrag['state'], 'online');
    },
    skip: ohne,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  // Agent und Registry haben keinen Spooler von selbst; den echten gibt allein
  // der Programmstart vor. Hier: unter Windows gibt `run` ihn auch vor.
  test(
    'run ohne Nahtstelle gibt dem Agenten den Spooler von Windows',
    () async {
      final ordner = Directory.systemTemp.createTempSync(
        'connect-windows-run-',
      );
      addTearDown(() => ordner.deleteSync(recursive: true));
      final out = StringBuffer();
      final ende = Completer<void>();
      final lauf = runCli(
        <String>['run'],
        out: out,
        err: StringBuffer(),
        paths: ConfigPaths(ordner),
        awaitShutdown: () => ende.future,
        preferredPort: 0,
        openBrowser: false,
        environment: const <String, String>{},
        runProcess: FakeProcessRunner().runner,
      );
      final adresse = RegExp(r'http://127\.0\.0\.1:(\d+)');
      await warteBis(
        () async => adresse.hasMatch('$out'),
        frist: const Duration(seconds: 20),
        grund: 'Adresse des Agenten',
      );
      final port = int.parse(adresse.firstMatch('$out')!.group(1)!);
      final status = await anAgent(port, 'GET', '/v1/status');
      expect(status.json['features'], contains('system_printers'));
      ende.complete();
      expect(await lauf, 0);
    },
  );
}
