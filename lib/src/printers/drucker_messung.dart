/// Messung einer Druckerwarteschlange (`kasseneck-connect drucker-messen`):
/// was Windows oder CUPS meldet, während jemand den Drucker aussteckt, das
/// Papier herausnimmt, den Deckel öffnet oder einen Bon druckt.
///
/// Für die Abnahme vor dem ersten Release und für jeden neuen Bondrucker:
/// erst mit diesen Zahlen steht fest, welche Bits ein Gerät wirklich setzt
/// (Spec, Abschnitt „Messung“). Geschrieben wird nur bei einer Änderung, je
/// Zeile die Zeit seit Beginn, der Zustand der Warteschlange und jeder
/// Auftrag. Nie Beleginhalt: Aufträge tragen nur ihren Dokumentnamen.
library;

import 'dart:async';

import 'spooler.dart';

/// Namen der Bits einer Warteschlange (`PRINTER_STATUS_*`).
const Map<int, String> druckerBitNamen = <int, String>{
  printerStatusPaused: 'PAUSED',
  printerStatusError: 'ERROR',
  printerStatusPendingDeletion: 'PENDING_DELETION',
  0x00000008: 'PAPER_JAM',
  printerStatusPaperOut: 'PAPER_OUT',
  0x00000020: 'MANUAL_FEED',
  0x00000040: 'PAPER_PROBLEM',
  printerStatusOffline: 'OFFLINE',
  0x00000100: 'IO_ACTIVE',
  0x00000200: 'BUSY',
  0x00000400: 'PRINTING',
  0x00000800: 'OUTPUT_BIN_FULL',
  printerStatusNotAvailable: 'NOT_AVAILABLE',
  0x00002000: 'WAITING',
  0x00004000: 'PROCESSING',
  0x00008000: 'INITIALIZING',
  0x00010000: 'WARMING_UP',
  0x00020000: 'TONER_LOW',
  0x00040000: 'NO_TONER',
  0x00080000: 'PAGE_PUNT',
  0x00100000: 'USER_INTERVENTION',
  0x00200000: 'OUT_OF_MEMORY',
  printerStatusDoorOpen: 'DOOR_OPEN',
  0x00800000: 'SERVER_UNKNOWN',
  0x01000000: 'POWER_SAVE',
};

/// Namen der Bits eines Auftrags (`JOB_STATUS_*`).
const Map<int, String> auftragBitNamen = <int, String>{
  jobStatusPaused: 'PAUSED',
  jobStatusError: 'ERROR',
  jobStatusDeleting: 'DELETING',
  jobStatusSpooling: 'SPOOLING',
  jobStatusPrinting: 'PRINTING',
  jobStatusOffline: 'OFFLINE',
  jobStatusPaperOut: 'PAPEROUT',
  jobStatusPrinted: 'PRINTED',
  jobStatusDeleted: 'DELETED',
  jobStatusBlockedDevq: 'BLOCKED_DEVQ',
  jobStatusUserIntervention: 'USER_INTERVENTION',
  jobStatusRestart: 'RESTART',
  jobStatusComplete: 'COMPLETE',
  jobStatusRetained: 'RETAINED',
  jobStatusRenderingLocally: 'RENDERING_LOCALLY',
};

/// `0x2014 RETAINED|PRINTING|DELETING`; unbekannte Bits als Hexzahl.
String bitsText(int wert, Map<int, String> namen) {
  final hex = '0x${wert.toRadixString(16)}';
  if (wert == 0) return '$hex -';
  final teile = <String>[];
  var rest = wert;
  for (final e in namen.entries) {
    if (wert & e.key != 0) {
      teile.add(e.value);
      rest &= ~e.key;
    }
  }
  if (rest != 0) teile.add('0x${rest.toRadixString(16)}');
  return '$hex ${teile.join('|')}';
}

