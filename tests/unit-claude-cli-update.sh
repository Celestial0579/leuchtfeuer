#!/usr/bin/env bash
# Unit-Test: Die aktualisierte Claude-Code-CLI lädt der Assistent, nicht Claude (claude_cli_aktualisieren
# in claude.sh).
#
# Bisher lud lf-claude die CLI selbst nach ~/.local/bin, und das Ergebnis der Prüfung stand in seinem
# Home. Claude konnte so eine eigene CLI samt Prüfmarke auf dem Stick ablegen, die bei jedem späteren
# Kunden startete. Jetzt gilt:
#   - geladen wird nur die stabile Fassung, die neuer ist als die der ISO,
#   - nur mit einem Manifest, das der Anthropic-Schlüssel signiert hat, und nur die Datei mit dem
#     sha256 aus diesem Manifest, geprüft an der Datei, die schon root gehört,
#   - "claude" heißt im Ordner nur eine Datei, die die Prüfung der Sperre bestanden hat (claude.ok),
#   - eine Fassung, die nicht bestanden hat, wird nicht noch einmal geladen (claude.fail),
#   - während und nach einer Freigabe wird nichts geladen, und kommt eine Freigabe während des
#     Downloads oder der Prüfung, wird nichts mehr auf den Speicher geschrieben,
#   - es läuft höchstens eine Aktualisierung (Sperrdatei mit flock).
# Ohne Netz und ohne root: curl, gpg, sudo, claude_as und lf-claude-check sind Attrappen.
set -u
cd "$(dirname "$0")/.." || exit 1
export LC_ALL=C.UTF-8

fails=0
check() {
	if eval "$2"; then echo "  ok   $1"; else echo "  FAIL $1 ($2)"; fails=$((fails + 1)); fi
}

T=$(mktemp -d)
export T
mkdir -p "$T/bin" "$T/netz"
# curl: liefert Dateien aus $T/netz, nur für https://downloads.claude.ai/…
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
out='' url=''
while (($#)); do
	case $1 in
	-o) out=$2; shift 2 ;;
	--proto | --max-time | --retry | --max-filesize) shift 2 ;;
	-*) shift ;;
	*) url=$1; shift ;;
	esac
done
echo "$url" >>"$T/curl.log"
# Mit FREIGABE_BEIM_DOWNLOAD schaltet der Techniker während des Downloads der CLI eine Freigabe ein.
[[ -n ${FREIGABE_BEIM_DOWNLOAD:-} && $url == */linux-x64/claude ]] && echo "an bis 12:00" >"$T/freigabe"
f="$T/netz/${url#https://downloads.claude.ai/}"
[[ $url == https://downloads.claude.ai/* && -f $f ]] || exit 22
cp "$f" "$out"
EOF
# gpg wie in unit-cli-fassung.sh: Die Schlüsseldatei nennt Hauptschlüssel ("haupt FPR"), die
# Signatur-Attrappe die Prüfsumme der Daten und den Schlüssel ("daten SHA256", "schluessel FPR").
cat >"$T/bin/gpg" <<'EOF'
#!/usr/bin/env bash
case " $* " in
*" --import "*)
	cat "${@: -1}" >>"$GNUPGHOME/schluessel"
	exit 0
	;;
*" --verify "*)
	sig=${@: -2:1} daten=${@: -1}
	soll=$(sed -n 's/^daten //p' "$sig")
	sk=$(sed -n 's/^schluessel //p' "$sig")
	echo "[GNUPG:] NEWSIG"
	if ! grep -qx "haupt $sk" "$GNUPGHOME/schluessel" 2>/dev/null; then
		echo "[GNUPG:] ERRSIG ${sk: -16} 1 10 00 1795198147 9 $sk"
		exit 2
	fi
	if [[ $(sha256sum <"$daten" | cut -d' ' -f1) != "$soll" ]]; then
		echo "[GNUPG:] BADSIG ${sk: -16} Attrappe"
		exit 1
	fi
	echo "[GNUPG:] GOODSIG ${sk: -16} Attrappe"
	echo "[GNUPG:] VALIDSIG $sk 2026-11-20 1795198147 0 4 0 1 10 00 $sk"
	exit 0
	;;
esac
exit 2
EOF
chmod +x "$T/bin/curl" "$T/bin/gpg"
PATH="$T/bin:$PATH"

