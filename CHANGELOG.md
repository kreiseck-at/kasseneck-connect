# Änderungen

Alle nennenswerten Änderungen an Kasseneck Connect. Die Versionsnummer folgt
[SemVer](https://semver.org/lang/de/); sie steht in `pubspec.yaml` und
`lib/src/version.dart` und wird über `GET /v1/status` sowie im Update-Feed
gemeldet.

## 1.6.1 — noch nicht veröffentlicht

Windows: Connect startet nach der Installation von selbst, ohne
Administratorrechte und ohne schwarzes Fenster.

- **Autostart ohne Administratorrechte.** Bis 1.6.0 legte der Installer eine
  Aufgabe „Bei Anmeldung“ an. Das darf unter Windows nur ein Administrator
  (`schtasks`: „Zugriff verweigert“); bei allen anderen lief Connect nach der
  Installation nicht. Jetzt steht der Start im Run-Schlüssel des angemeldeten
  Benutzers (`HKCU`). Eine Aufgabe aus einer älteren Fassung entfernt der
  Installer; hat sie ein Administrator angelegt, fragt Windows dafür einmal.
- **Kein schwarzes Fenster mehr.** Der neue Starter
  `kasseneck-connect-start.exe` startet den Agenten unsichtbar. Bisher beendete
  das Schließen des Fensters auch Connect.
- **Der Installer meldet, wenn etwas nicht geklappt hat.** `install-autostart`
  wartet bis zu 20 s, bis der Agent antwortet, und meldet sonst einen Fehler;
  der Installer zeigt ihn. Bisher endete er immer mit „fertig“.
- **Nur ein Agent je Benutzer (Windows).** Ein zweiter Start endet mit „Connect
  läuft schon.“ statt sich den nächsten Port zu nehmen.
- Startmenü: „Kopplungscode“ und „Diagnose“ bleiben offen, bis man sie schließt.
  Am Ende der Installation ist „Kopplungscode anzeigen“ nicht mehr vorausgewählt,
  sonst stünde doch wieder ein schwarzes Fenster da.
- CI: Installation, nächster Start, Update und Deinstallation als gewöhnlicher
  Windows-Benutzer ohne Administratorrechte.

## 1.6.0 — nur als Vorab-Fassung für einen Pilot

USB-Bondrucker am Windows-PC und am Mac über die Druckerwarteschlange des
Systems (Windows-Spooler, CUPS). Ein doppelter Bon ist schlimmer als ein
fehlender: Connect löscht jeden gescheiterten eigenen Auftrag aus der
Warteschlange, damit ihn das System nicht nach dem Einschalten druckt.

- **Neue Anbindung `kind: "system"`** mit `queue` (Name der Windows-
  Warteschlange, 1 bis 256 Zeichen, ohne Steuerzeichen) statt `host`/`port`.
  Nur mit der Fähigkeit `system_printers`, die es unter Windows und macOS
  gibt; sonst ist `system` eine unbekannte Anbindung wie bis 1.5.0.
- **`GET /v1/printers/system`:** die Drucker des PCs (Warteschlange, Anschluss,
  Treiber, Standard, `likelyReceipt`, `raw`, `state`, `configuredId`) ohne
  PDF, XPS, OneNote, Fax und Datei-Anschlüsse; vermutliche Bondrucker zuerst.
  Abgeschaltet oder unter Linux 404 wie ein unbekannter Pfad.
- **Druck:** RAW über `winspool.drv` (FFI, eigener Isolate), Dokumentname
  immer „Kasseneck Bon“. Vor dem ersten Byte prüft Connect die Warteschlange:
  fehlt, angehalten, offline, Papier leer, Deckel offen oder noch wartende
  Aufträge – dann kein Byte und `printer_offline`, `paper_out`, `cover_open`
  bzw. `printer_not_ready`. Danach beobachtet Connect den Auftrag alle 150 ms
  bis 1,5 s vor dem Zeitlimit; Fehlerstatus oder Zeit um: der Auftrag wird
  gelöscht. `mayHavePrinted: false` nur, wenn er nachweislich gelöscht ist und
  nie gedruckt hat; sonst `true`. Kein zweiter Versuch aus der Warteschlange
  von Connect – die Windows-Warteschlange hält und wiederholt selbst.
- **macOS über CUPS:** `libcups` über FFI, Rohdaten als
  `application/vnd.cups-raw` an jedem Treiber vorbei (alle 256 Bytewerte
  unverändert, in der CI gegen das echte CUPS geprüft). Die Zustände von CUPS
  werden in dieselben Bits übersetzt; die Liste zeigt den Anzeigenamen des
  Mac, als Anschluss nur die Art (`USB`, `socket` …), nie Adresse oder
  Seriennummer. Ein vom Gerät gemeldetes `offline` sperrt nicht (CUPS lässt es
  nach dem Ausstecken stehen, bis der nächste Auftrag läuft); die Kasse sieht
  `offline` nur, solange ein Auftrag läuft, denn im Leerlauf ist die Meldung
  von einem früheren Auftrag. Ein Auftrag, den CUPS nicht mehr kennt, gilt als unklar, nie
  als gedruckt. Ist der Drucker nicht erreichbar, meldet CUPS den Auftrag
  trotzdem als laufend: dann `mayHavePrinted: true`, bis die Messung am Gerät
  Genaueres zeigt. Die Sätze nennen den Mac und „Drucker & Scanner“ statt
  Windows.
- **Eigener Bon noch im Löschen:** hängt der Anschluss, bleibt ein gelöschter
  Bon eine Weile im Zustand DELETING (Windows-CI: `0x2014`). Der nächste Bon
  wartet weiter (`printer_not_ready`), aber mit eigenem Satz: „Der letzte Bon
  wird in der Windows-Druckerwarteschlange noch abgebrochen. Drucker
  einschalten oder kurz warten, dann erneut drucken.“
- **Vorab-Release für einen Pilot:** `tool/release.sh --vorab` (GitHub
  „Pre-release“, nie das neueste; kein Connect bietet es an; der Tag zeigt
  auf den gebauten, gepushten Stand) und `tool/release.sh --freigeben` (nur
  mit jeder Datei des bisher neuesten Releases).
- **Messwerkzeug `drucker-messen`:** ohne `--queue` die Drucker des Computers,
  mit `--queue` schreibt es jede Änderung an Warteschlange und Aufträgen (Bits
  mit Namen, Rohwerte von CUPS) mit Zeit auf den Bildschirm und nach
  `logs/drucker-messung-<Zeit>.txt`; `--testbon` druckt dabei einen kurzen
  Testbon auf demselben Weg wie die Kasse.
- **Neuer Fehlercode `raw_unsupported`:** der Windows-Treiber nimmt keine
  Bon-Daten an (v4-/XPS-Treiber). Kein Byte gesendet.
- **Für Systemdrucker entfällt** Kennung (GS I, ARP), Wiederfinden,
  Papier/Deckel über `DLE EOT` und das Warten auf das Ende der Verbindung. Der
  Statustakt fragt nur den Zustand der Warteschlange.
- **Not-Aus:** `disabledFeatures: ["system_printers"]` – die Fähigkeit
  verschwindet, die Liste antwortet 404, ein eingerichteter Systemdrucker
  meldet `printer_offline` mit „USB-Druck ist in Kasseneck Connect
  abgeschaltet.“
- **Downgrade auf 1.5.0:** 1.5.0 liest einen Systemdrucker als `tcp9100` ohne
  Adresse (er druckt dort nicht) und behält `queue` als unbekanntes Feld. 1.6.0
  heilt ihn danach wieder zu `system`.
- **Diagnose und `doctor`** zeigen die Warteschlange je Drucker und die Drucker
  am PC (Anschluss, Treiber, RAW, Aufträge in der Warteschlange).
- Zwei Punkte über die Spec hinaus: Scheitert das Schreiben nach dem ersten
  Byte, gilt dieselbe Regel wie nach dem Zeitlimit (löschen, `false` nur ohne
  Druck). Und gezählt werden nur Aufträge, die noch nicht gedruckt sind
  (`EnumJobsW`) – ein eben gedruckter Bon steht in Windows noch einen
  Augenblick in der Warteschlange und hielte sonst den nächsten auf. Ein halb
  geschriebenes Dokument verwirft Connect mit `AbortPrinter`, nie mit
  `EndDocPrinter`.
- **Status-Bits noch nicht am Gerät gemessen:** die Auslegung folgt der
  Dokumentation von Windows und CUPS; Messung (`drucker-messen`) und Abnahme
  am Windows-PC und am Mac mit USB-Bondrucker kommen vor der Veröffentlichung.

## 1.5.0 — 2026-11-13

Grundsatz: nie schlechter als 1.4.2 – „es darf nicht kaputt gehen“ geht vor
Abdeckung. Jede Neuerung lässt sich in der `config.json` einzeln abschalten
(`disabledFeatures`), abgeschaltet verhält sich Connect dort wie 1.4.2. Neue
Felder, Routen und Codes sind additiv; die Kasse entscheidet an `features`.

- **Nur bewiesene Modelle:** Papier und Deckel, `printer_not_ready`, die
  Kennungsprüfung vor dem Bon, das Warten auf das Ende der Druckverbindung und
  der Statustakt laufen nur für Drucker, deren
  über `GS I 67` gelesenes Modell im Gerätetest bewiesen ist
  (`bewieseneModelle`). Jeder andere Drucker druckt exakt wie bis 1.4.2.
- **Gerätetest Epson TM-T20III** (10. und 11.11.2026, Firmware 20.05,
  Netzwerk) – damit das erste bewiesene Modell: `DLE EOT 2/4` antworten
  sofort; Deckel offen oder Rolle heraus: Verbindung angenommen, keine Antwort
  am Stück; nach dem Schließen antwortet er nach rund 3 s wieder; nach einem
  Bon von 8 KB schweigt er rund 0,5 s und antwortet nach 1,0 s, auch während
  er noch druckt.
- **Gerätetest zwei Connect an einem TM-T20III** (12.11.2026, Firmware
  20.05): der Drucker bedient nur eine Verbindung zugleich und schweigt auf
  weitere, solange er die eine bedient. Mit dem Vorabstand von 1.5.0 hielt jeder Connect
  das Schweigen des anderen für „Deckel offen“, beide blieben nach dem
  Schließen 90 s und länger `not_ready`, ein Bon wurde mit
  `printer_not_ready` abgelehnt, während der andere Connect druckte, und Bons
  eines Connect kamen in falscher Reihenfolge (A2 vor A1). Daraus folgen die
  drei nächsten Punkte.
- **Schweigen ist nur ein Hinweis:** Schweigen hält nie einen Bon auf – weder
  aus dem Takt noch aus der Prüfung vor dem Bon; er geht wie bis 1.4.2 hinaus.
  `printer_not_ready` und `readiness: not_ready` nur noch aus einer Antwort
  des Druckers (Papierende, Deckel offen). Bleiben bei einem Drucker mit
  `statusCapableAt` zwei Abfragen in Folge ohne Antwort: `readiness: unknown`
  und neu `readinessHint: "no_status_answer"`; eine einzelne ändert nichts
  (kein Flackern), jede gültige Antwort beendet den Hinweis.
- **Abfragen kurz und selten:** keine Nachfragen mehr nach Schweigen (bisher
  alle 5 s); jede Abfrage eine Verbindung (bisher zwei), Antwortfenster 1 s
  bei einem Drucker mit `statusCapableAt`, sonst 250 ms; Takt 60 s plus
  zufällig bis 15 s; der Takt fragt nicht, wenn ein eigener Bon vor ihm in
  der Warteschlange stand. `GET /v1/printers` öffnet zu einem bewiesenen
  Modell, mit dem Connect in den letzten 10 s erfolgreich verbunden war, keine
  Verbindung. Gerätetest 12.11.2026 abends (zwei Connect, Kasse ruft die
  Liste jede Sekunde ab): der TM-T20III bedient eine neue Verbindung erst rund
  0,5 s nach dem Ende der vorigen – mit 250 ms und einer Probe je Abruf zeigte
  ein Connect den Hinweis fast dauernd, obwohl der Drucker bereit war.
- **Reihenfolge je Drucker** (`print_order`): bei einem bewiesenen Modell geht
  der nächste Bon (oder eine Abfrage) erst an den Drucker, wenn dieser die
  vorige Druckverbindung beendet hat, höchstens 3 s; `ok` kommt wie bis 1.4.2
  sofort. Beendet ein Drucker die Verbindung nie selbst, entfällt das Warten.
- **Nachprüfung zwei Connect an einem TM-T20III** (13.11.2026): 10 Bons
  abwechselnd von beiden, je 0,1–0,8 s bis `ok`, auf dem Papier genau in
  dieser Reihenfolge. Deckel offen: die Bons beider angenommen (rund 1,1 s),
  `readinessHint: "no_status_answer"` statt `not_ready`; nach dem Schließen in
  Reihenfolge gedruckt, der Hinweis verschwand von selbst. 10 min Leerlauf, die
  Liste alle 15 s abgerufen: kein falscher Hinweis. Das kurze leere Stück nach
  dem Schließen des Deckels schneidet der Drucker selbst ab, auch ohne Bon.
- **Gerätetest Hobex-Testterminal** (12.11.2026, HPS 1.14.4, Testsystem):
  Terminal unter neuer Adresse über die TID gefunden; ein Aufruf an die alte
  Adresse ging nach 10 s ohne Verbindung genau einmal an die bestätigte neue
  (`endpoint.relocated: true`), auch mit führender Null in der TID; während
  einer Zahlung `terminal_busy` für jeden zweiten Aufruf, Status frei;
  `betrieb-abwarten` wartet und `caffeinate -w` hält den Mac nur während der
  Zahlung wach; Abbruch vor dem Karteneinlesen und Aufhebung einer Zahlung
  über Connect wie beschrieben.
- **Installationskennung:** `installationId` (UUID v4) in `GET /v1/status`,
  auch ohne Token; zusätzlich in `installation-id`, damit ein Zurückstufen sie
  nicht verliert. Der Start scheitert nie an ihr.
- **Gerätekennung der Drucker** aus mDNS-TXT (Frist 0,5 s), `GS I 67/68` und
  ARP – beim Anlegen, nach einer Druckersuche und auf Zuruf, nie wegen eines
  Bons. Nach einem `GS I` ohne gültige Antwort folgt keines mehr; ein Gerät,
  das `DLE EOT`, aber nicht `GS I 67` beantwortet (volle Frist, kein eigener
  Bon druckt), bekommt frühestens 6 h später ein zweites und danach keins mehr
  (`idQueryMissedAt`, `idQueryUnansweredAt`; erst eine andere Adresse oder Art
  setzt beides zurück). Nur eine andere
  Seriennummer beweist einen anderen Drucker; der Druck
  wird dadurch nie blockiert. Steht dort dauerhaft ein anderer und ist der alte
  nirgends zu finden, übernimmt Connect die neue Kennung (`relocations` mit
  `kind: replaced`). `POST /v1/printers/discover` nennt je Fund `model` und
  `serial`.
- **Papier und Deckel** vor jedem Bon (`DLE EOT 2/4`): `paper_out` und
  `cover_open` statt eines stillen „gedruckt“, kein Byte gesendet; „fast
  leer“ druckt. Schweigen siehe „Schweigen ist nur ein Hinweis“. Vor einem
  Bon fragt Connect nicht, solange der eigene vorige noch druckt (Bons direkt
  hintereinander ohne Zuschlag). Statustakt bei offener Kasse,
  `POST /v1/printers/{id}/status`, Felder `paper`, `cover`, `readiness`,
  `readinessHint`, `statusAt`.
- **Langsame Freigabe:** lehnt ein Drucker die Druckverbindung direkt nach der
  eigenen ab, versucht Connect dieselbe Adresse bis zu 3 s lang erneut und
  prüft danach nicht mehr vor seinen Bons. Das gilt auch auf dem Weg wie bis
  1.4.2 nach einer eigenen Abfrage-Verbindung (Erkennung nach dem Anlegen oder
  einer Suche, Statusabfrage, Suche): der Testdruck direkt nach dem Anlegen
  geht so wie in 1.4.2.
- **Mehrere Kassen an einem Drucker:** fragt ein anderer Rechner einen
  bewiesenen Drucker gerade ab und lehnt er deshalb ab, gilt er nach eigenem
  Kontakt in den letzten 10 s als belegt (Wiederholung bis 3 s, ohne „gibt
  langsam frei“); nach einer abgelehnten Druckverbindung folgt der zweite
  Versuch nach 0,6 s – nie weniger Druckversuche als bis 1.4.2.
- **Wiederfinden:** Drucker unter neuer Adresse nur mit derselben über
  `GS I 68` gelesenen Seriennummer (die MAC ist nur ein Hinweis), nie unter der
  Adresse eines anderen eingerichteten Druckers; die gründliche Suche schickt
  Bytes nur an Geräte mit derselben Herstellerkennung (OUI) wie die gemerkte
  MAC und sucht ohne gemerkte MAC gar nicht – andere Geräte im Netz bekommen
  wie bis 1.4.2 kein Byte. Terminal per TID; Terminal-Aufrufe ohne Verbindung laufen genau einmal an der
  bestätigten Adresse derselben TID (Geld bei älterer Bestätigung erst nach
  einer Diagnose dort). `endpoint` in Terminal-Antworten, `locate` für Drucker
  und Terminal, `device_not_found`. Ein ausgeschalteter Drucker kostet nie
  länger als bis 1.4.2. Die Terminal-Suche im Hintergrund läuft nur bei
  offener Kasse, im Abstand 5, 15, dann 60 min.
- **TID ohne führende Nullen:** Connect schickt die TID so, wie das Terminal
  sie annimmt (`012345678` → `12345678`; HPS 1.14.4 lehnt die Form mit Null
  ab). Meldet ein Terminal darauf „Invalid TID“, geht derselbe Aufruf genau
  einmal in der Form der Kasse hinaus (wie 1.4.2). Die gemerkte Adresse des
  Terminals überschreibt kein älterer Speichervorgang, und die Suche
  übernimmt nichts, wenn inzwischen ein anderes Terminal gemerkt ist. Die Seriennummer des Terminals (`sn`) wird zusätzlich gemerkt.
- **terminal_busy:** ein zweiter langer Terminal-Aufruf, Diagnose, Test oder
  Suche während einer Zahlung bekommt sofort `terminal_busy` (mit
  `terminalHttpStatus: 409`); eine Suche, die eine Zahlung unterbricht, meldet
  `incomplete: true`.
- **Sperren bei laufenden Vorgängen:** `update_device_busy`, Warten vor dem
  Installer (Phase `waiting`), `betrieb.lock` samt Warten im postinstall,
  `POST /v1/restart` mit `restart_busy`, Schlafsperre nur während Druck und
  Zahlung. Jede Sperre läuft nach spätestens 6 min ab; überlappende Vorgänge
  frischen sie auf. Ein Fehler beim Schreiben von `betrieb.lock` bleibt beim
  einen Schritt (Logzeile), der nächste Vorgang schreibt wieder.
- **Diagnose:** `GET /v1/diagnosis` nach Positivliste, Kopplungscodes
  geschwärzt; `doctor` nennt abgeschaltete Neuerungen.
- **Log:** 5 MB je Datei, 50 MB insgesamt; `launchd.*.log` beim Start gekürzt.
  Zwei Prozesse, die zugleich rotieren, überschreiben einander keinen Teil.
- **Terminal-Aufrufe** haben eine Frist für Verbindung, Kopf und Rumpf
  zusammen.
- **Konfiguration:** Felder einer neueren Fassung überleben das Speichern.

## 1.4.2 — 2026-11-09

- **Terminal: „nichts gesendet“ ist jetzt erkennbar.** Kommt keine Verbindung
  zum Terminal zustande (abgelehnt, keine Route, kein Aufbau in 10 s), meldet
  Connect den neuen Code `terminal_unreachable`: die Anfrage hat das Terminal
  nachweislich nicht erreicht. `terminal_offline` heißt nur noch „Verbindung
  stand und ist abgerissen“ (Ausgang offen), `timeout` und `terminal_error`
  bleiben, wie sie waren. Der Verbindungsaufbau hat bei jedem Aufruf ein
  eigenes Limit von 10 s – eine falsche Terminal-IP blockierte eine Zahlung
  bisher bis zu 4 Minuten. Der Weckversuch der Probe greift auch bei
  `terminal_unreachable`; Zahlung und Gutschrift wiederholt Connect weiterhin
  nie. Ein Proxy aus der Umgebung gilt für das Terminal nicht mehr.
- **Konfiguration geht nicht mehr verloren.** Jedes Speichern behält die
  vorige gute Fassung als `config.json.bak`. Eine unbrauchbare `config.json`
  (kein JSON, leer, nicht lesbar) legt Connect einmalig als
  `config.json.defekt-<UTC-Zeitstempel>` ab (Rechte 600), meldet sie als
  Fehler und nimmt die Sicherung. Bisher fiel er still auf die
  Standardkonfiguration zurück, und das nächste Speichern überschrieb
  Kopplungen und Drucker endgültig.
- **macOS „Lokales Netzwerk“:** `Kasseneck Connect.app` trägt jetzt
  `NSLocalNetworkUsageDescription` (Text im Freigabe-Dialog) und die
  Druckerdienste in `NSBonjourServices`. Scheitert eine Verbindung zu Drucker
  oder Terminal am Mac mit „No route to host“, nennt die Meldung den Weg zur
  Freigabe; die Codes bleiben (`printer_offline`, `terminal_unreachable`).
  `detail.reason` nennt bei Druckfehlern zusätzlich den Betriebssystem-Fehler.
- **Release nur signiert und notarisiert:** `tool/release.sh` bricht bei einem
  macOS-Paket ohne Developer-ID-Signatur des Teams, ohne Notarisierung oder
  ohne Zusage von Gatekeeper ab (bisher: Warnung und trotzdem veröffentlicht);
  es prüft wie der Agent vor dem Ein-Klick-Update. `build_pkg.sh` bricht ohne
  beide Signaturen ab; die CI baut mit `--testbau` (Name `…-testbau.pkg`, nie
  veröffentlicht). Alle drei Skripte warnen, wenn ein Signierzertifikat in
  weniger als 60 Tagen abläuft.

## 1.4.1 — 2026-11-02

- Keine Änderung am Verhalten. Versionsschritt, an dem die Aktualisierung auf
  einen Klick aus der Kasse (ab 1.4.0) am Gerät erprobt wird.

## 1.4.0 — 2026-11-02

- **Aktualisieren auf einen Klick (macOS):** `GET /v1/update` nennt die
  neueste Version aus `latest.json` (höchstens alle 6 Stunden abgerufen, die
  Antwort wartet nie länger als ~1 s), `POST /v1/update` lädt das Paket,
  prüft Größe, SHA-256, Signatur des Teams `6KMT4H4CNE` und Notarisierung und
  öffnet den Installer; Fortschritt als `update.progress`, Fehler als
  `update.failed`, vor dem Öffnen `agent.restarting`. Neue Fähigkeit `update`
  in `features`. Windows und Linux: nur Anzeige, Aktualisieren per Download.
- **Systemangaben im Status:** mit Token zusätzlich `osVersion` und `arch`
  (für den Bestand in Kasseneck: welche Connect-Version auf welchem System).

## 1.3.0 — 2026-11-02

- **Bluetooth-Brücke (macOS):** die Kasse erreicht Bluetooth-Geräte, allen
  voran den Etikettendrucker, über die lokale API statt über Web Bluetooth —
  damit auch in Safari. Neue Pfade unter `/v1/bluetooth` (Zustand, Suche,
  Zulassen/Vergessen, Verbinden bei Bedarf, GATT, Lesen, Schreiben, Abos,
  Meldungspuffer, Belegung je Gerät) und die Ereignisse `bluetooth.state`,
  `bluetooth.device` und `bluetooth.notification`. Nutzbar sind nur
  zugelassene Geräte (höchstens 16, in der `config.json`); Sperrliste wie bei
  Web Bluetooth plus Firmware-Update-Dienste. Connect hält eine Verbindung 60 s
  nach, verbindet während eines Bedarfs still neu samt Abos und setzt die
  Verbindung zurück, wenn eine Belegung ohne Freigabe endet. Geschriebene
  Bytes kommen nie ins Log. `GET /v1/status` meldet die Fähigkeit in
  `features` (`bluetooth`), `doctor` zeigt das Hilfsprogramm und ob der Agent Bluetooth kann.
- **Bluetooth-Hilfsprogramm:** ein kleines Swift-Programm (CoreBluetooth)
  spricht Bluetooth, die Logik bleibt im Agenten. Der Agent startet es erst
  beim ersten Bluetooth-Aufruf, überwacht es und startet es nach Absturz oder
  Hänger neu; die übrigen Endpunkte laufen dabei unberührt weiter.
  CLI-Befehle berühren Bluetooth nie.
- **HTTPS-Zugang (macOS):** zusätzlich zu HTTP lauscht der Agent auf
  `https://127.0.0.1:27190` (Ausweich bis 27197), weil Safari eine Seite unter
  `https://` nicht an `http://127.0.0.1` lässt. Das Zertifikat stammt von einer
  lokalen Zertifizierungsstelle je Rechner (nur für `127.0.0.1` und
  `localhost`); der Installer vertraut ihr einmal (Kennwort oder Touch ID),
  sonst `kasseneck-connect zertifikat-vertrauen`. Das Serverzertifikat erneuert
  der Agent selbst.
- **App-Paket:** Connect liegt am Mac als `Kasseneck Connect.app` unter
  `/usr/local/kasseneck-connect/` (Agent und Hilfsprogramm, Info.plist mit
  Freigabetext, Symbol aus der Marke, kein Dock-Symbol). Der LaunchAgent
  startet die Binary im Paket, `/usr/local/bin/kasseneck-connect` zeigt
  hinein. macOS fragt die Bluetooth-Freigabe beim ersten Bluetooth-Zugriff
  im Namen von „Kasseneck Connect“. Ein Update von 1.2.x behält
  Konfiguration, Kopplungen und Drucker; beim ersten Update von 1.2.x fragt
  macOS einmal nach Kennwort oder Touch ID (Vertrauen in die lokale
  Zertifizierungsstelle), bei späteren Updates nicht mehr. Mindestens
  macOS 14.
- **Deinstallieren:** `uninstall.sh` entfernt zusätzlich das App-Paket, das
  Vertrauen in die lokale Zertifizierungsstelle und die Bluetooth-Freigabe.

## 1.2.5 — 2026-08-20

- **Terminal-Wachhalten:** Android-Terminals legen das WLAN im Ruhezustand
  schlafen; nach ein paar Minuten Stille antworten sie minutenlang gar nicht
  mehr. Der Agent merkt sich das Terminal beim ersten erfolgreichen Kontakt
  (Suche, Test oder Zahlung), schreibt die Adresse in die Konfiguration und
  berührt sie fortan alle 45 s per kurzem TCP-Verbindungsaufbau — keine Daten,
  keine Zahlung, nur genug, damit das Funkmodul nicht einschläft. Nach einem
  Neustart des Agenten läuft das Wachhalten von selbst weiter.

## 1.2.4 — 2026-08-20

- **Schlafende Terminals werden gefunden:** das Hobex-Terminal verschläft im
  WLAN-Stromsparmodus die erste Anfrage (sie weckt nur das Funkmodul) und
  antwortet auf die zweite in Millisekunden — belegt am Gerät. Die
  Terminal-Suche klopft jetzt 2 s je Adresse an (statt 300 ms; Budget 18 s),
  und Probe/Diagnose/Status machen bei Timeout oder „nicht erreichbar“ genau
  EINEN Weckversuch. Zahlungen bekommen den Automatismus bewusst nicht — die
  dürfen nie doppelt hinausgehen.

## 1.2.3 — 2026-08-20

- **Update startet den Agenten zuverlässig neu:** beim Aktualisieren über
  einen laufenden Agenten beendet `bootout` den alten Dienst asynchron — das
  sofortige `bootstrap` scheiterte, und der Agent blieb stehen (belegt beim
  Update auf 1.2.2; die Kasse meldete „nicht gefunden“). `install-autostart`
  wiederholt das Laden jetzt mit kurzen Pausen, bis launchd den Platz
  freigegeben hat.

## 1.2.2 — 2026-08-20

- **Terminal-Zahlung repariert:** HPS-Aufrufe gehen jetzt mit ausdrücklichem
  `Content-Length` hinaus. Ohne ihn schickte Dart den Rumpf chunked, und der
  eingebettete HPS-Server antwortete mit Klartext statt JSON — die Zahlung
  kam nie am Terminal an (belegt an hps 1.10.0). Der Fix ist end-to-end am
  Gerät verifiziert (Zahlung → Kartenflow → saubere JSON-Antwort).

## 1.2.1 — 2026-08-20

- **Terminal-Suche und -Test repariert:** das echte HPS kennt
  `GET /api/terminals` gar nicht („Endpoint not implemented“) — den Endpunkt
  gibt es nur in der Hobex-Cloud-API. Erkennungs-Probe ist jetzt die TID-lose
  Diagnose `GET /api/terminals/0/diagnosis`: das Terminal antwortet darauf mit
  HTTP 200 und `responseCode 100108 „Invalid TID“` (belegt an hps 1.10.0),
  ohne Zahlung und ohne Nebenwirkung. `POST /v1/terminal/test` nimmt optional
  eine `tid` und liefert dann die echte Diagnose samt Gerätestatus; die TID
  selbst kann die Suche nicht liefern (sie steht im Vertrag/Panel).

## 1.2.0 — 2026-08-20

- **Terminal-Suche:** `POST /v1/terminal/discover` scannt das Kassen-Netz auf
  Port 8080 (gleiches Verfahren wie die Druckersuche) und fragt jeden offenen
  Kandidaten mit `GET /api/terminals` nach — nur wer mit einer Terminal-Liste
  antwortet, ist ein Treffer (Router-UIs und Kameras lauschen auch auf 8080).
  Liefert Host, Port und TIDs; die Kasse muss die IP nicht mehr am Gerät
  ablesen.

## 1.1.0 — 2026-08-20

- **Kartenterminal (Hobex HPS):** der Agent reicht Terminal-Aufrufe der Kasse
  an das HPS im Kassen-Netz weiter (JSON-REST auf Port 8080; der Browser kann
  das von einer https-Seite aus nicht selbst). Neue, token-geschützte
  Endpunkte: `POST /v1/terminal/test` (Erreichbarkeit, liefert die
  Terminal-Stammdaten samt TID), `…/diagnosis`, `…/payment` (blockiert bis
  zum Ende des Kartenflows, bis zu 4 Minuten; Beträge in Cent, die Brücke
  übersetzt in Euro), `…/status` (Rettungsweg nach Verbindungsabriss) und
  `…/abort`. Eine **Ablehnung** ist keine Störung: sie kommt als `ok:true`
  mit dem HPS-`responseCode` durch — nur Transportfehler werden übersetzt
  (`terminal_offline`, `timeout`, `terminal_error`).

## 1.0.3 — 2026-08-20

- **Kopplung in einem Schritt:** neuer Endpunkt `POST /v1/pair/direct` gibt der
  Kasse den Token direkt in der Antwort zurück — kein Browsersprung auf die
  Kopplungsseite, kein Code. Erreichbar nur für Seiten, deren Herkunft die
  serverseitige Allowlist passiert; Aufrufe ohne Origin-Kopfzeile werden
  abgewiesen (Werkzeuge koppeln weiter über `kasseneck-connect pair`). Teilt
  sich die 10-Sekunden-Drossel mit `POST /v1/pair/request`. Der bisherige
  Code-Weg bleibt vollständig bestehen.
- `tool/notarize_macos.sh`: die Profil-Vorprüfung läuft jetzt über
  `notarytool` selbst — `security find-generic-password` sieht den
  Profileintrag nicht, wodurch 1.0.2 zunächst unnotarisiert veröffentlicht
  wurde (die Assets wurden nachträglich ersetzt).

## 1.0.2 — 2026-08-20

- **Signiert und notarisiert (macOS).** Binary und Installationspaket tragen
  eine Developer-ID-Signatur — Herausgeber **POST NOW e.U.** (Team-ID
  6KMT4H4CNE) — und sind bei Apple notarisiert; das Ticket ist ins Paket
  geheftet. Der Umweg über „Systemeinstellungen → Datenschutz & Sicherheit →
  Dennoch öffnen“ entfällt, das Paket öffnet sich wie jede gekaufte Software.
  Die Binary läuft mit Hardened Runtime.
- `tool/build_macos.sh` und `tool/pkg/macos/build_pkg.sh` signieren, sobald der
  Schlüsselbund die Zertifikate hergibt, und warnen sonst (die CI baut
  weiterhin unsigniert). Neu dazu `tool/notarize_macos.sh`; `tool/release.sh`
  holt die Notarisierung vor dem Veröffentlichen selbst nach.

## 1.0.1 — 2026-08-20

- **Kopplung aus der Kasse anstoßbar.** `POST /v1/pair/request` erzeugt einen
  frischen Kopplungscode und öffnet die Kopplungsseite im Standardbrowser des
  Rechners — die Kasse braucht dafür weder einen Token noch den Umweg über
  `kasseneck-connect pair`. Der Code steht ausschließlich in dem lokal
  geöffneten Fenster, die Antwort ist bloß `{ok: true}`. Höchstens eine
  Anforderung je 10 Sekunden (`pair_request_throttled`).

## 1.0.0 — 2026-08-19

Erste ausgelieferte Fassung: der Agent kann alles, was die Browser-Kasse zum
Drucken braucht.

- **Lokale API und Kopplung.** HTTP-Schnittstelle ausschließlich auf
  `127.0.0.1:27182` (Fallback bis 27189), feste Herkunftsliste und
  Kopplungstoken. Der sechsstellige Code gilt 10 Minuten, nach 5 Fehlversuchen
  ist die Kopplung 60 Sekunden gesperrt; vom Token bleibt nur der SHA-256-Hash
  im Agenten.
- **Netzwerkdrucker.** Bondrucker über TCP 9100 (roher ESC/POS-Strom) und über
  Epson ePOS-Print (HTTP/HTTPS, `devid` je Gerät). Der Agent ist reiner
  Transport — die Bytes entstehen in der Kasse.
- **Druckersuche.** mDNS (3 s) und auf Wunsch ein Portscan **aller** lokalen
  IPv4-Netze (höchstens vier, ein Netz je /24, insgesamt bis 8 s). Die Antwort
  nennt die abgesuchten Netze, damit die Kasse zeigen kann, wo gesucht wurde.
- **Druckwarteschlange.** Seriell je Drucker, 10 s Zeitlimit je Versuch, genau
  eine Wiederholung — und nur, wenn sicher nichts hinausgegangen ist. Derselbe
  `jobId` druckt auf demselben Drucker 60 Sekunden lang kein zweites Mal;
  gemerkt wird nur, was ein zweiter Druck verschlimmern könnte.
- **Ereignisse.** WebSocket `/v1/events` mit `hello`, `printer.state`,
  `print.done` und `print.failed`, Ping alle 30 Sekunden, Token auch als
  Query-Parameter (der Browser kann bei `new WebSocket(…)` keine Kopfzeilen
  setzen).
- **Autostart.** LaunchAgent (macOS), Aufgabenplanung „Bei Anmeldung"
  (Windows) und `systemd --user` (Linux) — eingerichtet und wieder entfernt
  über `install-autostart` / `uninstall-autostart`.
- **Diagnose.** `kasseneck-connect doctor` nennt Version, Pfade, den Port, auf
  dem ein Agent antwortet, die eingetragenen Drucker samt Zustand, den
  Autostart-Zustand und die letzten Fehlerzeilen. Das Log rotiert täglich und
  enthält nie Beleginhalte.
- **Installer.** macOS-`.pkg`, Windows-`.exe` (Inno Setup, ohne
  Administratorrechte nach `%LocalAppData%`) und Linux-`.deb`. Beide
  Signaturen fehlen in dieser Fassung — die Wege an Gatekeeper und SmartScreen
  vorbei stehen in der README.
- **Release-Feed.** `tool/release.sh` lädt die Artefakte nach
  `connect/<version>/` und `connect/latest/` und schreibt `latest.json`
  (Version, SHA-256, Größe je Plattform) als Grundlage des Selbstaustauschs.
