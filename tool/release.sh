#!/usr/bin/env bash
# Veröffentlicht die gebauten Dateien als GitHub Release.
#
#   tool/release.sh --dry-run     # nur zeigen, was passieren würde
#   tool/release.sh               # wirklich veröffentlichen
#   tool/release.sh --vorab       # Vorab-Release für einen Pilot
#   tool/release.sh --freigeben   # das Vorab-Release dieser Version freigeben
#
# Vorab-Release (`--vorab`): GitHub führt es als „Pre-release“, nie als
# neuestes. Der Feed (`releases/latest/download/latest.json`) und die Links
# der Kasse zeigen weiter auf das letzte gewöhnliche Release: kein Connect
# bietet die Version zum Aktualisieren an. Den Pilot erreicht sie nur über die
# direkten Links, die das Skript nennt. Danach prüft es, dass das neueste
# Release unverändert ist. Der Tag zeigt auf den gebauten Stand (`HEAD`, muss
# auf GitHub liegen), nicht auf main: der Pilot läuft vor dem Merge. Die
# Installer kommen aus dem CI-Lauf genau dieses Stands. `--freigeben` macht
# dasselbe Release später ohne neuen Upload zum neuesten, aber nur, wenn es
# jede Datei des bisher neuesten hat (sonst brächen die Links auf „latest“). Braucht der Pilot eine Änderung, wird die
# nächste Version (etwa 1.6.1) gewöhnlich veröffentlicht: auf eine gleiche
# Versionsnummer aktualisiert Connect nicht.
#
# Der Lauf ist **von Hand** gedacht und läuft nicht in der CI: er braucht eine
# angemeldete `gh` (`gh auth login`) mit Schreibrecht auf das Repo.
#
# Warum GitHub Releases statt Firebase Storage: der Storage-Bucket hält
# Kundendaten und darf nicht öffentlich lesbar sein. Das Repo hier ist
# öffentlich — damit liefert es kostenlos stabile Download-Adressen, ohne dass
# irgendwo ein Bucket-Präfix freigeschaltet werden müsste.
#
# Jede Datei landet als Release-Asset **ohne** Version im Namen — die vier
# Namen sind fest verlinkt (README, Kasse ab v1.2 für die Selbstaktualisierung):
#
#   KasseneckConnect-macos-arm64.pkg
#   KasseneckConnect-macos-x64.pkg
#   KasseneckConnect-windows-x64.exe
#   KasseneckConnect-linux-x64.deb
#
# Die Build-Skripte legen sie versioniert in `build/` ab; hier werden sie vor
# dem Hochladen in die unversionierten Namen kopiert. Dazu kommt `latest.json`
# (Feed für den Selbstaustausch ab v1.2) mit den Schlüsseln `darwin-arm64`,
# `darwin-x64`, `windows-x64`, `linux-x64` — die URLs zeigen auf
# `releases/download/v<version>/<unversionierter Name>`. Die Kasse selbst
# verlinkt `releases/latest/download/<name>` (siehe lib/src/downloads.dart) —
# das löst GitHub immer auf das jeweils letzte Release auf, ganz ohne Feed.
#
# Die vier Namen stehen zusätzlich in `lib/src/downloads.dart` und in der
# README-Tabelle; `test/downloads_test.dart` prüft, dass alle drei Stellen
# dasselbe sagen.
#
# macOS-Pakete müssen vor dem Hochladen dieselbe Prüfung bestehen wie im
# Agenten vor dem Ein-Klick-Update (lib/src/update/mac_package.dart): mit
# „Developer ID Installer“ des Teams signiert und von Apple notarisiert
# (Gatekeeper: „Notarized Developer ID“). Fehlt nur das Ticket, holt das
# Skript die Notarisierung nach (`tool/notarize_macos.sh`) — vor den
# unversionierten Kopien, weil der Stapler die Datei verändert. Alles andere
# (unsigniert, fremdes Team, kein notarytool-Profil, Notarisierung
# gescheitert, kein xcrun) bricht ab, auch im Probelauf. Einen Schalter
# dagegen gibt es bewusst nicht: ein solches Paket blockt Gatekeeper auf
# jedem Kundenrechner, und das Ein-Klick-Update lehnt es ab. Testbauten
# (`build_pkg.sh --testbau`) tragen einen anderen Namen und werden hier nie
# gefunden.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=tool/_common.sh
. tool/_common.sh

