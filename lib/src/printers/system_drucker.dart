/// Treiber für Drucker des Betriebssystems (`kind: system`, ab 1.6.0).
///
/// Leitsatz wie überall in Connect: ein doppelter Bon ist schlimmer als ein
/// fehlender. Windows und CUPS halten einen Auftrag für einen ausgeschalteten
/// Drucker fest und drucken ihn beim Einschalten. Bliebe er liegen, käme der
/// Bon nach dem Nachdruck der Kasse ein zweites Mal. Darum löscht Connect
/// jeden gescheiterten eigenen Auftrag aus der Warteschlange, und
/// `mayHavePrinted: false` gibt es nur, wenn nachweislich nichts hinausging:
/// gelöscht und nie `PRINTING` gesehen.
library;

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:typed_data';

import '../log/logger.dart';
import 'driver.dart';
import 'spooler.dart';
import 'spooler_cups.dart';
import 'spooler_windows.dart';

/// So oft fragt Connect den Stand eines Auftrags ab.
const Duration spoolerTakt = Duration(milliseconds: 150);

/// So viel vom Zeitlimit eines Druckversuchs bleibt fürs Löschen. Die
/// Warteschlange (`queue.dart`) bricht bei Zeitlimit plus `attemptGrace`
/// selbst ab – dann gilt `mayHavePrinted: true`, und ein liegen gebliebener
/// Auftrag druckte später nach.
const Duration spoolerLoeschReserve = Duration(milliseconds: 1500);

/// So lange wartet Connect nach dem Löschen darauf, dass der Auftrag aus der
/// Warteschlange verschwindet.
const Duration spoolerLoeschPruefung = Duration(seconds: 1);

/// Takt, in dem Connect nach dem Löschen nachsieht.
const Duration spoolerLoeschTakt = Duration(milliseconds: 50);

/// Neuer Fehlercode: der Treiber nimmt keinen RAW-Datentyp (v4-/XPS-Treiber).
/// Kein Byte ging hinaus.
const String errorRawUnsupported = 'raw_unsupported';

/// Satz zu [errorRawUnsupported].
const String rawUnsupportedMessage =
    'Der Windows-Treiber dieses Druckers nimmt keine Bon-Daten an. Bitte den '
    'Treiber des Herstellers installieren oder „Generic / Text Only“ wählen.';

/// Satz, wenn die Neuerung `system_printers` abgeschaltet ist.
const String systemDruckerAbgeschaltetMessage =
    'USB-Druck ist in Kasseneck Connect abgeschaltet.';

/// Satz, wenn die Warteschlange in Windows fehlt.
const String warteschlangeFehltMessage =
    'Diesen Drucker gibt es in Windows nicht mehr – bitte neu wählen.';

/// Satz, wenn die Warteschlange offline ist.
const String warteschlangeOfflineMessage =
    'Der Drucker ist in Windows offline oder angehalten. USB-Kabel und Strom '
    'prüfen, dann die Windows-Druckerwarteschlange fortsetzen.';

/// Satz, wenn die Warteschlange angehalten ist.
const String warteschlangeAngehaltenMessage =
    'Die Windows-Druckerwarteschlange dieses Druckers ist angehalten – bitte '
    'dort fortsetzen.';

/// Satz, wenn Connect auf diesem System keine Systemdrucker kennt.
const String systemDruckerNurWindowsMessage =
    'Drucker am Computer gehen mit Kasseneck Connect nur unter Windows und '
    'macOS.';

/// Satz, wenn ein gelöschter Auftrag nie gedruckt hat.
const String auftragGeloeschtMessage =
    'Der Drucker hat den Bon nicht angenommen – er ist aus der '
    'Windows-Druckerwarteschlange gelöscht. Drucker prüfen und erneut drucken.';

