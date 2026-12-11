@TestOn('mac-os')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Gegen das echte CUPS von macOS (CI-Job „macOS-CUPS“). Der Job richtet
/// vorher Warteschlangen ein, die an `socket://127.0.0.1:<Port>` gehen – den
/// Empfänger stellt dieser Test selbst ([_Empfaenger]):
///
/// * `KASSENECK_CUPS_DRUCKER` / `KASSENECK_CUPS_PORT`: ohne Treiber
///   (Rohdaten),
/// * `KASSENECK_CUPS_TREIBER` / `KASSENECK_CUPS_TREIBER_PORT`: mit Treiber
///   (wie beim Kunden mit Herstellertreiber),
/// * `KASSENECK_CUPS_HAENGT` / `KASSENECK_CUPS_HAENGT_PORT`: niemand hört zu –
///   ein Auftrag hängt dort, das Backend versucht es alle 30 Sekunden neu.
///
/// Fehlt die Einrichtung, wird übersprungen – mit Grund, sichtbar im
/// Protokoll.
final Map<String, String> _env = Platform.environment;
final String? _drucker = _env['KASSENECK_CUPS_DRUCKER'];
final int? _port = int.tryParse(_env['KASSENECK_CUPS_PORT'] ?? '');
final String? _mitTreiber = _env['KASSENECK_CUPS_TREIBER'];
final int? _treiberPort = int.tryParse(
  _env['KASSENECK_CUPS_TREIBER_PORT'] ?? '',
);
final String? _haengt = _env['KASSENECK_CUPS_HAENGT'];
final int? _haengtPort = int.tryParse(_env['KASSENECK_CUPS_HAENGT_PORT'] ?? '');

/// Alle 256 Bytewerte: Rohdaten müssen sie unverändert durchreichen.
final Uint8List _alleBytes = Uint8List.fromList(
  List<int>.generate(256, (i) => i),
);

/// Was das Backend über `socket://` schickt, je Verbindung ein Auftrag.
class _Empfaenger {
  _Empfaenger._(this._server) {
    _server.listen((s) {
      final puffer = BytesBuilder();
      s.listen(
        puffer.add,
        onDone: () {
          auftraege.add(puffer.takeBytes());
          s.destroy();
        },
        onError: (Object _) => s.destroy(),
      );
    });
  }

  static Future<_Empfaenger> starte(int port) async => _Empfaenger._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, port),
  );

  final ServerSocket _server;
  final List<Uint8List> auftraege = <Uint8List>[];

  /// Wartet auf [anzahl] Aufträge, höchstens [bis].
  Future<List<Uint8List>> warte(int anzahl, Duration bis) async {
    final uhr = Stopwatch()..start();
    while (auftraege.length < anzahl && uhr.elapsed < bis) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return List<Uint8List>.of(auftraege);
  }

  Future<void> schliesse() => _server.close();
}