REPO="${REPO:-kreiseck-at/kasseneck-connect}"
VERSION="$(pubspec_version)"
TAG="v$VERSION"

DRY_RUN=0
MODUS=gewoehnlich
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --vorab|--freigeben)
      if [ "$MODUS" != gewoehnlich ]; then
        echo "--vorab und --freigeben schließen sich aus." >&2
        exit 64
      fi
      MODUS="${arg#--}" ;;
    *) echo "Unbekannte Option: $arg" >&2; exit 64 ;;
  esac
done

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

if ! command -v gh >/dev/null 2>&1; then
  echo "gh (GitHub CLI) wurde nicht gefunden — https://cli.github.com" >&2
  exit 70
fi

# Freigeben: das bestehende Vorab-Release wird das neueste, nichts wird
# hochgeladen.
if [ "$MODUS" = freigeben ]; then
  vorab="$(gh release view "$TAG" --repo "$REPO" --json isPrerelease --jq .isPrerelease 2>/dev/null || true)"
  if [ "$vorab" != "true" ]; then
    echo "$TAG ist auf $REPO kein Vorab-Release (fehlt oder ist schon freigegeben) – nichts zu tun." >&2
    exit 70
  fi
  bisher="$(gh release view --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null | sort -u)"
  jetzt="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null | sort -u)"
  fehlend="$(comm -23 <(printf '%s\n' "$bisher") <(printf '%s\n' "$jetzt") | sed '/^$/d')"
  if [ -n "$fehlend" ]; then
    echo "$TAG fehlen Dateien, die das bisher neueste Release hat – die Links der Kasse auf „latest“ brächen:" >&2
    printf '  %s\n' $fehlend >&2
    echo "Erst hochladen (gh release upload $TAG …), dann freigeben." >&2
    exit 70
  fi
  run gh release edit "$TAG" --repo "$REPO" --prerelease=false --latest
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "Probelauf: nichts geändert."
  else
    echo "Freigegeben: $TAG ist das neueste Release, Connect bietet es zum Aktualisieren an."
  fi
  exit 0
fi

# Ein zweiter Lauf mit derselben Version darf nicht stillschweigend über ein
# bestehendes Release drüberbügeln.
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  echo "Release $TAG existiert bereits auf $REPO." >&2
  echo "Version in pubspec.yaml erhöhen oder das bestehende Release von Hand löschen." >&2
  exit 70
fi

# Vorab: der Tag zeigt auf den gebauten Stand; der muss auf GitHub liegen.
# Vor jeder Prüfung und Notarisierung, damit nichts Falsches eingereicht wird.
if [ "$MODUS" = vorab ]; then
  ZIEL="$(git rev-parse HEAD)"
  if [ -z "$(git branch -r --contains "$ZIEL" 2>/dev/null)" ]; then
    echo "Der Stand $ZIEL liegt nicht auf GitHub – erst pushen, dann die Installer aus dem CI-Lauf dieses Stands nehmen." >&2
    exit 70
  fi
fi

# Plattformschlüssel des Feeds -> Dateiname (mit Version) in build/.
FEED_KEYS=(darwin-arm64 darwin-x64 windows-x64 linux-x64)

file_for_key() {
  case "$1" in
    darwin-arm64) release_name "$VERSION" macos arm64 pkg ;;
    darwin-x64) release_name "$VERSION" macos x64 pkg ;;
    windows-x64) release_name "$VERSION" windows x64 exe ;;
    linux-x64) release_name "$VERSION" linux x64 deb ;;
    *) echo "" ;;
  esac
}

# Was liegt tatsächlich in build/? Ein Release entsteht auf mehreren Rechnern;
# fehlende Plattformen werden übersprungen statt zu scheitern.
PRESENT=()
MISSING=()
for key in "${FEED_KEYS[@]}"; do
  candidate="build/$(file_for_key "$key")"
  if [ -f "$candidate" ]; then
    PRESENT+=("$key")
  else
    MISSING+=("$key")
    echo "Hinweis: $candidate fehlt — $key wird ausgelassen." >&2
  fi
done

if [ "${#PRESENT[@]}" -eq 0 ]; then
  echo "In build/ liegt keine einzige Auslieferungsdatei." >&2
  echo "Erwartet wird z. B. build/$(file_for_key darwin-arm64)." >&2
  exit 70
fi

