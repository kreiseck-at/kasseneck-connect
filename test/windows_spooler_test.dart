@TestOn('windows')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Gegen den echten Windows-Spooler (CI-Job „Windows-Spooler“). Der Job
/// richtet vorher ein:
///
/// * `KASSENECK_SPOOLER_DRUCKER`: Warteschlange mit „Generic / Text Only“ an
///   einem Datei-Anschluss ([_datei]),
/// * `KASSENECK_SPOOLER_DATEI`: diese Datei,
/// * `KASSENECK_SPOOLER_HAENGT`: Warteschlange an einem TCP-Anschluss ohne
///   Gerät dahinter (192.0.2.1, TEST-NET-1) – ein Auftrag hängt dort.
///
/// Fehlt die Einrichtung (Treiber nicht installierbar), wird übersprungen –
/// mit Grund, sichtbar im Protokoll.
final String? _drucker = Platform.environment['KASSENECK_SPOOLER_DRUCKER'];
final String? _datei = Platform.environment['KASSENECK_SPOOLER_DATEI'];
final String? _haengt = Platform.environment['KASSENECK_SPOOLER_HAENGT'];

/// Alle 256 Bytewerte: RAW muss sie unverändert durchreichen.
final Uint8List _alleBytes = Uint8List.fromList(
  List<int>.generate(256, (i) => i),
);

