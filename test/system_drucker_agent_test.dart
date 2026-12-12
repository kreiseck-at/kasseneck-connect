import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/agent_klient.dart';
import 'support/fake_process_runner.dart';
import 'support/fake_spooler.dart';

const SpoolerDrucker _pos = SpoolerDrucker(
  name: 'POS-80C',
  anschluss: 'USB001',
  treiber: 'POS-80C',
  raw: RawEignung.ok,
);

const SpoolerDrucker _pdf = SpoolerDrucker(
  name: 'Microsoft Print to PDF',
  anschluss: 'PORTPROMPT:',
  treiber: 'Microsoft Print To PDF',
);

void main() {
  late Directory temp;
  late ConfigStore store;
  late Agent agent;
  late String token;
  late ReceivePort eingang;
  late List<String> aufrufe;

  Future<void> starten({
    String betriebssystem = 'windows',
    SpoolerSkript skript = const SpoolerSkript(
      drucker: <SpoolerDrucker>[_pos, _pdf],
    ),
    bool mitSpooler = true,
  }) async {
    agent = Agent(
      store: store,
      log: AgentLog(Directory(p.join(temp.path, 'logs'))),
      preferredPort: 0,
      openBrowser: false,
      environment: const <String, String>{},
      runProcess: FakeProcessRunner().runner,
      betriebssystem: betriebssystem,
      spooler: mitSpooler ? fakeFabrik(skript, melde: eingang.sendPort) : null,
    );
    await agent.start();
    token = await agent.context.pairing.issueToken();
  }

  setUp(() {
    temp = Directory.systemTemp.createTempSync('connect-system-');
    store = ConfigStore.forDirectory(temp);
    eingang = ReceivePort();
    aufrufe = <String>[];
    eingang.listen((m) => aufrufe.add('$m'));
  });

  tearDown(() async {
    await agent.stop();
    eingang.close();
    temp.deleteSync(recursive: true);
  });

  Future<AgentAntwort> anlegen(Object? rumpf) =>
      anAgent(agent.port, 'PUT', '/v1/printers', token: token, rumpf: rumpf);

  Future<List<Object?>> features() async =>
      (await anAgent(agent.port, 'GET', '/v1/status')).json['features']!
          as List<Object?>;

  group('Fähigkeit system_printers', () {
    test('unter Windows mit Spooler da, abschaltbar', () async {
      await starten();
      expect(await features(), contains('system_printers'));
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      expect(await features(), isNot(contains('system_printers')));
    });

    test('außerhalb von Windows nie – auch mit Spooler', () async {
      await starten(betriebssystem: 'linux');
      expect(await features(), isNot(contains('system_printers')));
      final liste = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(liste.status, 404);
      final angelegt = await anlegen(<String, Object?>{
        'name': 'Kasse',
        'kind': 'system',
        'queue': 'POS-80C',
      });
      expect(angelegt.code, errorBadRequest);
      expect(
        angelegt.json['error'],
        containsPair(
          'message',
          'Unbekannte Anbindung (kind): erlaubt sind tcp9100 und epos.',
        ),
      );
    });

    test('ohne vorgegebenen Spooler nie da, auch unter Windows und macOS: '
        'den echten gibt nur der Programmstart vor, kein Test fragt die '
        'echte Druckerwarteschlange', () async {
      for (final os in ['windows', 'macos']) {
        await starten(betriebssystem: os, mitSpooler: false);
        expect(
          await features(),
          isNot(contains('system_printers')),
          reason: os,
        );
        final diagnose = await anAgent(
          agent.port,
          'GET',
          '/v1/diagnosis',
          token: token,
        );
        expect(diagnose.ok, isTrue, reason: diagnose.text);
        expect(diagnose.json, isNot(contains('systemPrinters')), reason: os);
        await agent.stop();
      }
      // Für tearDown ein laufender Agent.
      await starten(mitSpooler: false);
      expect(PrinterRegistry(store: store).spooler, isNull);
    });

    test('unter macOS mit Spooler da, abschaltbar', () async {
      await starten(betriebssystem: 'macos');
      expect(await features(), contains('system_printers'));
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      expect(await features(), isNot(contains('system_printers')));
    });
  });

  group('GET /v1/printers/system', () {
    test('ohne Token 401', () async {
      await starten();
      expect(
        (await anAgent(agent.port, 'GET', '/v1/printers/system')).status,
        401,
      );
    });

    test('Liste ohne PDF, mit configuredId nach dem Anlegen', () async {
      await starten();
      final vorher = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(vorher.status, 200);
      final drucker = (vorher.json['printers']! as List)
          .cast<Map<String, Object?>>();
      expect(drucker.map((d) => d['queue']), <String>['POS-80C']);
      expect(drucker.single['likelyReceipt'], isTrue);
      expect(drucker.single['configuredId'], isNull);

      final angelegt = await anlegen(<String, Object?>{
        'name': 'Kasse vorne',
        'kind': 'system',
        'queue': 'POS-80C',
      });
      final id =
          (angelegt.json['printer']! as Map<String, Object?>)['id']! as String;
      final nachher = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(
        ((nachher.json['printers']! as List).single
            as Map<String, Object?>)['configuredId'],
        id,
      );
    });

    test('abgeschaltet: 404 wie ein unbekannter Pfad', () async {
      await starten();
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      final antwort = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(antwort.status, 404);
      expect(antwort.code, 'not_found');
    });

    test('leere Liste ist eine gültige Antwort', () async {
      await starten(skript: const SpoolerSkript());
      final antwort = await anAgent(
        agent.port,
        'GET',
        '/v1/printers/system',
        token: token,
      );
      expect(antwort.status, 200);
      expect(antwort.json['printers'], isEmpty);
    });
  });

  group('PUT /v1/printers mit kind system', () {
    test('legt an: Warteschlange statt Adresse, keine Kennung', () async {
      await starten();
      final antwort = await anlegen(<String, Object?>{
        'name': 'Kasse vorne',
        'kind': 'system',
        'queue': '  POS-80C ',
        'host': '192.168.0.50',
        'port': 9100,
      });
      expect(antwort.status, 200, reason: antwort.text);
      final drucker = antwort.json['printer']! as Map<String, Object?>;
      expect(drucker['kind'], 'system');
      expect(drucker['queue'], 'POS-80C');
      expect(drucker['host'], '');
      expect(drucker['port'], 0);
      final gespeichert = (await store.load()).printers.single;
      expect(gespeichert.kind, PrinterKind.system);
      expect(gespeichert.hatKennung, isFalse);
    });

    test(
      'dieselbe Warteschlange (Groß/Klein egal) bleibt ein Drucker',
      () async {
        await starten();
        final a = await anlegen(<String, Object?>{
          'name': 'Kasse',
          'kind': 'system',
          'queue': 'POS-80C',
        });
        final b = await anlegen(<String, Object?>{
          'name': 'Kasse neu',
          'kind': 'system',
          'queue': 'pos-80c',
        });
        expect(
          (b.json['printer']! as Map<String, Object?>)['id'],
          (a.json['printer']! as Map<String, Object?>)['id'],
        );
        expect((await store.load()).printers, hasLength(1));
      },
    );

    for (final falsch in <Object?>[
      null,
      '',
      '   ',
      'POS\n80C',
      'POS\u007f',
      42,
    ]) {
      test(
        'ungültige Warteschlange ${jsonEncode(falsch)}: bad_request',
        () async {
          await starten();
          final antwort = await anlegen(<String, Object?>{
            'name': 'Kasse',
            'kind': 'system',
            'queue': falsch,
          });
          expect(antwort.code, errorBadRequest);
        },
      );
    }

    test(
      'Warteschlange über 256 Zeichen: bad_request, genau 256 geht',
      () async {
        await starten();
        expect(
          (await anlegen(<String, Object?>{
            'kind': 'system',
            'queue': 'A' * 257,
          })).code,
          errorBadRequest,
        );
        expect(
          (await anlegen(<String, Object?>{
            'kind': 'system',
            'queue': 'A' * 256,
          })).ok,
          isTrue,
        );
      },
    );

    test('abgeschaltet: unbekannte Anbindung wie bis 1.5.0', () async {
      await starten();
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      final antwort = await anlegen(<String, Object?>{
        'kind': 'system',
        'queue': 'POS-80C',
      });
      expect(antwort.code, errorBadRequest);
    });
  });

  group('Drucken über den Agenten', () {
    Future<String> systemDrucker() async {
      final antwort = await anlegen(<String, Object?>{
        'name': 'Kasse vorne',
        'kind': 'system',
        'queue': 'POS-80C',
      });
      return (antwort.json['printer']! as Map<String, Object?>)['id']!
          as String;
    }

    Future<AgentAntwort> drucke(String id, String jobId) => anAgent(
      agent.port,
      'POST',
      '/v1/print',
      token: token,
      rumpf: <String, Object?>{
        'printerId': id,
        'jobId': jobId,
        'bytes': base64Encode(utf8.encode('Bäckerei Kornblum\n')),
      },
    );

    test('Bon geht über die Warteschlange (echter Isolate)', () async {
      await starten();
      final id = await systemDrucker();
      final antwort = await drucke(id, 'bon-1');
      expect(antwort.ok, isTrue, reason: antwort.text);
      expect(aufrufe, contains('sende Kasseneck Bon'));
      // Kein DLE EOT, keine Suche: nichts als Spooler-Aufrufe.
    });

    test('abgeschaltet: printer_offline mit dem Satz zum Not-Aus', () async {
      await starten();
      final id = await systemDrucker();
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      final antwort = await drucke(id, 'bon-2');
      expect(antwort.code, 'printer_offline');
      expect(
        antwort.json['error'],
        containsPair('message', systemDruckerAbgeschaltetMessage),
      );
      expect(aufrufe, isNot(contains('sende Kasseneck Bon')));
    });

    test('unter macOS: die Sätze des Mac (echter Isolate)', () async {
      await starten(
        betriebssystem: 'macos',
        skript: const SpoolerSkript(status: printerStatusPaused),
      );
      final id = await systemDrucker();
      final antwort = await drucke(id, 'bon-4');
      expect(antwort.code, 'printer_offline');
      expect(
        antwort.json['error'],
        containsPair('message', SystemTexte.macos.angehalten),
      );
      expect(aufrufe, isNot(contains('sende Kasseneck Bon')));
    });

    test('am Mac gemeldetes offline (offline-report): die Liste sagt offline, '
        'gedruckt wird trotzdem – ein Druck hebt die Meldung auf', () async {
      await starten(
        betriebssystem: 'macos',
        skript: const SpoolerSkript(offlineGemeldet: true),
      );
      final id = await systemDrucker();
      final liste = await anAgent(
        agent.port,
        'GET',
        '/v1/printers',
        token: token,
      );
      final eintrag = (liste.json['printers']! as List<Object?>)
          .cast<Map<String, Object?>>()
          .singleWhere((d) => d['id'] == id);
      expect(eintrag['state'], 'offline');
      final antwort = await drucke(id, 'bon-5');
      expect(antwort.ok, isTrue, reason: antwort.text);
      expect(aufrufe, contains('sende Kasseneck Bon'));
    });

    test('Drucker in Windows offline: kein Byte, wiederholbar', () async {
      await starten(skript: const SpoolerSkript(status: printerStatusOffline));
      final id = await systemDrucker();
      final antwort = await drucke(id, 'bon-3');
      expect(antwort.code, 'printer_offline');
      expect(antwort.detail?['mayHavePrinted'], isNot(true));
      expect(aufrufe, isNot(contains('sende Kasseneck Bon')));
    });
  });

  group('Diagnose', () {
    test('nennt die Warteschlange und die Drucker am PC', () async {
      await starten();
      await anlegen(<String, Object?>{
        'name': 'Kasse vorne',
        'kind': 'system',
        'queue': 'POS-80C',
      });
      final antwort = await anAgent(
        agent.port,
        'GET',
        '/v1/diagnosis',
        token: token,
      );
      expect(antwort.status, 200);
      final text = antwort.text;
      expect(text, contains('"queue":"POS-80C"'));
      final d = antwort.json;
      final liste = (d['systemPrinters']! as List).cast<Map<String, Object?>>();
      expect(liste.single['queue'], 'POS-80C');
      expect(liste.single['port'], 'USB001');
      expect(liste.single['raw'], 'ok');
      expect(liste.single['jobs'], 0);
      expect(liste.single['configuredId'], isNotNull);
    });

    test('ohne Systemdrucker kein Feld', () async {
      await starten(betriebssystem: 'linux');
      final antwort = await anAgent(
        agent.port,
        'GET',
        '/v1/diagnosis',
        token: token,
      );
      expect(antwort.text, isNot(contains('systemPrinters')));
    });
  });
}
