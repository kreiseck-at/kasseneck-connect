/// Die Druckerwarteschlange von macOS (CUPS) über FFI (`libcups`), Bindungen
/// von Hand wie in `spooler_windows.dart`.
///
/// CUPS spricht IPP: Zustände sind Zahlen und Stichwörter
/// (`printer-state`, `printer-state-reasons`, `job-state`,
/// `job-state-reasons`). Connect übersetzt sie in die Bits aus
/// `spooler.dart` ([cupsDruckerBits], [cupsAuftragBits]), damit Windows und
/// macOS denselben Druckablauf haben (`spoolerDruck`). Die Rohwerte gehen
/// daneben in Log und Messung ([WarteschlangenZustand.roh],
/// [SpoolerAuftrag.roh]).
///
/// Drei Unterschiede zu Windows, die die Übersetzung trägt:
///
/// * **Meldungen des Geräts können veraltet sein.** `offline-report`,
///   `media-empty` und `cover-open` setzt das Backend während eines
///   Auftrags; danach bleiben sie stehen, bis der nächste Auftrag läuft
///   (gesehen: ausgesteckte USB-Drucker stehen im Leerlauf auf
///   `offline-report`). Sperrte die Vorprüfung darauf, liefe nie wieder ein
///   Auftrag, der sie aufhebt. Darum sperrt nur, was der Scheduler selbst
///   entscheidet (angehalten, nimmt keine Aufträge). `offline-report` zeigt
///   die Kasse nur als `offline`, solange ein Auftrag läuft (dann ist die
///   Meldung frisch); gedruckt wird trotzdem.
/// * **Ein Auftrag verschwindet nicht.** CUPS führt erledigte, abgebrochene
///   und gelöschte Aufträge weiter (`completed`, `canceled`, `aborted`). Ein
///   Auftrag, den CUPS nicht (mehr) kennt, gilt deshalb nicht als gedruckt
///   wie unter Windows, sondern als unklar.
/// * **`processing` heißt „vielleicht gedruckt“.** Ob das Backend schon
///   Bytes an den Drucker gab, sagt CUPS nicht; bis zur Messung am Gerät
///   gilt jeder Auftrag, der einmal lief, als womöglich gedruckt.
///
/// Läuft nur in einem eigenen Isolate (siehe `Spooler`). Die Verbindung zum
/// Scheduler (`httpConnect2`) hält der Spooler selbst, statt der
/// Thread-Vorgabe von CUPS: der Isolate wechselt zwischen zwei Abfragen
/// womöglich den Thread. `cupsLastError()` ist je Thread – gelesen wird es
/// darum sofort nach dem Aufruf, im selben synchronen Abschnitt.
library;

import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'spooler.dart';

/// Baut den CUPS-Spooler (sendbar: Funktion auf oberster Ebene).
Spooler cupsSpooler() => CupsSpooler();

// --- cups.h / ipp.h / http.h ---------------------------------------------

/// `printer-type`: Klasse von Druckern.
const int cupsDruckerKlasse = 0x0001;

/// `printer-type`: implizite Klasse.
const int cupsDruckerImplizit = 0x00010000;

/// `printer-type`: Fax.
const int cupsDruckerFax = 0x00040000;

/// `printer-type`: im Netz entdeckt, noch keine eingerichtete Warteschlange.
const int cupsDruckerEntdeckt = 0x01000000;

/// `printer-state`.
const int cupsDruckerBereit = 3;
const int cupsDruckerDruckt = 4;
const int cupsDruckerAngehalten = 5;

/// `job-state`.
const int cupsAuftragWartet = 3;
const int cupsAuftragGehalten = 4;
const int cupsAuftragLaeuft = 5;
const int cupsAuftragAngehalten = 6;
const int cupsAuftragAbgebrochen = 7;
const int cupsAuftragAbgewiesen = 8;
const int cupsAuftragFertig = 9;

/// Format der Rohdaten: CUPS reicht die Bytes ohne Filter ans Backend.
const String cupsRohformat = 'application/vnd.cups-raw';