/// Eine Zeile zum Zustand: Bits mit Namen, Rohwerte, jeder Auftrag.
String messZeile(WarteschlangenZustand z, List<SpoolerAuftrag> auftraege) {
  if (!z.vorhanden) {
    return 'Warteschlange fehlt${z.roh == null ? '' : ' (${z.roh})'}';
  }
  final b = StringBuffer('Warteschlange ')
    ..write(bitsText(z.status, druckerBitNamen))
    ..write(', Attribute 0x${z.attribute.toRadixString(16)}');
  if (z.offlineGemeldet) b.write(', offline gemeldet');
  if (z.roh != null) b.write(' (${z.roh})');
  b.write(' · Aufträge ${auftraege.length}');
  for (final a in auftraege) {
    b.write(' · ${a.id} ${bitsText(a.status, auftragBitNamen)}');
    if (a.dokument != null) b.write(' „${a.dokument}“');
    if (a.roh != null) b.write(' (${a.roh})');
  }
  return b.toString();
}

/// Die Drucker zur Auswahl, eine Zeile je Warteschlange.
List<String> messListe(List<SpoolerDrucker> drucker) => <String>[
  for (final d in drucker)
    '„${d.name}“'
        '${d.anzeigename == null || d.anzeigename == d.name ? '' : ' (${d.anzeigename})'}'
        ' · Anschluss ${d.anschluss.isEmpty ? '-' : d.anschluss}'
        ' · Treiber ${d.treiber.isEmpty ? '-' : d.treiber} · RAW ${d.raw.wireName}'
        ' · ${bitsText(d.status, druckerBitNamen)}'
        '${d.offlineGemeldet ? ', offline gemeldet' : ''}'
        ' · Aufträge ${d.auftraege}',
];

/// Fragt [queue] alle [takt] ab, bis [dauer] um ist oder [abbruch] kommt,
/// und gibt jede Änderung an [ausgabe]. Liefert die Zahl der Zeilen.
///
/// [vergangen] und [warte] sind Nahtstellen für Tests (gestellte Uhr).
Future<int> messeWarteschlange(
  Spooler spooler,
  String queue, {
  required void Function(String zeile) ausgabe,
  Duration dauer = const Duration(minutes: 2),
  Duration takt = const Duration(milliseconds: 200),
  Future<void>? abbruch,
  Duration Function()? vergangen,
  Future<void> Function(Duration)? warte,
}) async {
  final uhr = Stopwatch()..start();
  final jetzt = vergangen ?? () => uhr.elapsed;
  final schlafe = warte ?? (d) => Future<void>.delayed(d);
  var abgebrochen = false;
  unawaited(abbruch?.then((_) => abgebrochen = true));
  String? letzte;
  var zeilen = 0;
  while (true) {
    final t = jetzt();
    String zeile;
    try {
      final z = spooler.zustand(queue);
      zeile = messZeile(
        z,
        z.vorhanden ? spooler.auftraege(queue) : const <SpoolerAuftrag>[],
      );
    } on SpoolerFehler catch (e) {
      zeile = 'nicht lesbar: $e';
    }
    if (zeile != letzte) {
      ausgabe('${messZeit(t)}  $zeile');
      letzte = zeile;
      zeilen++;
    }
    if (abgebrochen || t >= dauer) return zeilen;
    await schlafe(takt);
  }
}

/// `+12.345 s`: Zeit seit Beginn der Messung.
String messZeit(Duration t) {
  final ms = t.inMilliseconds;
  return '+${ms ~/ 1000}.${(ms % 1000).toString().padLeft(3, '0')} s';
}

/// Ein kurzer Testbon (ESC/POS, nur ASCII): Kopfzeile, Uhrzeit, Vorschub,
/// Schnitt. Druckt ein Drucker ohne ESC/POS, kommen ein paar Zeichen Text.
List<int> messTestbon(DateTime zeit) {
  String zwei(int n) => n.toString().padLeft(2, '0');
  final text =
      'Kasseneck Connect\n'
      'Messung der Warteschlange\n'
      '${zwei(zeit.hour)}:${zwei(zeit.minute)}:${zwei(zeit.second)}\n';
  return <int>[
    0x1B, 0x40, // ESC @: Grundstellung
    ...text.codeUnits,
    0x0A, 0x0A, 0x0A, 0x0A,
    0x1D, 0x56, 0x42, 0x00, // GS V 66 0: Vorschub und Schnitt
  ];
}
