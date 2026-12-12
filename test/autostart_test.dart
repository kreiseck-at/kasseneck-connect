import 'dart:io';

import 'package:kasseneck_connect/kasseneck_connect.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fake_process_runner.dart';

void main() {
  late Directory temp;
  late Directory home;
  late ConfigPaths paths;
  late FakeProcessRunner runner;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('connect-autostart-');
    home = Directory(p.join(temp.path, 'home'))..createSync(recursive: true);
    paths = ConfigPaths(Directory(p.join(temp.path, 'daten')));
    runner = FakeProcessRunner()..stdoutOf['-u'] = '501\n';
  });

  tearDown(() => temp.deleteSync(recursive: true));

  Map<String, String> env() => <String, String>{'HOME': home.path};

  MacosAutostart macos({String executable = '/usr/local/bin/connect'}) =>
      MacosAutostart(
        environment: env(),
        paths: paths,
        executable: executable,
        runProcess: runner.runner,
        // Tests warten nicht: die Wiederholungs-Pause faellt weg.
        retryPause: Duration.zero,
      );

  LinuxAutostart linux({
    String executable = '/opt/connect/kasseneck-connect',
  }) => LinuxAutostart(
    environment: env(),
    executable: executable,
    runProcess: runner.runner,
  );

  group('macOS — Plist', () {
    test('trägt Label, Binary und `run` ein', () {
      final plist = launchAgentPlist(
        executable: '/usr/local/kasseneck-connect/kasseneck-connect',
        logDirectory: paths.logDirectory,
      );

      expect(plist, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
      expect(plist, contains('<key>Label</key>'));
      expect(plist, contains('<string>at.kasseneck.connect</string>'));
      expect(
        plist,
        contains(
          '<string>/usr/local/kasseneck-connect/kasseneck-connect</string>\n'
          '\t\t<string>run</string>',
        ),
      );
    });

    test('startet bei der Anmeldung und kommt nach einem Absturz zurück', () {
      final plist = launchAgentPlist(
        executable: '/bin/connect',
        logDirectory: paths.logDirectory,
      );
      expect(plist, contains('<key>RunAtLoad</key>\n\t<true/>'));
      expect(plist, contains('<key>KeepAlive</key>\n\t<true/>'));
    });

    test('leitet Ausgabe und Fehler ins Logverzeichnis um', () {
      final plist = launchAgentPlist(
        executable: '/bin/connect',
        logDirectory: paths.logDirectory,
      );
      expect(
        plist,
        contains(
          '<string>${p.join(paths.logDirectory.path, 'launchd.out.log')}</string>',
        ),
      );
      expect(
        plist,
        contains(
          '<string>${p.join(paths.logDirectory.path, 'launchd.err.log')}</string>',
        ),
      );
    });

    test('maskiert Sonderzeichen im Pfad', () {
      final plist = launchAgentPlist(
        executable: '/Users/A & B/connect',
        logDirectory: paths.logDirectory,
      );
      expect(plist, contains('<string>/Users/A &amp; B/connect</string>'));
      expect(plist, isNot(contains('A & B')));
    });
  });

  group('macOS — Einrichten und Entfernen', () {
    test('schreibt die Plist und lädt sie über launchctl bootstrap', () async {
      final autostart = macos();
      final result = await autostart.install();

      expect(result.ok, isTrue, reason: result.detail);
      final plist = File(
        p.join(
          home.path,
          'Library',
          'LaunchAgents',
          'at.kasseneck.connect.plist',
        ),
      );
      expect(plist.existsSync(), isTrue);
      expect(plist.readAsStringSync(), contains('at.kasseneck.connect'));
      expect(
        runner.sawCall('launchctl', <String>[
          'bootstrap',
          'gui/501',
          plist.path,
        ]),
        isTrue,
        reason: runner.lines.join('\n'),
      );
      expect(await autostart.isInstalled(), isTrue);
    });

    test('LaunchAgent zeigt auf die Binary im App-Paket', () async {
      // Aufbau wie nach der Installation: Symlink im PATH → Symlink im
      // Installationsordner → Binary im Paket (Ordnername mit Leerzeichen).
      final ordner = Directory(p.join(temp.path, 'kasseneck-connect'));
      final imPaket = File(
        p.join(
          ordner.path,
          'Kasseneck Connect.app',
          'Contents',
          'MacOS',
          'kasseneck-connect',
        ),
      )..createSync(recursive: true);
      final imOrdner = Link(p.join(ordner.path, 'kasseneck-connect'))
        ..createSync(
          p.join(
            'Kasseneck Connect.app',
            'Contents',
            'MacOS',
            'kasseneck-connect',
          ),
        );
      final imPfad = Link(p.join(temp.path, 'bin', 'kasseneck-connect'))
        ..createSync(imOrdner.path, recursive: true);

      final result = await macos(executable: imPfad.path).install();

      expect(result.ok, isTrue, reason: result.detail);
      final plist = File(
        p.join(
          home.path,
          'Library',
          'LaunchAgents',
          'at.kasseneck.connect.plist',
        ),
      ).readAsStringSync();
      final programm = RegExp(
        r'<key>ProgramArguments</key>\s*<array>\s*<string>([^<]*)</string>',
      ).firstMatch(plist)?.group(1);
      expect(
        programm,
        endsWith('Kasseneck Connect.app/Contents/MacOS/kasseneck-connect'),
      );
      expect(programm, imPaket.resolveSymbolicLinksSync());
    }, testOn: '!windows');

    test('wirft eine alte Fassung vor dem Laden hinaus', () async {
      await macos().install();
      final order = runner.lines.where((line) => line.startsWith('launchctl'));
      expect(order.first, 'launchctl bootout gui/501/at.kasseneck.connect');
      expect(order.elementAt(1), startsWith('launchctl bootstrap gui/501 '));
    });

    test(
      'Update über laufendem Agenten: bootstrap wird wiederholt, bis launchd den alten Job abgeräumt hat',
      () async {
        // Belegt beim Update 1.2.1 → 1.2.2: `bootout` beendet asynchron, die
        // ersten `bootstrap`-Versuche scheitern — der Agent blieb stehen.
        runner.exitCodeFolge['bootstrap'] = <int>[5, 5];

        final result = await macos().install();

        expect(result.ok, isTrue);
        final bootstraps = runner.calls
            .where(
              (c) => c.arguments.isNotEmpty && c.arguments.first == 'bootstrap',
            )
            .length;
        expect(bootstraps, 3);
        // Zwischen den Versuchen wird erneut abgemeldet (halber Abbau).
        final bootouts = runner.calls
            .where(
              (c) => c.arguments.isNotEmpty && c.arguments.first == 'bootout',
            )
            .length;
        expect(bootouts, greaterThanOrEqualTo(2));
        // Kein Rueckfall auf das alte `load` noetig.
        expect(runner.lines.any((l) => l.contains(' load ')), isFalse);
      },
    );

    test('fällt auf launchctl load zurück, wenn bootstrap scheitert', () async {
      runner.exitCodes['bootstrap'] = 5;
      final result = await macos().install();

      expect(result.ok, isTrue);
      expect(runner.lines.last, endsWith('load -w ${macos().plistFile.path}'));
    });

    test('meldet einen Fehler, wenn beide Wege scheitern', () async {
      runner.exitCodes['bootstrap'] = 5;
      runner.exitCodes['load'] = 5;
      final result = await macos().install();

      expect(result.ok, isFalse);
      expect(result.message, contains('launchctl'));
    });

    test('ohne Benutzerkennung wird nichts geschrieben', () async {
      runner.exitCodes['-u'] = 1;
      final result = await macos().install();

      expect(result.ok, isFalse);
      expect(macos().plistFile.existsSync(), isFalse);
    });

    test('bootout und Löschen beim Entfernen', () async {
      final autostart = macos();
      await autostart.install();
      runner.calls.clear();

      final result = await autostart.uninstall();

      expect(result.ok, isTrue);
      expect(
        runner.sawCall('launchctl', <String>[
          'bootout',
          'gui/501/at.kasseneck.connect',
        ]),
        isTrue,
      );
      expect(autostart.plistFile.existsSync(), isFalse);
      expect(await autostart.isInstalled(), isFalse);
    });

    test('Entfernen ohne vorhandenen Eintrag ist in Ordnung', () async {
      final result = await macos().uninstall();
      expect(result.ok, isTrue);
    });
  });

  group('Windows', () {
    const agent =
        r'C:\Users\Anna Muster\AppData\Local\KasseneckConnect\kasseneck-connect.exe';
    const starter =
        r'C:\Users\Anna Muster\AppData\Local\KasseneckConnect\kasseneck-connect-start.exe';

    WindowsAutostart installiert({
      Future<bool> Function()? agentAntwortet,
      bool mitStarter = true,
    }) => WindowsAutostart(
      executable: agent,
      runProcess: runner.runner,
      agentAntwortet: agentAntwortet,
      dateiDa: (pfad) => mitStarter && pfad == starter,
      eigenePid: 4711,
    );

    setUp(() => runner.exitCodes['/Query'] = 1); // keine alte Aufgabe

    test('der Eintrag steht beim Benutzer, der Pfad in Anführungszeichen', () {
      expect(regAddArguments(starter), <String>[
        'add',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run',
        '/v',
        'Kasseneck Connect',
        '/t',
        'REG_SZ',
        '/d',
        '"$starter" start',
        '/f',
      ]);
    });

    test('install trägt ein und startet ohne Fenster – nie über eine Aufgabe, '
        'die Administratorrechte braucht', () async {
      final result = await installiert().install();
      expect(result.ok, isTrue);
      expect(runner.calls.first.executable, 'reg');
      expect(runner.calls.first.arguments, regAddArguments(starter));
      expect(runner.calls.last.executable, starter);
      expect(runner.calls.last.arguments, <String>['start']);
      expect(runner.lines.where((z) => z.contains('/Create')), isEmpty);
    });

    test(
      'ohne Installer (kein Starter daneben) startet die Binary selbst',
      () async {
        await installiert(mitStarter: false).install();
        expect(runner.calls.first.arguments, regAddArguments(agent));
        expect(runner.calls.last.executable, agent);
      },
    );

    test('der Agent antwortet nicht: Fehler statt stillem Erfolg', () async {
      final result = await installiert(
        agentAntwortet: () async => false,
      ).install();
      expect(result.ok, isFalse);
      expect(result.message, 'Connect wurde gestartet, antwortet aber nicht.');
      expect(
        (await installiert(agentAntwortet: () async => true).install()).ok,
        isTrue,
      );
    });

    test('Eintrag oder Start scheitert: Fehler', () async {
      runner.exitCodes['add'] = 1;
      expect(
        (await installiert().install()).message,
        'Der Autostart ließ sich nicht eintragen.',
      );
      runner.exitCodes
        ..remove('add')
        ..['start'] = 70;
      expect(
        (await installiert().install()).message,
        'Connect ließ sich nicht starten.',
      );
    });

    test(
      'eine alte Aufgabe (bis 1.6.0) wird entfernt, sonst starteten beide',
      () async {
        runner.exitCodes['/Query'] = 1;
        runner.exitCodeFolge['/Query'] = <int>[0, 1];
        final result = await installiert().install();
        expect(result.ok, isTrue);
        expect(result.message, isNot(contains('alte Aufgabe')));
        expect(
          runner.lines,
          contains('schtasks /Delete /F /TN Kasseneck Connect'),
        );
      },
    );

    test(
      'lässt sich die alte Aufgabe nicht entfernen, startet Connect trotzdem und sagt es',
      () async {
        runner.exitCodes['/Query'] = 0;
        runner.exitCodes['/Delete'] = 1;
        final result = await installiert().install();
        expect(result.ok, isTrue);
        expect(result.message, contains('alte Aufgabe'));
      },
    );

    test(
      'uninstall entfernt den Eintrag und beendet den Agenten, nie sich selbst',
      () async {
        final result = await installiert().uninstall();
        expect(result.ok, isTrue);
        expect(runner.sawCall('reg', regDeleteArguments()), isTrue);
        expect(runner.calls.last.executable, 'taskkill');
        expect(runner.calls.last.arguments, <String>[
          '/F',
          '/IM',
          'kasseneck-connect.exe',
          '/FI',
          'PID ne 4711',
        ]);
      },
    );

    test('uninstall ohne Eintrag ist in Ordnung', () async {
      runner.exitCodes['query'] = 1;
      expect((await installiert().uninstall()).ok, isTrue);
      expect(runner.sawCall('reg', regDeleteArguments()), isFalse);
    });

    test('isInstalled: der Eintrag oder die alte Aufgabe', () async {
      expect(await installiert().isInstalled(), isTrue);
      runner.exitCodes['query'] = 1;
      expect(await installiert().isInstalled(), isFalse);
      runner.exitCodes['/Query'] = 0;
      expect(await installiert().isInstalled(), isTrue);
    });

    test('der Starter ruft den Agenten daneben, der Agent sich selbst', () {
      expect(agentNeben(starter), agent);
      expect(
        agentNeben(starter.toUpperCase()),
        endsWith('kasseneck-connect.exe'),
      );
      expect(agentNeben(agent), agent);
    });
  });

  group('warteAufAgent', () {
    test('antwortet einer der acht Ports, ist er da', () async {
      final gefragt = <int>[];
      var runde = 0;
      final da = await warteAufAgent(
        probe: (port) async {
          gefragt.add(port);
          if (port == 27182) runde++;
          return runde >= 3 && port == 27184
              ? <String, Object?>{'ok': true}
              : null;
        },
        takt: Duration.zero,
      );
      expect(da, isTrue);
      expect(gefragt.toSet(), <int>{for (var p = 27182; p <= 27189; p++) p});
    });

    test('antwortet keiner, endet es nach der Frist mit nein', () async {
      expect(
        await warteAufAgent(
          probe: (_) async => null,
          hoechstens: const Duration(milliseconds: 30),
          takt: const Duration(milliseconds: 5),
        ),
        isFalse,
      );
    });
  });

  group('Linux', () {
    test('die Unit startet die Binary mit `run`', () {
      final unit = systemdUnit('/opt/connect/kasseneck-connect');
      expect(unit, contains('ExecStart="/opt/connect/kasseneck-connect" run'));
      expect(unit, contains('Restart=always'));
      expect(unit, contains('WantedBy=default.target'));
      expect(unit, contains('[Service]'));
    });

    test('der Pfad in ExecStart steht in Anführungszeichen', () {
      // Ohne Anführungszeichen zerlegt systemd den Pfad am Leerzeichen und
      // startet ein Programm, das es nicht gibt.
      final unit = systemdUnit('/opt/Kasseneck Connect/kasseneck-connect');
      expect(
        unit,
        contains('ExecStart="/opt/Kasseneck Connect/kasseneck-connect" run'),
      );
    });

    test('kein After=network-online.target in einer User-Unit', () {
      // Das Ziel gehört der System-Instanz und ist hier wirkungslos; der
      // Agent bindet ohnehin nur die Loopback-Adresse.
      expect(systemdUnit('/bin/connect'), isNot(contains('After=')));
      expect(systemdUnit('/bin/connect'), isNot(contains('network')));
    });

    test('schreibt die Unit nach ~/.config/systemd/user', () async {
      final autostart = linux();
      final result = await autostart.install();

      expect(result.ok, isTrue);
      expect(
        autostart.unitFile.path,
        p.join(
          home.path,
          '.config',
          'systemd',
          'user',
          'kasseneck-connect.service',
        ),
      );
      expect(autostart.unitFile.existsSync(), isTrue);
    });

    test('lädt systemd neu und aktiviert die Unit sofort', () async {
      await linux().install();
      expect(runner.lines, <String>[
        'systemctl --user daemon-reload',
        'systemctl --user enable --now kasseneck-connect.service',
      ]);
    });

    test('XDG_CONFIG_HOME schlägt HOME', () async {
      final xdg = Directory(p.join(temp.path, 'xdg'));
      final autostart = LinuxAutostart(
        environment: <String, String>{
          'HOME': home.path,
          'XDG_CONFIG_HOME': xdg.path,
        },
        executable: '/bin/connect',
        runProcess: runner.runner,
      );
      expect(autostart.unitFile.path, startsWith(xdg.path));
    });

    test('uninstall schaltet ab und löscht die Unit', () async {
      final autostart = linux();
      await autostart.install();
      runner.calls.clear();

      final result = await autostart.uninstall();

      expect(result.ok, isTrue);
      expect(
        runner.lines.first,
        'systemctl --user disable --now kasseneck-connect.service',
      );
      expect(autostart.unitFile.existsSync(), isFalse);
    });

    test('scheiterndes enable meldet einen Fehler', () async {
      runner.exitCodes['--user'] = 1;
      final result = await linux().install();
      expect(result.ok, isFalse);
    });
  });

  group('Auswahl je Betriebssystem', () {
    test('macOS, Windows und Linux bekommen ihren eigenen Weg', () {
      expect(
        autostartForPlatform(
          operatingSystem: 'macos',
          environment: env(),
          paths: paths,
          runProcess: runner.runner,
          executable: '/bin/connect',
        ),
        isA<MacosAutostart>(),
      );
      expect(
        autostartForPlatform(
          operatingSystem: 'windows',
          environment: env(),
          paths: paths,
          runProcess: runner.runner,
          executable: r'C:\c.exe',
        ),
        isA<WindowsAutostart>(),
      );
      expect(
        autostartForPlatform(
          operatingSystem: 'linux',
          environment: env(),
          paths: paths,
          runProcess: runner.runner,
          executable: '/bin/connect',
        ),
        isA<LinuxAutostart>(),
      );
    });

    test('ein fehlendes Programm bleibt eine Fehlermeldung', () async {
      runner.missing.add('launchctl');
      final result = await macos().install();
      expect(result.ok, isFalse);
      expect(result.message, contains('launchctl'));
    });
  });
}