/// Satz, wenn noch fremde Aufträge warten.
String wartendeAuftraegeMessage(int anzahl) => anzahl == 1
    ? 'In der Windows-Druckerwarteschlange wartet noch 1 Auftrag. Bitte dort '
          'löschen oder den Drucker einschalten.'
    : 'In der Windows-Druckerwarteschlange warten noch $anzahl Aufträge. Bitte '
          'dort löschen oder den Drucker einschalten.';

/// Satz, wenn nur der eigene, schon abgebrochene Bon noch in der
/// Warteschlange steht (Windows hält ihn auf `DELETING`, solange der
/// Anschluss hängt).
const String eigenerImLoeschenMessage =
    'Der letzte Bon wird in der Windows-Druckerwarteschlange noch '
    'abgebrochen. Drucker einschalten oder kurz warten, dann erneut drucken.';

/// Die Sätze an die Kasse je Betriebssystem. Windows sind die Konstanten
/// oben (byte-gleich zur Spec); der Mac nennt seine Wege („Drucker &
/// Scanner“ in den Systemeinstellungen). Sendbar: ein Enum.
enum SystemTexte {
  windows,
  macos;

  /// Die Sätze für [betriebssystem] (`Platform.operatingSystem`).
  static SystemTexte fuer(String betriebssystem) =>
      betriebssystem == 'macos' ? macos : windows;

  /// Die Warteschlange fehlt.
  String get fehlt => switch (this) {
    windows => warteschlangeFehltMessage,
    macos => 'Diesen Drucker gibt es am Mac nicht mehr – bitte neu wählen.',
  };

  /// Offline (Vorprüfung, Senden, gelöscht nach Offline).
  String get offline => switch (this) {
    windows => warteschlangeOfflineMessage,
    macos =>
      'Der Drucker ist am Mac offline oder angehalten. USB-Kabel und Strom '
          'prüfen, dann in den Systemeinstellungen unter „Drucker & Scanner“ '
          'die Warteschlange fortsetzen.',
  };

  /// Die Warteschlange ist angehalten.
  String get angehalten => switch (this) {
    windows => warteschlangeAngehaltenMessage,
    macos =>
      'Die Druckerwarteschlange dieses Druckers ist am Mac angehalten – '
          'bitte in den Systemeinstellungen unter „Drucker & Scanner“ '
          'fortsetzen.',
  };

  /// Ein gelöschter Auftrag hat nie gedruckt.
  String get geloescht => switch (this) {
    windows => auftragGeloeschtMessage,
    macos =>
      'Der Drucker hat den Bon nicht angenommen – er ist aus der '
          'Druckerwarteschlange des Mac gelöscht. Drucker prüfen und erneut '
          'drucken.',
  };

  /// Nur der eigene, schon abgebrochene Bon steht noch an.
  String get eigenerImLoeschen => switch (this) {
    windows => eigenerImLoeschenMessage,
    macos =>
      'Der letzte Bon wird in der Druckerwarteschlange des Mac noch '
          'abgebrochen. Drucker einschalten oder kurz warten, dann erneut '
          'drucken.',
  };

  /// Es warten noch [anzahl] Aufträge.
  String wartend(int anzahl) => switch (this) {
    windows => wartendeAuftraegeMessage(anzahl),
    macos =>
      anzahl == 1
          ? 'In der Druckerwarteschlange des Mac wartet noch 1 Auftrag. Bitte '
                'dort löschen oder den Drucker einschalten.'
          : 'In der Druckerwarteschlange des Mac warten noch $anzahl Aufträge. '
                'Bitte dort löschen oder den Drucker einschalten.',
  };
}

/// Was vor einem Druck noch in der Warteschlange steht (Schritt 1).
class Wartend {
  const Wartend(this.anzahl, {this.eigeneImLoeschen = 0});

  /// Aufträge, die noch nicht gedruckt oder gelöscht sind.
  final int anzahl;