# shellcheck disable=SC1091
. rescue/lib/common.sh
# shellcheck disable=SC1091
. rescue/lib/claude.sh
LF_LOG=$T/log
CLAUDE_CLI_NEU=$T/persist/claude-cli
CLAUDE_CLI_ISO=$T/iso-cli
CLAUDE_CLI_SCHLUESSEL=$T/key.asc
CLAUDE_CLI_SPERRE=$T/claude-cli.lock
# Was lf-freigabe gerade meldet, steht in $T/freigabe (fehlt sie: aus). Gefragt wird bei jedem Aufruf neu.
claude_freigabe_zustand() {
	CLAUDE_FREIGABE_STAND=$(cat "$T/freigabe" 2>/dev/null || echo aus)
	printf '%s\n' "$CLAUDE_FREIGABE_STAND"
}
# Ohne flock (etwa Git Bash unter Windows) nimmt die Attrappe die Sperre immer. Den Test der Sperre
# gibt es dann nicht.
FLOCK_ECHT=1
command -v flock >/dev/null || { FLOCK_ECHT=0; flock() { return 0; }; }
FPR=$CLAUDE_CLI_FPR
FREMD=0123456789ABCDEF0123456789ABCDEF01234567
printf 'haupt %s\n' "$FPR" >"$CLAUDE_CLI_SCHLUESSEL"
printf '#!/bin/sh\necho "2.1.330 (Claude Code)"\n' >"$CLAUDE_CLI_ISO"
chmod +x "$CLAUDE_CLI_ISO"
mkdir -p "$T/persist"

# sudo: führt den Befehl ohne -o/-g (Besitzer root) aus und schreibt ihn mit.
sudo() {
	local a=() skip=0 x
	echo "sudo $*" >>"$T/sudo.log"
	for x; do
		if ((skip)); then skip=0; continue; fi
		case $x in -o | -g) skip=1 ;; *) a+=("$x") ;; esac
	done
	"${a[@]}"
}
claude_as() { "$@"; }
# lf-claude-check: besteht, wenn PRUEFUNG=ok, und schreibt mit, welche Datei es prüfte. Mit
#   FREIGABE_BEI_PRUEFUNG schaltet der Techniker währenddessen eine Freigabe ein.
lf-claude-check() {
	echo "$*" >>"$T/pruefung.log"
	[[ -n ${FREIGABE_BEI_PRUEFUNG:-} ]] && echo "an bis 12:00" >"$T/freigabe"
	if [[ ${PRUEFUNG:-ok} == ok ]]; then echo "Kontrolle: ein lesender Befehl läuft"; return 0; fi
	echo "FEHLT: blockdev --setrw wurde nicht vom Hook gesperrt"
	return 1
}

# fassung FASSUNG INHALT [SCHLÜSSEL] [MANIFEST-FASSUNG] [SUMME]   Der Hersteller bietet FASSUNG als
#   stabil an, die Datei für linux-x64 hat INHALT. Das Manifest signiert SCHLÜSSEL (Standard: FPR).
fassung() {
	local v=$1 m=$T/netz/claude-code-releases/$1 sum
	mkdir -p "$m/linux-x64"
	printf '%s' "$2" >"$m/linux-x64/claude"
	sum=${5:-$(sha256sum <"$m/linux-x64/claude" | cut -d' ' -f1)}
	printf '%s\n' "$v" >"$T/netz/claude-code-releases/stable"
	printf '{"version": "%s", "platforms": {"linux-x64": {"checksum": "%s"}}}\n' "${4:-$v}" "$sum" >"$m/manifest.json"
	printf 'daten %s\nschluessel %s\n' "$(sha256sum <"$m/manifest.json" | cut -d' ' -f1)" "${3:-$FPR}" >"$m/manifest.json.sig"
}
lauf() {
	rm -f "$T/curl.log" "$T/pruefung.log" "$T/sudo.log" "$T/log"
	claude_cli_aktualisieren
	RC=$?
}
geladen() { grep -q "/linux-x64/claude$" "$T/curl.log" 2>/dev/null; }
N=$CLAUDE_CLI_NEU

echo "Herkunft und Ablage:"
check "derselbe Schlüssel wie im Build" '[[ $(sed -n "s/^CLAUDE_DESKTOP_FPR=\"\([0-9A-F]*\)\"$/\1/p" build/chroot-setup.sh) == "$FPR" ]] && grep -qx "key=$(sed -n "s/^CLAUDE_CLI_SCHLUESSEL=//p" rescue/lib/claude.sh)" build/chroot-setup.sh'
check "dieselbe Quelle wie im Build" 'grep -qF "$(sed -n "s/^CLAUDE_CLI_QUELLE=//p" rescue/lib/claude.sh)/\$CLAUDE_CLI_VERSION/linux-x64/claude" build/chroot-setup.sh'

