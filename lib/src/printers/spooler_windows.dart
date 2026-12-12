/// Der Windows-Spooler über FFI (`winspool.drv`), Bindungen von Hand wie in
/// `betrieb/schlafsperre.dart` – ohne das `win32`-Paket.
///
/// Läuft nur in einem eigenen Isolate (siehe `Spooler`): `WritePrinter` kann
/// bei „Direkt an den Drucker drucken“ blockieren. Darum sind die Aufrufe
/// auch nicht als `isLeaf` gebunden – ein blockierender Leaf-Aufruf hielte die
/// Speicherbereinigung der ganzen Isolate-Gruppe an, also auch die lokale API.
///
/// `GetLastError()` liest Connect direkt nach jedem gescheiterten Aufruf, aber
/// nur als Hinweis: zwischen dem Aufruf und dem Lesen liegt der Übergang
/// zurück in die Dart-VM, der den Wert überschreiben könnte. Entschieden wird
/// darum an Beobachtbarem: ob ein Auftrag noch in `EnumJobsW` steht, ob eine
/// Warteschlange noch in `EnumPrintersW` steht, ob der Treiber ein
/// XPS-Treiber ist.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'spooler.dart';

/// Baut den Windows-Spooler (sendbar: Funktion auf oberster Ebene).
Spooler windowsSpooler() => WindowsSpooler();

// winspool.h / winerror.h
const int _printerEnumLocal = 0x00000002;
const int _printerEnumConnections = 0x00000004;
const int _jobControlDelete = 5;
const int _printerDriverXps = 0x00000002;
const int _errorInvalidPrinterName = 1801;
const int _errorInvalidDatatype = 1804;

typedef _Griff = Pointer<Void>;

// --- Strukturen ----------------------------------------------------------

final class _PrinterInfo2 extends Struct {
  external Pointer<Utf16> pServerName;
  external Pointer<Utf16> pPrinterName;
  external Pointer<Utf16> pShareName;
  external Pointer<Utf16> pPortName;
  external Pointer<Utf16> pDriverName;
  external Pointer<Utf16> pComment;
  external Pointer<Utf16> pLocation;
  external Pointer<Void> pDevMode;
  external Pointer<Utf16> pSepFile;
  external Pointer<Utf16> pPrintProcessor;
  external Pointer<Utf16> pDatatype;
  external Pointer<Utf16> pParameters;
  external Pointer<Void> pSecurityDescriptor;
  @Uint32()
  external int attributes;
  @Uint32()
  external int priority;
  @Uint32()
  external int defaultPriority;
  @Uint32()
  external int startTime;
  @Uint32()
  external int untilTime;
  @Uint32()
  external int status;
  @Uint32()
  external int cJobs;
  @Uint32()
  external int averagePpm;
}

final class _PrinterInfo4 extends Struct {
  external Pointer<Utf16> pPrinterName;
  external Pointer<Utf16> pServerName;
  @Uint32()
  external int attributes;
}

final class _FileTime extends Struct {
  @Uint32()
  external int low;
  @Uint32()
  external int high;
}

final class _DriverInfo8 extends Struct {
  @Uint32()
  external int cVersion;
  external Pointer<Utf16> pName;
  external Pointer<Utf16> pEnvironment;
  external Pointer<Utf16> pDriverPath;
  external Pointer<Utf16> pDataFile;
  external Pointer<Utf16> pConfigFile;
  external Pointer<Utf16> pHelpFile;
  external Pointer<Utf16> pDependentFiles;
  external Pointer<Utf16> pMonitorName;
  external Pointer<Utf16> pDefaultDataType;
  external Pointer<Utf16> pszzPreviousNames;
  external _FileTime ftDriverDate;
  @Uint64()
  external int dwlDriverVersion;
  external Pointer<Utf16> pszMfgName;
  external Pointer<Utf16> pszOemUrl;
  external Pointer<Utf16> pszHardwareId;
  external Pointer<Utf16> pszProvider;
  external Pointer<Utf16> pszPrintProcessor;
  external Pointer<Utf16> pszVendorSetup;
  external Pointer<Utf16> pszzColorProfiles;
  external Pointer<Utf16> pszInfPath;
  @Uint32()
  external int dwPrinterDriverAttributes;
  external Pointer<Utf16> pszzCoreDriverDependencies;
  external _FileTime ftMinInboxDriverVerDate;
  @Uint64()
  external int dwlMinInboxDriverVerVersion;
}

