/// Druckerwarteschlange des Betriebssystems (`kind: system`, ab 1.6.0).
///
/// Windows und macOS: ein Bondrucker, der nur USB hat, hängt dort an einer
/// Druckerwarteschlange (Windows: Herstellertreiber oder „Generic / Text
/// Only“; macOS: CUPS mit Herstellertreiber oder „Allgemein“). Connect
/// schickt ihm die ESC/POS-Bytes der Kasse unverändert als Rohdaten (Windows
/// Datentyp RAW, CUPS `application/vnd.cups-raw`) – die Kassenlade (`ESC p`)
/// steckt im Bytestrom und geht mit.
///
/// Hier stehen die Schnittstelle zum Spooler, die Bitwerte aus `winspool.h`
/// und alles, was sich ohne Windows entscheiden und prüfen lässt: Filter,
/// Bondrucker-Muster, Reihenfolge, Deutung der Zustände. Die Bits sind die
/// gemeinsame Sprache: CUPS übersetzt seine Zustände in sie
/// (`spooler_cups.dart`), damit beide Systeme denselben Druckablauf haben.
/// Die echten Aufrufe stehen in `spooler_windows.dart` und
/// `spooler_cups.dart`.
///
/// **Die Bitzuordnung ist vorläufig.** Welche Status-Bits Windows bei einem
/// USB-Bondrucker wirklich setzt (aus, Kabel gezogen, Papier leer, Löschen
/// eines laufenden Auftrags), ist nicht gemessen. Gebaut ist mit der
/// vorsichtigen Auslegung: jeder Auftragsstatus außer Warten, Spoolen und
/// Drucken gilt als Fehler; gemessen und festgezogen wird am Gerät vor dem
/// ersten Release.
library;

import 'dart:typed_data';

import '../config/model.dart';

// --- winspool.h: Zustand der Warteschlange (PRINTER_INFO_2.Status) ---------

const int printerStatusPaused = 0x00000001;
const int printerStatusError = 0x00000002;
const int printerStatusPendingDeletion = 0x00000004;
const int printerStatusPaperOut = 0x00000010;
const int printerStatusOffline = 0x00000080;
const int printerStatusNotAvailable = 0x00001000;
const int printerStatusDoorOpen = 0x00400000;

/// `PRINTER_ATTRIBUTE_WORK_OFFLINE`: „Drucker offline verwenden“ – von Hand
/// gesetzt oder von Windows, wenn der USB-Anschluss verschwindet.
const int printerAttributeWorkOffline = 0x00000400;

// --- winspool.h: Zustand eines Auftrags (JOB_INFO_1.Status) ---------------

const int jobStatusPaused = 0x00000001;
const int jobStatusError = 0x00000002;
const int jobStatusDeleting = 0x00000004;
const int jobStatusSpooling = 0x00000008;
const int jobStatusPrinting = 0x00000010;
const int jobStatusOffline = 0x00000020;
const int jobStatusPaperOut = 0x00000040;
const int jobStatusPrinted = 0x00000080;
const int jobStatusDeleted = 0x00000100;
const int jobStatusBlockedDevq = 0x00000200;
const int jobStatusUserIntervention = 0x00000400;
const int jobStatusRestart = 0x00000800;
const int jobStatusComplete = 0x00001000;
const int jobStatusRetained = 0x00002000;
const int jobStatusRenderingLocally = 0x00004000;

/// Bits, mit denen ein Auftrag „läuft noch“ heißt. Jedes andere Bit ohne
/// [jobStatusPrinted]/[jobStatusComplete] gilt als Fehler (vorsichtige
/// Auslegung, siehe oben) – auch `RESTART`: ein neu gestarteter Auftrag
/// druckte womöglich ein zweites Mal.
const int jobStatusLaeuft =
    jobStatusSpooling |
    jobStatusPrinting |
    jobStatusRetained |
    jobStatusRenderingLocally;