const int _ippTagOperation = 0x01;
const int _ippTagInteger = 0x21;
const int _ippTagKeyword = 0x44;
const int _ippTagName = 0x42;
const int _ippTagUri = 0x45;

const int _ippOpGetJobAttributes = 0x0009;
const int _ippOpGetJobs = 0x000A;
const int _ippOpGetPrinterAttributes = 0x000B;

const int _ippStatusNotFound = 0x0406;
const int _httpStatusContinue = 100;

/// IPP-Status bis hierher heißt Erfolg.
const int _ippStatusErfolgBis = 0x00FF;

// --- Übersetzung in die gemeinsamen Bits (ohne FFI, mit Test) -----------

/// Ein Stichwort aus `printer-state-reasons` ohne Schwere (`-error`,
/// `-warning`, `-report`).
String cupsGrund(String grund) {
  for (final schwere in const ['-error', '-warning', '-report']) {
    if (grund.endsWith(schwere)) {
      return grund.substring(0, grund.length - schwere.length);
    }
  }
  return grund;
}

/// Zustand einer CUPS-Warteschlange in den Bits aus `spooler.dart`.
///
/// Sperren ([status]) nur, was der Scheduler selbst entscheidet: angehalten
/// (`printer-state` 5, Grund `paused`) oder nimmt keine Aufträge. Was das
/// Gerät meldete, kann veraltet sein (siehe oben): `offline-report` und
/// `shutdown` werden [offlineGemeldet], aber nur, während ein Auftrag läuft
/// (`printer-state` 4). Im Leerlauf stammen sie von einem früheren Auftrag:
/// Nach dem Wiedereinstecken stünde der Drucker sonst bis zum nächsten Bon
/// auf `offline`, und keine Abfrage könnte das aufheben. Der Rest steht nur
/// im Rohwert.
({int status, bool offlineGemeldet}) cupsDruckerBits({
  required int zustand,
  required List<String> gruende,
  required bool nimmtAuftraege,
}) {
  var status = 0;
  var offline = false;
  if (zustand == cupsDruckerAngehalten || !nimmtAuftraege) {
    status |= printerStatusPaused;
  }
  for (final g in gruende) {
    switch (cupsGrund(g)) {
      case 'paused':
        status |= printerStatusPaused;
      case 'offline' || 'shutdown':
        offline = zustand == cupsDruckerDruckt;
    }
  }
  return (status: status, offlineGemeldet: offline);
}

/// Stand eines CUPS-Auftrags in den Bits aus `spooler.dart`; [zustand]
/// `null`: CUPS kennt ihn nicht (mehr) – das gilt als unklar (Fehler und
/// vielleicht gedruckt), nie als gedruckt.
int cupsAuftragBits({required int? zustand, List<String> gruende = const []}) {
  final stopp = gruende.any(
    (g) => g == 'processing-to-stop-point' || g == 'job-canceled-by-user',
  );
  return switch (zustand) {
    cupsAuftragWartet => stopp ? jobStatusDeleting : 0,
    cupsAuftragGehalten => jobStatusPaused,
    cupsAuftragLaeuft => jobStatusPrinting | (stopp ? jobStatusDeleting : 0),
    // Angehalten mitten im Auftrag: ob schon etwas hinausging, weiß niemand.
    cupsAuftragAngehalten => jobStatusError | jobStatusPrinting,
    cupsAuftragAbgebrochen => jobStatusDeleted,
    cupsAuftragAbgewiesen => jobStatusDeleted | jobStatusError,
    cupsAuftragFertig => jobStatusPrinted | jobStatusComplete,
    _ => jobStatusError | jobStatusPrinting,
  };
}

/// Die Art des Anschlusses aus `device-uri` – nie die ganze Adresse (sie
/// trägt Seriennummer und Kennung des Geräts). USB heißt `USB` wie der
/// Windows-Anschluss `USB001` ([usbAnschluss]).
String cupsAnschluss(String? deviceUri) {
  if (deviceUri == null) return '';
  final i = deviceUri.indexOf(':');
  if (i <= 0) return '';
  final art = deviceUri.substring(0, i).toLowerCase();
  return art == 'usb' ? 'USB' : art;
}