final class _DocInfo1 extends Struct {
  external Pointer<Utf16> pDocName;
  external Pointer<Utf16> pOutputFile;
  external Pointer<Utf16> pDatatype;
}

final class _JobInfo1 extends Struct {
  @Uint32()
  external int jobId;
  external Pointer<Utf16> pPrinterName;
  external Pointer<Utf16> pMachineName;
  external Pointer<Utf16> pUserName;
  external Pointer<Utf16> pDocument;
  external Pointer<Utf16> pDatatype;
  external Pointer<Utf16> pStatus;
  @Uint32()
  external int status;
  @Uint32()
  external int priority;
  @Uint32()
  external int position;
  @Uint32()
  external int totalPages;
  @Uint32()
  external int pagesPrinted;
  // SYSTEMTIME Submitted: acht WORD.
  @Array(8)
  external Array<Uint16> submitted;
}

// --- Funktionen ----------------------------------------------------------

class _Winspool {
  _Winspool(DynamicLibrary w, DynamicLibrary k)
    : enumPrinters = w
          .lookupFunction<
            Int32 Function(
              Uint32,
              Pointer<Utf16>,
              Uint32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
              Pointer<Uint32>,
            ),
            int Function(
              int,
              Pointer<Utf16>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint32>,
              Pointer<Uint32>,
            )
          >('EnumPrintersW'),
      openPrinter = w
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<_Griff>, Pointer<Void>),
            int Function(Pointer<Utf16>, Pointer<_Griff>, Pointer<Void>)
          >('OpenPrinterW'),
      closePrinter = w
          .lookupFunction<Int32 Function(_Griff), int Function(_Griff)>(
            'ClosePrinter',
          ),
      getPrinter = w
          .lookupFunction<
            Int32 Function(
              _Griff,
              Uint32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
            ),
            int Function(_Griff, int, Pointer<Uint8>, int, Pointer<Uint32>)
          >('GetPrinterW'),
      getDefaultPrinter = w
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Uint32>),
            int Function(Pointer<Utf16>, Pointer<Uint32>)
          >('GetDefaultPrinterW'),
      getPrinterDriver = w
          .lookupFunction<
            Int32 Function(
              _Griff,
              Pointer<Utf16>,
              Uint32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
            ),
            int Function(
              _Griff,
              Pointer<Utf16>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint32>,
            )
          >('GetPrinterDriverW'),
      startDocPrinter = w
          .lookupFunction<
            Uint32 Function(_Griff, Uint32, Pointer<Uint8>),
            int Function(_Griff, int, Pointer<Uint8>)
          >('StartDocPrinterW'),
      startPagePrinter = w
          .lookupFunction<Int32 Function(_Griff), int Function(_Griff)>(
            'StartPagePrinter',
          ),
      writePrinter = w
          .lookupFunction<
            Int32 Function(_Griff, Pointer<Void>, Uint32, Pointer<Uint32>),
            int Function(_Griff, Pointer<Void>, int, Pointer<Uint32>)
          >('WritePrinter'),
      endPagePrinter = w
          .lookupFunction<Int32 Function(_Griff), int Function(_Griff)>(
            'EndPagePrinter',
          ),
      endDocPrinter = w
          .lookupFunction<Int32 Function(_Griff), int Function(_Griff)>(
            'EndDocPrinter',
          ),
      abortPrinter = w
          .lookupFunction<Int32 Function(_Griff), int Function(_Griff)>(
            'AbortPrinter',
          ),
      getJob = w
          .lookupFunction<
            Int32 Function(
              _Griff,
              Uint32,
              Uint32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
            ),
            int Function(_Griff, int, int, Pointer<Uint8>, int, Pointer<Uint32>)
          >('GetJobW'),
      setJob = w
          .lookupFunction<
            Int32 Function(_Griff, Uint32, Uint32, Pointer<Uint8>, Uint32),
            int Function(_Griff, int, int, Pointer<Uint8>, int)
          >('SetJobW'),
      enumJobs = w
          .lookupFunction<
            Int32 Function(
              _Griff,
              Uint32,
              Uint32,
              Uint32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
              Pointer<Uint32>,
            ),
            int Function(
              _Griff,
              int,
              int,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint32>,
              Pointer<Uint32>,
            )
          >('EnumJobsW'),
      getLastError = k.lookupFunction<Uint32 Function(), int Function()>(
        'GetLastError',
        isLeaf: true,
      );

  factory _Winspool.laden() => _Winspool(
    DynamicLibrary.open('winspool.drv'),
    DynamicLibrary.open('kernel32.dll'),
  );

  final int Function(
    int,
    Pointer<Utf16>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Uint32>,
    Pointer<Uint32>,
  )
  enumPrinters;
  final int Function(Pointer<Utf16>, Pointer<_Griff>, Pointer<Void>)
  openPrinter;
  final int Function(_Griff) closePrinter;
  final int Function(_Griff, int, Pointer<Uint8>, int, Pointer<Uint32>)
  getPrinter;
  final int Function(Pointer<Utf16>, Pointer<Uint32>) getDefaultPrinter;
  final int Function(
    _Griff,
    Pointer<Utf16>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Uint32>,
  )
  getPrinterDriver;
  final int Function(_Griff, int, Pointer<Uint8>) startDocPrinter;
  final int Function(_Griff) startPagePrinter;
  final int Function(_Griff, Pointer<Void>, int, Pointer<Uint32>) writePrinter;
  final int Function(_Griff) endPagePrinter;
  final int Function(_Griff) endDocPrinter;
  final int Function(_Griff) abortPrinter;
  final int Function(_Griff, int, int, Pointer<Uint8>, int, Pointer<Uint32>)
  getJob;
  final int Function(_Griff, int, int, Pointer<Uint8>, int) setJob;
  final int Function(
    _Griff,
    int,
    int,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Uint32>,
    Pointer<Uint32>,
  )
  enumJobs;
  final int Function() getLastError;
}

