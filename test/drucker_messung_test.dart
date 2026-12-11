import 'dart:io';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fake_spooler.dart';

/// Eine Warteschlange, die je Abfrage den nächsten Zustand meldet (der
/// letzte gilt weiter).
class _Folge implements Spooler {
  _Folge(this.zustaende);

  final List<(WarteschlangenZustand, List<SpoolerAuftrag>)> zustaende;
  var _i = 0;
  var abfragen = 0;
  var geschlossen = false;

  (WarteschlangenZustand, List<SpoolerAuftrag>) get _jetzt =>
      zustaende[_i.clamp(0, zustaende.length - 1)];

  @override
  WarteschlangenZustand zustand(String queue) {
    abfragen++;
    final z = _jetzt.$1;
    return z;
  }

  @override
  List<SpoolerAuftrag> auftraege(String queue) {
    final a = _jetzt.$2;
    _i++;
    return a;
  }

  @override
  SpoolerListe liste() => const SpoolerListe(<SpoolerDrucker>[]);

  @override
  int sende(String queue, Uint8List bytes, String dokumentname) =>
      throw UnimplementedError('Messen sendet nie');

  @override
  int? auftrag(String queue, int jobId) => null;

  @override
  void loesche(String queue, int jobId) =>
      throw UnimplementedError('Messen löscht nie');

  @override
  void schliesse() => geschlossen = true;
}