echo "Die stabile Fassung ist nicht neuer als die der ISO:"
fassung 2.1.330 "CLI 330"
mkdir -p "$N" && echo alt >"$N/claude" && echo "sha256 x" >"$N/claude.ok"
lauf
check "nichts geladen, nichts geprüft" '[[ $RC == 0 ]] && ! geladen && [[ ! -e $T/pruefung.log ]]'
check "eine ältere Aktualisierung wird entfernt, die CLI der ISO gilt" '[[ ! -e $N/claude && ! -e $N/claude.ok ]]'

echo "Eine neuere stabile Fassung, signiert, Prüfung bestanden:"
fassung 2.1.340 "CLI 340"
SUM340=$(printf 'CLI 340' | sha256sum | cut -d' ' -f1)
lauf
check "geladen und als claude abgelegt" '[[ $RC == 0 ]] && geladen && [[ $(cat "$N/claude") == "CLI 340" && ! -e $N/claude.neu && ! -e $N/claude.neu.ok ]]'
check "geprüft wurde die Datei, die schon root gehört, nicht der Download" '[[ $(cat "$T/pruefung.log") == "--ohne-merken $N/claude.neu" ]]'
check "abgelegt mit Besitzer root, ausführbar, nicht für andere beschreibbar" 'grep -qF "sudo install -o root -g root -m 0755 -T -- " "$T/sudo.log" && grep -qF " $N/claude.neu" "$T/sudo.log" && grep -qF "sudo install -d -o root -g root -m 0755 $N" "$T/sudo.log"'
check "claude.ok nennt sha256 und Fassung" '[[ $(sed -n 1p "$N/claude.ok") == "sha256 $SUM340" && $(sed -n 2p "$N/claude.ok") == "Fassung 2.1.340" ]] && grep -qF "sudo install -o root -g root -m 0644 -T -- " "$T/sudo.log"'
lauf
check "beim nächsten Mal: nichts geladen, nichts geprüft" '[[ $RC == 0 ]] && ! geladen && [[ ! -e $T/pruefung.log ]]'

echo "Abgelehnt, die bisherige CLI bleibt:"
for fall in "andere Daten signiert" "fremder Schlüssel" "Manifest nennt eine andere Fassung" "sha256 passt nicht zum Manifest" "keine Fassung X.Y.Z"; do
	case $fall in
	"andere Daten signiert")
		fassung 2.1.350 "CLI 350"
		echo " " >>"$T/netz/claude-code-releases/2.1.350/manifest.json"
		;;
	"fremder Schlüssel") fassung 2.1.350 "CLI 350" "$FREMD" ;;
	"Manifest nennt eine andere Fassung") fassung 2.1.350 "CLI 350" "" 2.1.351 ;;
	"sha256 passt nicht zum Manifest") fassung 2.1.350 "CLI 350" "" "" "$(printf anders | sha256sum | cut -d" " -f1)" ;;
	"keine Fassung X.Y.Z")
		fassung 2.1.350 "CLI 350"
		printf '2.1.350; id\n' >"$T/netz/claude-code-releases/stable"
		;;
	esac
	lauf
	check "$fall: nichts übernommen, nicht geprüft" '[[ $RC != 0 && $(cat "$N/claude") == "CLI 340" && $(sed -n 1p "$N/claude.ok") == "sha256 $SUM340" && ! -e $N/claude.neu && ! -e $T/pruefung.log ]]'
done
check "…: geladen wird die Datei erst nach Signatur und Manifest" 'fassung 2.1.350 "CLI 350" "$FREMD"; lauf; ! geladen'

echo "Die Prüfung der Sperre besteht nicht:"
fassung 2.1.360 "CLI 360"
PRUEFUNG=nein lauf
check "nicht übernommen, die bisherige bleibt" '[[ $RC != 0 && $(cat "$N/claude") == "CLI 340" && ! -e $N/claude.neu ]]'
check "claude.fail merkt sich die Fassung, das Protokoll nennt den Grund" '[[ $(sed -n 2p "$N/claude.fail") == "Fassung 2.1.360" ]] && grep -q "FEHLT: blockdev" "$T/log"'
PRUEFUNG=nein lauf
check "beim nächsten Mal wird sie nicht noch einmal geladen" '[[ $RC != 0 ]] && ! geladen && grep -q "schon einmal nicht bestanden" "$T/log"'

