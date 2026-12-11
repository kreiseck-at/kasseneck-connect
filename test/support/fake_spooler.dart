import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:kasseneck_connect/kasseneck_connect.dart';

/// Was die Attrappe tut. Sendbar (nur Zahlen, Texte, Listen): sie entsteht
/// auch im Isolate des Treibers neu.
class SpoolerSkript {
  const SpoolerSkript({
    this.queue = 'POS-80C',
    this.vorhanden = true,
    this.status = 0,
    this.attribute = 0,
    this.fremdeAuftraege = const <int>[],
    this.eigeneAuftraege = const <int>[],
    this.offlineGemeldet = false,
    this.druckerAn = true,
    this.ausStatus = 0,
    this.verlauf,
    this.nachLoeschen = const <int?>[null],
    this.loeschenScheitert = false,
    this.zustandScheitert = false,
    this.auftragScheitertAb,
    this.sendeFehler,
    this.sendeGeschrieben = false,
    this.sendeJobId = true,
    this.rawAbgelehnt = false,
    this.sendeBlockiert = Duration.zero,
    this.fremdeAusnahmeNachSende = false,
    this.gedrucktBleibt = 0,
    this.drucker = const <SpoolerDrucker>[],
  });

  /// Die eine Warteschlange der Attrappe.
  final String queue;
  final bool vorhanden;

  /// `Status` und `Attributes` der Warteschlange.
  final int status;
  final int attribute;

  /// Status fremder Aufträge, die schon in der Warteschlange stehen.
  final List<int> fremdeAuftraege;

  /// Status eigener Bons (Dokumentname „Kasseneck Bon“) aus einem früheren
  /// Druck, die noch in der Warteschlange stehen – etwa im Löschen.
  final List<int> eigeneAuftraege;

  /// Das System meldet offline, womöglich veraltet (CUPS `offline-report`).
  final bool offlineGemeldet;

  /// Druckt der Drucker? An: der eigene Auftrag ist bei der ersten Abfrage
  /// gedruckt. Aus: er wartet mit [ausStatus] – bis [FakeSpooler.einschalten].
  final bool druckerAn;
  final int ausStatus;

  /// Statt [druckerAn]: Status je Abfrage des eigenen Auftrags; `null` heißt
  /// „weg“. Der letzte Wert gilt weiter.
  final List<int?>? verlauf;

  /// Status je Abfrage nach dem Löschen; `null` heißt „weg“.
  final List<int?> nachLoeschen;

  final bool loeschenScheitert;
  final bool zustandScheitert;

  /// Ab dieser Abfrage (gezählt ab 1) scheitert `auftrag`.
  final int? auftragScheitertAb;

  /// `sende` scheitert mit diesem Aufruf (`StartDocPrinterW` …).
  final String? sendeFehler;
  final bool sendeGeschrieben;

  /// Ob der gescheiterte `sende` schon einen Auftrag angelegt hatte.
  final bool sendeJobId;
  final bool rawAbgelehnt;

  /// So lange blockiert `sende` den Isolate (wie `WritePrinter` bei „direkt
  /// an den Drucker“).
  final Duration sendeBlockiert;

  /// Nach dem Senden wirft die erste Abfrage keinen `SpoolerFehler`, sondern
  /// eine fremde Ausnahme (wie ein FFI-Fehler).
  final bool fremdeAusnahmeNachSende;

  /// So viele Abfragen bleibt ein gedruckter Auftrag mit `PRINTED` in der
  /// Warteschlange stehen (wie in Windows einen Augenblick lang).
  final int gedrucktBleibt;

  final List<SpoolerDrucker> drucker;
}

class _Auftrag {
  _Auftrag(
    this.id,
    this.status, {
    this.bytes,
    this.fremd = false,
    this.dokument = spoolerDokumentname,
  });

  final int id;
  int status;
  final Uint8List? bytes;
  final bool fremd;
  final String dokument;

  /// Abfragen seit dem Druck (für [SpoolerSkript.gedrucktBleibt]).
  int gedrucktSeit = 0;
}

/// Spooler-Attrappe: eine Warteschlange, die sich wie Windows verhält, soweit
/// die Spec es annimmt. Protokolliert jeden Aufruf in [aufrufe] und – im
/// Isolate – an [melde].
class FakeSpooler implements Spooler {
  FakeSpooler(this.skript, {this.melde}) {
    for (final status in skript.fremdeAuftraege) {
      _auftraege.add(
        _Auftrag(_naechsteId++, status, fremd: true, dokument: 'Testseite'),
      );
    }
    for (final status in skript.eigeneAuftraege) {
      _auftraege.add(_Auftrag(_naechsteId++, status, fremd: true));
    }
  }

  final SpoolerSkript skript;
  final SendPort? melde;

  final List<String> aufrufe = <String>[];

  /// Was aus dem Drucker kam (je Auftrag die Bytes).
  final List<Uint8List> gedruckt = <Uint8List>[];

  final List<_Auftrag> _auftraege = <_Auftrag>[];
  int _naechsteId = 7;
  int _abfragen = 0;
  int _nachLoeschen = 0;
  final Set<int> _geloescht = <int>{};
  bool geschlossen = false;

  void _merke(String aufruf) {
    aufrufe.add(aufruf);
    melde?.send(aufruf);
  }