  /// Davon eigene Bons, die das System gerade löscht
  /// ([SpoolerAuftrag.eigenerImLoeschen]).
  final int eigeneImLoeschen;
}

/// Ein Treiber, dessen Gerät selbst hält und wiederholt: die Warteschlange
/// (`queue.dart`) versucht es nach einem Fehler nicht ein zweites Mal – das
/// verdoppelte nur die Wartezeit der Kasse.
abstract interface class WiederholtSelbst {}

/// Führt [arbeit] in einem eigenen Isolate aus (Vorgabe `Isolate.run`; Tests
/// geben einen Läufer vor, der im selben Isolate rechnet).
typedef Laeufer = Future<R> Function<R>(FutureOr<R> Function() arbeit);

Future<R> _isolateLauf<R>(FutureOr<R> Function() arbeit) =>
    Isolate.run(arbeit, debugName: 'spooler');

/// Der Spooler dieses Systems; `null`, wo es (noch) keinen gibt.
SpoolerFabrik? standardSpooler() => Platform.isWindows
    ? windowsSpooler
    : Platform.isMacOS
    ? cupsSpooler
    : null;

/// Ergebnis eines Druckablaufs. Sendbar: es kommt aus dem Isolate zurück.
class SpoolErgebnis {
  const SpoolErgebnis.gedruckt({this.jobId, this.protokoll = const <String>[]})
    : ok = true,
      code = null,
      meldung = null,
      detail = null,
      mayHavePrinted = false;

  const SpoolErgebnis.fehler(
    String this.code,
    String this.meldung, {
    this.detail,
    this.mayHavePrinted = false,
    this.jobId,
    this.protokoll = const <String>[],
  }) : ok = false;

  final bool ok;
  final String? code;
  final String? meldung;
  final String? detail;
  final bool mayHavePrinted;
  final int? jobId;

  /// Logzeilen aus dem Isolate: Warteschlange, Auftrag, Dauer, Status-Bits,
  /// Ergebnis – nie Bytes, nie Beleginhalt.
  final List<String> protokoll;

  PrinterFailure? get fehler => ok
      ? null
      : PrinterFailure(
          code!,
          meldung!,
          detail: detail,
          mayHavePrinted: mayHavePrinted,
        );
}

/// Schritt 1: was die Warteschlange vor dem ersten Byte sagt; `null`, wenn
/// gedruckt werden darf. [wartend] zählt die Aufträge, die noch nicht
/// gedruckt sind (nur gerufen, wenn `cJobs > 0`).
///
/// Ein eigener Bon, den das System noch löscht, sperrt wie jeder andere: der
/// neue Bon stünde hinter ihm, und ob der alte doch noch hinausgeht, weiß
/// niemand. Nur der Satz ist ein anderer – der Auftrag ist ja nicht fremd.
///
/// Schweigen des Treibers heißt nicht „bereit“, sondern nichts: Papier und
/// Deckel sperren nur, wenn das Bit gesetzt ist.
/// [WarteschlangenZustand.offlineGemeldet] sperrt nie (siehe dort).
SpoolErgebnis? warteschlangeSperre(
  WarteschlangenZustand zustand,
  Wartend Function() wartend, {
  SystemTexte texte = SystemTexte.windows,
}) {
  final detail = 'Warteschlange: $zustand';
  if (!zustand.vorhanden) {
    return SpoolErgebnis.fehler(
      errorPrinterOffline,
      texte.fehlt,
      detail: detail,
    );
  }
  if (zustand.auftraege > 0) {
    final w = wartend();
    if (w.anzahl > 0) {
      return SpoolErgebnis.fehler(
        errorPrinterNotReady,
        w.eigeneImLoeschen == w.anzahl
            ? texte.eigenerImLoeschen
            : texte.wartend(w.anzahl),
        detail: detail,
      );
    }
  }
  final s = zustand.status;
  if (s & printerStatusPaused != 0) {
    return SpoolErgebnis.fehler(
      errorPrinterOffline,
      texte.angehalten,
      detail: detail,
    );
  }
  if (zustand.attribute & printerAttributeWorkOffline != 0 ||
      s &
              (printerStatusOffline |
                  printerStatusNotAvailable |
                  printerStatusPendingDeletion) !=
          0) {
    return SpoolErgebnis.fehler(
      errorPrinterOffline,
      texte.offline,
      detail: detail,
    );
  }
  // Papier und Deckel vor dem allgemeinen Fehlerbit: Windows setzt zu ihnen
  // meist auch ERROR, der genauere Satz hilft mehr.
  if (s & printerStatusPaperOut != 0) {
    return SpoolErgebnis.fehler(errorPaperOut, _paperOut, detail: detail);
  }
  if (s & printerStatusDoorOpen != 0) {
    return SpoolErgebnis.fehler(errorCoverOpen, _coverOpen, detail: detail);
  }
  if (s & printerStatusError != 0) {
    return SpoolErgebnis.fehler(
      errorPrinterOffline,
      texte.offline,
      detail: detail,
    );
  }
  return null;
}