void main() {
  String? fehlt(List<Object?> werte, String was) =>
      werte.any((w) => w == null) ? 'nicht eingerichtet ($was)' : null;
  final ohneDrucker = fehlt([_drucker, _port], 'KASSENECK_CUPS_DRUCKER/-PORT');
  final ohneTreiber = fehlt([
    _mitTreiber,
    _treiberPort,
  ], 'KASSENECK_CUPS_TREIBER/-TREIBER_PORT');
  final ohneHaengt = fehlt([
    _haengt,
    _haengtPort,
  ], 'KASSENECK_CUPS_HAENGT/-HAENGT_PORT');

  late Directory temp;
  late AgentLog log;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('connect-cups-');
    log = AgentLog(Directory(p.join(temp.path, 'logs')));
  });

  tearDown(() async {
    // Das Protokoll (Rohwerte von CUPS, Dauer) gehört in die Ausgabe der CI:
    // es ist die Messung am echten Scheduler.
    final datei = File(p.join(temp.path, 'logs', 'connect.log'));
    if (datei.existsSync()) {
      // ignore: avoid_print
      print(datei.readAsStringSync());
    }
    temp.deleteSync(recursive: true);
  });

  SystemDrucker treiber(String queue) => SystemDrucker(
    queue,
    spooler: cupsSpooler,
    log: log,
    texte: SystemTexte.macos,
  );

  test(
    'Liste: die Testwarteschlangen sind da, mit Anschluss und RAW',
    () async {
      final roh = (await spoolerListeImIsolat(cupsSpooler)).drucker;
      final liste = systemDruckerListe(roh, const <PrinterConfig>[]);
      final test = liste.firstWhere((d) => d['queue'] == _drucker);
      expect(test['port'], 'socket', reason: 'nur die Art, nie die Adresse');
      expect(test['raw'], 'ok');
      expect(test['state'], 'online');
      expect(test['likelyReceipt'], isFalse, reason: 'kein USB');
      for (final d in liste) {
        expect('${d['port']}', isNot(contains('://')));
      }
    },
    skip: ohneDrucker,
  );

  test('alle 256 Bytewerte kommen unverändert an (ohne Treiber)', () async {
    final e = await _Empfaenger.starte(_port!);
    addTearDown(e.schliesse);
    await treiber(_drucker!).print(_alleBytes);
    final angekommen = await e.warte(1, const Duration(seconds: 10));
    expect(angekommen, hasLength(1));
    expect(angekommen.single, _alleBytes);
  }, skip: ohneDrucker);

  test('alle 256 Bytewerte kommen unverändert an (mit Treiber)', () async {
    final e = await _Empfaenger.starte(_treiberPort!);
    addTearDown(e.schliesse);
    await treiber(_mitTreiber!).print(_alleBytes);
    final angekommen = await e.warte(1, const Duration(seconds: 10));
    expect(angekommen, hasLength(1));
    expect(
      angekommen.single,
      _alleBytes,
      reason: 'Rohdaten gehen an keinem Filter des Treibers vorbei',
    );
  }, skip: ohneTreiber);

  test('zwei Bons direkt hintereinander: beide, keiner doppelt', () async {
    final e = await _Empfaenger.starte(_port!);
    addTearDown(e.schliesse);
    final erster = Uint8List.fromList('Bon 1 Bäckerei Kornblum\n'.codeUnits);
    final zweiter = Uint8List.fromList('Bon 2 Bäckerei Kornblum\n'.codeUnits);
    final d = treiber(_drucker!);
    await d.print(erster);
    await d.print(zweiter);
    final angekommen = await e.warte(2, const Duration(seconds: 10));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(e.auftraege, [erster, zweiter]);
    expect(angekommen, hasLength(2));
  }, skip: ohneDrucker);

  test('Zustand der Warteschlange: online', () async {
    expect(await treiber(_drucker!).status(), PrinterState.online);
  }, skip: ohneDrucker);

  test('Warteschlange gibt es nicht: printer_offline, Satz des Mac', () async {
    await expectLater(
      treiber('Kasseneck_gibt_es_nicht').print(_alleBytes),
      throwsA(
        isA<PrinterFailure>()
            .having((f) => f.code, 'code', errorPrinterOffline)
            .having((f) => f.message, 'message', SystemTexte.macos.fehlt)
            .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
      ),
    );
    expect(
      await treiber('Kasseneck_gibt_es_nicht').status(),
      PrinterState.offline,
    );
  });

  group('hängender Auftrag (niemand hört zu)', () {
    /// So lange wartet der Test, ob ein Auftrag doch noch kommt: das
    /// Backend `socket` versucht es alle 30 Sekunden neu.
    const nachlauf = Duration(seconds: 45);

    test(
      'gelöscht: auch wenn der Drucker danach erreichbar ist, kommt nichts',
      () async {
        final d = treiber(_haengt!);
        final uhr = Stopwatch()..start();
        PrinterFailure? fehler;
        try {
          await d.print(_alleBytes, timeout: const Duration(seconds: 5));
        } on PrinterFailure catch (f) {
          fehler = f;
        }
        expect(fehler, isNotNull, reason: 'ohne Empfänger druckt nichts');
        expect(uhr.elapsed, lessThan(const Duration(seconds: 7)));
        final spooler = cupsSpooler();
        try {
          final liegend = spooler.auftraege(_haengt!);
          // ignore: avoid_print
          print(
            'Hängender Auftrag: ${fehler!.code}, mayHavePrinted '
            '${fehler.mayHavePrinted}, ${uhr.elapsed.inMilliseconds} ms, '
            '${fehler.detail}; danach: $liegend',
          );
          expect(liegend.where((a) => a.wartend), isEmpty);
        } finally {
          spooler.schliesse();
        }
        // Jetzt „schaltet jemand den Drucker ein“.
        final e = await _Empfaenger.starte(_haengtPort!);
        addTearDown(e.schliesse);
        final spaet = await e.warte(1, nachlauf);
        expect(spaet, isEmpty, reason: 'ein gelöschter Bon kommt nie nach');
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('Gegenprobe ohne Löschen: derselbe Auftrag kommt später doch – so '
        'würde der Test oben einen nachkommenden Bon sehen', () async {
      final spooler = cupsSpooler();
      int? id;
      try {
        id = spooler.sende(_haengt!, _alleBytes, spoolerDokumentname);
        final e = await _Empfaenger.starte(_haengtPort!);
        addTearDown(e.schliesse);
        final spaet = await e.warte(1, nachlauf);
        expect(spaet, hasLength(1));
        expect(spaet.single, _alleBytes);
      } finally {
        if (id != null) {
          try {
            spooler.loesche(_haengt!, id);
          } on SpoolerFehler {
            // schon gedruckt
          }
        }
        spooler.schliesse();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: ohneHaengt);

  group('angehaltene Warteschlange', () {
    /// Hält die Warteschlange an (`cupsdisable`); `false`, wenn das nicht
    /// geht (der Test überspringt dann mit Grund).
    Future<bool> anhalten() async {
      final ergebnis = await Process.run('cupsdisable', <String>[_drucker!]);
      addTearDown(() => Process.run('cupsenable', <String>[_drucker!]));
      if (ergebnis.exitCode != 0) {
        markTestSkipped('Anhalten nicht möglich: ${ergebnis.stderr}');
        return false;
      }
      return true;
    }

    test('Druck: printer_offline mit dem Satz des Mac, kein Byte', () async {
      if (!await anhalten()) return;
      final e = await _Empfaenger.starte(_port!);
      addTearDown(e.schliesse);
      await expectLater(
        treiber(_drucker!).print(_alleBytes),
        throwsA(
          isA<PrinterFailure>()
              .having((f) => f.code, 'code', errorPrinterOffline)
              .having((f) => f.message, 'message', SystemTexte.macos.angehalten)
              .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
        ),
      );
      expect(await treiber(_drucker!).status(), PrinterState.offline);
      expect(await e.warte(1, const Duration(seconds: 2)), isEmpty);
    });

    test('Löschen am echten CUPS: ein wartender Auftrag ist danach '
        'abgebrochen und trägt den Dokumentnamen', () async {
      if (!await anhalten()) return;
      final spooler = cupsSpooler();
      try {
        final id = spooler.sende(_drucker!, _alleBytes, spoolerDokumentname);
        final vorher = spooler.auftraege(_drucker!);
        final eigener = vorher.firstWhere((a) => a.id == id);
        expect(eigener.wartend, isTrue);
        expect(eigener.dokument, spoolerDokumentname);
        spooler.loesche(_drucker!, id);
        final danach = spooler.auftrag(_drucker!, id);
        // ignore: avoid_print
        print(
          'Löschen: vorher $eigener, danach 0x${danach!.toRadixString(16)}',
        );
        expect(danach & jobStatusDeleted, isNot(0));
        expect(
          spooler.auftraege(_drucker!).map((a) => a.id),
          isNot(contains(id)),
        );
      } finally {
        spooler.schliesse();
      }
    });
  }, skip: ohneDrucker);
}