/// Bits eines Auftrags, der fertig ist: er zählt nie als wartend.
const int jobStatusFertig = jobStatusPrinted | jobStatusComplete;

/// Fester Dokumentname in der Windows-Warteschlange und im Ereignisprotokoll –
/// nie Beleginhalt.
const String spoolerDokumentname = 'Kasseneck Bon';

// --- Ausgeblendete Drucker (Konstante mit Test) ---------------------------

/// Anschlüsse, hinter denen kein Bondrucker steht (Druck in eine Datei, Fax,
/// XPS, Nirgendwo). Verglichen ohne Groß-/Kleinschreibung.
const List<String> ausgeblendeteAnschluesse = <String>[
  'PORTPROMPT:',
  'nul:',
  'XPSPort:',
  'SHRFAX:',
  'FILE:',
];

/// Treiber, die mit diesen Namen beginnen, sind keine Drucker im Laden.
const List<String> ausgeblendeteTreiber = <String>[
  'Microsoft Print To PDF',
  'Microsoft XPS Document Writer',
  'Send to Microsoft OneNote',
  'Microsoft Shared Fax',
];

/// Namen und Treiber, die nach Bondrucker aussehen (ohne Groß/Klein). Das
/// Muster bestimmt nur die Reihenfolge und die Gruppe in der Kasse, es
/// schließt nie etwas aus.
const List<String> bondruckerMuster = <String>[
  'POS',
  'Receipt',
  'Thermal',
  'TM-',
  'TSP',
  'MUNBYN',
  'ITPP',
  'Xprinter',
  'XP-',
  'Rongta',
  'HPRT',
  'Bixolon',
  'SRP-',
  'Citizen',
  'CT-S',
  '80mm',
  '58mm',
  // Windows-Treiber für Bondrucker ohne eigenen Treiber (Anleitung); an USB
  // fast immer ein Bon- oder Etikettendrucker.
  'Generic / Text Only',
];

/// Ob ein Drucker mit [anschluss] und [treiber] gar nicht in die Liste gehört.
bool ausgeblendet({required String anschluss, required String treiber}) {
  final a = anschluss.trim().toLowerCase();
  if (ausgeblendeteAnschluesse.any((x) => x.toLowerCase() == a)) return true;
  final t = treiber.trim().toLowerCase();
  return ausgeblendeteTreiber.any((x) => t.startsWith(x.toLowerCase()));
}

/// Ob der Anschluss ein USB-Anschluss ist (`USB001` …).
bool usbAnschluss(String anschluss) =>
    anschluss.trim().toUpperCase().startsWith('USB');

/// Ob Name oder Treiber auf ein Bondrucker-Muster passen.
bool bondruckerName(String name, String treiber) {
  final text = '$name $treiber'.toLowerCase();
  return bondruckerMuster.any((m) => text.contains(m.toLowerCase()));
}

/// `likelyReceipt`: USB-Anschluss und Name oder Treiber nach Bondrucker.
bool vermutlichBondrucker({
  required String name,
  required String anschluss,
  required String treiber,
}) => usbAnschluss(anschluss) && bondruckerName(name, treiber);

// --- Datentypen (alle sendbar: sie gehen zwischen Isolates hin und her) ---

/// Ob der Treiber RAW annimmt (`raw`).
enum RawEignung {
  /// Treiber gelesen, kein XPS-Treiber.
  ok('ok'),

  /// v4-/XPS-Treiber (`PRINTER_DRIVER_XPS`): nimmt kein RAW.
  unsupported('unsupported'),

  /// Treiber nicht lesbar.
  unknown('unknown');

  const RawEignung(this.wireName);

  final String wireName;
}

/// Ein Drucker, wie der Spooler ihn meldet (ungefiltert).
class SpoolerDrucker {
  const SpoolerDrucker({
    required this.name,
    required this.anschluss,
    required this.treiber,
    this.anzeigename,
    this.standard = false,
    this.status = 0,
    this.attribute = 0,
    this.auftraege = 0,
    this.raw = RawEignung.unknown,
    this.offlineGemeldet = false,
  });