const String _paperOut = 'Drucker: Papier leer – neue Rolle einlegen.';
const String _coverOpen = 'Drucker: Deckel offen – bitte schließen.';

/// Wie viele Aufträge der Warteschlange noch nicht gedruckt sind, davon
/// eigene im Löschen. Ist die Liste nicht lesbar, zählt jeder Auftrag
/// (`cJobs`) als fremd.
///
/// Warum nicht einfach `cJobs`: ein eben gedruckter Auftrag steht noch einen
/// Augenblick mit `COMPLETE` in der Warteschlange (mit „Gedruckte Dokumente
/// behalten“ sogar dauerhaft). Der nächste Bon direkt danach scheiterte sonst
/// an seinem eigenen Vorgänger.
Wartend wartendeAuftraege(Spooler spooler, String queue, int cJobs) {
  try {
    final wartend = spooler.auftraege(queue).where((a) => a.wartend).toList();
    return Wartend(
      wartend.length,
      eigeneImLoeschen: wartend.where((a) => a.eigenerImLoeschen).length,
    );
  } on Object {
    return Wartend(cJobs);
  }
}

/// Der ganze Druck über den Spooler (Schritte 1 bis 4 der Spec). Läuft im
/// Isolate des Auftrags und wirft nie.
///
/// [beobachten] zählt ab dem Eintritt in den Treiber: liefert `sende` erst
/// danach (blockierendes `WritePrinter`), geht es sofort ans Abbrechen.
Future<SpoolErgebnis> spoolerDruck(
  Spooler spooler,
  String queue,
  Uint8List bytes, {
  required Duration beobachten,
  Duration takt = spoolerTakt,
  Duration loeschPruefung = spoolerLoeschPruefung,
  Duration loeschTakt = spoolerLoeschTakt,
  SystemTexte texte = SystemTexte.windows,
  Duration Function()? vergangen,
  Future<void> Function(Duration dauer)? warte,
  bool Function()? abgebrochen,
}) async {
  final uhr = Stopwatch()..start();
  final zeit = vergangen ?? () => uhr.elapsed;
  final warten = warte ?? (d) => Future<void>.delayed(d);
  final log = <String>[];
  final name = '„$queue“';
  int? jobId;
  var geschrieben = false;
  var druckend = false;
  var code = errorPrintTimeout;

  SpoolErgebnis fertig(SpoolErgebnis e) {
    if (e.ok) {
      log.add(
        'Warteschlange $name: Auftrag $jobId gedruckt nach '
        '${zeit().inMilliseconds} ms.',
      );
      return SpoolErgebnis.gedruckt(jobId: jobId, protokoll: log);
    }
    log.add(
      'Warteschlange $name: Auftrag ${jobId ?? '-'} ${e.code}'
      '${e.mayHavePrinted ? ' (vielleicht gedruckt)' : ''} nach '
      '${zeit().inMilliseconds} ms'
      '${e.detail == null ? '' : ' – ${e.detail}'}.',
    );
    return SpoolErgebnis.fehler(
      e.code!,
      e.meldung!,
      detail: e.detail,
      mayHavePrinted: e.mayHavePrinted,
      jobId: jobId,
      protokoll: log,
    );
  }

  /// Schritt 4: eigenen Auftrag löschen; `false` nur, wenn gelöscht und nie
  /// `PRINTING` gesehen.
  Future<SpoolErgebnis> abbrechen(String grund) async {
    final id = jobId!;
    try {
      spooler.loesche(queue, id);
    } on Object catch (e) {
      return fertig(
        SpoolErgebnis.fehler(
          code,
          unconfirmedPrintMessage,
          detail: '$grund; Löschen gescheitert: $e',
          mayHavePrinted: true,
        ),
      );
    }
    final bis = zeit() + loeschPruefung;
    while (true) {
      int? status;
      try {
        status = spooler.auftrag(queue, id);
      } on Object catch (e) {
        return fertig(
          SpoolErgebnis.fehler(
            code,
            unconfirmedPrintMessage,
            detail: '$grund; nach dem Löschen unlesbar: $e',
            mayHavePrinted: true,
          ),
        );
      }
      if (status != null && status & jobStatusFertig != 0) {
        // Er war schneller als das Löschen: gedruckt.
        return fertig(const SpoolErgebnis.gedruckt());
      }
      if (status == null || status & jobStatusDeleted != 0) break;
      if (status & jobStatusPrinting != 0) druckend = true;
      if (zeit() >= bis) {
        return fertig(
          SpoolErgebnis.fehler(
            code,
            unconfirmedPrintMessage,
            detail:
                '$grund; nach dem Löschen noch da (Status '
                '0x${status.toRadixString(16)})',
            mayHavePrinted: true,
          ),
        );
      }
      await warten(loeschTakt);
    }
    log.add('Warteschlange $name: Auftrag $id gelöscht ($grund).');
    if (druckend) {
      return fertig(
        SpoolErgebnis.fehler(
          code,
          unconfirmedPrintMessage,
          detail: '$grund; der Drucker hatte schon begonnen',
          mayHavePrinted: true,
        ),
      );
    }
    return fertig(
      SpoolErgebnis.fehler(code, switch (code) {
        errorPaperOut => _paperOut,
        errorPrinterOffline => texte.offline,
        _ => texte.geloescht,
      }, detail: grund),
    );
  }

  try {
    // 1. Vorprüfung: kein Byte hinaus.
    final WarteschlangenZustand zustand;
    try {
      zustand = spooler.zustand(queue);
    } on Object catch (e) {
      return fertig(
        SpoolErgebnis.fehler(
          errorPrinterOffline,
          texte.offline,
          detail: 'Warteschlange nicht lesbar: $e',
        ),
      );
    }
    final sperre = warteschlangeSperre(
      zustand,
      () => wartendeAuftraege(spooler, queue, zustand.auftraege),
      texte: texte,
    );
    if (sperre != null) return fertig(sperre);

    // 2. Senden.
    try {
      jobId = spooler.sende(queue, bytes, spoolerDokumentname);
      geschrieben = true;
      log.add(
        'Warteschlange $name: Auftrag $jobId angelegt '
        '(${bytes.length} Bytes, ${zeit().inMilliseconds} ms).',
      );
    } on SpoolerFehler catch (e) {
      jobId = e.jobId;
      geschrieben = e.geschrieben;
      if (!e.geschrieben) {
        // Vor dem ersten Byte: nichts kann gedruckt sein. Ein angelegter,
        // leerer Auftrag wird trotzdem gelöscht.
        if (e.jobId case final id?) {
          try {
            spooler.loesche(queue, id);
          } on Object catch (l) {
            log.add(
              'Warteschlange $name: leerer Auftrag $id nicht gelöscht: '
              '$l',
            );
          }
        }
        return fertig(
          e.rawAbgelehnt
              ? SpoolErgebnis.fehler(
                  errorRawUnsupported,
                  rawUnsupportedMessage,
                  detail: '$e',
                )
              : SpoolErgebnis.fehler(
                  errorPrinterOffline,
                  texte.offline,
                  detail: '$e',
                ),
        );
      }
      code = errorPrinterOffline;
      if (jobId == null) {
        return fertig(
          SpoolErgebnis.fehler(
            code,
            unconfirmedPrintMessage,
            detail: '$e',
            mayHavePrinted: true,
          ),
        );
      }
      // Nach dem ersten Byte: Windows kann schon während des Spoolens
      // drucken. Regel aus Schritt 4.
      druckend = _kannGedrucktHaben(spooler, queue, jobId);
      return await abbrechen('$e');
    }

    // 3. Beobachten.
    var letzterStatus = -1;
    String grund;
    while (true) {
      final int? status;
      try {
        status = spooler.auftrag(queue, jobId);
      } on Object catch (e) {
        druckend = true; // Stand unlesbar: offen, ob er druckte.
        grund = 'Stand unlesbar: $e';
        break;
      }
      if (status == null || status & jobStatusFertig != 0) {
        return fertig(const SpoolErgebnis.gedruckt());
      }
      if (status != letzterStatus) {
        log.add(
          'Warteschlange $name: Auftrag $jobId Status '
          '0x${status.toRadixString(16)} (${zeit().inMilliseconds} ms).',
        );
        letzterStatus = status;
      }
      if (status & jobStatusPrinting != 0) druckend = true;
      if (status & ~jobStatusLaeuft != 0) {
        code = status & jobStatusPaperOut != 0
            ? errorPaperOut
            : errorPrinterOffline;
        grund = 'Fehlerstatus 0x${status.toRadixString(16)}';
        break;
      }
      if (abgebrochen?.call() ?? false) {
        grund = 'abgebrochen';
        break;
      }
      if (zeit() >= beobachten) {
        grund = 'Zeit um nach ${zeit().inMilliseconds} ms';
        break;
      }
      await warten(takt);
    }

    // 4. Abbrechen.
    return await abbrechen(grund);
  } on Object catch (e) {
    // Fremde Ausnahme: nach dem ersten Byte gilt die Regel aus Schritt 4,
    // davor ist nichts hinaus.
    if (!geschrieben) {
      return fertig(
        SpoolErgebnis.fehler(errorPrinterOffline, texte.offline, detail: '$e'),
      );
    }
    if (jobId != null) {
      try {
        return await abbrechen('$e');
      } on Object {
        // fällt durch
      }
    }
    return fertig(
      SpoolErgebnis.fehler(
        errorPrinterOffline,
        unconfirmedPrintMessage,
        detail: '$e',
        mayHavePrinted: true,
      ),
    );
  } finally {
    spooler.schliesse();
  }
}

