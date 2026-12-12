import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:test/test.dart';

import 'support/druck_aufbau.dart' show beispielBon;
import 'support/fake_spooler.dart';

/// Druckt [bon] über [spooler] mit gestellter Uhr: jedes Warten rückt sie
/// vor, ohne dass der Test wirklich wartet.
Future<SpoolErgebnis> drucke(
  FakeSpooler spooler, {
  Uint8List? bon,
  Duration beobachten = const Duration(milliseconds: 8500),
  SystemTexte texte = SystemTexte.windows,
}) {
  var jetzt = Duration.zero;
  return spoolerDruck(
    spooler,
    spooler.skript.queue,
    bon ?? beispielBon,
    beobachten: beobachten,
    texte: texte,
    vergangen: () => jetzt,
    warte: (d) async => jetzt += d,
  );
}

void main() {
  group('Druck über die Windows-Warteschlange', () {
    test('Drucker an: gedruckt, nichts gelöscht, Griffe frei', () async {
      final s = FakeSpooler(const SpoolerSkript());
      final e = await drucke(s);
      expect(e.ok, isTrue);
      expect(s.gedruckt, hasLength(1));
      expect(s.gedruckt.single, beispielBon);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), isEmpty);
      expect(s.aufrufe, contains('sende Kasseneck Bon'));
      expect(s.geschlossen, isTrue);
    });

    test('der Dokumentname ist fest, nie Beleginhalt', () async {
      final s = FakeSpooler(const SpoolerSkript());
      final e = await drucke(s);
      expect(
        s.aufrufe.where((a) => a.startsWith('sende')).single,
        'sende $spoolerDokumentname',
      );
      expect(e.protokoll.join('\n'), isNot(contains('Kornblum')));
    });

    test(
      'Drucker aus, Auftrag hängt: wird gelöscht, nach dem Einschalten kommt '
      'nichts nach',
      () async {
        final s = FakeSpooler(const SpoolerSkript(druckerAn: false));
        final e = await drucke(s);
        // Zuerst der Schaden selbst: nichts bleibt liegen, nichts druckt nach.
        expect(s.liegend, 0, reason: 'Windows-Warteschlange leer');
        s.einschalten();
        expect(s.gedruckt, isEmpty, reason: 'kein Bon kommt nach');
        expect(e.ok, isFalse);
        expect(e.code, errorPrintTimeout);
        expect(e.mayHavePrinted, isFalse, reason: 'gelöscht, nie PRINTING');
        expect(e.fehler!.retryable, isTrue);
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
      },
    );

    test(
      'Zeit um: höchstens bis zur Beobachtungsfrist, dann löschen',
      () async {
        final s = FakeSpooler(const SpoolerSkript(druckerAn: false));
        var jetzt = Duration.zero;
        final e = await spoolerDruck(
          s,
          'POS-80C',
          beispielBon,
          beobachten: const Duration(seconds: 2),
          vergangen: () => jetzt,
          warte: (d) async => jetzt += d,
        );
        expect(e.code, errorPrintTimeout);
        // 2 s Beobachten im Takt von 150 ms, danach das Löschen.
        expect(jetzt, lessThan(const Duration(milliseconds: 2200)));
        expect(jetzt, greaterThanOrEqualTo(const Duration(seconds: 2)));
      },
    );

    test('Fehlerstatus ohne PRINTING: gelöscht, wiederholbar', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          verlauf: <int?>[0, jobStatusError | jobStatusOffline],
        ),
      );
      final e = await drucke(s);
      expect(e.code, errorPrinterOffline);
      expect(e.mayHavePrinted, isFalse);
      expect(e.meldung, warteschlangeOfflineMessage);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
    });

    test('PAPEROUT ohne PRINTING: paper_out, gelöscht', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusPaperOut]),
      );
      final e = await drucke(s);
      expect(e.code, errorPaperOut);
      expect(e.mayHavePrinted, isFalse);
    });

    for (final bit in <String, int>{
      'BLOCKED_DEVQ': jobStatusBlockedDevq,
      'USER_INTERVENTION': jobStatusUserIntervention,
      'PAUSED': jobStatusPaused,
      'RESTART': jobStatusRestart,
      'unbekanntes Bit': 0x00100000,
    }.entries) {
      test('${bit.key} zählt als Fehler (vorsichtige Auslegung)', () async {
        final s = FakeSpooler(SpoolerSkript(verlauf: <int?>[bit.value]));
        final e = await drucke(s);
        expect(e.ok, isFalse);
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
      });
    }

    test('PRINTING gesehen, dann Fehler: vielleicht gedruckt', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          verlauf: <int?>[
            jobStatusPrinting,
            jobStatusPrinting | jobStatusError,
          ],
        ),
      );
      final e = await drucke(s);
      expect(e.mayHavePrinted, isTrue);
      expect(e.meldung, unconfirmedPrintMessage);
      expect(e.fehler!.retryable, isFalse);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
    });

    test('Zeit um, während er druckt: vielleicht gedruckt', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusPrinting]),
      );
      final e = await drucke(s, beobachten: const Duration(seconds: 1));
      expect(e.code, errorPrintTimeout);
      expect(e.mayHavePrinted, isTrue);
    });

    test('Löschen scheitert: vielleicht gedruckt', () async {
      final s = FakeSpooler(
        const SpoolerSkript(druckerAn: false, loeschenScheitert: true),
      );
      final e = await drucke(s);
      expect(e.mayHavePrinted, isTrue);
      expect(e.meldung, unconfirmedPrintMessage);
    });

    test('nach dem Löschen noch da: vielleicht gedruckt', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          druckerAn: false,
          nachLoeschen: <int?>[jobStatusDeleting],
        ),
      );
      final e = await drucke(s);
      expect(e.mayHavePrinted, isTrue);
    });

    test('nach dem Löschen kurz DELETING, dann weg: sicher nicht', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          druckerAn: false,
          nachLoeschen: <int?>[jobStatusDeleting, null],
        ),
      );
      final e = await drucke(s);
      expect(e.mayHavePrinted, isFalse);
    });

    test('schneller als das Löschen gedruckt: Erfolg', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          druckerAn: false,
          nachLoeschen: <int?>[jobStatusPrinted],
        ),
      );
      expect((await drucke(s)).ok, isTrue);
    });

    test('Stand unlesbar: vielleicht gedruckt', () async {
      final s = FakeSpooler(const SpoolerSkript(auftragScheitertAb: 1));
      final e = await drucke(s);
      expect(e.mayHavePrinted, isTrue);
    });

    test('Auftrag weg oder COMPLETE: gedruckt', () async {
      final weg = FakeSpooler(const SpoolerSkript(verlauf: <int?>[0, null]));
      expect((await drucke(weg)).ok, isTrue);
      final fertig = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusComplete]),
      );
      expect((await drucke(fertig)).ok, isTrue);
    });

    test('Spoolen und Drucken heißen „läuft noch“', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          verlauf: <int?>[jobStatusSpooling, jobStatusPrinting, null],
        ),
      );
      expect((await drucke(s)).ok, isTrue);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), isEmpty);
    });

    test('Protokoll: Warteschlange, Auftrag, Status-Bits, Ergebnis', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusError]),
      );
      final e = await drucke(s);
      final log = e.protokoll.join('\n');
      expect(log, contains('„POS-80C“'));
      expect(log, contains('Auftrag 7'));
      expect(log, contains('0x2'));
      expect(log, contains('printer_offline'));
    });
  });

  group('Vorprüfung: kein Byte hinaus', () {
    Future<(SpoolErgebnis, FakeSpooler)> pruefe(
      SpoolerSkript skript, {
      SystemTexte texte = SystemTexte.windows,
    }) async {
      final s = FakeSpooler(skript);
      return (await drucke(s, texte: texte), s);
    }

    void keinByte(FakeSpooler s) =>
        expect(s.aufrufe.where((a) => a.startsWith('sende')), isEmpty);

    test('Warteschlange gibt es nicht mehr', () async {
      final (e, s) = await pruefe(const SpoolerSkript(vorhanden: false));
      expect(e.code, errorPrinterOffline);
      expect(e.meldung, warteschlangeFehltMessage);
      expect(e.mayHavePrinted, isFalse);
      keinByte(s);
    });

    for (final fall in <(String, SpoolerSkript, String)>[
      (
        'WORK_OFFLINE',
        const SpoolerSkript(attribute: printerAttributeWorkOffline),
        errorPrinterOffline,
      ),
      (
        'OFFLINE',
        const SpoolerSkript(status: printerStatusOffline),
        errorPrinterOffline,
      ),
      (
        'NOT_AVAILABLE',
        const SpoolerSkript(status: printerStatusNotAvailable),
        errorPrinterOffline,
      ),
      (
        'PENDING_DELETION',
        const SpoolerSkript(status: printerStatusPendingDeletion),
        errorPrinterOffline,
      ),
      (
        'ERROR',
        const SpoolerSkript(status: printerStatusError),
        errorPrinterOffline,
      ),
      (
        'PAPER_OUT (mit ERROR)',
        const SpoolerSkript(status: printerStatusPaperOut | printerStatusError),
        errorPaperOut,
      ),
      (
        'DOOR_OPEN',
        const SpoolerSkript(status: printerStatusDoorOpen),
        errorCoverOpen,
      ),
    ]) {
      test('${fall.$1} → ${fall.$3}', () async {
        final (e, s) = await pruefe(fall.$2);
        expect(e.code, fall.$3);
        expect(e.mayHavePrinted, isFalse);
        keinByte(s);
      });
    }

    test('PAUSED: der Satz nennt die angehaltene Warteschlange', () async {
      final (e, s) = await pruefe(
        const SpoolerSkript(status: printerStatusPaused),
      );
      expect(e.code, errorPrinterOffline);
      expect(e.meldung, warteschlangeAngehaltenMessage);
      keinByte(s);
    });

    test(
      'wartende fremde Aufträge: printer_not_ready, nichts gelöscht',
      () async {
        final (e, s) = await pruefe(
          const SpoolerSkript(fremdeAuftraege: <int>[0, jobStatusError]),
        );
        expect(e.code, errorPrinterNotReady);
        expect(e.meldung, wartendeAuftraegeMessage(2));
        expect(e.meldung, contains('warten noch 2 Aufträge'));
        expect(e.mayHavePrinted, isFalse);
        keinByte(s);
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), isEmpty);
        expect(s.liegend, 2, reason: 'fremde Aufträge unangetastet');
      },
    );

    test('ein wartender Auftrag: Einzahl', () {
      expect(wartendeAuftraegeMessage(1), contains('wartet noch 1 Auftrag'));
    });

    // Gemessen in der Windows-CI: ein hängender eigener Auftrag bleibt nach
    // dem Löschen auf RETAINED | PRINTING | DELETING (0x2014), solange der
    // TCP-Anschluss hängt.
    const imLoeschen =
        jobStatusRetained | jobStatusPrinting | jobStatusDeleting;

    test(
      'eigener Bon noch im Löschen: sperrt wie jeder Auftrag, eigener Satz',
      () async {
        final (e, s) = await pruefe(
          const SpoolerSkript(eigeneAuftraege: <int>[imLoeschen]),
        );
        expect(e.code, errorPrinterNotReady);
        expect(e.meldung, eigenerImLoeschenMessage);
        expect(e.mayHavePrinted, isFalse);
        keinByte(s);
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), isEmpty);
        expect(s.liegend, 1);
      },
    );

    test('eigener im Löschen und ein fremder: der allgemeine Satz', () async {
      final (e, s) = await pruefe(
        const SpoolerSkript(
          fremdeAuftraege: <int>[0],
          eigeneAuftraege: <int>[imLoeschen],
        ),
      );
      expect(e.meldung, wartendeAuftraegeMessage(2));
      keinByte(s);
    });

    test('fremder Auftrag im Löschen: der allgemeine Satz', () async {
      final (e, s) = await pruefe(
        const SpoolerSkript(fremdeAuftraege: <int>[jobStatusDeleting]),
      );
      expect(e.meldung, wartendeAuftraegeMessage(1));
      keinByte(s);
    });

    test('eigener Bon, der noch wartet (nicht im Löschen): der allgemeine '
        'Satz', () async {
      final (e, s) = await pruefe(
        const SpoolerSkript(eigeneAuftraege: <int>[0]),
      );
      expect(e.meldung, wartendeAuftraegeMessage(1));
      keinByte(s);
    });

    test('offline gemeldet (veraltet möglich): gedruckt wird trotzdem, die '
        'Kasse sieht offline', () async {
      const skript = SpoolerSkript(offlineGemeldet: true);
      final (e, _) = await pruefe(skript);
      expect(e.ok, isTrue);
      expect(
        warteschlangeLesen(() => FakeSpooler(skript), skript.queue),
        'offline',
      );
    });

    test('Sätze des Mac: ohne Windows, mit „Drucker & Scanner“', () async {
      const mac = SystemTexte.macos;
      final faelle = <(SpoolerSkript, String)>[
        (const SpoolerSkript(vorhanden: false), mac.fehlt),
        (const SpoolerSkript(status: printerStatusPaused), mac.angehalten),
        (const SpoolerSkript(status: printerStatusOffline), mac.offline),
        (const SpoolerSkript(fremdeAuftraege: <int>[0]), mac.wartend(1)),
        (
          const SpoolerSkript(eigeneAuftraege: <int>[imLoeschen]),
          mac.eigenerImLoeschen,
        ),
      ];
      for (final (skript, satz) in faelle) {
        final (e, s) = await pruefe(skript, texte: mac);
        expect(e.meldung, satz);
        keinByte(s);
      }
      for (final satz in <String>[
        mac.fehlt,
        mac.offline,
        mac.angehalten,
        mac.geloescht,
        mac.eigenerImLoeschen,
        mac.wartend(1),
        mac.wartend(2),
      ]) {
        expect(satz, isNot(contains('Windows')));
        expect(satz, contains('Mac'));
      }
      expect(mac.offline, contains('„Drucker & Scanner“'));
      expect(mac.wartend(2), contains('warten noch 2 Aufträge'));
    });

    test('Sätze von Windows: byte-gleich zu den Konstanten', () {
      const w = SystemTexte.windows;
      expect(w.fehlt, warteschlangeFehltMessage);
      expect(w.offline, warteschlangeOfflineMessage);
      expect(w.angehalten, warteschlangeAngehaltenMessage);
      expect(w.geloescht, auftragGeloeschtMessage);
      expect(w.eigenerImLoeschen, eigenerImLoeschenMessage);
      expect(w.wartend(3), wartendeAuftraegeMessage(3));
      expect(SystemTexte.fuer('windows'), w);
      expect(SystemTexte.fuer('linux'), w);
      expect(SystemTexte.fuer('macos'), SystemTexte.macos);
    });

    test('nur gedruckte Aufträge in der Liste: es wird gedruckt', () async {
      final (e, _) = await pruefe(
        const SpoolerSkript(
          fremdeAuftraege: <int>[jobStatusPrinted, jobStatusComplete],
        ),
      );
      expect(e.ok, isTrue);
    });

    test('zwei Bons direkt hintereinander: der gedruckte Vorgänger steht noch '
        'kurz in der Warteschlange und hält den zweiten nicht auf', () async {
      final s = FakeSpooler(const SpoolerSkript(gedrucktBleibt: 1));
      expect((await drucke(s)).ok, isTrue);
      expect(s.liegend, 1, reason: 'Vorgänger noch mit PRINTED da');
      expect((await drucke(s)).ok, isTrue);
      expect(s.gedruckt, hasLength(2));
    });

    test('Warteschlange nicht lesbar: offline, kein Byte', () async {
      final (e, s) = await pruefe(const SpoolerSkript(zustandScheitert: true));
      expect(e.code, errorPrinterOffline);
      expect(e.mayHavePrinted, isFalse);
      keinByte(s);
    });
  });

  group('Senden scheitert', () {
    test('RAW abgelehnt (XPS-Treiber): raw_unsupported', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          sendeFehler: 'StartDocPrinterW',
          sendeJobId: false,
          rawAbgelehnt: true,
        ),
      );
      final e = await drucke(s);
      expect(e.code, errorRawUnsupported);
      expect(e.meldung, rawUnsupportedMessage);
      expect(e.mayHavePrinted, isFalse);
    });

    test(
      'vor dem ersten Byte mit angelegtem Auftrag: gelöscht, sicher nicht',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(sendeFehler: 'StartPagePrinter'),
        );
        final e = await drucke(s);
        expect(e.code, errorPrinterOffline);
        expect(e.mayHavePrinted, isFalse);
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
      },
    );

    test('nach dem ersten Byte, Auftrag druckt nicht: Regel aus Schritt 4 – '
        'gelöscht, sicher nicht', () async {
      final s = FakeSpooler(
        const SpoolerSkript(
          sendeFehler: 'WritePrinter',
          sendeGeschrieben: true,
          druckerAn: false,
        ),
      );
      final e = await drucke(s);
      expect(e.mayHavePrinted, isFalse);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
      expect(s.liegend, 0);
    });

    test(
      'nach dem ersten Byte, Auftrag schon weg: vielleicht gedruckt',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(
            sendeFehler: 'WritePrinter',
            sendeGeschrieben: true,
          ),
        );
        final e = await drucke(s);
        expect(e.mayHavePrinted, isTrue);
      },
    );

    test(
      'nach dem ersten Byte, Auftrag druckt schon: vielleicht gedruckt',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(
            sendeFehler: 'WritePrinter',
            sendeGeschrieben: true,
            verlauf: <int?>[jobStatusPrinting],
          ),
        );
        final e = await drucke(s);
        expect(e.mayHavePrinted, isTrue);
      },
    );

    test(
      'nach dem ersten Byte ohne Auftragsnummer: vielleicht gedruckt',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(
            sendeFehler: 'WritePrinter',
            sendeGeschrieben: true,
            sendeJobId: false,
          ),
        );
        expect((await drucke(s)).mayHavePrinted, isTrue);
      },
    );

    test(
      'fremde Ausnahme nach dem ersten Byte wird nach Schritt 4 übersetzt',
      () async {
        final s = FakeSpooler(
          const SpoolerSkript(fremdeAusnahmeNachSende: true),
        );
        final e = await drucke(s);
        expect(e.ok, isFalse);
        expect(e.mayHavePrinted, isTrue);
        expect(e.fehler, isA<PrinterFailure>());
        expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
      },
    );
  });

  group('Treiber SystemDrucker', () {
    test('wiederholt selbst, wartet nie auf das Verbindungsende', () {
      final d = SystemDrucker('POS-80C');
      expect(d, isA<WiederholtSelbst>());
      expect(d, isNot(isA<EndeAbwartbar>()));
    });

    test(
      'abgeschaltet: printer_offline, der Spooler wird nie gefragt',
      () async {
        var gebaut = 0;
        final d = SystemDrucker(
          'POS-80C',
          spooler: () {
            gebaut++;
            return FakeSpooler(const SpoolerSkript());
          },
          aktiv: () async => false,
          lauf: imSelbenIsolat,
        );
        await expectLater(
          d.print(beispielBon),
          throwsA(
            isA<PrinterFailure>()
                .having((f) => f.code, 'code', errorPrinterOffline)
                .having(
                  (f) => f.message,
                  'message',
                  systemDruckerAbgeschaltetMessage,
                )
                .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
          ),
        );
        expect(await d.status(), PrinterState.offline);
        expect(gebaut, 0);
      },
    );

    test('ohne Spooler (nicht Windows): offline, kein Druck', () async {
      final d = SystemDrucker('POS-80C');
      await expectLater(
        d.print(beispielBon),
        throwsA(
          isA<PrinterFailure>().having(
            (f) => f.message,
            'message',
            systemDruckerNurWindowsMessage,
          ),
        ),
      );
      expect(await d.status(), PrinterState.offline);
    });

    test('Fehler kommt als PrinterFailure mit allen Angaben', () async {
      final s = FakeSpooler(
        const SpoolerSkript(verlauf: <int?>[jobStatusPrinting, jobStatusError]),
      );
      final d = SystemDrucker(
        'POS-80C',
        spooler: () => s,
        lauf: imSelbenIsolat,
        takt: const Duration(milliseconds: 1),
      );
      await expectLater(
        d.print(beispielBon),
        throwsA(
          isA<PrinterFailure>()
              .having((f) => f.mayHavePrinted, 'mayHavePrinted', isTrue)
              .having((f) => f.message, 'message', unconfirmedPrintMessage),
        ),
      );
    });

    test(
      'Beobachten endet Zeitlimit minus Löschreserve nach dem Eintritt',
      () async {
        final s = FakeSpooler(const SpoolerSkript(druckerAn: false));
        final d = SystemDrucker(
          'POS-80C',
          spooler: () => s,
          lauf: imSelbenIsolat,
          takt: const Duration(milliseconds: 5),
          loeschReserve: const Duration(milliseconds: 150),
        );
        final uhr = Stopwatch()..start();
        await expectLater(
          d.print(beispielBon, timeout: const Duration(milliseconds: 300)),
          throwsA(isA<PrinterFailure>()),
        );
        expect(uhr.elapsed, lessThan(const Duration(milliseconds: 300)));
        expect(s.liegend, 0);
      },
    );

    test('status: online, offline, unbekannt', () async {
      Future<PrinterState> stand(SpoolerSkript skript) => SystemDrucker(
        'POS-80C',
        spooler: () => FakeSpooler(skript),
        lauf: imSelbenIsolat,
      ).status();
      expect(await stand(const SpoolerSkript()), PrinterState.online);
      expect(
        await stand(const SpoolerSkript(status: printerStatusPaperOut)),
        PrinterState.online,
        reason: 'Papier leer heißt nicht offline',
      );
      expect(
        await stand(const SpoolerSkript(status: printerStatusPaused)),
        PrinterState.offline,
      );
      expect(
        await stand(
          const SpoolerSkript(attribute: printerAttributeWorkOffline),
        ),
        PrinterState.offline,
      );
      expect(
        await stand(const SpoolerSkript(vorhanden: false)),
        PrinterState.offline,
      );
      expect(
        await stand(const SpoolerSkript(zustandScheitert: true)),
        PrinterState.unknown,
      );
    });

    test('läuft im echten Isolate (alles Gesendete ist sendbar)', () async {
      final eingang = ReceivePort();
      addTearDown(eingang.close);
      final aufrufe = <String>[];
      eingang.listen((m) => aufrufe.add('$m'));
      final d = SystemDrucker(
        'POS-80C',
        spooler: fakeFabrik(const SpoolerSkript(), melde: eingang.sendPort),
        takt: const Duration(milliseconds: 5),
      );
      await d.print(beispielBon);
      expect(await d.status(), PrinterState.online);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(aufrufe, containsAll(<String>['zustand', 'sende Kasseneck Bon']));
    });

    test('Fehler aus dem echten Isolate kommt vollständig an', () async {
      final d = SystemDrucker(
        'POS-80C',
        spooler: fakeFabrik(const SpoolerSkript(druckerAn: false)),
        takt: const Duration(milliseconds: 5),
        loeschReserve: const Duration(milliseconds: 100),
      );
      await expectLater(
        d.print(beispielBon, timeout: const Duration(milliseconds: 300)),
        throwsA(
          isA<PrinterFailure>()
              .having((f) => f.code, 'code', errorPrintTimeout)
              .having((f) => f.mayHavePrinted, 'mayHavePrinted', isFalse),
        ),
      );
    });

    test(
      'abort bricht ein noch beobachteter Auftrag ab und löscht ihn',
      () async {
        final s = FakeSpooler(const SpoolerSkript(druckerAn: false));
        final d = SystemDrucker(
          'POS-80C',
          spooler: () => s,
          lauf: imSelbenIsolat,
          takt: const Duration(milliseconds: 5),
        );
        final druck = d.print(
          beispielBon,
          timeout: const Duration(seconds: 30),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await d.abort();
        await expectLater(druck, throwsA(isA<PrinterFailure>()));
        expect(s.liegend, 0);
      },
    );
  });

  group('Liste der Systemdrucker', () {
    const pos = SpoolerDrucker(
      name: 'POS-80C',
      anschluss: 'USB001',
      treiber: 'POS-80C',
      raw: RawEignung.ok,
    );

    test('ausgeblendet: PDF, XPS, OneNote, Fax und Datei-Anschlüsse', () {
      for (final anschluss in ausgeblendeteAnschluesse) {
        expect(
          ausgeblendet(anschluss: anschluss.toUpperCase(), treiber: 'X'),
          isTrue,
          reason: anschluss,
        );
      }
      for (final treiber in <String>[
        'Microsoft Print To PDF',
        'Microsoft XPS Document Writer v4',
        'Send to Microsoft OneNote 16 Driver',
        'Microsoft Shared Fax Driver',
      ]) {
        expect(
          ausgeblendet(anschluss: 'USB001', treiber: treiber),
          isTrue,
          reason: treiber,
        );
      }
      expect(ausgeblendet(anschluss: 'USB001', treiber: 'POS-80C'), isFalse);
    });

    test('Bondrucker-Muster ohne Groß/Klein, nur mit USB-Anschluss', () {
      for (final name in <String>[
        'POS-80C',
        'receipt printer',
        'Thermal 80',
        'EPSON TM-T20III Receipt',
        'Star TSP100',
        'MUNBYN ITPP047',
        'Xprinter XP-58',
        'Rongta RP80',
        'HPRT TP805',
        'BIXOLON SRP-350',
        'Citizen CT-S310',
        'Drucker 80mm',
        'Drucker 58MM',
      ]) {
        expect(
          vermutlichBondrucker(name: name, anschluss: 'USB002', treiber: ''),
          isTrue,
          reason: name,
        );
      }
      expect(
        vermutlichBondrucker(
          name: 'POS-80C',
          anschluss: '192.168.0.50',
          treiber: '',
        ),
        isFalse,
        reason: 'nur USB',
      );
      expect(
        vermutlichBondrucker(
          name: 'Brother HL-L2350DW',
          anschluss: 'USB001',
          treiber: 'Brother HL-L2350DW series',
        ),
        isFalse,
      );
      expect(
        vermutlichBondrucker(
          name: 'Kasse',
          anschluss: 'USB001',
          treiber: 'Generic POS Driver',
        ),
        isTrue,
        reason: 'auch der Treibername zählt',
      );
      // Der Windows-Treiber, den die Anleitung für Bondrucker ohne eigenen
      // Treiber nennt: an USB fast immer ein Bon- oder Etikettendrucker.
      expect(
        vermutlichBondrucker(
          name: 'Generic / Text Only',
          anschluss: 'USB001',
          treiber: 'Generic / Text Only',
        ),
        isTrue,
        reason: 'Generic / Text Only an USB',
      );
      expect(
        vermutlichBondrucker(
          name: 'Generic / Text Only',
          anschluss: 'FILE:',
          treiber: 'Generic / Text Only',
        ),
        isFalse,
        reason: 'ohne USB nicht',
      );
    });

    test('Reihenfolge, Felder, configuredId; nichts ausgeschlossen', () {
      final liste = systemDruckerListe(
        <SpoolerDrucker>[
          const SpoolerDrucker(
            name: 'Microsoft Print to PDF',
            anschluss: 'PORTPROMPT:',
            treiber: 'Microsoft Print To PDF',
          ),
          const SpoolerDrucker(
            name: 'Büro',
            anschluss: '192.168.0.20',
            treiber: 'Brother',
            standard: true,
          ),
          const SpoolerDrucker(
            name: 'Etiketten',
            anschluss: 'USB003',
            treiber: 'Brother QL',
          ),
          const SpoolerDrucker(
            name: 'XPS',
            anschluss: 'USB004',
            treiber: 'Kasse v4',
            raw: RawEignung.unsupported,
            status: printerStatusOffline,
          ),
          pos,
        ],
        <PrinterConfig>[
          PrinterConfig(
            id: 'p_abc',
            name: 'Kasse',
            kind: PrinterKind.system,
            host: '',
            port: 0,
            queue: 'pos-80c',
          ),
        ],
      );
      expect(liste.map((d) => d['queue']), <String>[
        'POS-80C',
        'Etiketten',
        'XPS',
        'Büro',
      ]);
      expect(liste.first, <String, Object?>{
        'queue': 'POS-80C',
        'name': 'POS-80C',
        'port': 'USB001',
        'driver': 'POS-80C',
        'default': false,
        'likelyReceipt': true,
        'raw': 'ok',
        'state': 'online',
        'configuredId': 'p_abc',
      });
      expect(liste[2]['raw'], 'unsupported');
      expect(liste[2]['state'], 'offline');
      expect(liste[3]['default'], isTrue);
      expect(liste[3]['configuredId'], isNull);
    });

    test('leere Liste ist gültig', () {
      expect(systemDruckerListe(const <SpoolerDrucker>[], const []), isEmpty);
    });
  });
}