String? _text(Pointer<Utf16> p) => p == nullptr ? null : p.toDartString();

/// Ein Puffer aus einem Aufruf mit Größenabfrage (erst ohne Puffer, dann mit
/// der verlangten Größe). `null`, wenn schon der erste Aufruf gelang (nichts
/// zu lesen, etwa keine Aufträge). Wirft [SpoolerFehler].
Pointer<Uint8>? _mitPuffer(
  _Winspool w,
  String name,
  int Function(Pointer<Uint8> puffer, int groesse, Pointer<Uint32> noetig)
  aufruf,
) {
  final noetig = calloc<Uint32>();
  try {
    if (aufruf(nullptr, 0, noetig) != 0) return null;
    var fehler = w.getLastError();
    var groesse = noetig.value;
    for (var versuch = 0; versuch < 3 && groesse > 0; versuch++) {
      final puffer = calloc<Uint8>(groesse);
      if (aufruf(puffer, groesse, noetig) != 0) return puffer;
      fehler = w.getLastError();
      calloc.free(puffer);
      // Zwischen den Aufrufen gewachsen (neuer Auftrag): noch einmal.
      if (noetig.value <= groesse) break;
      groesse = noetig.value;
    }
    throw SpoolerFehler(name, fehler);
  } finally {
    calloc.free(noetig);
  }
}