/// Nach einem gescheiterten Schreiben: ob der Auftrag schon gedruckt haben
/// kann – er druckt, ist fertig, ist schon weg oder sein Stand ist nicht
/// lesbar. Nur ein Auftrag, der nachweislich noch wartet, zählt als „nein“.
bool _kannGedrucktHaben(Spooler spooler, String queue, int jobId) {
  try {
    final status = spooler.auftrag(queue, jobId);
    return status == null ||
        status & (jobStatusPrinting | jobStatusFertig) != 0;
  } on Object {
    return true;
  }
}

/// Zustand einer Warteschlange für `status()`: `online`, `offline` oder
/// `unknown`. Läuft im Isolate.
String warteschlangeLesen(SpoolerFabrik fabrik, String queue) {
  final spooler = fabrik();
  try {
    final zustand = spooler.zustand(queue);
    if (!zustand.vorhanden) return PrinterState.offline.wireName;
    return warteschlangenStand(
      zustand.status,
      zustand.attribute,
      offlineGemeldet: zustand.offlineGemeldet,
    );
  } on Object {
    return PrinterState.unknown.wireName;
  } finally {
    spooler.schliesse();
  }
}

/// Alle Drucker des Systems (ungefiltert). Läuft im Isolate.
SpoolerListe spoolerListeLesen(SpoolerFabrik fabrik) {
  final spooler = fabrik();
  try {
    return spooler.liste();
  } finally {
    spooler.schliesse();
  }
}