void main() {
  group('Bits mit Namen', () {
    test('Auftrag im Löschen, wie in der Windows-CI gemessen', () {
      expect(
        bitsText(0x2014, auftragBitNamen),
        '0x2014 DELETING|PRINTING|RETAINED',
      );
    });

    test('Warteschlange, unbekannte Bits als Hexzahl', () {
      expect(
        bitsText(printerStatusOffline | 0x80000000, druckerBitNamen),
        '0x80000080 OFFLINE|0x80000000',
      );
      expect(bitsText(0, druckerBitNamen), '0x0 -');
    });

    test('Zeile: Zustand, Rohwert, Aufträge mit Dokumentnamen', () {
      expect(
        messZeile(
          const WarteschlangenZustand(
            status: printerStatusPaused,
            auftraege: 1,
            offlineGemeldet: true,
            roh: 'printer-state 5, reasons paused',
          ),
          const <SpoolerAuftrag>[
            SpoolerAuftrag(
              12,
              jobStatusPrinting,
              dokument: spoolerDokumentname,
              roh: 'job-state 5, reasons job-printing',
            ),
          ],
        ),
        'Warteschlange 0x1 PAUSED, Attribute 0x0, offline gemeldet '
        '(printer-state 5, reasons paused) · Aufträge 1 · 12 0x10 PRINTING '
        '„Kasseneck Bon“ (job-state 5, reasons job-printing)',
      );
      expect(
        messZeile(const WarteschlangenZustand.fehlt(), const []),
        'Warteschlange fehlt',
      );
    });

    test('Testbon: nur ASCII, Grundstellung vorne, Schnitt hinten', () {
      final bon = messTestbon(DateTime(2026, 12, 11, 9, 5, 7));
      expect(bon.every((b) => b < 0x80), isTrue);
      expect(bon.take(2), <int>[0x1B, 0x40]);
      expect(bon.skip(bon.length - 4), <int>[0x1D, 0x56, 0x42, 0x00]);
      expect(String.fromCharCodes(bon), contains('09:05:07'));
    });
  });

  group('messeWarteschlange', () {
    test('schreibt nur Änderungen, mit Zeit seit Beginn', () async {
      const bereit = WarteschlangenZustand();
      const eigener = SpoolerAuftrag(
        7,
        jobStatusPrinting,
        dokument: spoolerDokumentname,
      );
      final s = _Folge(<(WarteschlangenZustand, List<SpoolerAuftrag>)>[
        (bereit, const []),
        (bereit, const []),
        (bereit, const [eigener]),
        (bereit, const [eigener]),
        (const WarteschlangenZustand(status: printerStatusOffline), const []),
        (bereit, const []),
      ]);
      var jetzt = Duration.zero;
      final zeilen = <String>[];
      final anzahl = await messeWarteschlange(
        s,
        'POS-80C',
        ausgabe: zeilen.add,
        dauer: const Duration(seconds: 1),
        takt: const Duration(milliseconds: 200),
        vergangen: () => jetzt,
        warte: (d) async => jetzt += d,
      );
      expect(anzahl, 4);
      expect(zeilen, <String>[
        '+0.000 s  Warteschlange 0x0 -, Attribute 0x0 · Aufträge 0',
        '+0.400 s  Warteschlange 0x0 -, Attribute 0x0 · Aufträge 1 · 7 0x10 '
            'PRINTING „Kasseneck Bon“',
        '+0.800 s  Warteschlange 0x80 OFFLINE, Attribute 0x0 · Aufträge 0',
        '+1.000 s  Warteschlange 0x0 -, Attribute 0x0 · Aufträge 0',
      ]);
      expect(s.abfragen, 6, reason: '0 bis 1 s im Takt von 200 ms');
    });

    test('Abbruch (Strg+C) beendet nach der nächsten Abfrage', () async {
      final s = _Folge(<(WarteschlangenZustand, List<SpoolerAuftrag>)>[
        (const WarteschlangenZustand(), const []),
      ]);
      final zeilen = <String>[];
      await messeWarteschlange(
        s,
        'POS-80C',
        ausgabe: zeilen.add,
        dauer: const Duration(hours: 1),
        takt: const Duration(milliseconds: 20),
        abbruch: Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      expect(zeilen, hasLength(1));
    });

    test('nicht lesbar: eine Zeile, Messung läuft weiter', () async {
      final s = FakeSpooler(const SpoolerSkript(zustandScheitert: true));
      final zeilen = <String>[];
      var jetzt = Duration.zero;
      await messeWarteschlange(
        s,
        'POS-80C',
        ausgabe: zeilen.add,
        dauer: const Duration(seconds: 1),
        vergangen: () => jetzt,
        warte: (d) async => jetzt += d,
      );
      expect(zeilen, hasLength(1));
      expect(
        zeilen.single,
        contains('nicht lesbar: SpoolerFehler(GetPrinterW'),
      );
    });
  });

  group('Kommandozeile drucker-messen', () {
    late Directory temp;
    late ConfigPaths paths;
    late StringBuffer out;
    late StringBuffer err;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('connect-messen-');
      paths = ConfigPaths(temp);
      out = StringBuffer();
      err = StringBuffer();
    });

    tearDown(() => temp.deleteSync(recursive: true));

    Future<int> run(
      List<String> argumente, {
      SpoolerSkript skript = const SpoolerSkript(),
    }) {
      var jetzt = Duration.zero;
      return runCli(
        <String>['drucker-messen', ...argumente],
        out: out,
        err: err,
        paths: paths,
        operatingSystem: 'windows',
        awaitShutdown: () => Future<void>.delayed(const Duration(hours: 1)),
        spooler: fakeFabrik(skript),
        messUhr: (vergangen: () => jetzt, warte: (d) async => jetzt += d),
      );
    }

    test('ohne --queue: die Liste, mit Namen zum Abschreiben', () async {
      const pos = SpoolerDrucker(
        name: 'POS-80C',
        anschluss: 'USB001',
        treiber: 'POS-80C',
        raw: RawEignung.ok,
        auftraege: 2,
      );
      expect(
        await run(
          const <String>[],
          skript: const SpoolerSkript(drucker: <SpoolerDrucker>[pos]),
        ),
        0,
      );
      expect(
        out.toString(),
        contains(
          '„POS-80C“ · Anschluss USB001 · Treiber POS-80C · RAW ok · 0x0 - · '
          'Aufträge 2',
        ),
      );
    });

    test(
      'Messung: Bildschirm und Datei unter logs/, gleicher Inhalt',
      () async {
        expect(
          await run(const <String>['--queue', 'POS-80C', '--sekunden', '2']),
          0,
        );
        final dateien = paths.logDirectory
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('drucker-messung-'))
            .toList();
        expect(dateien, hasLength(1));
        final inhalt = dateien.single.readAsStringSync();
        expect(inhalt, contains('Messung „POS-80C“'));
        expect(inhalt, contains('+0.000 s  Warteschlange 0x0 -'));
        expect(out.toString(), startsWith(inhalt.trim().split('\n').first));
        expect(out.toString(), contains('Ende der Messung. Datei: '));
      },
    );

    test(
      'mit --testbon: derselbe Weg wie ein Bon, Ergebnis in der Messung',
      () async {
        expect(
          await run(const <String>[
            '--queue',
            'POS-80C',
            '--sekunden',
            '1',
            '--testbon',
          ]),
          0,
        );
        expect(out.toString(), contains('Testbon geht an die Warteschlange.'));
        expect(out.toString(), contains('Testbon: gedruckt.'));
      },
    );

    test(
      'mit --testbon, Drucker angehalten: Code und mayHavePrinted',
      () async {
        expect(
          await run(const <String>[
            '--queue',
            'POS-80C',
            '--sekunden',
            '1',
            '--testbon',
          ], skript: const SpoolerSkript(status: printerStatusPaused)),
          0,
        );
        expect(
          out.toString(),
          contains('Testbon: printer_offline, mayHavePrinted false'),
        );
      },
    );

    test('falsche Zahlen: Code 64', () async {
      expect(
        await run(const <String>['--queue', 'X', '--sekunden', '0']),
        exitCodeUsage,
      );
      expect(
        await run(const <String>['--queue', 'X', '--takt', 'schnell']),
        exitCodeUsage,
      );
      expect(err.toString(), contains('--sekunden ab 1'));
    });

    test('ohne Spooler (Linux): Hinweis, Code 70', () async {
      final code = await runCli(
        const <String>['drucker-messen'],
        out: out,
        err: err,
        paths: paths,
      );
      expect(code, exitCodeFailed);
      expect(err.toString(), contains(systemDruckerNurWindowsMessage));
    }, testOn: 'linux');
  });
}
