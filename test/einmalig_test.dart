import 'dart:convert';
import 'dart:io';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('connect_einmalig'));
  tearDown(() => temp.deleteSync(recursive: true));

  // Dateisperren gelten je Prozess: der erste „Agent“ ist darum ein eigener.
  Future<Process> haelt(Directory ordner) async {
    final skript = File(p.join(temp.path, 'haelt.dart'))
      ..writeAsStringSync('''
import 'dart:io';
Future<void> main(List<String> a) async {
  final f = await File(a.single).open(mode: FileMode.append);
  await f.lock(FileLock.exclusive);
  print('gesperrt');
  await stdin.drain<void>();
}
''');
    final process = await Process.start(Platform.resolvedExecutable, <String>[
      skript.path,
      p.join(ordner.path, agentLockName),
    ]);
    await process.stdout
        .transform(utf8.decoder)
        .firstWhere((z) => z.contains('gesperrt'));
    return process;
  }

  test(
    'läuft schon ein Agent, bekommt der zweite die Sperre nicht; danach schon',
    () async {
      final erster = await haelt(temp);
      expect(await EinmaligSperre.nimm(temp), isNull);

      erster.kill(ProcessSignal.sigkill);
      await erster.exitCode;
      // Die liegen gebliebene Datei stört nicht.
      expect(File(p.join(temp.path, agentLockName)).existsSync(), isTrue);
      final sperre = await EinmaligSperre.nimm(temp);
      expect(sperre, isNotNull);
      await sperre!.gibFrei();
    },
  );

  test(
    'run unter Windows: der zweite Start endet gleich, ohne Port und ohne Fehler',
    () async {
      final erster = await haelt(temp);
      addTearDown(() async {
        erster.kill(ProcessSignal.sigkill);
        await erster.exitCode;
      });
      final out = StringBuffer();
      final code = await runCli(
        <String>['run'],
        out: out,
        err: StringBuffer(),
        paths: ConfigPaths(temp),
        operatingSystem: 'windows',
        openBrowser: false,
        awaitShutdown: () => fail('der Agent darf nicht starten'),
      );
      expect(code, 0);
      expect(out.toString().trim(), 'Connect läuft schon.');
    },
  );

  group('start', () {
    Future<(int, List<String>)> starte(String os, int? pid) async {
      final gerufen = <String>[];
      final code = await runCli(
        <String>['start'],
        out: StringBuffer(),
        err: StringBuffer(),
        paths: ConfigPaths(temp),
        operatingSystem: os,
        ohneFenster: (agent) {
          gerufen.add(agent);
          return pid;
        },
      );
      return (code, gerufen);
    }

    test('unter Windows startet er den Agenten ohne Fenster', () async {
      final (code, gerufen) = await starte('windows', 4711);
      expect(code, 0);
      expect(gerufen, hasLength(1));
    });

    test('lehnt Windows ab, endet er mit Fehler', () async {
      expect((await starte('windows', null)).$1, exitCodeFailed);
    });

    test('anderswo gibt es ihn nicht', () async {
      final (code, gerufen) = await starte('macos', 4711);
      expect(code, exitCodeFailed);
      expect(gerufen, isEmpty);
    });
  });
}