// Die Abschlüsse für den Isolate entstehen nur in diesen Funktionen: ihr
// Kontext hält allein sendbare Werte (nie den Treiber mit seinem Log).

Future<SpoolErgebnis> _druckImIsolat(
  Laeufer lauf,
  SpoolerFabrik fabrik,
  String queue,
  Uint8List bytes,
  Duration beobachten,
  Duration takt,
  SystemTexte texte,
  SendPort abbruchMelden,
) => lauf(() async {
  final abbruch = ReceivePort();
  var abgebrochen = false;
  abbruch.listen((_) => abgebrochen = true);
  abbruchMelden.send(abbruch.sendPort);
  try {
    return await spoolerDruck(
      fabrik(),
      queue,
      bytes,
      beobachten: beobachten,
      takt: takt,
      texte: texte,
      abgebrochen: () => abgebrochen,
    );
  } on Object catch (e) {
    // fabrik() selbst gescheitert (Bibliothek fehlt): nichts hinaus.
    return SpoolErgebnis.fehler(
      errorPrinterOffline,
      texte.offline,
      detail: 'Spooler nicht verfügbar: $e',
    );
  } finally {
    abbruch.close();
  }
});

Future<String> _zustandImIsolat(
  Laeufer lauf,
  SpoolerFabrik fabrik,
  String queue,
) => lauf(() => warteschlangeLesen(fabrik, queue));

