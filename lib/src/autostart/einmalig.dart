import 'dart:io';

import 'package:path/path.dart' as p;

/// Datei, an der ein laufender Agent unter Windows erkennbar ist.
const String agentLockName = 'agent.lock';

/// Hält fest, dass für diesen Benutzer schon ein Agent läuft (Windows).
///
/// Unter macOS und Linux sorgt der Autostart (launchd, systemd) dafür, dass es
/// nur einen gibt. Unter Windows kann er zweimal gestartet werden (Anmeldung,
/// alte Aufgabe bis 1.6.0, Doppelklick); der zweite nähme sich still den
/// nächsten Port, und die Kasse spräche mal mit dem einen, mal mit dem
/// anderen. Die Sperre liegt auf der offenen Datei: endet der Prozess, gibt
/// Windows sie frei, eine liegen gebliebene Datei stört nie.
class EinmaligSperre {
  EinmaligSperre._(this._datei);

  final RandomAccessFile _datei;

  /// `null`, wenn schon ein Agent die Sperre hält.
  static Future<EinmaligSperre?> nimm(Directory verzeichnis) async {
    await verzeichnis.create(recursive: true);
    final datei = await File(
      p.join(verzeichnis.path, agentLockName),
    ).open(mode: FileMode.append);
    try {
      await datei.lock(FileLock.exclusive);
      return EinmaligSperre._(datei);
    } on FileSystemException {
      await datei.close();
      return null;
    }
  }

  Future<void> gibFrei() => _datei.close();
}