/// Ob Rohdaten an dieser Warteschlange ankommen: direkt am Gerät (USB,
/// Seriell, Socket, LPD) ja; ohne Treiber im Netz (AirPrint, IPP) ist es
/// offen.
RawEignung cupsRawEignung(String anschluss) => switch (anschluss) {
  'USB' || 'socket' || 'serial' || 'parallel' || 'lpd' => RawEignung.ok,
  _ => RawEignung.unknown,
};

/// Ob eine Warteschlange gar nicht in die Liste gehört: Fax, Klasse oder ein
/// nur entdeckter Drucker ohne eingerichtete Warteschlange.
bool cupsAusgeblendet(int druckerTyp) =>
    druckerTyp &
        (cupsDruckerFax |
            cupsDruckerKlasse |
            cupsDruckerImplizit |
            cupsDruckerEntdeckt) !=
    0;

/// Rohwert eines Druckers für Log und Messung.
String cupsDruckerRoh(int zustand, List<String> gruende, bool nimmtAuftraege) =>
    'printer-state $zustand, reasons '
    '${gruende.isEmpty ? '-' : gruende.join(',')}'
    '${nimmtAuftraege ? '' : ', nimmt keine Aufträge'}';

/// Rohwert eines Auftrags für Log und Messung.
String cupsAuftragRoh(int? zustand, List<String> gruende) =>
    'job-state ${zustand ?? 'unbekannt'}, reasons '
    '${gruende.isEmpty ? '-' : gruende.join(',')}';

// --- Strukturen ----------------------------------------------------------

final class _CupsOption extends Struct {
  external Pointer<Utf8> name;
  external Pointer<Utf8> value;
}

final class _CupsDest extends Struct {
  external Pointer<Utf8> name;
  external Pointer<Utf8> instance;
  @Int32()
  external int isDefault;
  @Int32()
  external int numOptions;
  external Pointer<_CupsOption> options;
}

typedef _Http = Pointer<Void>;
typedef _Ipp = Pointer<Void>;
typedef _Attr = Pointer<Void>;

// --- Funktionen ----------------------------------------------------------