Future<Uint8List> _lies(String pfad, int erwartet) async {
  final uhr = Stopwatch()..start();
  while (true) {
    try {
      final bytes = await File(pfad).readAsBytes();
      if (bytes.length >= erwartet ||
          uhr.elapsed > const Duration(seconds: 5)) {
        return bytes;
      }
    } on FileSystemException {
      if (uhr.elapsed > const Duration(seconds: 5)) rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

bool _endetMit(Uint8List text, Uint8List ende) {
  if (text.length < ende.length) return false;
  final start = text.length - ende.length;
  for (var i = 0; i < ende.length; i++) {
    if (text[start + i] != ende[i]) return false;
  }
  return true;
}

void main() {
  final ohneEinrichtung = _drucker == null || _datei == null
      ? 'Testdrucker nicht eingerichtet (KASSENECK_SPOOLER_DRUCKER/-DATEI)'
      : null;

  late Directory temp;
  late AgentLog log;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('connect-spooler-');
    log = AgentLog(Directory(p.join(temp.path, 'logs')));
  });

  tearDown(() async {
    // Das Protokoll (Status-Bits, Dauer) gehört in die Ausgabe der CI: es ist
    // die erste Messung am echten Spooler.
    final datei = File(p.join(temp.path, 'logs', 'connect.log'));
    if (datei.existsSync()) {
      // ignore: avoid_print
      print(datei.readAsStringSync());
    }
    temp.deleteSync(recursive: true);
  });

  SystemDrucker treiber(String queue) =>
      SystemDrucker(queue, spooler: windowsSpooler, log: log);

  test('Liste: der Testdrucker ist da, PDF ist ausgeblendet', () async {
    final roh = (await spoolerListeImIsolat(windowsSpooler)).drucker;
    // ignore: avoid_print
    print(
      roh
          .map(
            (d) =>
                '${d.name} | ${d.anschluss} | ${d.treiber} | '
                'raw ${d.raw.wireName} | status 0x${d.status.toRadixString(16)}'
                ' | attr 0x${d.attribute.toRadixString(16)}',
          )
          .join('\n'),
    );
    final liste = systemDruckerListe(roh, const <PrinterConfig>[]);
    final namen = liste.map((d) => d['queue']).toList();
    expect(namen, contains(_drucker));
    expect(namen, isNot(contains('Microsoft Print to PDF')));
    final test = liste.firstWhere((d) => d['queue'] == _drucker);
    expect(test['raw'], 'ok');
    expect(test['state'], 'online');
    for (final pdf in roh.where((d) => d.name == 'Microsoft Print to PDF')) {
      expect(pdf.raw, RawEignung.unsupported, reason: 'v4-Treiber (XPS)');
    }
  }, skip: ohneEinrichtung);

  test('alle 256 Bytewerte kommen unverändert an', () async {
    await treiber(_drucker!).print(_alleBytes);
    final angekommen = await _lies(_datei!, _alleBytes.length);
    expect(_endetMit(angekommen, _alleBytes), isTrue, reason: '$angekommen');
  }, skip: ohneEinrichtung);

  test('zwei Bons direkt hintereinander: der zweite wartet nicht auf den '
      'ersten', () async {
    final erster = Uint8List.fromList('Bon 1 Bäckerei Kornblum\n'.codeUnits);
    final zweiter = Uint8List.fromList('Bon 2 Bäckerei Kornblum\n'.codeUnits);
    final d = treiber(_drucker!);
    await d.print(erster);
    await d.print(zweiter);
    final angekommen = await _lies(_datei!, zweiter.length);
    expect(_endetMit(angekommen, zweiter), isTrue);
  }, skip: ohneEinrichtung);

  test('Zustand der Warteschlange: online', () async {
    expect(await treiber(_drucker!).status(), PrinterState.online);
  }, skip: ohneEinrichtung);

  test('Warteschlange gibt es nicht: printer_offline, kein Auftrag', () async {
    await expectLater(
      treiber('Kasseneck gibt es nicht').print(_alleBytes),
      throwsA(
        isA<PrinterFailure>()
            .having((f) => f.code, 'code', errorPrinterOffline)
            .having((f) => f.message, 'message', warteschlangeFehltMessage)
            .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
      ),
    );
    expect(
      await treiber('Kasseneck gibt es nicht').status(),
      PrinterState.offline,
    );
  });

  test(
    'hängender Auftrag: ohne Druck sicher gelöscht, sonst vielleicht gedruckt',
    () async {
      final queue = _haengt!;
      final d = treiber(queue);
      final uhr = Stopwatch()..start();
      PrinterFailure? fehler;
      try {
        await d.print(_alleBytes, timeout: const Duration(seconds: 5));
      } on PrinterFailure catch (f) {
        fehler = f;
      }
      expect(fehler, isNotNull, reason: 'ohne Gerät kann nichts drucken');
      expect(uhr.elapsed, lessThan(const Duration(seconds: 7)));
      // Was danach noch in der Warteschlange steht – die Messung für die
      // Abnahme (ein Auftrag im TCP-Anschluss bleibt womöglich eine Weile im
      // Zustand DELETING).
      final spooler = windowsSpooler();
      try {
        final liegend = spooler.auftraege(queue);
        // ignore: avoid_print
        print(
          'Hängender Auftrag: ${fehler!.code}, mayHavePrinted '
          '${fehler.mayHavePrinted}, ${uhr.elapsed.inMilliseconds} ms, '
          '${fehler.detail}; danach in der Warteschlange: '
          '${liegend.map((a) => '${a.id}:0x${a.status.toRadixString(16)}')}',
        );
        // Die Zusage des Treibers: mayHavePrinted false heißt, es bleibt
        // nichts liegen, das später nachdrucken könnte.
        if (!fehler.mayHavePrinted) {
          expect(liegend.where((a) => a.wartend), isEmpty);
        }
        // Steht der eigene Bon noch im Löschen, sperrt der nächste – mit
        // dem eigenen Satz, nicht mit „warten noch Aufträge“.
        if (liegend.any((a) => a.eigenerImLoeschen)) {
          PrinterFailure? zweiter;
          try {
            await d.print(_alleBytes, timeout: const Duration(seconds: 5));
          } on PrinterFailure catch (f) {
            zweiter = f;
          }
          // ignore: avoid_print
          print(
            'Nächster Bon: ${zweiter?.code}, ${zweiter?.message}, '
            'mayHavePrinted ${zweiter?.mayHavePrinted}',
          );
          expect(zweiter, isNotNull);
          if (zweiter!.code == errorPrinterNotReady) {
            expect(zweiter.message, eigenerImLoeschenMessage);
            expect(zweiter.mayHavePrinted, isFalse);
          }
        }
      } finally {
        spooler.schliesse();
      }
    },
    skip: _haengt == null
        ? 'Warteschlange ohne Gerät nicht eingerichtet '
              '(KASSENECK_SPOOLER_HAENGT)'
        : null,
  );

  group('angehaltene Warteschlange', () {
    Future<ProcessResult> cim(String methode) =>
        Process.run('powershell', <String>[
          '-NoProfile',
          '-Command',
          "Get-CimInstance Win32_Printer -Filter \"Name='$_drucker'\" | "
              'Invoke-CimMethod -MethodName $methode',
        ]);

    /// Hält die Warteschlange an; `false`, wenn das nicht geht (der Test
    /// überspringt dann mit Grund).
    Future<bool> anhalten() async {
      final ergebnis = await cim('Pause');
      addTearDown(() => cim('Resume'));
      if (ergebnis.exitCode != 0) {
        markTestSkipped('Anhalten nicht möglich: ${ergebnis.stderr}');
        return false;
      }
      return true;
    }

    test('Druck: printer_offline mit eigenem Satz, kein Byte', () async {
      if (!await anhalten()) return;
      await expectLater(
        treiber(_drucker!).print(_alleBytes),
        throwsA(
          isA<PrinterFailure>()
              .having((f) => f.code, 'code', errorPrinterOffline)
              .having(
                (f) => f.message,
                'message',
                warteschlangeAngehaltenMessage,
              )
              .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
        ),
      );
      expect(await treiber(_drucker!).status(), PrinterState.offline);
    });

    test('Löschen am echten Spooler: ein Auftrag in der angehaltenen '
        'Warteschlange ist danach weg', () async {
      if (!await anhalten()) return;
      final spooler = windowsSpooler();
      try {
        // Ohne die Vorprüfung des Treibers: eine angehaltene Warteschlange
        // gibt nichts an den Anschluss, der Auftrag bleibt sicher stehen.
        final id = spooler.sende(_drucker!, _alleBytes, spoolerDokumentname);
        final vorher = spooler.auftrag(_drucker!, id);
        expect(vorher, isNotNull, reason: 'Auftrag steht in der Schlange');
        expect(spooler.auftraege(_drucker!).map((a) => a.id), contains(id));
        spooler.loesche(_drucker!, id);
        var danach = spooler.auftrag(_drucker!, id);
        final bis = DateTime.now().add(const Duration(seconds: 3));
        while (danach != null &&
            danach & jobStatusDeleted == 0 &&
            DateTime.now().isBefore(bis)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          danach = spooler.auftrag(_drucker!, id);
        }
        // ignore: avoid_print
        print(
          'Löschen: vorher 0x${vorher!.toRadixString(16)}, danach '
          '${danach == null ? 'weg' : '0x${danach.toRadixString(16)}'}',
        );
        expect(danach == null || danach & jobStatusDeleted != 0, isTrue);
      } finally {
        spooler.schliesse();
      }
    });
  }, skip: ohneEinrichtung);
}