echo "Eine Freigabe kommt, während die Aktualisierung läuft:"
fassung 2.1.370 "CLI 370"
FREIGABE_BEIM_DOWNLOAD=1 lauf
rm -f "$T/freigabe"
check "während des Downloads: nichts abgelegt, nichts geprüft, die bisherige CLI bleibt" '[[ $RC != 0 ]] && geladen && [[ $(cat "$N/claude") == "CLI 340" && ! -e $N/claude.neu && ! -e $T/pruefung.log ]] && ! grep -q "install" "$T/sudo.log" 2>/dev/null && grep -q "Während des Downloads kam eine Freigabe" "$T/log"'
FREIGABE_BEI_PRUEFUNG=1 lauf
rm -f "$T/freigabe"
check "während der Prüfung: weder claude noch claude.ok noch claude.fail geändert" '[[ $RC != 0 && $(cat "$N/claude") == "CLI 340" && $(sed -n 1p "$N/claude.ok") == "sha256 $SUM340" && $(sed -n 2p "$N/claude.fail") == "Fassung 2.1.360" ]] && ! grep -q " mv " "$T/sudo.log" && grep -q "kam eine Freigabe" "$T/log"'
FREIGABE_BEI_PRUEFUNG=1 PRUEFUNG=nein lauf
rm -f "$T/freigabe"
check "… auch wenn die Prüfung scheitert: kein claude.fail für diese Fassung" '[[ $RC != 0 && $(sed -n 2p "$N/claude.fail") == "Fassung 2.1.360" ]]'
fassung 2.1.330 "CLI 330"
echo "an bis 12:00" >"$T/freigabe"
lauf
rm -f "$T/freigabe"
check "Freigabe an, die ISO ist aktuell: die bisherige Aktualisierung bleibt (kein rm auf dem Speicher)" '[[ $RC != 0 && -e $N/claude && -e $N/claude.ok ]] && ! grep -q " rm " "$T/sudo.log" 2>/dev/null'
lauf
check "ohne Freigabe danach wieder wie vorher" '[[ $RC == 0 && ! -e $N/claude && ! -e $N/claude.ok ]]'

echo "Höchstens eine Aktualisierung zugleich:"
if ((FLOCK_ECHT)); then
	fassung 2.1.380 "CLI 380"
	flock "$CLAUDE_CLI_SPERRE" sleep 3 &
	SPERRER=$!
	sleep 0.5
	lauf
	check "die Sperre ist belegt: nichts geladen, nichts abgelegt" '[[ $RC != 0 ]] && ! geladen && [[ ! -e $T/sudo.log ]] && grep -q "andere Aktualisierung" "$T/log"'
	wait "$SPERRER"
	lauf
	check "danach läuft sie wieder" '[[ $RC == 0 && $(cat "$N/claude") == "CLI 380" ]]'
else
	echo "  --   übersprungen: flock fehlt auf diesem Rechner"
fi
check "die Sperre gilt dem ganzen Lauf" '[[ $(sed -n "/^claude_cli_aktualisieren() {/,/^}/p" rescue/lib/claude.sh | grep -c "flock -n") == 1 ]] && sed -n "/^claude_cli_aktualisieren() {/,/^}/p" rescue/lib/claude.sh | grep -q "claude_cli_laden"'

echo "Wann im Hintergrund aktualisiert wird:"
claude_cli_aktualisieren() { : >"$T/aktualisiert"; }
persist_is_open() { return 0; }
is_online() { return 0; }
for z in "aus" "an bis 12:00" "an, ohne Ablauf" "Neustart nötig: x"; do
	rm -f "$T/aktualisiert"
	claude_startbar() { CLAUDE_FREIGABE_STAND=$Z; [[ $Z != Neustart* ]]; }
	Z=$z claude_update_bg
	# Im Hintergrund: bis zu 5 s warten.
	for i in 1 2 3 4 5 6 7 8 9 10; do
		[[ -e $T/aktualisiert ]] && break
		sleep 0.5
	done
	if [[ $z == aus ]]; then
		check "ohne Freigabe: ja" '[[ -e $T/aktualisiert ]]'
	else
		check "Freigabe $z: nein" '[[ ! -e $T/aktualisiert ]]'
	fi
done

rm -rf "$T"
((fails == 0)) && echo "Alle Tests bestanden." || { echo "$fails Test(s) fehlgeschlagen."; exit 1; }