class _Cups {
  _Cups(DynamicLibrary l)
    : server = l
          .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'cupsServer',
          ),
      port = l.lookupFunction<Int32 Function(), int Function()>('ippPort'),
      verschluesselung = l.lookupFunction<Int32 Function(), int Function()>(
        'cupsEncryption',
      ),
      benutzer = l
          .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'cupsUser',
          ),
      verbinde = l
          .lookupFunction<
            _Http Function(
              Pointer<Utf8>,
              Int32,
              Pointer<Void>,
              Int32,
              Int32,
              Int32,
              Int32,
              Pointer<Int32>,
            ),
            _Http Function(
              Pointer<Utf8>,
              int,
              Pointer<Void>,
              int,
              int,
              int,
              int,
              Pointer<Int32>,
            )
          >('httpConnect2'),
      trenne = l.lookupFunction<Void Function(_Http), void Function(_Http)>(
        'httpClose',
      ),
      ziele = l
          .lookupFunction<
            Int32 Function(_Http, Pointer<Pointer<_CupsDest>>),
            int Function(_Http, Pointer<Pointer<_CupsDest>>)
          >('cupsGetDests2'),
      zieleFrei = l
          .lookupFunction<
            Void Function(Int32, Pointer<_CupsDest>),
            void Function(int, Pointer<_CupsDest>)
          >('cupsFreeDests'),
      auftragAnlegen = l
          .lookupFunction<
            Int32 Function(
              _Http,
              Pointer<Utf8>,
              Pointer<Utf8>,
              Int32,
              Pointer<Void>,
            ),
            int Function(
              _Http,
              Pointer<Utf8>,
              Pointer<Utf8>,
              int,
              Pointer<Void>,
            )
          >('cupsCreateJob'),
      dokumentBeginnen = l
          .lookupFunction<
            Int32 Function(
              _Http,
              Pointer<Utf8>,
              Int32,
              Pointer<Utf8>,
              Pointer<Utf8>,
              Int32,
            ),
            int Function(
              _Http,
              Pointer<Utf8>,
              int,
              Pointer<Utf8>,
              Pointer<Utf8>,
              int,
            )
          >('cupsStartDocument'),
      schreibe = l
          .lookupFunction<
            Int32 Function(_Http, Pointer<Uint8>, Size),
            int Function(_Http, Pointer<Uint8>, int)
          >('cupsWriteRequestData'),
      dokumentBeenden = l
          .lookupFunction<
            Int32 Function(_Http, Pointer<Utf8>),
            int Function(_Http, Pointer<Utf8>)
          >('cupsFinishDocument'),
      abbrechen = l
          .lookupFunction<
            Int32 Function(_Http, Pointer<Utf8>, Int32, Int32),
            int Function(_Http, Pointer<Utf8>, int, int)
          >('cupsCancelJob2'),
      letzterFehler = l.lookupFunction<Int32 Function(), int Function()>(
        'cupsLastError',
      ),
      neueAnfrage = l.lookupFunction<_Ipp Function(Int32), _Ipp Function(int)>(
        'ippNewRequest',
      ),
      text = l
          .lookupFunction<
            _Attr Function(
              _Ipp,
              Int32,
              Int32,
              Pointer<Utf8>,
              Pointer<Utf8>,
              Pointer<Utf8>,
            ),
            _Attr Function(
              _Ipp,
              int,
              int,
              Pointer<Utf8>,
              Pointer<Utf8>,
              Pointer<Utf8>,
            )
          >('ippAddString'),
      texte = l
          .lookupFunction<
            _Attr Function(
              _Ipp,
              Int32,
              Int32,
              Pointer<Utf8>,
              Int32,
              Pointer<Utf8>,
              Pointer<Pointer<Utf8>>,
            ),
            _Attr Function(
              _Ipp,
              int,
              int,
              Pointer<Utf8>,
              int,
              Pointer<Utf8>,
              Pointer<Pointer<Utf8>>,
            )
          >('ippAddStrings'),
      zahl = l
          .lookupFunction<
            _Attr Function(_Ipp, Int32, Int32, Pointer<Utf8>, Int32),
            _Attr Function(_Ipp, int, int, Pointer<Utf8>, int)
          >('ippAddInteger'),
      anfrage = l
          .lookupFunction<
            _Ipp Function(_Http, _Ipp, Pointer<Utf8>),
            _Ipp Function(_Http, _Ipp, Pointer<Utf8>)
          >('cupsDoRequest'),
      antwortStatus = l
          .lookupFunction<Int32 Function(_Ipp), int Function(_Ipp)>(
            'ippGetStatusCode',
          ),
      ersteAngabe = l
          .lookupFunction<_Attr Function(_Ipp), _Attr Function(_Ipp)>(
            'ippFirstAttribute',
          ),
      naechsteAngabe = l
          .lookupFunction<_Attr Function(_Ipp), _Attr Function(_Ipp)>(
            'ippNextAttribute',
          ),
      angabeName = l
          .lookupFunction<
            Pointer<Utf8> Function(_Attr),
            Pointer<Utf8> Function(_Attr)
          >('ippGetName'),
      anzahl = l.lookupFunction<Int32 Function(_Attr), int Function(_Attr)>(
        'ippGetCount',
      ),
      ganzzahl = l
          .lookupFunction<
            Int32 Function(_Attr, Int32),
            int Function(_Attr, int)
          >('ippGetInteger'),
      wahrheit = l
          .lookupFunction<
            Int32 Function(_Attr, Int32),
            int Function(_Attr, int)
          >('ippGetBoolean'),
      zeichen = l
          .lookupFunction<
            Pointer<Utf8> Function(_Attr, Int32, Pointer<Pointer<Utf8>>),
            Pointer<Utf8> Function(_Attr, int, Pointer<Pointer<Utf8>>)
          >('ippGetString'),
      angabeArt = l.lookupFunction<Int32 Function(_Attr), int Function(_Attr)>(
        'ippGetValueTag',
      ),
      freigeben = l.lookupFunction<Void Function(_Ipp), void Function(_Ipp)>(
        'ippDelete',
      );

  /// macOS: aus dem System-Cache (die Datei liegt nicht auf der Platte);
  /// sonst die übliche Bibliothek von CUPS.
  factory _Cups.laden() => _Cups(
    DynamicLibrary.open(
      Platform.isMacOS ? '/usr/lib/libcups.2.dylib' : 'libcups.so.2',
    ),
  );

  final Pointer<Utf8> Function() server;
  final int Function() port;
  final int Function() verschluesselung;
  final Pointer<Utf8> Function() benutzer;
  final _Http Function(
    Pointer<Utf8>,
    int,
    Pointer<Void>,
    int,
    int,
    int,
    int,
    Pointer<Int32>,
  )
  verbinde;
  final void Function(_Http) trenne;
  final int Function(_Http, Pointer<Pointer<_CupsDest>>) ziele;
  final void Function(int, Pointer<_CupsDest>) zieleFrei;
  final int Function(_Http, Pointer<Utf8>, Pointer<Utf8>, int, Pointer<Void>)
  auftragAnlegen;
  final int Function(
    _Http,
    Pointer<Utf8>,
    int,
    Pointer<Utf8>,
    Pointer<Utf8>,
    int,
  )
  dokumentBeginnen;
  final int Function(_Http, Pointer<Uint8>, int) schreibe;
  final int Function(_Http, Pointer<Utf8>) dokumentBeenden;
  final int Function(_Http, Pointer<Utf8>, int, int) abbrechen;
  final int Function() letzterFehler;
  final _Ipp Function(int) neueAnfrage;
  final _Attr Function(
    _Ipp,
    int,
    int,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
  )
  text;
  final _Attr Function(
    _Ipp,
    int,
    int,
    Pointer<Utf8>,
    int,
    Pointer<Utf8>,
    Pointer<Pointer<Utf8>>,
  )
  texte;
  final _Attr Function(_Ipp, int, int, Pointer<Utf8>, int) zahl;
  final _Ipp Function(_Http, _Ipp, Pointer<Utf8>) anfrage;
  final int Function(_Ipp) antwortStatus;
  final _Attr Function(_Ipp) ersteAngabe;
  final _Attr Function(_Ipp) naechsteAngabe;
  final Pointer<Utf8> Function(_Attr) angabeName;
  final int Function(_Attr) anzahl;
  final int Function(_Attr, int) ganzzahl;
  final int Function(_Attr, int) wahrheit;
  final Pointer<Utf8> Function(_Attr, int, Pointer<Pointer<Utf8>>) zeichen;
  final int Function(_Attr) angabeArt;
  final void Function(_Ipp) freigeben;
}