/// Windows-Spooler; die Griffe gelten nur in diesem Isolate.
class WindowsSpooler implements Spooler {
  WindowsSpooler() : _w = _Winspool.laden();

  final _Winspool _w;

  /// Offene Griffe je Warteschlange (ohne Groß/Klein).
  final Map<String, _Griff> _griffe = <String, _Griff>{};

  /// Ein Dokument, das nach einem Fehler noch offen ist (vor `EndDocPrinter`
  /// gescheitert): [loesche] bzw. [schliesse] verwerfen es mit
  /// `AbortPrinter`, statt es mit `EndDocPrinter` zum Druck freizugeben.
  ({_Griff griff, int jobId})? _offen;

  /// Öffnet die Warteschlange; `null`, wenn es sie nicht gibt. Wirft
  /// [SpoolerFehler], wenn sie da, aber nicht zu öffnen ist.
  _Griff? _oeffne(String queue) {
    final schluessel = queue.toLowerCase();
    final vorhanden = _griffe[schluessel];
    if (vorhanden != null) return vorhanden;
    final name = queue.toNativeUtf16();
    final griff = calloc<_Griff>();
    try {
      if (_w.openPrinter(name, griff, nullptr) != 0) {
        return _griffe[schluessel] = griff.value;
      }
      final fehler = _w.getLastError();
      if (fehler == _errorInvalidPrinterName ||
          !_namen().contains(schluessel)) {
        return null;
      }
      throw SpoolerFehler('OpenPrinterW', fehler);
    } finally {
      calloc
        ..free(name)
        ..free(griff);
    }
  }

  _Griff _griff(String queue) {
    final griff = _oeffne(queue);
    if (griff == null) {
      throw SpoolerFehler('OpenPrinterW', _errorInvalidPrinterName);
    }
    return griff;
  }

  /// Namen aller Warteschlangen, klein (`EnumPrintersW`, Stufe 4).
  Set<String> _namen() {
    final anzahl = calloc<Uint32>();
    try {
      final puffer = _mitPuffer(
        _w,
        'EnumPrintersW',
        (p, g, n) => _w.enumPrinters(
          _printerEnumLocal | _printerEnumConnections,
          nullptr,
          4,
          p,
          g,
          n,
          anzahl,
        ),
      );
      if (puffer == null) return <String>{};
      try {
        final infos = puffer.cast<_PrinterInfo4>();
        return <String>{
          for (var i = 0; i < anzahl.value; i++)
            if (_text(infos[i].pPrinterName) case final name?)
              name.toLowerCase(),
        };
      } finally {
        calloc.free(puffer);
      }
    } finally {
      calloc.free(anzahl);
    }
  }

  @override
  SpoolerListe liste() {
    final standard = _standard()?.toLowerCase();
    final anzahl = calloc<Uint32>();
    final drucker = <SpoolerDrucker>[];
    final probleme = <String>[];
    try {
      final puffer = _mitPuffer(
        _w,
        'EnumPrintersW',
        (p, g, n) => _w.enumPrinters(
          _printerEnumLocal | _printerEnumConnections,
          nullptr,
          2,
          p,
          g,
          n,
          anzahl,
        ),
      );
      if (puffer == null) return const SpoolerListe(<SpoolerDrucker>[]);
      try {
        final infos = puffer.cast<_PrinterInfo2>();
        for (var i = 0; i < anzahl.value; i++) {
          try {
            final info = infos[i];
            final name = _text(info.pPrinterName);
            if (name == null || name.trim().isEmpty) {
              probleme.add('Drucker $i ohne Namen');
              continue;
            }
            drucker.add(
              SpoolerDrucker(
                name: name,
                anschluss: _text(info.pPortName) ?? '',
                treiber: _text(info.pDriverName) ?? '',
                standard: name.toLowerCase() == standard,
                status: info.status,
                attribute: info.attributes,
                auftraege: info.cJobs,
                raw: _rawEignung(name),
              ),
            );
          } on Object catch (e) {
            probleme.add('Drucker $i nicht lesbar: $e');
          }
        }
      } finally {
        calloc.free(puffer);
      }
    } finally {
      calloc.free(anzahl);
    }
    return SpoolerListe(drucker, probleme: probleme);
  }

