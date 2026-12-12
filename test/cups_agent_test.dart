@TestOn('mac-os')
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

/// Der ganze Weg der Kasse am Mac, gegen das echte CUPS: Liste der Drucker
/// am Mac, anlegen, drucken über `POST /v1/print`. Dieselbe Einrichtung wie
/// `cups_spooler_test.dart` (CI-Job „macOS-CUPS“); ohne sie übersprungen.
final String? _drucker = Platform.environment['KASSENECK_CUPS_DRUCKER'];
final int? _port = int.tryParse(
  Platform.environment['KASSENECK_CUPS_PORT'] ?? '',
);

void main() {
  final ohne = _drucker == null || _port == null
      ? 'nicht eingerichtet (KASSENECK_CUPS_DRUCKER/-PORT)'
      : null;

  late Directory temp;
  late Agent agent;
  late String token;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('connect-cups-agent-');
    agent = Agent(
      store: ConfigStore.forDirectory(temp),
      log: AgentLog(Directory(p.join(temp.path, 'logs'))),
      preferredPort: 0,
      openBrowser: false,
      environment: const <String, String>{},
      runProcess: FakeProcessRunner().runner,
      betriebssystem: 'macos',
      spooler: cupsSpooler,
    );
    await agent.start();
    token = await agent.context.pairing.issueToken();
  });

  tearDown(() async {
    await agent.stop();
    temp.deleteSync(recursive: true);
  });

  test(
    'Liste, anlegen, Bon drucken: die Bytes kommen genau einmal an',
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
      expect(drucker['port'], 'socket');
      expect(drucker['raw'], 'ok');
      expect(liste.text, isNot(contains('://')), reason: 'nie eine Adresse');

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

      final empfang = <List<int>>[];
      final server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        _port!,
      );
      addTearDown(server.close);
      server.listen((s) {
        final puffer = BytesBuilder();
        s.listen(
          puffer.add,
          onDone: () {
            empfang.add(puffer.takeBytes());
            s.destroy();
          },
        );
      });

      final bon = utf8.encode('Bäckerei Kornblum\nBon 1\n');
      final gedruckt = await anAgent(
        agent.port,
        'POST',
        '/v1/print',
        token: token,
        rumpf: <String, Object?>{
          'printerId': id,
          'jobId': 'bon-mac-1',
          'bytes': base64Encode(bon),
        },
      );
      expect(gedruckt.ok, isTrue, reason: gedruckt.text);
      final bis = DateTime.now().add(const Duration(seconds: 10));
      while (empfang.isEmpty && DateTime.now().isBefore(bis)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(empfang, [bon]);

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

  // Agent und Registry haben keinen Spooler von selbst (Tests fragen nie die
  // echte Warteschlange); den echten gibt allein der Programmstart vor. Dieser
  // Test hält fest, dass `run` ihn am Mac auch wirklich vorgibt. Er fragt
  // CUPS nicht ab: die Fähigkeit hängt nur am vorhandenen Spooler.
  test('run ohne Nahtstelle gibt dem Agenten den Spooler des Mac', () async {
    final ordner = Directory.systemTemp.createTempSync('connect-cups-run-');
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
  });
}