  bool _gleich(String queue) =>
      queue.toLowerCase() == skript.queue.toLowerCase();

  /// Der Drucker geht an: was noch in der Warteschlange steht, druckt – wie
  /// Windows es nach dem Einschalten tut.
  void einschalten() {
    for (final a in _auftraege.toList()) {
      if (a.bytes != null && !a.fremd) gedruckt.add(a.bytes!);
      _auftraege.remove(a);
    }
  }

  /// Aufträge, die noch in der Warteschlange stehen.
  int get liegend => _auftraege.length;

  @override
  SpoolerListe liste() {
    _merke('liste');
    return SpoolerListe(skript.drucker);
  }

  @override
  WarteschlangenZustand zustand(String queue) {
    _merke('zustand');
    if (skript.zustandScheitert) {
      throw const SpoolerFehler('GetPrinterW', 5);
    }
    if (!skript.vorhanden || !_gleich(queue)) {
      return const WarteschlangenZustand.fehlt();
    }
    return WarteschlangenZustand(
      status: skript.status,
      attribute: skript.attribute,
      auftraege: _auftraege.length,
      offlineGemeldet: skript.offlineGemeldet,
    );
  }

  @override
  List<SpoolerAuftrag> auftraege(String queue) {
    _merke('auftraege');
    return <SpoolerAuftrag>[
      for (final a in _auftraege)
        SpoolerAuftrag(a.id, a.status, dokument: a.dokument),
    ];
  }

  @override
  int sende(String queue, Uint8List bytes, String dokumentname) {
    _merke('sende $dokumentname');
    if (skript.sendeBlockiert > Duration.zero) sleep(skript.sendeBlockiert);
    if (skript.sendeFehler case final aufruf?) {
      int? id;
      if (skript.sendeJobId) {
        id = _naechsteId++;
        _auftraege.add(_Auftrag(id, jobStatusSpooling, bytes: bytes));
      }
      throw SpoolerFehler(
        aufruf,
        skript.rawAbgelehnt ? 1804 : 31,
        jobId: id,
        geschrieben: skript.sendeGeschrieben,
        rawAbgelehnt: skript.rawAbgelehnt,
      );
    }
    final id = _naechsteId++;
    _auftraege.add(
      _Auftrag(id, skript.druckerAn ? 0 : skript.ausStatus, bytes: bytes),
    );
    return id;
  }

  @override
  int? auftrag(String queue, int jobId) {
    _merke('auftrag $jobId');
    final a = _auftraege.where((x) => x.id == jobId).firstOrNull;
    if (_geloescht.contains(jobId)) {
      final i = _nachLoeschen < skript.nachLoeschen.length
          ? _nachLoeschen
          : skript.nachLoeschen.length - 1;
      _nachLoeschen++;
      final status = skript.nachLoeschen[i];
      if (status == null) _auftraege.remove(a);
      return status;
    }
    _abfragen++;
    if (skript.fremdeAusnahmeNachSende && _abfragen == 1) {
      throw StateError('FFI gestolpert');
    }
    if (skript.auftragScheitertAb case final ab? when _abfragen >= ab) {
      throw SpoolerFehler('GetJobW', 5, jobId: jobId);
    }
    if (a == null) return null;
    if (skript.verlauf case final verlauf?) {
      final i = _abfragen <= verlauf.length
          ? _abfragen - 1
          : verlauf.length - 1;
      final status = verlauf[i];
      if (status == null) {
        _auftraege.remove(a);
        if (a.bytes != null) gedruckt.add(a.bytes!);
        return null;
      }
      a.status = status;
      return status;
    }
    if (skript.druckerAn) {
      if (a.status & jobStatusPrinted == 0) {
        a.status = jobStatusPrinted;
        if (a.bytes != null) gedruckt.add(a.bytes!);
      }
      if (a.gedrucktSeit++ >= skript.gedrucktBleibt) {
        _auftraege.remove(a);
        return null;
      }
      return a.status;
    }
    return a.status;
  }

  @override
  void loesche(String queue, int jobId) {
    _merke('loesche $jobId');
    if (skript.loeschenScheitert) {
      throw SpoolerFehler('SetJobW', 5, jobId: jobId);
    }
    // Wie Windows: einen Auftrag, den es nicht (mehr) gibt, löscht SetJobW
    // nicht (ERROR_INVALID_PARAMETER).
    if (!_auftraege.any((a) => a.id == jobId)) {
      throw SpoolerFehler('SetJobW', 87, jobId: jobId);
    }
    _geloescht.add(jobId);
    if (skript.nachLoeschen.first == null) {
      _auftraege.removeWhere((a) => a.id == jobId);
    }
  }

  @override
  void schliesse() {
    _merke('schliesse');
    geschlossen = true;
  }
}

/// Fabrik für den Treiber im echten Isolate: entsteht hier, damit der
/// Abschluss nur Sendbares hält ([skript], [melde]).
SpoolerFabrik fakeFabrik(SpoolerSkript skript, {SendPort? melde}) =>
    () => FakeSpooler(skript, melde: melde);

/// Läufer im selben Isolate: die Attrappe bleibt von außen sichtbar.
Future<R> imSelbenIsolat<R>(FutureOr<R> Function() arbeit) async =>
    await arbeit();