  String? _standard() {
    final laenge = calloc<Uint32>();
    try {
      if (_w.getDefaultPrinter(nullptr, laenge) != 0 || laenge.value == 0) {
        return null;
      }
      final puffer = calloc<Uint16>(laenge.value);
      try {
        if (_w.getDefaultPrinter(puffer.cast(), laenge) == 0) return null;
        return puffer.cast<Utf16>().toDartString();
      } finally {
        calloc.free(puffer);
      }
    } finally {
      calloc.free(laenge);
    }
  }

  RawEignung _rawEignung(String queue) {
    try {
      final griff = _oeffne(queue);
      if (griff == null) return RawEignung.unknown;
      final xps = _xpsTreiber(griff);
      if (xps == null) return RawEignung.unknown;
      return xps ? RawEignung.unsupported : RawEignung.ok;
    } on Object {
      return RawEignung.unknown;
    }
  }

  /// Ob der Treiber ein v4-/XPS-Treiber ist (`GetPrinterDriverW`, Stufe 8);
  /// `null`, wenn nicht lesbar.
  bool? _xpsTreiber(_Griff griff) {
    try {
      final puffer = _mitPuffer(
        _w,
        'GetPrinterDriverW',
        (p, g, n) => _w.getPrinterDriver(griff, nullptr, 8, p, g, n),
      );
      if (puffer == null) return null;
      try {
        final info = puffer.cast<_DriverInfo8>().ref;
        return info.dwPrinterDriverAttributes & _printerDriverXps != 0;
      } finally {
        calloc.free(puffer);
      }
    } on Object {
      return null;
    }
  }

  @override
  WarteschlangenZustand zustand(String queue) {
    final griff = _oeffne(queue);
    if (griff == null) return const WarteschlangenZustand.fehlt();
    final puffer = _mitPuffer(
      _w,
      'GetPrinterW',
      (p, g, n) => _w.getPrinter(griff, 2, p, g, n),
    );
    if (puffer == null) throw const SpoolerFehler('GetPrinterW', 0);
    try {
      final info = puffer.cast<_PrinterInfo2>().ref;
      return WarteschlangenZustand(
        status: info.status,
        attribute: info.attributes,
        auftraege: info.cJobs,
        anschluss: _text(info.pPortName),
        treiber: _text(info.pDriverName),
      );
    } finally {
      calloc.free(puffer);
    }
  }

  @override
  List<SpoolerAuftrag> auftraege(String queue) {
    final griff = _griff(queue);
    final anzahl = calloc<Uint32>();
    try {
      final puffer = _mitPuffer(
        _w,
        'EnumJobsW',
        (p, g, n) => _w.enumJobs(griff, 0, 0xFFFFFFFF, 1, p, g, n, anzahl),
      );
      if (puffer == null) return const <SpoolerAuftrag>[];
      try {
        final infos = puffer.cast<_JobInfo1>();
        return <SpoolerAuftrag>[
          for (var i = 0; i < anzahl.value; i++)
            SpoolerAuftrag(
              infos[i].jobId,
              infos[i].status,
              dokument: infos[i].pDocument == nullptr
                  ? null
                  : infos[i].pDocument.toDartString(),
            ),
        ];
      } finally {
        calloc.free(puffer);
      }
    } finally {
      calloc.free(anzahl);
    }
  }