  /// Name der Warteschlange (`pPrinterName`, CUPS: Name der Warteschlange
  /// wie `EPSON_TM_T20III`).
  final String name;

  /// Name für Menschen, wo er vom Namen der Warteschlange abweicht (CUPS:
  /// `printer-info`, etwa „EPSON TM-T20III“). Windows: `null`.
  final String? anzeigename;

  /// `pPortName`, etwa `USB001`. CUPS: nur die Art des Anschlusses aus
  /// `device-uri` (`USB`, `socket`, `dnssd` …) – nie die ganze Adresse, sie
  /// trägt Seriennummer und Kennung des Geräts.
  final String anschluss;

  /// `pDriverName`.
  final String treiber;

  /// Standarddrucker des Benutzers.
  final bool standard;

  /// `Status` und `Attributes` aus `PRINTER_INFO_2`.
  final int status;
  final int attribute;

  /// `cJobs`: Aufträge in der Warteschlange.
  final int auftraege;

  final RawEignung raw;

  /// Siehe [WarteschlangenZustand.offlineGemeldet].
  final bool offlineGemeldet;
}

/// Ergebnis von [Spooler.liste]: die lesbaren Drucker und, was nicht lesbar
/// war (für das Log).
class SpoolerListe {
  const SpoolerListe(this.drucker, {this.probleme = const <String>[]});

  final List<SpoolerDrucker> drucker;
  final List<String> probleme;
}

/// Zustand einer Warteschlange (`GetPrinterW`, Stufe 2).
class WarteschlangenZustand {
  const WarteschlangenZustand({
    this.status = 0,
    this.attribute = 0,
    this.auftraege = 0,
    this.anschluss,
    this.treiber,
    this.offlineGemeldet = false,
    this.roh,
  }) : vorhanden = true;

  /// Die Warteschlange gibt es nicht (mehr).
  const WarteschlangenZustand.fehlt({this.roh})
    : vorhanden = false,
      status = 0,
      attribute = 0,
      auftraege = 0,
      anschluss = null,
      treiber = null,
      offlineGemeldet = false;

  final bool vorhanden;
  final int status;
  final int attribute;

  /// `cJobs`.
  final int auftraege;
  final String? anschluss;
  final String? treiber;

  /// Das System meldet den Drucker offline, aber die Meldung kann veraltet
  /// sein (CUPS `offline-report`: bleibt nach dem Ausstecken stehen, bis der
  /// nächste Auftrag läuft). Die Kasse sieht `offline`, gedruckt wird
  /// trotzdem: sperrte die Vorprüfung, liefe nie wieder ein Auftrag, der die
  /// Meldung aufhebt. Ist der Drucker wirklich weg, wartet der Auftrag, und
  /// Schritt 3 und 4 greifen. Windows: immer `false`.
  final bool offlineGemeldet;

  /// Die Rohwerte des Systems für Log und Messung (CUPS: `printer-state`,
  /// `printer-state-reasons`); Windows: `null`, die Bits sind roh.
  final String? roh;

  @override
  String toString() => vorhanden
      ? 'Status 0x${status.toRadixString(16)}, Attribute '
            '0x${attribute.toRadixString(16)}, Aufträge $auftraege'
            '${offlineGemeldet ? ', offline gemeldet' : ''}'
            '${roh == null ? '' : ' ($roh)'}'
      : 'fehlt${roh == null ? '' : ' ($roh)'}';
}

/// Ein Auftrag in der Warteschlange (`EnumJobsW`, Stufe 1).
class SpoolerAuftrag {
  const SpoolerAuftrag(this.id, this.status, {this.dokument, this.roh});

  final int id;
  final int status;

  /// Dokumentname (`pDocument`, CUPS `job-name`); `null`, wenn das System
  /// ihn nicht nennt (fremder Benutzer).
  final String? dokument;