/// Die Angaben einer IPP-Gruppe (ein Drucker, ein Auftrag): Name → Werte.
typedef _Angaben = Map<String, List<Object>>;

/// Die Druckerwarteschlange von CUPS. Synchron, nur im eigenen Isolate.
class CupsSpooler implements Spooler {
  CupsSpooler() : _c = _Cups.laden();

  final _Cups _c;
  _Http _http = nullptr;

  /// Die Verbindung zum Scheduler; nach einem Fehler beim Senden neu (der
  /// Zustand der alten ist dann offen).
  _Http _verbindung() {
    if (_http != nullptr) return _http;
    final http = _c.verbinde(
      _c.server(),
      _c.port(),
      nullptr,
      0, // AF_UNSPEC
      _c.verschluesselung(),
      1, // blockierend
      30000,
      nullptr,
    );
    if (http == nullptr) {
      throw SpoolerFehler('httpConnect2', _c.letzterFehler());
    }
    return _http = http;
  }

  void _verwerfen() {
    if (_http == nullptr) return;
    _c.trenne(_http);
    _http = nullptr;
  }

  String _druckerUri(String queue) =>
      'ipp://localhost/printers/${Uri.encodeComponent(queue)}';

  /// Eine IPP-Anfrage an die Warteschlange [queue]; liefert die Gruppen der
  /// Antwort (Operation, Drucker, Aufträge) oder `null`, wenn CUPS das Ziel
  /// nicht kennt. Wirft [SpoolerFehler].
  List<_Angaben>? _frage(
    String aufruf,
    int operation,
    String queue, {
    int? jobId,
    String? welcheAuftraege,
    required List<String> angaben,
  }) {
    return using((arena) {
      final c = _c;
      final req = c.neueAnfrage(operation);
      c.text(
        req,
        _ippTagOperation,
        _ippTagUri,
        'printer-uri'.toNativeUtf8(allocator: arena),
        nullptr,
        _druckerUri(queue).toNativeUtf8(allocator: arena),
      );
      if (jobId != null) {
        c.zahl(
          req,
          _ippTagOperation,
          _ippTagInteger,
          'job-id'.toNativeUtf8(allocator: arena),
          jobId,
        );
      }
      c.text(
        req,
        _ippTagOperation,
        _ippTagName,
        'requesting-user-name'.toNativeUtf8(allocator: arena),
        nullptr,
        c.benutzer(),
      );
      if (welcheAuftraege != null) {
        c.text(
          req,
          _ippTagOperation,
          _ippTagKeyword,
          'which-jobs'.toNativeUtf8(allocator: arena),
          nullptr,
          welcheAuftraege.toNativeUtf8(allocator: arena),
        );
      }
      final liste = arena<Pointer<Utf8>>(angaben.length);
      for (var i = 0; i < angaben.length; i++) {
        liste[i] = angaben[i].toNativeUtf8(allocator: arena);
      }
      c.texte(
        req,
        _ippTagOperation,
        _ippTagKeyword,
        'requested-attributes'.toNativeUtf8(allocator: arena),
        angaben.length,
        nullptr,
        liste,
      );
      // cupsDoRequest gibt die Anfrage selbst frei.
      final antwort = c.anfrage(
        _verbindung(),
        req,
        '/'.toNativeUtf8(allocator: arena),
      );
      final fehler = c.letzterFehler();
      if (antwort == nullptr) {
        if (fehler == _ippStatusNotFound) return null;
        throw SpoolerFehler(aufruf, fehler);
      }
      try {
        final status = c.antwortStatus(antwort);
        if (status == _ippStatusNotFound) return null;
        if (status > _ippStatusErfolgBis) throw SpoolerFehler(aufruf, status);
        return _gruppen(antwort);
      } finally {
        c.freigeben(antwort);
      }
    });
  }