/// Liest die Drucker des Systems in einem eigenen Isolate.
Future<SpoolerListe> spoolerListeImIsolat(
  SpoolerFabrik fabrik, {
  Laeufer? lauf,
}) => (lauf ?? _isolateLauf)(() => spoolerListeLesen(fabrik));

/// Ein Drucker des Betriebssystems über seine Warteschlange.
///
/// Implementiert bewusst **nicht** `EndeAbwartbar`: der Spooler reiht selbst,
/// `print_order` ist hier gegenstandslos. [WiederholtSelbst]: die
/// Warteschlange versucht es nach einem Fehler kein zweites Mal.
class SystemDrucker implements PrinterDriver, WiederholtSelbst {
  SystemDrucker(
    this.queue, {
    SpoolerFabrik? spooler,
    Future<bool> Function()? aktiv,
    AgentLog? log,
    Laeufer? lauf,
    SystemTexte? texte,
    this.takt = spoolerTakt,
    this.loeschReserve = spoolerLoeschReserve,
  }) : texte = texte ?? SystemTexte.windows,
       _fabrik = spooler,
       _aktiv = aktiv ?? (() async => true),
       _log = log,
       _lauf = lauf ?? _isolateLauf;

  /// Name der Warteschlange (Windows oder CUPS).
  final String queue;

  /// Die Sätze dieses Systems; die Registry gibt sie nach dem Betriebssystem
  /// des Agenten vor (Vorgabe Windows, wie bis 1.6.0 vorgesehen).
  final SystemTexte texte;

  final SpoolerFabrik? _fabrik;

  /// Ob die Neuerung `system_printers` an ist (je Aufruf frisch gelesen).
  final Future<bool> Function() _aktiv;
  final AgentLog? _log;
  final Laeufer _lauf;