  /// Rohwerte des Systems für Log und Messung (CUPS: `job-state`,
  /// `job-state-reasons`); Windows: `null`.
  final String? roh;

  /// Ob der Auftrag noch zählt (nicht schon gedruckt oder gelöscht).
  bool get wartend => status & (jobStatusFertig | jobStatusDeleted) == 0;

  /// Ein eigener Bon (Dokumentname [spoolerDokumentname]), den das System
  /// gerade löscht: Connect hat ihn nach einem Fehler abgebrochen, das
  /// System ist damit noch nicht fertig (Windows `DELETING`, etwa solange
  /// ein TCP-Anschluss hängt).
  bool get eigenerImLoeschen =>
      wartend &&
      status & jobStatusDeleting != 0 &&
      dokument == spoolerDokumentname;

  @override
  String toString() =>
      'Auftrag $id Status 0x${status.toRadixString(16)}'
      '${dokument == null ? '' : ' „$dokument“'}'
      '${roh == null ? '' : ' ($roh)'}';
}

/// Ein Aufruf an den Spooler ist gescheitert.
class SpoolerFehler implements Exception {
  const SpoolerFehler(
    this.aufruf,
    this.fehlercode, {
    this.jobId,
    this.geschrieben = false,
    this.rawAbgelehnt = false,
  });

  /// Name des Aufrufs (`StartDocPrinterW` …), für Log und Diagnose.
  final String aufruf;

  /// `GetLastError()` direkt danach – nur ein Hinweis (siehe
  /// `spooler_windows.dart`), nie die einzige Grundlage einer Entscheidung.
  final int fehlercode;

  /// Ein schon angelegter Auftrag, den der Aufrufer löschen muss.
  final int? jobId;

  /// Ob schon mindestens ein `WritePrinter` Bytes übernommen hat.
  final bool geschrieben;

  /// Der Treiber nimmt den Datentyp RAW nicht (`ERROR_INVALID_DATATYPE`).
  final bool rawAbgelehnt;

  @override
  String toString() =>
      'SpoolerFehler($aufruf, $fehlercode'
      '${jobId == null ? '' : ', Auftrag $jobId'})';
}

/// Die Aufrufe an die Druckerwarteschlange.
///
/// **Synchron und nur in einem eigenen Isolate.** Die echte Umsetzung ruft
/// `winspool.drv` über FFI; `WritePrinter` kann bei „Direkt an den Drucker
/// drucken“ blockieren, und die lokale API von Connect muss dabei antworten.
/// Darum entsteht der Spooler erst im Isolate ([SpoolerFabrik]) und hält
/// seine Griffe nur dort.
abstract interface class Spooler {
  /// Alle lokalen und verbundenen Drucker (`EnumPrintersW`, Stufe 2) samt
  /// Standarddrucker und RAW-Eignung. Ein einzelner unlesbarer Drucker fällt
  /// aus der Liste und steht in [SpoolerListe.probleme].
  SpoolerListe liste();

  /// Zustand der Warteschlange; [WarteschlangenZustand.fehlt], wenn es sie
  /// nicht (mehr) gibt. Wirft [SpoolerFehler], wenn sie nicht lesbar ist.
  WarteschlangenZustand zustand(String queue);

  /// Die Aufträge der Warteschlange. Wirft [SpoolerFehler].
  List<SpoolerAuftrag> auftraege(String queue);

  /// Legt einen Auftrag mit [bytes] als RAW an und schließt das Dokument
  /// (`StartDocPrinterW` … `EndDocPrinter`); liefert die Auftragsnummer. Der
  /// Griff bleibt offen bis [schliesse]. Wirft [SpoolerFehler] – mit
  /// [SpoolerFehler.jobId], wenn der Auftrag schon angelegt war.
  int sende(String queue, Uint8List bytes, String dokumentname);

