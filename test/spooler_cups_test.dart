import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:test/test.dart';

import 'support/fake_spooler.dart';

/// Die Übersetzung von CUPS in die gemeinsamen Bits – ohne CUPS, läuft
/// überall. Gegen das echte CUPS: `cups_spooler_test.dart` (macOS).

Future<SpoolErgebnis> _drucke(FakeSpooler spooler) {
  var jetzt = Duration.zero;
  return spoolerDruck(
    spooler,
    spooler.skript.queue,
    Uint8List.fromList('Bäckerei Kornblum\n'.codeUnits),
    beobachten: const Duration(milliseconds: 8500),
    texte: SystemTexte.macos,
    vergangen: () => jetzt,
    warte: (d) async => jetzt += d,
  );
}

void main() {
  group('Zustand der Warteschlange', () {
    test('Schwere fällt weg', () {
      expect(cupsGrund('offline-report'), 'offline');
      expect(cupsGrund('media-empty-error'), 'media-empty');
      expect(cupsGrund('media-low-warning'), 'media-low');
      expect(cupsGrund('paused'), 'paused');
    });

    test('bereit: keine Bits', () {
      final b = cupsDruckerBits(
        zustand: cupsDruckerBereit,
        gruende: const <String>[],
        nimmtAuftraege: true,
      );
      expect(b.status, 0);
      expect(b.offlineGemeldet, isFalse);
    });

    test('angehalten oder nimmt keine Aufträge: sperrt (PAUSED)', () {
      for (final b in [
        cupsDruckerBits(
          zustand: cupsDruckerAngehalten,
          gruende: const <String>[],
          nimmtAuftraege: true,
        ),
        cupsDruckerBits(
          zustand: cupsDruckerBereit,
          gruende: const <String>['paused'],
          nimmtAuftraege: true,
        ),
        cupsDruckerBits(
          zustand: cupsDruckerBereit,
          gruende: const <String>[],
          nimmtAuftraege: false,
        ),
      ]) {
        expect(b.status & printerStatusPaused, isNot(0));
      }
    });

    test('offline-report und shutdown während eines Auftrags: gemeldet, '
        'kein Sperr-Bit', () {
      for (final g in ['offline-report', 'offline', 'shutdown']) {
        final b = cupsDruckerBits(
          zustand: cupsDruckerDruckt,
          gruende: <String>[g],
          nimmtAuftraege: true,
        );
        expect(b.offlineGemeldet, isTrue, reason: g);
        expect(b.status, 0, reason: g);
      }
    });

    test('offline-report im Leerlauf ist von einem früheren Auftrag: nicht '
        'gemeldet (sonst stünde der Drucker nach dem Wiedereinstecken bis zum '
        'nächsten Bon auf offline, und „Nochmal prüfen“ hülfe nicht)', () {
      for (final g in ['offline-report', 'offline', 'shutdown']) {
        final b = cupsDruckerBits(
          zustand: cupsDruckerBereit,
          gruende: <String>[g],
          nimmtAuftraege: true,
        );
        expect(b.offlineGemeldet, isFalse, reason: g);
        expect(b.status, 0, reason: g);
      }
      expect(
        cupsDruckerRoh(3, const <String>['offline-report'], true),
        'printer-state 3, reasons offline-report',
        reason: 'im Rohwert für Log und Messung bleibt sie sichtbar',
      );
    });

    test('Papier, Deckel, Fehler des Geräts: sperren nicht (ebenso '
        'womöglich veraltet), sie stehen nur im Rohwert', () {
      final b = cupsDruckerBits(
        zustand: cupsDruckerBereit,
        gruende: const <String>[
          'media-empty-error',
          'cover-open-report',
          'other-error',
        ],
        nimmtAuftraege: true,
      );
      expect(b.status, 0);
      expect(b.offlineGemeldet, isFalse);
      expect(
        cupsDruckerRoh(3, const <String>['media-empty-error'], true),
        'printer-state 3, reasons media-empty-error',
      );
    });
  });

  group('Stand eines Auftrags', () {
    test('jeder Zustand', () {
      expect(cupsAuftragBits(zustand: cupsAuftragWartet), 0);
      expect(cupsAuftragBits(zustand: cupsAuftragGehalten), jobStatusPaused);
      expect(cupsAuftragBits(zustand: cupsAuftragLaeuft), jobStatusPrinting);
      expect(
        cupsAuftragBits(zustand: cupsAuftragAngehalten),
        jobStatusError | jobStatusPrinting,
      );
      expect(
        cupsAuftragBits(zustand: cupsAuftragAbgebrochen),
        jobStatusDeleted,
      );
      expect(
        cupsAuftragBits(zustand: cupsAuftragAbgewiesen),
        jobStatusDeleted | jobStatusError,
      );
      expect(
        cupsAuftragBits(zustand: cupsAuftragFertig),
        jobStatusPrinted | jobStatusComplete,
      );
    });

    test('unbekannt (CUPS kennt ihn nicht mehr): unklar, nie gedruckt', () {
      final b = cupsAuftragBits(zustand: null);
      expect(b & jobStatusFertig, 0);
      expect(b & jobStatusPrinting, isNot(0));
      expect(b & jobStatusError, isNot(0));
    });

    test('auf dem Weg zum Abbruch: DELETING', () {
      expect(
        cupsAuftragBits(
          zustand: cupsAuftragLaeuft,
          gruende: const <String>['processing-to-stop-point'],
        ),
        jobStatusPrinting | jobStatusDeleting,
      );
      final eigener = SpoolerAuftrag(
        3,
        cupsAuftragBits(
          zustand: cupsAuftragLaeuft,
          gruende: const <String>['job-canceled-by-user'],
        ),
        dokument: spoolerDokumentname,
      );
      expect(eigener.eigenerImLoeschen, isTrue);
      expect(
        SpoolerAuftrag(
          4,
          jobStatusPrinting | jobStatusDeleting,
          dokument: 'Rechnung.pdf',
        ).eigenerImLoeschen,
        isFalse,
      );
    });
  });

  group('Druckablauf mit den Ständen von CUPS', () {
    test(
      'Auftrag verschwindet (unbekannt): vielleicht gedruckt, nie Erfolg',
      () async {
        final e = await _drucke(
          FakeSpooler(
            SpoolerSkript(verlauf: <int?>[cupsAuftragBits(zustand: null)]),
          ),
        );
        expect(e.ok, isFalse);
        expect(e.mayHavePrinted, isTrue);
      },
    );

    test('von jemand anderem abgebrochen: vielleicht gedruckt', () async {
      final e = await _drucke(
        FakeSpooler(
          SpoolerSkript(
            verlauf: <int?>[
              cupsAuftragBits(zustand: cupsAuftragLaeuft),
              cupsAuftragBits(zustand: cupsAuftragAbgebrochen),
            ],
            nachLoeschen: <int?>[
              cupsAuftragBits(zustand: cupsAuftragAbgebrochen),
            ],
          ),
        ),
      );
      expect(e.ok, isFalse);
      expect(e.mayHavePrinted, isTrue);
    });

    test('fertig: gedruckt', () async {
      final e = await _drucke(
        FakeSpooler(
          SpoolerSkript(
            verlauf: <int?>[
              cupsAuftragBits(zustand: cupsAuftragWartet),
              cupsAuftragBits(zustand: cupsAuftragLaeuft),
              cupsAuftragBits(zustand: cupsAuftragFertig),
            ],
          ),
        ),
      );
      expect(e.ok, isTrue);
    });

    test('gehalten, nie gelaufen: gelöscht, sicher nicht gedruckt', () async {
      final s = FakeSpooler(
        SpoolerSkript(
          verlauf: <int?>[cupsAuftragBits(zustand: cupsAuftragGehalten)],
          nachLoeschen: <int?>[
            cupsAuftragBits(zustand: cupsAuftragAbgebrochen),
          ],
        ),
      );
      final e = await _drucke(s);
      expect(e.ok, isFalse);
      expect(e.mayHavePrinted, isFalse);
      // Gehalten zählt als Fehler: der Satz sagt „angehalten … fortsetzen“.
      expect(e.meldung, SystemTexte.macos.offline);
      expect(s.aufrufe.where((a) => a.startsWith('loesche')), hasLength(1));
    });

    test('lief, dann Zeit um: gelöscht, vielleicht gedruckt', () async {
      final e = await _drucke(
        FakeSpooler(
          SpoolerSkript(
            verlauf: <int?>[cupsAuftragBits(zustand: cupsAuftragLaeuft)],
            nachLoeschen: <int?>[
              cupsAuftragBits(zustand: cupsAuftragAbgebrochen),
            ],
          ),
        ),
      );
      expect(e.ok, isFalse);
      expect(e.mayHavePrinted, isTrue);
    });
  });

  group('Anschluss, RAW, Liste', () {
    test('Anschluss: nur die Art, nie Adresse oder Seriennummer', () {
      expect(cupsAnschluss('usb://EPSON/TM-T20III?serial=X12345'), 'USB');
      expect(cupsAnschluss('socket://192.168.0.52:9100'), 'socket');
      expect(
        cupsAnschluss('dnssd://Drucker._ipps._tcp.local./?uuid=0000'),
        'dnssd',
      );
      expect(cupsAnschluss(null), '');
      expect(cupsAnschluss('kaputt'), '');
      expect(usbAnschluss(cupsAnschluss('usb://Star/TSP100')), isTrue);
    });

    test('RAW: direkt am Gerät ok, im Netz ohne Treiber offen', () {
      expect(cupsRawEignung('USB'), RawEignung.ok);
      expect(cupsRawEignung('socket'), RawEignung.ok);
      expect(cupsRawEignung('dnssd'), RawEignung.unknown);
      expect(cupsRawEignung('ipp'), RawEignung.unknown);
      expect(cupsRawEignung(''), RawEignung.unknown);
    });

    test('ausgeblendet: Fax, Klasse, nur entdeckt – Werte von einem echten '
        'Mac', () {
      expect(cupsAusgeblendet(0x24101C), isTrue, reason: 'Fax');
      expect(cupsAusgeblendet(0x1009006), isTrue, reason: 'entdeckt');
      expect(cupsAusgeblendet(cupsDruckerKlasse), isTrue);
      expect(cupsAusgeblendet(0xA08F04), isFalse, reason: 'USB-Drucker');
      expect(cupsAusgeblendet(0x420901C), isFalse, reason: 'AirPrint');
    });

    test('Liste: Anzeigename statt Warteschlange, Bondrucker auch über den '
        'Anzeigenamen, offline gemeldet heißt offline', () {
      const epson = SpoolerDrucker(
        name: 'EPSON_TM_T20III',
        anzeigename: 'EPSON TM-T20III',
        anschluss: 'USB',
        treiber: 'EPSON TM-T20III Receipt',
        raw: RawEignung.ok,
      );
      const theke = SpoolerDrucker(
        name: 'Bondrucker_Theke',
        anzeigename: 'POS-80C',
        anschluss: 'USB',
        treiber: 'Generic PostScript Printer',
        raw: RawEignung.ok,
        offlineGemeldet: true,
      );
      const laser = SpoolerDrucker(
        name: 'Buero_Laser',
        anzeigename: 'Büro Laser',
        anschluss: 'USB',
        treiber: 'Generic PCL Laser Printer',
        raw: RawEignung.ok,
      );
      final liste = systemDruckerListe(const [laser, theke, epson], const []);
      expect(liste.map((d) => d['queue']), [
        'EPSON_TM_T20III',
        'Bondrucker_Theke',
        'Buero_Laser',
      ]);
      expect(liste.map((d) => d['name']), [
        'EPSON TM-T20III',
        'POS-80C',
        'Büro Laser',
      ]);
      expect(liste.map((d) => d['likelyReceipt']), [true, true, false]);
      expect(liste.map((d) => d['state']), ['online', 'offline', 'online']);
    });
  });
}