  /// Die Gruppen einer Antwort: eine Angabe ohne Namen trennt sie.
  List<_Angaben> _gruppen(_Ipp antwort) {
    final gruppen = <_Angaben>[];
    var aktuell = <String, List<Object>>{};
    for (
      var a = _c.ersteAngabe(antwort);
      a != nullptr;
      a = _c.naechsteAngabe(antwort)
    ) {
      final name = _c.angabeName(a);
      if (name == nullptr) {
        if (aktuell.isNotEmpty) gruppen.add(aktuell);
        aktuell = <String, List<Object>>{};
        continue;
      }
      aktuell[name.toDartString()] = _werte(a);
    }
    if (aktuell.isNotEmpty) gruppen.add(aktuell);
    return gruppen;
  }

  List<Object> _werte(_Attr a) {
    final art = _c.angabeArt(a);
    final n = _c.anzahl(a);
    return <Object>[
      for (var i = 0; i < n; i++)
        switch (art) {
          0x21 || 0x23 => _c.ganzzahl(a, i), // integer, enum
          0x22 => _c.wahrheit(a, i) != 0, // boolean
          _ => _text(_c.zeichen(a, i, nullptr)),
        },
    ];
  }

  static String _text(Pointer<Utf8> p) => p == nullptr ? '' : p.toDartString();

  static int? _zahl(_Angaben g, String name) {
    final w = g[name];
    return w != null && w.isNotEmpty && w.first is int ? w.first as int : null;
  }