  @override
  int sende(String queue, Uint8List bytes, String dokumentname) {
    final griff = _griff(queue);
    final doc = calloc<_DocInfo1>();
    final dokName = dokumentname.toNativeUtf16();
    final datentyp = 'RAW'.toNativeUtf16();
    final daten = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    final geschrieben = calloc<Uint32>();
    try {
      doc.ref
        ..pDocName = dokName
        ..pOutputFile = nullptr
        ..pDatatype = datentyp;
      final jobId = _w.startDocPrinter(griff, 1, doc.cast());
      if (jobId == 0) {
        final fehler = _w.getLastError();
        throw SpoolerFehler(
          'StartDocPrinterW',
          fehler,
          rawAbgelehnt:
              fehler == _errorInvalidDatatype || (_xpsTreiber(griff) ?? false),
        );
      }
      if (_w.startPagePrinter(griff) == 0) {
        final fehler = _w.getLastError();
        _offen = (griff: griff, jobId: jobId);
        throw SpoolerFehler('StartPagePrinter', fehler, jobId: jobId);
      }
      daten.asTypedList(bytes.length).setAll(0, bytes);
      var gesendet = 0;
      while (gesendet < bytes.length) {
        // Ab dem ersten Aufruf gilt: womöglich ist etwas hinaus.
        final ok = _w.writePrinter(
          griff,
          (daten + gesendet).cast(),
          bytes.length - gesendet,
          geschrieben,
        );
        if (ok == 0 || geschrieben.value == 0) {
          final fehler = _w.getLastError();
          _offen = (griff: griff, jobId: jobId);
          throw SpoolerFehler(
            'WritePrinter',
            fehler,
            jobId: jobId,
            geschrieben: true,
          );
        }
        gesendet += geschrieben.value;
      }
      if (_w.endPagePrinter(griff) == 0 || _w.endDocPrinter(griff) == 0) {
        final fehler = _w.getLastError();
        _offen = (griff: griff, jobId: jobId);
        throw SpoolerFehler(
          'EndDocPrinter',
          fehler,
          jobId: jobId,
          geschrieben: true,
        );
      }
      return jobId;
    } finally {
      calloc
        ..free(doc)
        ..free(dokName)
        ..free(datentyp)
        ..free(daten)
        ..free(geschrieben);
    }
  }

  @override
  int? auftrag(String queue, int jobId) {
    final griff = _griff(queue);
    Pointer<Uint8>? puffer;
    try {
      puffer = _mitPuffer(
        _w,
        'GetJobW',
        (p, g, n) => _w.getJob(griff, jobId, 1, p, g, n),
      );
    } on SpoolerFehler {
      // Meist ERROR_INVALID_PARAMETER: den Auftrag gibt es nicht mehr. Ob
      // das stimmt, sagt die Liste – nicht der womöglich überschriebene
      // Fehlercode.
      if (!auftraege(queue).any((a) => a.id == jobId)) return null;
      rethrow;
    }
    if (puffer == null) throw SpoolerFehler('GetJobW', 0, jobId: jobId);
    try {
      return puffer.cast<_JobInfo1>().ref.status;
    } finally {
      calloc.free(puffer);
    }
  }

  @override
  void loesche(String queue, int jobId) {
    final griff = _griff(queue);
    if (_w.setJob(griff, jobId, 0, nullptr, _jobControlDelete) == 0) {
      throw SpoolerFehler('SetJobW', _w.getLastError(), jobId: jobId);
    }
    _verwerfeOffenes(jobId);
  }

  void _verwerfeOffenes([int? jobId]) {
    final offen = _offen;
    if (offen == null || (jobId != null && offen.jobId != jobId)) return;
    _offen = null;
    _w.abortPrinter(offen.griff);
  }

  @override
  void schliesse() {
    try {
      // Nie ein halbes Dokument mit EndDocPrinter zum Druck freigeben.
      _verwerfeOffenes();
    } on Object {
      // weiter
    }
    for (final griff in _griffe.values) {
      try {
        _w.closePrinter(griff);
      } on Object {
        // weiter
      }
    }
    _griffe.clear();
  }
}
