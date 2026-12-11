import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/druck_aufbau.dart' show beispielBon;
import 'support/fake_process_runner.dart';
import 'support/fake_spooler.dart';

const String _id = 'p_sys';

PrinterConfig _systemDrucker({String queue = 'POS-80C'}) => PrinterConfig(
  id: _id,
  name: 'Kasse vorne',
  kind: PrinterKind.system,
  host: '',
  port: 0,
  queue: queue,
);

void main() {
  late Directory temp;
  late ConfigStore store;
  late AgentLog log;
  late EventBus bus;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('connect-system-queue-');
    store = ConfigStore.forDirectory(temp);
    log = AgentLog(Directory(p.join(temp.path, 'logs')));
    bus = EventBus();
    await store.mutate(
      (c) => c.copyWith(printers: <PrinterConfig>[_systemDrucker()]),
    );
  });

  tearDown(() async {
    await bus.close();
    temp.deleteSync(recursive: true);
  });

  PrinterRegistry registryMit(SpoolerFabrik spooler, {Laeufer? lauf}) =>
      PrinterRegistry(
        store: store,
        log: log,
        events: bus,
        spooler: spooler,
        spoolerLauf: lauf ?? imSelbenIsolat,
      );

  int gesendet(FakeSpooler s) =>
      s.aufrufe.where((a) => a.startsWith('sende')).length;

  group('Warteschlange: kein zweiter Versuch', () {
    test(
      'Fehler ohne Druck: genau ein Versuch, die Kasse darf nachdrucken',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(verlauf: <int?>[jobStatusError]),
        );
        final queue = PrintQueue(registry: registryMit(() => s), events: bus);
        final ergebnis = await queue.enqueue(_id, 'bon-1', beispielBon);
        expect(ergebnis.ok, isFalse);
        expect(ergebnis.code, errorPrinterOffline);
        expect(ergebnis.mayHavePrinted, isFalse);
        expect(gesendet(s), 1);
      },
    );

    test('Zustand eben abgefragt, Druck scheitert offline: keine '
        'Freigabe-Schleife, genau ein Versuch', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusOffline]),
      );
      final registry = registryMit(() => s);
      registry.lagen.von(_id).abgefragt();
      final queue = PrintQueue(registry: registry, events: bus);
      final ergebnis = await queue.enqueue(_id, 'bon-2', beispielBon);
      expect(ergebnis.code, errorPrinterOffline);
      expect(ergebnis.mayHavePrinted, isFalse);
      expect(gesendet(s), 1);
    });

    test('vielleicht gedruckt: kein zweiter Versuch, mayHavePrinted', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusPrinting, jobStatusError]),
      );
      final queue = PrintQueue(registry: registryMit(() => s), events: bus);
      final ergebnis = await queue.enqueue(_id, 'bon-3', beispielBon);
      expect(ergebnis.mayHavePrinted, isTrue);
      expect(gesendet(s), 1);
    });

    test('derselbe Auftrag ein zweites Mal: nicht erneut gedruckt', () async {
      final s = FakeSpooler(const SpoolerSkript());
      final queue = PrintQueue(registry: registryMit(() => s), events: bus);
      expect((await queue.enqueue(_id, 'bon-4', beispielBon)).ok, isTrue);
      expect((await queue.enqueue(_id, 'bon-4', beispielBon)).ok, isTrue);
      expect(gesendet(s), 1);
      expect(s.gedruckt, hasLength(1));
    });

    test(
      'mit Vorprüfung: Freigabe ohne ARP und ohne Verbindung, ein Versuch',
      () async {
        final s = FakeSpooler(const SpoolerSkript());
        final registry = registryMit(() => s);
        final prozesse = FakeProcessRunner();
        final queue = PrintQueue(registry: registry, events: bus)
          ..vorpruefung = DruckVorpruefung(
            registry: registry,
            abfrage: EscPosAbfrage(),
            arp: ArpTabelle(
              start: prozesse.starter,
              betriebssystem: 'windows',
              log: log,
            ),
            schnittstellen: () async => const <LocalInterface>[],
          );
        expect(
          await queue.vorpruefung!.pruefe(_systemDrucker(), await store.load()),
          isA<DruckFreigabe>(),
        );
        expect((await queue.enqueue(_id, 'bon-7', beispielBon)).ok, isTrue);
        expect(prozesse.calls, isEmpty, reason: 'kein arp');
        expect(gesendet(s), 1);
      },
    );
  });

  group('Sicherheitsnetz der Warteschlange (echter Isolate)', () {
    test('blockiertes Senden: die Warteschlange gibt mit mayHavePrinted auf, '
        'der Isolate löscht den Auftrag danach trotzdem', () async {
      final eingang = ReceivePort();
      addTearDown(eingang.close);
      final aufrufe = <String>[];
      final geloescht = Completer<void>();
      eingang.listen((m) {
        aufrufe.add('$m');
        if ('$m'.startsWith('loesche') && !geloescht.isCompleted) {
          geloescht.complete();
        }
      });
      final registry = PrinterRegistry(
        store: store,
        log: log,
        events: bus,
        spooler: fakeFabrik(
          const SpoolerSkript(
            druckerAn: false,
            sendeBlockiert: Duration(milliseconds: 1500),
          ),
          melde: eingang.sendPort,
        ),
      );
      final queue = PrintQueue(
        registry: registry,
        events: bus,
        jobTimeout: const Duration(milliseconds: 600),
        attemptGrace: const Duration(milliseconds: 200),
      );
      final uhr = Stopwatch()..start();
      final ergebnis = await queue.enqueue(_id, 'bon-5', beispielBon);
      expect(ergebnis.code, errorPrintTimeout);
      expect(ergebnis.mayHavePrinted, isTrue);
      expect(uhr.elapsed, lessThan(const Duration(milliseconds: 1400)));
      await geloescht.future.timeout(const Duration(seconds: 10));
      expect(aufrufe.where((a) => a.startsWith('sende')), hasLength(1));
    });
  });

  group('Not-Aus über disabledFeatures', () {
    test('abgeschaltet: printer_offline, kein Spooler-Aufruf', () async {
      final s = FakeSpooler(const SpoolerSkript());
      await store.mutate(
        (c) => c.copyWith(disabledFeatures: <String>['system_printers']),
      );
      final queue = PrintQueue(registry: registryMit(() => s), events: bus);
      final ergebnis = await queue.enqueue(_id, 'bon-6', beispielBon);
      expect(ergebnis.code, errorPrinterOffline);
      expect(ergebnis.message, systemDruckerAbgeschaltetMessage);
      expect(s.aufrufe, isEmpty);
    });
  });

  group('Statustakt', () {
    late DateTime jetzt;

    DruckerStatusDienst dienstMit(PrinterRegistry registry) =>
        DruckerStatusDienst(
          registry: registry,
          queue: PrintQueue(registry: registry, events: bus),
          abfrage: EscPosAbfrage(),
          kasseZuletzt: () => jetzt,
          clock: () => jetzt,
          log: log,
          budget: const Duration(seconds: 2),
        );

    setUp(() => jetzt = DateTime(2026, 12, 11, 10));

    test('fragt den Systemdrucker nur über status() ab', () async {
      final s = FakeSpooler(const SpoolerSkript());
      final registry = registryMit(() => s);
      await dienstMit(registry).runde();
      expect(registry.stateOf(_id), PrinterState.online);
      expect(s.aufrufe, everyElement(anyOf('zustand', 'schliesse')));
    });

    test('offline: nie eine Suche nach neuer Adresse', () async {
      final s = FakeSpooler(const SpoolerSkript(status: printerStatusOffline));
      final registry = registryMit(() => s);
      final verfehlt = <String>[];
      final dienst = dienstMit(registry)..beiDauerndVerfehlt = verfehlt.add;
      for (var i = 0; i < verfehltBisSuche + 3; i++) {
        await dienst.runde();
        jetzt = jetzt.add(const Duration(seconds: 5));
      }
      expect(registry.stateOf(_id), PrinterState.offline);
      expect(verfehlt, isEmpty);
    });

    test('auf Zuruf: Zustand der Warteschlange', () async {
      final s = FakeSpooler(const SpoolerSkript(status: printerStatusPaused));
      final registry = registryMit(() => s);
      final antwort = await dienstMit(registry).jetzt(_id);
      expect(antwort?['state'], 'offline');
      expect(antwort?['queue'], 'POS-80C');
    });
  });

  group('Konfiguration', () {
    test('Systemdrucker übersteht Speichern und Laden', () {
      final json = _systemDrucker().toJson();
      final wieder = PrinterConfig.fromJson(json);
      expect(wieder.kind, PrinterKind.system);
      expect(wieder.queue, 'POS-80C');
      expect(wieder.host, '');
      expect(wieder.port, 0);
      expect(_systemDrucker().toApiJson(), containsPair('queue', 'POS-80C'));
    });

    test('Heilung nach einem Downgrade auf 1.5.0: tcp9100 ohne Host, mit queue '
        'wird wieder system', () {
      // So schreibt 1.5.0 den Eintrag zurück: unbekannte Anbindung als
      // tcp9100, das unbekannte Feld `queue` unverändert.
      final geheilt = PrinterConfig.fromJson(<String, Object?>{
        'id': _id,
        'name': 'Kasse vorne',
        'kind': 'tcp9100',
        'host': '',
        'port': 9100,
        'queue': 'POS-80C',
      });
      expect(geheilt.kind, PrinterKind.system);
      expect(geheilt.queue, 'POS-80C');
      expect(geheilt.port, 0);
    });

    test(
      'tcp9100 mit Host behält seine Adresse, ein queue-Rest zählt nicht',
      () {
        final netz = PrinterConfig.fromJson(<String, Object?>{
          'id': 'p_netz',
          'name': 'Küche',
          'kind': 'tcp9100',
          'host': '192.168.0.50',
          'port': 9100,
          'queue': 'POS-80C',
        });
        expect(netz.kind, PrinterKind.tcp9100);
        expect(netz.queue, isNull);
        expect(netz.toApiJson().containsKey('queue'), isFalse);
      },
    );

    test('fromWireName: system ab 1.6.0, Unbekanntes bleibt tcp9100', () {
      expect(PrinterKind.fromWireName('system'), PrinterKind.system);
      expect(PrinterKind.fromWireName('lpd'), PrinterKind.tcp9100);
    });

    test('Warteschlangenname: getrimmt, 1 bis 256 Zeichen, keine '
        'Steuerzeichen', () {
      expect(warteschlangenName('  POS-80C '), 'POS-80C');
      expect(warteschlangenName(r'\\kasse-pc\POS-80C'), r'\\kasse-pc\POS-80C');
      expect(warteschlangenName('Bäckerei Kornblum Bon'), isNotNull);
      expect(warteschlangenName('A' * 256), hasLength(256));
      for (final falsch in <Object?>[
        null,
        '',
        '  ',
        'A' * 257,
        'POS\t80',
        'POS\u0000',
        'POS\u007f',
        42,
      ]) {
        expect(warteschlangenName(falsch), isNull, reason: '$falsch');
      }
    });
  });

  group('doctor', () {
    test('zeigt die Warteschlange und die Drucker am PC', () async {
      final bericht = await collectDoctorReport(
        paths: ConfigPaths(temp),
        probe: (int port) async => null,
        printerStates: () async => <Map<String, Object?>>[
          <String, Object?>{..._systemDrucker().toApiJson(), 'state': 'online'},
        ],
        operatingSystem: 'windows',
        systemDrucker: () async => <Map<String, Object?>>[
          <String, Object?>{
            'queue': 'POS-80C',
            'port': 'USB001',
            'driver': 'POS-80C',
            'raw': 'ok',
            'state': 'online',
            'jobs': 0,
            'configuredId': _id,
          },
        ],
      );
      final text = formatDoctorReport(bericht);
      expect(text, contains('system Warteschlange „POS-80C“'));
      expect(text, contains('Drucker am PC'));
      expect(text, contains('Anschluss USB001'));
      expect(text, contains('RAW ok'));
      expect(text, contains('eingerichtet'));
    });

    test('keine Drucker am PC: Hinweis auf den Treiber', () async {
      final bericht = await collectDoctorReport(
        paths: ConfigPaths(temp),
        probe: (int port) async => null,
        printerStates: () async => <Map<String, Object?>>[],
        operatingSystem: 'windows',
        systemDrucker: () async => <Map<String, Object?>>[],
      );
      expect(
        formatDoctorReport(bericht),
        contains('ist der Windows-Treiber des Bondruckers installiert?'),
      );
    });

    test('am Mac: Hinweis auf „Drucker & Scanner“', () async {
      final bericht = await collectDoctorReport(
        paths: ConfigPaths(temp),
        probe: (int port) async => null,
        printerStates: () async => <Map<String, Object?>>[],
        operatingSystem: 'macos',
        systemDrucker: () async => <Map<String, Object?>>[],
      );
      final text = formatDoctorReport(bericht);
      expect(text, contains('unter „Drucker & Scanner“ hinzugefügt?'));
      expect(text, isNot(contains('Windows')));
    });

    test('unter Linux kein Abschnitt', () async {
      final bericht = await collectDoctorReport(
        paths: ConfigPaths(temp),
        probe: (int port) async => null,
        printerStates: () async => <Map<String, Object?>>[],
        operatingSystem: 'linux',
      );
      expect(formatDoctorReport(bericht), isNot(contains('Drucker am PC')));
    });
  });
}