  static String? _wort(_Angaben g, String name) {
    final w = g[name];
    return w != null && w.isNotEmpty && w.first is String
        ? w.first as String
        : null;
  }

  static List<String> _woerter(_Angaben g, String name) => <String>[
    for (final w in g[name] ?? const <Object>[])
      if (w is String && w.isNotEmpty && w != 'none') w,
  ];

  static bool _ja(_Angaben g, String name) {
    final w = g[name];
    return w == null || w.isEmpty || w.first != false;
  }

  @override
  SpoolerListe liste() {
    final drucker = <SpoolerDrucker>[];
    final probleme = <String>[];
    final p = calloc<Pointer<_CupsDest>>();
    try {
      final n = _c.ziele(_verbindung(), p);
      try {
        for (var i = 0; i < n; i++) {
          final d = p.value[i];
          if (d.instance != nullptr) continue;
          final name = d.name.toDartString();
          try {
            final o = <String, String>{
              for (var j = 0; j < d.numOptions; j++)
                d.options[j].name.toDartString(): d.options[j].value
                    .toDartString(),
            };
            final typ = int.tryParse(o['printer-type'] ?? '') ?? 0;
            if (cupsAusgeblendet(typ)) continue;
            final zustand =
                int.tryParse(o['printer-state'] ?? '') ?? cupsDruckerBereit;
            final gruende = <String>[
              for (final g in (o['printer-state-reasons'] ?? '').split(','))
                if (g.trim().isNotEmpty && g.trim() != 'none') g.trim(),
            ];
            final nimmt = o['printer-is-accepting-jobs'] != 'false';
            final bits = cupsDruckerBits(
              zustand: zustand,
              gruende: gruende,
              nimmtAuftraege: nimmt,
            );
            final anschluss = cupsAnschluss(o['device-uri']);
            drucker.add(
              SpoolerDrucker(
                name: name,
                anzeigename: o['printer-info'],
                anschluss: anschluss,
                treiber: o['printer-make-and-model'] ?? '',
                standard: d.isDefault != 0,
                status: bits.status,
                offlineGemeldet: bits.offlineGemeldet,
                raw: cupsRawEignung(anschluss),
              ),
            );
          } on Object catch (e) {
            probleme.add('„$name“ nicht lesbar: $e');
          }
        }
      } finally {
        _c.zieleFrei(n, p.value);
      }
    } finally {
      calloc.free(p);
    }
    return SpoolerListe(drucker, probleme: probleme);
  }

  @override
  WarteschlangenZustand zustand(String queue) {
    final gruppen = _frage(
      'Get-Printer-Attributes',
      _ippOpGetPrinterAttributes,
      queue,
      angaben: const [
        'printer-state',
        'printer-state-reasons',
        'printer-is-accepting-jobs',
        'queued-job-count',
        'device-uri',
        'printer-make-and-model',
      ],
    );
    if (gruppen == null) {
      return const WarteschlangenZustand.fehlt(roh: 'CUPS kennt sie nicht');
    }
    final g = gruppen.firstWhere(
      (g) => g.containsKey('printer-state'),
      orElse: () => const <String, List<Object>>{},
    );
    final zustand = _zahl(g, 'printer-state') ?? cupsDruckerBereit;
    final gruende = _woerter(g, 'printer-state-reasons');
    final nimmt = _ja(g, 'printer-is-accepting-jobs');
    final bits = cupsDruckerBits(
      zustand: zustand,
      gruende: gruende,
      nimmtAuftraege: nimmt,
    );
    return WarteschlangenZustand(
      status: bits.status,
      auftraege: _zahl(g, 'queued-job-count') ?? 0,
      anschluss: cupsAnschluss(_wort(g, 'device-uri')),
      treiber: _wort(g, 'printer-make-and-model'),
      offlineGemeldet: bits.offlineGemeldet,
      roh: cupsDruckerRoh(zustand, gruende, nimmt),
    );
  }

  static const List<String> _auftragsAngaben = [
    'job-id',
    'job-state',
    'job-state-reasons',
    'job-name',
  ];