# Fremde Versionen in build/ sind ein Abbruchgrund, kein Schönheitsfehler: die
# nackten Binaries (kasseneck-connect-<os>-<arch>) tragen keine Version im
# Namen. Aus einem nicht geleerten Verzeichnis wanderte die Binary der
# Vorversion unbemerkt in den Ordner der neuen — und wäre ab v1.2 die Grundlage
# des Selbstaustauschs. Vor jedem Release also: `rm -rf build`, dann bauen.
STALE=()
for candidate in build/KasseneckConnect-*; do
  [ -f "$candidate" ] || continue
  base="$(basename "$candidate")"
  case "$base" in
    *-"$VERSION"-*) ;;
    # Die unversionierten Kopien erzeugt dieses Skript selbst (auch im
    # Trockenlauf) — sie sind kein Fremdbestand und werden gleich überschrieben.
    KasseneckConnect-macos-*.pkg|KasseneckConnect-windows-*.exe|KasseneckConnect-linux-*.deb) ;;
    *) STALE+=("$candidate") ;;
  esac
done

if [ "${#STALE[@]}" -gt 0 ]; then
  echo "In build/ liegen Dateien einer anderen Version als $VERSION:" >&2
  for file in "${STALE[@]}"; do echo "  $file" >&2; done
  echo "Bitte 'rm -rf build' und neu bauen — sonst gehen alte Binaries mit hoch." >&2
  exit 70
fi

# Bricht die Veröffentlichung wegen des macOS-Pakets $1 ab, Grund $2.
abbruch_mac() {
  echo >&2
  echo "Abbruch: $1 – $2" >&2
  echo "Ein solches Paket blockt Gatekeeper beim Kunden, und das Ein-Klick-Update lehnt es ab." >&2
  echo "Abhilfe: README, „Signierung & Notarisierung“. Es wurde nichts veröffentlicht." >&2
  exit 70
}

# macOS-Pakete prüfen und notarisieren — und zwar **vor** den unversionierten
# Kopien: der Stapler schreibt das Ticket in die Datei, also müssen Kopie und
# Prüfsumme im Feed das fertig notarisierte Paket meinen. Was schon ein Ticket
# trägt, wird nicht noch einmal eingereicht (ein zweiter Lauf ist unschädlich).
for key in "${PRESENT[@]}"; do
  case "$key" in darwin-*) ;; *) continue ;; esac
  pkg="build/$(file_for_key "$key")"

  for werkzeug in xcrun pkgutil spctl; do
    command -v "$werkzeug" >/dev/null 2>&1 \
      || abbruch_mac "$pkg" "$werkzeug fehlt; macOS-Pakete lassen sich nur am Mac prüfen und veröffentlichen."
  done

  if ! pkg_developer_id_signed "$pkg"; then
    abbruch_mac "$pkg" "nicht mit „Developer ID Installer … ($CONNECT_TEAM_ID)“ signiert."
  fi
  warn_pkg_cert_expiry "$pkg"

  if xcrun stapler validate "$pkg" >/dev/null 2>&1; then
    echo "Bereits notarisiert: $pkg"
  elif [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] tool/notarize_macos.sh $pkg"
    echo "Hinweis: $pkg ist noch nicht notarisiert. Der echte Lauf holt das nach und bricht ab, wenn es misslingt." >&2
    continue
  else
    echo "Notarisierung nachholen: $pkg"
    NOTARY_STATUS=0
    tool/notarize_macos.sh "$pkg" || NOTARY_STATUS=$?
    if [ "$NOTARY_STATUS" -eq 69 ]; then
      abbruch_mac "$pkg" "nicht notarisiert, und es gibt kein notarytool-Profil (oder kein xcrun)."
    elif [ "$NOTARY_STATUS" -ne 0 ]; then
      abbruch_mac "$pkg" "die Notarisierung ist fehlgeschlagen."
    fi
    if ! xcrun stapler validate "$pkg" >/dev/null 2>&1; then
      abbruch_mac "$pkg" "nach der Notarisierung trägt das Paket kein Ticket."
    fi
  fi

  if ! pkg_notarized "$pkg"; then
    abbruch_mac "$pkg" "Gatekeeper nimmt es nicht als notarisiertes Paket des Teams $CONNECT_TEAM_ID an."
  fi
  echo "Geprüft: $pkg (signiert, notarisiert, von Gatekeeper angenommen)"
done