  /// Status eines Auftrags (`GetJobW`, Stufe 1); `null`, wenn der Spooler ihn
  /// nicht kennt. Wirft [SpoolerFehler].
  int? auftrag(String queue, int jobId);

  /// Löscht einen Auftrag (`SetJobW`, `JOB_CONTROL_DELETE`). Wirft
  /// [SpoolerFehler].
  void loesche(String queue, int jobId);

  /// Gibt alle offenen Griffe frei. Wirft nie.
  void schliesse();
}

/// Baut den Spooler – im Isolate, in dem er benutzt wird. Muss sendbar sein:
/// eine Funktion auf oberster Ebene oder ein Abschluss, der nur sendbare Werte
/// hält.
typedef SpoolerFabrik = Spooler Function();

// --- Liste für GET /v1/printers/system -----------------------------------

/// Zustand einer Warteschlange für die Kasse: `offline` bei den Bits, die
/// auch einen Druck ablehnen ([warteschlangeSperre]) und bei
/// [WarteschlangenZustand.offlineGemeldet], sonst `online`.
String warteschlangenStand(
  int status,
  int attribute, {
  bool offlineGemeldet = false,
}) =>
    offlineGemeldet ||
        attribute & printerAttributeWorkOffline != 0 ||
        status &
                (printerStatusOffline |
                    printerStatusNotAvailable |
                    printerStatusPaused |
                    printerStatusPendingDeletion |
                    printerStatusError) !=
            0
    ? 'offline'
    : 'online';

/// Die Liste für `GET /v1/printers/system`: ohne ausgeblendete Drucker,
/// vermutliche Bondrucker zuerst, dann USB-Anschluss, dann Name; mit der ID,
/// wenn die Warteschlange in Connect schon eingerichtet ist.
List<Map<String, Object?>> systemDruckerListe(
  List<SpoolerDrucker> roh,
  List<PrinterConfig> eingerichtet,
) {
  final sichtbar = roh
      .where((d) => !ausgeblendet(anschluss: d.anschluss, treiber: d.treiber))
      .toList();
  // Beide Namen: CUPS schreibt die Warteschlange mit Unterstrich
  // (`EPSON_TM_T20III`), das Muster `TM-` trifft nur den Anzeigenamen.
  bool bon(SpoolerDrucker d) => vermutlichBondrucker(
    name: '${d.name} ${d.anzeigename ?? ''}',
    anschluss: d.anschluss,
    treiber: d.treiber,
  );
  int rang(SpoolerDrucker d) => bon(d)
      ? 0
      : usbAnschluss(d.anschluss)
      ? 1
      : 2;
  sichtbar.sort((a, b) {
    final r = rang(a).compareTo(rang(b));
    if (r != 0) return r;
    return (a.anzeigename ?? a.name).toLowerCase().compareTo(
      (b.anzeigename ?? b.name).toLowerCase(),
    );
  });
  return <Map<String, Object?>>[
    for (final d in sichtbar)
      <String, Object?>{
        'queue': d.name,
        'name': d.anzeigename ?? d.name,
        'port': d.anschluss,
        'driver': d.treiber,
        'default': d.standard,
        'likelyReceipt': bon(d),
        'raw': d.raw.wireName,
        'state': warteschlangenStand(
          d.status,
          d.attribute,
          offlineGemeldet: d.offlineGemeldet,
        ),
        'configuredId': _eingerichteteId(d.name, eingerichtet),
      },
  ];
}

String? _eingerichteteId(String queue, List<PrinterConfig> eingerichtet) {
  for (final p in eingerichtet) {
    if (p.kind == PrinterKind.system && gleicheWarteschlange(p.queue, queue)) {
      return p.id;
    }
  }
  return null;
}

/// Druckernamen unterscheiden Groß- und Kleinschreibung nicht (Windows und
/// CUPS).
bool gleicheWarteschlange(String? a, String? b) =>
    a != null && b != null && a.trim().toLowerCase() == b.trim().toLowerCase();