  SpoolerAuftrag _auftragAus(_Angaben g, int id) {
    final zustand = _zahl(g, 'job-state');
    final gruende = _woerter(g, 'job-state-reasons');
    return SpoolerAuftrag(
      id,
      cupsAuftragBits(zustand: zustand, gruende: gruende),
      dokument: _wort(g, 'job-name'),
      roh: cupsAuftragRoh(zustand, gruende),
    );
  }

  @override
  List<SpoolerAuftrag> auftraege(String queue) {
    final gruppen = _frage(
      'Get-Jobs',
      _ippOpGetJobs,
      queue,
      welcheAuftraege: 'not-completed',
      angaben: _auftragsAngaben,
    );
    if (gruppen == null) return const <SpoolerAuftrag>[];
    return <SpoolerAuftrag>[
      for (final g in gruppen)
        if (_zahl(g, 'job-id') case final id?) _auftragAus(g, id),
    ];
  }

  @override
  int sende(String queue, Uint8List bytes, String dokumentname) {
    return using((arena) {
      final http = _verbindung();
      final name = queue.toNativeUtf8(allocator: arena);
      final titel = dokumentname.toNativeUtf8(allocator: arena);
      final jobId = _c.auftragAnlegen(http, name, titel, 0, nullptr);
      if (jobId <= 0) {
        final fehler = _c.letzterFehler();
        _verwerfen();
        throw SpoolerFehler('cupsCreateJob', fehler);
      }
      final beginn = _c.dokumentBeginnen(
        http,
        name,
        jobId,
        titel,
        cupsRohformat.toNativeUtf8(allocator: arena),
        1,
      );
      if (beginn != _httpStatusContinue) {
        _verwerfen();
        throw SpoolerFehler('cupsStartDocument', beginn, jobId: jobId);
      }
      // Ab hier können Bytes beim Scheduler sein.
      final puffer = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
      puffer.asTypedList(bytes.length).setAll(0, bytes);
      final geschrieben = _c.schreibe(http, puffer, bytes.length);
      if (geschrieben != _httpStatusContinue) {
        _verwerfen();
        throw SpoolerFehler(
          'cupsWriteRequestData',
          geschrieben,
          jobId: jobId,
          geschrieben: true,
        );
      }
      final ende = _c.dokumentBeenden(http, name);
      if (ende > _ippStatusErfolgBis) {
        _verwerfen();
        throw SpoolerFehler(
          'cupsFinishDocument',
          ende,
          jobId: jobId,
          geschrieben: true,
        );
      }
      return jobId;
    });
  }

  @override
  int? auftrag(String queue, int jobId) {
    final gruppen = _frage(
      'Get-Job-Attributes',
      _ippOpGetJobAttributes,
      queue,
      jobId: jobId,
      angaben: _auftragsAngaben,
    );
    // Unbekannt heißt bei CUPS nicht „gedruckt“ (siehe oben).
    if (gruppen == null) return cupsAuftragBits(zustand: null);
    final g = gruppen.firstWhere(
      (g) => g.containsKey('job-state'),
      orElse: () => const <String, List<Object>>{},
    );
    return _auftragAus(g, jobId).status;
  }

  @override
  void loesche(String queue, int jobId) {
    final ok = using(
      (arena) => _c.abbrechen(
        _verbindung(),
        queue.toNativeUtf8(allocator: arena),
        jobId,
        0,
      ),
    );
    if (ok != 0) return;
    final fehler = _c.letzterFehler();
    // Schon fertig, abgebrochen oder abgewiesen: CUPS lehnt das Löschen ab,
    // der Stand sagt dem Druckablauf, was war.
    final status = auftrag(queue, jobId);
    if (status != null && status & (jobStatusFertig | jobStatusDeleted) != 0) {
      return;
    }
    throw SpoolerFehler('cupsCancelJob2', fehler, jobId: jobId);
  }

  @override
  void schliesse() {
    try {
      _verwerfen();
    } on Object {
      // Wirft nie.
    }
  }
}