# Unversionierte Kopien anlegen — das sind die eigentlichen Release-Assets.
ASSET_FILES=()
for key in "${PRESENT[@]}"; do
  name="$(file_for_key "$key")"
  latest="$(strip_version "$name" "$VERSION")"
  cp -f "build/$name" "build/$latest"
  ASSET_FILES+=("build/$latest")
done

# latest.json zusammenbauen.
FEED="build/latest.json"
{
  echo '{'
  echo "  \"version\": \"$VERSION\","
  echo "  \"notes\": \"${NOTES:-}\","
  echo '  "files": {'
  first=1
  for key in "${PRESENT[@]}"; do
    name="$(file_for_key "$key")"
    latest="$(strip_version "$name" "$VERSION")"
    file="build/$latest"
    [ "$first" -eq 0 ] && echo ','
    first=0
    printf '    "%s": {\n' "$key"
    printf '      "url": "https://github.com/%s/releases/download/%s/%s",\n' "$REPO" "$TAG" "$latest"
    printf '      "sha256": "%s",\n' "$(sha256_of "$file")"
    printf '      "size": %s\n' "$(size_of "$file")"
    printf '    }'
  done
  echo
  echo '  }'
  echo '}'
} > "$FEED"
ASSET_FILES+=("$FEED")

echo "== $FEED =="
cat "$FEED"
echo

# Release-Notes aus dem Changelog-Abschnitt dieser Version ziehen — sonst
# steht am Release nirgends, was in der Fassung steckt.
NOTES_FILE="build/RELEASE_NOTES.md"
awk -v ver="$VERSION" '
  $0 ~ "^## " ver "([[:space:]]|$)" { found=1; next }
  found && /^## / { found=0 }
  found { print }
' CHANGELOG.md | sed -e '/./,$!d' > "$NOTES_FILE"

if [ ! -s "$NOTES_FILE" ]; then
  echo "Warnung: kein Changelog-Abschnitt für $VERSION gefunden — Release-Notes bleiben leer." >&2
  echo "Kasseneck Connect $VERSION." > "$NOTES_FILE"
fi

VORAB_ARGS=()
if [ "$MODUS" = vorab ]; then
  VORAB_ARGS=(--prerelease --latest=false --target "$ZIEL")
fi
# Leeres Feld unter `set -u` auch mit bash 3.2 (macOS): nur einsetzen, wenn belegt.
run gh release create "$TAG" --repo "$REPO" --title "$TAG" --notes-file "$NOTES_FILE" ${VORAB_ARGS[@]+"${VORAB_ARGS[@]}"} "${ASSET_FILES[@]}"

if [ "$MODUS" = vorab ]; then
  echo
  echo "Vorab-Release $TAG: kein Connect bietet es zum Aktualisieren an, die Kasse verlinkt weiter das letzte Release."
  echo "Direkte Links für den Pilot:"
  for datei in "${ASSET_FILES[@]}"; do
    name="$(basename "$datei")"
    [ "$name" = "latest.json" ] && continue
    echo "  https://github.com/$REPO/releases/download/$TAG/$name"
  done
  if [ "$DRY_RUN" -eq 0 ]; then
    neuestes="$(gh api "repos/$REPO/releases/latest" --jq .tag_name 2>/dev/null || true)"
    if [ "$neuestes" = "$TAG" ]; then
      echo "FEHLER: GitHub führt $TAG als neuestes Release – Connect bietet es allen an." >&2
      echo "Sofort zurück: gh release edit $TAG --repo $REPO --prerelease --latest=false" >&2
      exit 70
    elif [ -z "$neuestes" ]; then
      echo "WARNUNG: Das neueste Release ließ sich nicht abfragen – von Hand prüfen:" >&2
      echo "  https://github.com/$REPO/releases/latest" >&2
    else
      echo "Geprüft: Das neueste Release bleibt $neuestes."
    fi
  fi
  echo "Später für alle freigeben: tool/release.sh --freigeben"
fi

if [ "${#MISSING[@]}" -gt 0 ]; then
  echo
  echo "Ausgelassen (fehlten in build/):" >&2
  for key in "${MISSING[@]}"; do
    echo "  $key ($(file_for_key "$key"))" >&2
  done
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo
  echo "Nur Probelauf — es wurde nichts veröffentlicht."
else
  echo
  echo "Version $VERSION veröffentlicht: https://github.com/$REPO/releases/tag/$TAG"
fi