  /// Abfragetakt im Isolate (Tests kürzer).
  final Duration takt;

  /// Was vom Zeitlimit fürs Löschen bleibt.
  final Duration loeschReserve;

  /// Zum Abbrechen eines noch beobachteten Auftrags ([abort]).
  SendPort? _abbruch;

  /// Der laufende Druck; die Warteschlange gibt womöglich vorher auf.
  Future<SpoolErgebnis>? _laufend;

  /// Wartet auf einen Druck, den die Warteschlange schon aufgegeben hat
  /// (Tests, Anhalten). Wirft nie.
  Future<void> get erledigt async {
    try {
      await _laufend;
    } on Object {
      // Ergebnis steht im Log.
    }
  }

  @override
  Future<void> print(
    Uint8List bytes, {
    Duration timeout = defaultPrintTimeout,
  }) async {
    final uhr = Stopwatch()..start();
    if (!await _aktiv()) {
      throw const PrinterFailure(
        errorPrinterOffline,
        systemDruckerAbgeschaltetMessage,
        detail: 'system_printers abgeschaltet',
      );
    }
    final fabrik = _fabrik;
    if (fabrik == null) {
      throw const PrinterFailure(
        errorPrinterOffline,
        systemDruckerNurWindowsMessage,
      );
    }
    final rest = timeout - loeschReserve - uhr.elapsed;
    final rueck = ReceivePort();
    rueck.listen((nachricht) {
      if (nachricht is SendPort) _abbruch = nachricht;
    });
    final SpoolErgebnis ergebnis;
    try {
      final lauf = _druckImIsolat(
        _lauf,
        fabrik,
        queue,
        bytes,
        rest.isNegative ? Duration.zero : rest,
        takt,
        texte,
        rueck.sendPort,
      );
      _laufend = lauf;
      ergebnis = await lauf;
    } on Object catch (e) {
      // Der Isolate selbst ist gescheitert (Absturz, nicht sendbar): ob der
      // Spooler den Auftrag schon hatte, weiß hier niemand.
      _log?.error('Warteschlange „$queue“: Druck im Isolate gescheitert', e);
      throw PrinterFailure(
        errorPrinterOffline,
        unconfirmedPrintMessage,
        detail: '$e',
        mayHavePrinted: true,
      );
    } finally {
      _abbruch = null;
      rueck.close();
    }
    final spaet = uhr.elapsed > timeout;
    for (final zeile in ergebnis.protokoll) {
      _log?.info(zeile);
    }
    if (spaet) {
      // Die Warteschlange hat womöglich schon `mayHavePrinted` gemeldet.
      _log?.warn(
        'Warteschlange „$queue“: Druck erst nach ${uhr.elapsed.inMilliseconds} '
        'ms fertig (${ergebnis.ok ? 'gedruckt' : ergebnis.code}) – nach dem '
        'Zeitlimit.',
      );
    }
    final fehler = ergebnis.fehler;
    if (fehler != null) throw fehler;
  }

  @override
  Future<PrinterState> status({Duration timeout = defaultPrintTimeout}) async {
    try {
      final fabrik = _fabrik;
      if (fabrik == null || !await _aktiv()) return PrinterState.offline;
      final stand = await _zustandImIsolat(
        _lauf,
        fabrik,
        queue,
      ).timeout(timeout, onTimeout: () => PrinterState.unknown.wireName);
      return PrinterState.values.firstWhere(
        (s) => s.wireName == stand,
        orElse: () => PrinterState.unknown,
      );
    } on Object catch (e) {
      _log?.warn('Warteschlange „$queue“: Zustand nicht lesbar: $e');
      return PrinterState.unknown;
    }
  }

  /// Hält nichts offen; ein noch beobachteter Auftrag wird gelöscht (Regel
  /// aus Schritt 4, im Isolate).
  @override
  Future<void> abort() async {
    _abbruch?.send(true);
  }
}
