#!/usr/bin/env bash
# =============================================================================
#  🎙️ Speakr – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/SpeakrServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Speakr (https://github.com/murtaza-nasir/speakr): selbstgehostete
#  Transkriptions- & Notizen-Plattform (Audio aufnehmen/hochladen →
#  Transkript mit Sprecher-Erkennung → Zusammenfassung/Chat). Nach dem
#  Vorbild der Proxmox VE Community Scripts.
#
#  Architektur im Container: Docker CE + das offizielle Lite-Image
#  (learnedmachine/speakr:*-lite, ~725 MB ohne PyTorch) in einer
#  Compose-Datei. Der App-Port (8899) ist NUR an 127.0.0.1 gebunden;
#  davor terminiert nginx TLS (selbstsigniert, SAN = CT-IP) auf dem
#  öffentlichen Port (Default 8899). HTTPS ist Pflicht: die Browser-
#  Aufnahme (Mikrofon/getUserMedia) läuft nur im Secure Context.
#  KEIN Build im CT.
#
#  Provider (Transkription + Text-LLM) sind austauschbar und werden per
#  Flag in die .env geschrieben, z. B.:
#    --transcription-key KEY   OpenAI-Transkription mit Diarisierung
#    --asr-url http://HOST:9000  lokales WhisperX (eigener Dienst)
#    --text-key KEY --text-base-url URL --text-model NAME
#                              Zusammenfassung/Chat (z. B. lokales Ollama/
#                              llama.cpp über OpenAI-kompatible API)
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SpeakrServer/main/install/speakr.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --port 8899 --transcription-key sk-...
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.3"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="speakr"
UPSTREAM_OWNER="murtaza-nasir"
UPSTREAM_REPO="speakr"
SPEAKR_VERSION="0.12.2"     # Image-Pin (Docker-Hub-Tag 0.12.2-lite, 2026-12-14);
                            # KEIN :latest – Updates laufen gezielt über --update.
SPEAKR_IMAGE=""             # leer = learnedmachine/speakr:${SPEAKR_VERSION}-lite.
                            # --image überschreibt alles (z. B. ...:latest oder
                            # das Voll-Image ohne -lite für lokale Embeddings).
APP_DIR="/opt/speakr"       # Projektverzeichnis im Container
CT_ID=""                    # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="speakr"
CT_STORAGE="local-lvm"
CT_ROOTFS=20                # GB – Lite-Image (~0,7 GB) + Docker + Audio-Uploads (wachsen!)
CT_CORES=2                  # App + nginx; Transkription/LLM laufen extern/lokal-anderweitig
CT_MEMORY=2048              # MB – Lite-App ist leichtgewichtig; 4 GB bei vielen gleichzeitigen Uploads
CT_SWAP=1024                # MB Puffer für den Image-Pull
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""             # aufgelöste Key-Datei für pct create
HTTPS_PORT=8899             # nginx-TLS-Port (öffentlich, wie upstream-Default 8899)
UPSTREAM_PORT=18899         # Loopback-Port des Containers hinter nginx (fix, intern)
ADMIN_USER="admin"
# NICHT .local: email-validator lehnt Special-Use-TLDs (.local/.example/
# .invalid) ab → Admin-Erzeugung exitiert → Crash-Loop (Live-Fund CT 203).
# example.com ist dagegen der von Upstream vorgesehene Platzhalter.
ADMIN_EMAIL="admin@example.com"
# Provider-Flags (leer = bestehende .env-Einträge unverändert lassen)
TRANSCRIPTION_KEY=""
TRANSCRIPTION_MODEL=""
ASR_URL=""
TEXT_KEY=""
TEXT_MODEL=""
TEXT_BASE_URL=""
EMBEDDING_URL=""
EMBEDDING_KEY=""
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SpeakrServer/main/install/speakr.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Docker-Compose), falls schon
# ein Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/speakr-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            timeout 15 docker compose --project-directory /opt/speakr ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            timeout 15 docker compose --project-directory /opt/speakr logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u speakr -u nginx -u docker ---"
            journalctl -u speakr --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u nginx --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Die VMID ist die ERSTE Spalte von `pct list` (der Name die letzte –
    # wer hier $NF prüft, vergleicht die ID mit dem Hostnamen).
    if pct list 2>/dev/null | awk '{print $1}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

get_compose_image() {
    # Image-Referenz aus der Compose-Datei des Containers lesen (leer, wenn
    # nicht vorhanden). awk statt sed (Delimiter-Kollision bei der Ersetzung).
    local ct_id="$1"
    pct exec "$ct_id" -- awk '/^[[:space:]]*image:/{sub(/^[[:space:]]*image:[[:space:]]*/,""); print; exit}' "${APP_DIR}/docker-compose.yaml" 2>/dev/null | head -1 || true
    return 0
}

find_free_id() {
    # IDs sind systemweit eindeutig (CT UND VM) – qm list mitprüfen, sonst
    # scheitert pct create mit "VM xxx already exists" trotz freier pct-ID.
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id" ||
          { command -v qm >/dev/null 2>&1 && qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$id"; }; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    # Primär pct list ($NF = Name); Fallback: pct config je VMID (der Live-Fall
    # ProxSmartHome: Listen-Parsing fand den laufenden CT nicht).
    local found="" mid
    found=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}')
    if [[ -n "$found" ]]; then
        echo "$found"
        return 0
    fi
    for mid in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
        if pct config "$mid" 2>/dev/null | grep -qx "hostname: $CT_HOSTNAME"; then
            echo "$mid"
            return 0
        fi
    done
    return 0
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct create --start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – Docker-Images + get.docker.com brauchen Namensauflösung.
    # DHCP-DNS ist FLAKY – ein einzelner getent-Erfolg reicht nicht. Deshalb:
    # 3 Erfolge in Folge verlangen; eine einzige Störung in diesem Fenster
    # → Fallback + Schutz gegen DHCP-Überschreiben.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: DNS des Hosts (falls nicht loopback) + öffentliche Resolver eintragen
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    # Dauerhaft: dhclient-Hook (verhindert das Überschreiben durch Lease-Renewals —
    # chattr +i funktioniert in unprivilegierten LXCs nicht).
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungs-Pfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Admin-Zugangsdaten zurücklesen (Summary zeigt User + Passwort IMMER) ───
get_admin_user() {
    local ct_id="$1" v=""
    v=$(pct exec "$ct_id" -- sed -n 's/^BENUTZER=//p' /root/speakr-admin-pass.txt 2>/dev/null | head -1 || true)
    if [[ -z "$v" ]]; then
        v=$(pct exec "$ct_id" -- sed -n 's/^ADMIN_USERNAME=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    fi
    echo "${v:-$ADMIN_USER}"
    return 0
}

get_admin_pass() {
    local ct_id="$1" v=""
    v=$(pct exec "$ct_id" -- sed -n 's/^PASSWORT=//p' /root/speakr-admin-pass.txt 2>/dev/null | head -1 || true)
    if [[ -z "$v" ]]; then
        v=$(pct exec "$ct_id" -- sed -n 's/^ADMIN_PASSWORD=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    fi
    echo "$v"
    return 0
}

resolve_image() {
    # --image hat Vorrang; sonst Lite-Pin aus SPEAKR_VERSION.
    if [[ -z "$SPEAKR_IMAGE" ]]; then
        SPEAKR_IMAGE="learnedmachine/speakr:${SPEAKR_VERSION}-lite"
    fi
    ok "Speakr-Image: ${SPEAKR_IMAGE}"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)                i=$((i+1)) ;;   # bash -c "..." -- --update (Trenner, Grube «--»)
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            HTTPS_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --image)           SPEAKR_IMAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)         SPEAKR_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-user)      ADMIN_USER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --admin-email)     ADMIN_EMAIL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --transcription-key)   TRANSCRIPTION_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --transcription-model) TRANSCRIPTION_MODEL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --asr-url)         ASR_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --text-key)        TEXT_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --text-model)      TEXT_MODEL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --text-base-url)   TEXT_BASE_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --embedding-url)   EMBEDDING_URL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --embedding-key)   EMBEDDING_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Ports hart validieren – sie landen direkt in nginx/Compose im Container.
    if ! [[ "$HTTPS_PORT" =~ ^[0-9]+$ ]] || [[ "$HTTPS_PORT" -lt 1 || "$HTTPS_PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$HTTPS_PORT' (1–65535 erwartet, z. B. --port 8899)"
    fi
    if [[ "$HTTPS_PORT" == "$UPSTREAM_PORT" ]]; then
        die "HTTPS-Port und interner Upstream-Port dürfen nicht identisch sein (${UPSTREAM_PORT} ist intern reserviert)."
    fi
    # Image-Pin: nur sichere Zeichen (Repo:Tag[/Digest]) – er landet direkt
    # im Image-Reference im Container.
    if [[ -n "$SPEAKR_IMAGE" ]] && ! [[ "$SPEAKR_IMAGE" =~ ^[0-9A-Za-z][0-9A-Za-z._/:@-]*$ ]]; then
        die "Ungültige --image-Angabe: '$SPEAKR_IMAGE' (erwartet z. B. learnedmachine/speakr:0.12.2-lite)"
    fi
    if ! [[ "$SPEAKR_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die "Ungültige Versions-Pin-Angabe: '$SPEAKR_VERSION' (erwartet z. B. 0.12.2)"
    fi
    # Admin-Bootstrap validiert Upstream hart (Exit 1 → Crash-Loop):
    # Username 2–20 Zeichen, E-Mail ohne Special-Use-TLD (Live-Fund CT 203:
    # admin@speakr.local wurde abgelehnt). Lieber hier sterben als im CT.
    if [[ ${#ADMIN_USER} -lt 2 || ${#ADMIN_USER} -gt 20 ]]; then
        die "Ungültiger --admin-user: '$ADMIN_USER' (2–20 Zeichen erwartet, wie Upstream)"
    fi
    if [[ "$ADMIN_EMAIL" != *@*.* ]]; then
        die "Ungültige --admin-email: '$ADMIN_EMAIL' (erwartet z. B. admin@example.com)"
    fi
    case "$ADMIN_EMAIL" in
        *@*.local|*@*.example|*@*.invalid)
            die "Ungültige --admin-email: '$ADMIN_EMAIL' – .local/.example/.invalid lehnt Speakrs E-Mail-Prüfung ab (Special-Use-Domain). example.com oder die echte Domain verwenden." ;;
    esac
    if [[ -n "$TRANSCRIPTION_KEY" && -n "$ASR_URL" ]]; then
        warn "--transcription-key und --asr-url gleichzeitig gesetzt – ASR-URL gewinnt (TRANSCRIPTION_API_KEY wird geleert)."
    fi
}

print_help() {
    cat <<'EOF'
🎙️ Speakr – Proxmox-Installer (Transkription & Notizen, murtaza-nasir/speakr)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SpeakrServer/main/install/speakr.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: speakr)
  --storage NAME     Storage für rootfs (Default: local-lvm)
  --rootfs GB        Disk-Größe (Default: 20 – Image + Audio-Uploads wachsen)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 2048)
  --swap MB          Swap (Default: 1024)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Öffentlicher HTTPS-Port (Default: 8899, wie upstream)
  --image IMG        Image überschreiben (Default: learnedmachine/speakr:0.12.2-lite;
                     ohne -lite = Voll-Image ~4,4 GB für lokale Embeddings)
  --version V        Version-Pin überschreiben (Default: 0.12.2, Lite-Image)
  --admin-user NAME  Site-Admin-Benutzer (Default: admin)
  --admin-email EM   Site-Admin-E-Mail (Default: admin@example.com; keine
                     .local/.example/.invalid-Domain – lehnt die App ab)
  --transcription-key KEY   OpenAI-Transkription (Default-Modell gpt-4o-transcribe-diarize)
  --transcription-model M   Transkriptions-Modell überschreiben
  --asr-url URL      Lokaler ASR-Dienst (WhisperX/ASR-Endpoint), z. B. http://HOST:9000
  --text-key KEY     Text-LLM-Key (Zusammenfassung/Chat; Default-Basis: OpenRouter)
  --text-base-url U  OpenAI-kompatible Text-API, z. B. lokales Ollama http://HOST:11434/v1
  --text-model M     Text-Modellname (z. B. llama3.1 oder openai/gpt-4o-mini)
  --embedding-url U  Externe Embedding-API für semantische Suche (OpenAI-kompatibel)
  --embedding-key KEY  Key für die Embedding-API (optional)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           Speakr im bestehenden Container aktualisieren (.env/Daten bleiben)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  HTTPS: nginx mit selbstsigniertem Zert (SAN = CT-IP) auf dem --port.
  Das Zertifikat muss der Browser einmal akzeptieren – dafür bleibt das
  Mikrofon im Browser nutzbar (Secure Context), nicht nur der Upload.
  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den
# Container. Das vermeidet die Escaping-Gruben bei Sonderzeichen komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Speakr In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, SPEAKR_IMAGE, HTTPS_PORT, UPSTREAM_PORT,
#   ADMIN_USER, ADMIN_EMAIL, HOST_DNS, SPK_TRANSCRIPTION_KEY,
#   SPK_TRANSCRIPTION_MODEL, SPK_ASR_URL, SPK_TEXT_KEY, SPK_TEXT_MODEL,
#   SPK_TEXT_BASE_URL, SPK_EMBEDDING_URL, SPK_EMBEDDING_KEY
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${SPEAKR_IMAGE:?SPEAKR_IMAGE fehlt (env)}"
: "${HTTPS_PORT:?HTTPS_PORT fehlt (env)}"
: "${UPSTREAM_PORT:?UPSTREAM_PORT fehlt (env)}"
: "${ADMIN_USER:?ADMIN_USER fehlt (env)}"
SPK_TRANSCRIPTION_KEY="${SPK_TRANSCRIPTION_KEY-}"
SPK_TRANSCRIPTION_MODEL="${SPK_TRANSCRIPTION_MODEL-}"
SPK_ASR_URL="${SPK_ASR_URL-}"
SPK_TEXT_KEY="${SPK_TEXT_KEY-}"
SPK_TEXT_MODEL="${SPK_TEXT_MODEL-}"
SPK_TEXT_BASE_URL="${SPK_TEXT_BASE_URL-}"
SPK_EMBEDDING_URL="${SPK_EMBEDDING_URL-}"
SPK_EMBEDDING_KEY="${SPK_EMBEDDING_KEY-}"

echo ">>> curl sicherstellen (nacktes Debian-Template hat KEIN curl – VOR jedem Download!) ..."
if ! command -v curl >/dev/null 2>&1; then
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates >/dev/null
fi

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
# dhclient-Hook: verhindert, dass Lease-Renewals /etc/resolv.conf überschreiben.
# (chattr +i funktioniert in unprivilegierten LXCs nicht.)
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Speakr: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS}" > /etc/resolv.conf

echo ">>> Docker + nginx + openssl installieren/prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
# Docker-Daemon muss laufen (Debian startet ihn bei apt-Install meist schon)
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi
# nginx (TLS-Terminierung) + openssl (Zert) – für Mikrofon/Secure-Context nötig
apt-get update -qq
apt-get install -y -qq nginx openssl >/dev/null
command -v openssl >/dev/null 2>&1 || die "openssl fehlt nach apt-Install (nginx-HTTPS-Zert nicht erzeugbar)."
# Verzeichnisse defensiv anlegen (können im Minimal-Template fehlen)
mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/ssl

echo ">>> Compose-Datei schreiben (offizielles Lite-Image, Loopback-Härtung) ..."
#  - App-Port NUR auf 127.0.0.1:${UPSTREAM_PORT} – von außen kommt man nur
#    über nginx/HTTPS herein (kein Klartext-Zugang zur App)
#  - Bind-Mounts uploads/ + instance/ (SQLite-DB + Dateien, upstream-Empfehlung)
#  - restart: unless-stopped → Überleben nach Reboot/Crash
mkdir -p "${APP_DIR}/uploads" "${APP_DIR}/instance"
cat > "${APP_DIR}/docker-compose.yaml" <<COMPEOF
name: speakr

services:
  app:
    image: ${SPEAKR_IMAGE}
    container_name: speakr
    restart: unless-stopped
    env_file:
      - path: .env
        required: true
    ports:
      - "127.0.0.1:${UPSTREAM_PORT}:8899"
    volumes:
      - ./uploads:/data/uploads
      - ./instance:/data/instance
COMPEOF
cd "$APP_DIR"

# ── .env: idempotent pflegen (bestehende Werte bleiben erhalten) ───────────
generate_secret() {
    # Admin-Passwort: Hex (keine Sonderzeichen → .env- und Summary-sicher)
    if command -v openssl >/dev/null 2>&1; then openssl rand -hex 16; return 0; fi
    od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
}
dotenv_get() {
    # Wert eines Keys aus .env lesen (leer, wenn nicht vorhanden)
    local key=$1 line
    [[ -f .env ]] || { return 0; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < .env
    return 0
}
dotenv_set() {
    # Key setzen/ersetzen; fehlende .env wird erzeugt. Leerer Wert = Key
    # bleibt als "KEY=" stehen (Speakr-Rezepte sind so aufgebaut).
    local key=$1 value=$2 tmp=".env.tmp.$$" line updated=false
    if [[ -f .env ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key"=*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < .env > "$tmp"
        if [[ "$updated" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" .env
}

echo ">>> .env erzeugen/prüfen (Secrets bleiben bei Update erhalten) ..."
# Admin-Bootstrap: genau EINMAL gültig (Konto wird beim ersten Start erzeugt).
# Passwort wird generiert, in /root/speakr-admin-pass.txt (0600) persistiert
# und vom Host in der Summary ausgegeben – ein .env-Edit danach ändert das
# bestehende Konto NICHT mehr.
PASS_FILE="/root/speakr-admin-pass.txt"
saved_pass=""
if [[ -f "$PASS_FILE" ]]; then
    saved_pass=$(sed -n 's/^PASSWORT=//p' "$PASS_FILE" | head -1 || true)
fi
if [[ -z "$saved_pass" ]]; then
    saved_pass=$(dotenv_get ADMIN_PASSWORD)
fi
if [[ -z "$saved_pass" ]] || [[ "$saved_pass" == your_* ]]; then
    saved_pass=$(generate_secret)
    echo "    Admin-Passwort erzeugt"
fi
umask 077
printf 'BENUTZER=%s\nPASSWORT=%s\n' "${ADMIN_USER}" "${saved_pass}" > "$PASS_FILE"
chmod 600 "$PASS_FILE" || true
umask 022
[[ -n "$(dotenv_get ADMIN_USERNAME)" ]] || dotenv_set ADMIN_USERNAME "${ADMIN_USER}"
dotenv_set ADMIN_PASSWORD "${saved_pass}"
[[ -n "$(dotenv_get ADMIN_EMAIL)" ]]    || dotenv_set ADMIN_EMAIL "${ADMIN_EMAIL}"
# Migration des v1.0.0-Defaults (Live-Fund CT 203): @speakr.local lässt den
# Admin-Bootstrap mit "Invalid email" sterben → Crash-Loop. Bestehenden
# .local-Eintrag auf den funktionierenden Platzhalter umstellen.
if [[ "$(dotenv_get ADMIN_EMAIL)" == *"@speakr.local" ]]; then
    dotenv_set ADMIN_EMAIL "admin@example.com"
    echo "    ADMIN_EMAIL korrigiert (@speakr.local → admin@example.com, sonst startet die App nicht)"
fi
[[ -n "$(dotenv_get ALLOW_REGISTRATION)" ]] || dotenv_set ALLOW_REGISTRATION "false"
# HTTPS läuft (nginx terminiert TLS) → Secure-Cookies + nur dem eigenen
# nginx/docker-Gateway die X-Forwarded-*-Header vertrauen (Live-Log-Warnungen
# der App: Session-Cookie sonst nicht Secure, Proxy-Header von jedem Client).
[[ -n "$(dotenv_get SESSION_COOKIE_SECURE)" ]] || dotenv_set SESSION_COOKIE_SECURE "true"
[[ -n "$(dotenv_get TRUSTED_PROXIES)" ]] || dotenv_set TRUSTED_PROXIES "127.0.0.1,172.16.0.0/12"

# ── Provider: nur setzen, wenn ein Flag einen Wert geliefert hat ───────────
# (Vorhandene Einträge/Nutzer-Edits bleiben bei --update unangetastet.)
if [[ -n "$SPK_ASR_URL" ]]; then
    dotenv_set ASR_BASE_URL "$SPK_ASR_URL"
    dotenv_set TRANSCRIPTION_API_KEY ""
    echo "    Transkription: lokaler ASR-Dienst $SPK_ASR_URL"
elif [[ -n "$SPK_TRANSCRIPTION_KEY" ]]; then
    dotenv_set TRANSCRIPTION_API_KEY "$SPK_TRANSCRIPTION_KEY"
    dotenv_set TRANSCRIPTION_BASE_URL "https://api.openai.com/v1"
    if [[ -n "$SPK_TRANSCRIPTION_MODEL" ]]; then
        dotenv_set TRANSCRIPTION_MODEL "$SPK_TRANSCRIPTION_MODEL"
    fi
    [[ -n "$(dotenv_get TRANSCRIPTION_MODEL)" ]] || dotenv_set TRANSCRIPTION_MODEL "gpt-4o-transcribe-diarize"
    echo "    Transkription: OpenAI-API (Modell: $(dotenv_get TRANSCRIPTION_MODEL))"
elif [[ -z "$(dotenv_get TRANSCRIPTION_API_KEY)" && -z "$(dotenv_get ASR_BASE_URL)" ]]; then
    # BOOT-PFLICHT (Live-Fund CT 203): Ohne jede Transkriptions-Config
    # beendet sich Speakr beim Start selbst (sys.exit im Legacy-Check:
    # "No transcription service configured!") → Crash-Loop, nginx liefert
    # 502, die Web-UI kommt NIE hoch. Ein Platzhalter-Key genügt zum
    # Starten (der Connector prüft nur "nicht leer"); echte Transkription
    # braucht danach einen Key (--update --transcription-key) oder eine
    # ASR-URL. Summary/Status warnen, solange nur der Platzhalter steht.
    dotenv_set TRANSCRIPTION_API_KEY "sk-kein-api-key-gesetzt"
    dotenv_set TRANSCRIPTION_BASE_URL "https://api.openai.com/v1"
    echo "    Transkription: PLATZHALTER-Key gesetzt (App startet; für echte Transkription --transcription-key oder --asr-url nötig)"
fi
if [[ -n "$SPK_TEXT_KEY" || -n "$SPK_TEXT_MODEL" || -n "$SPK_TEXT_BASE_URL" ]]; then
    if [[ -n "$SPK_TEXT_KEY" ]]; then
        dotenv_set TEXT_MODEL_API_KEY "$SPK_TEXT_KEY"
    fi
    if [[ -n "$SPK_TEXT_BASE_URL" ]]; then
        dotenv_set TEXT_MODEL_BASE_URL "$SPK_TEXT_BASE_URL"
    elif [[ -n "$SPK_TEXT_KEY" && -z "$(dotenv_get TEXT_MODEL_BASE_URL)" ]]; then
        dotenv_set TEXT_MODEL_BASE_URL "https://openrouter.ai/api/v1"
    fi
    if [[ -n "$SPK_TEXT_MODEL" ]]; then
        dotenv_set TEXT_MODEL_NAME "$SPK_TEXT_MODEL"
    fi
    echo "    Text-LLM: $(dotenv_get TEXT_MODEL_BASE_URL) / $(dotenv_get TEXT_MODEL_NAME)"
fi
if [[ -n "$SPK_EMBEDDING_URL" ]]; then
    dotenv_set EMBEDDING_BASE_URL "$SPK_EMBEDDING_URL"
    if [[ -n "$SPK_EMBEDDING_KEY" ]]; then
        dotenv_set EMBEDDING_API_KEY "$SPK_EMBEDDING_KEY"
    fi
    echo "    Embeddings: $SPK_EMBEDDING_URL"
fi
chmod 600 .env

echo ">>> Compose-Konfiguration validieren ..."
docker compose config -q || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> systemd-Unit 'speakr' schreiben (detached oneshot) ..."
# Type=oneshot+RemainAfterExit: `docker compose up -d` kehrt sofort zurück –
# kein hängender Compose-Prozess, der spätere compose-Calls im Installer
# blockieren würde (Grube: attached up = Projekt-Lock). Neustarts nach
# Reboot/Crash sichern restart: unless-stopped der Container.
cat > /etc/systemd/system/speakr.service <<'UNITEOF'
[Unit]
Description=Speakr Transkription & Notizen (docker compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/opt/speakr
ExecStart=/usr/bin/docker compose --project-directory /opt/speakr up -d --pull=missing
ExecStop=/usr/bin/docker compose --project-directory /opt/speakr stop
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable speakr >/dev/null 2>&1 || true

echo ">>> nginx-HTTPS konfigurieren (selbstsigniert, SAN = CT-IP) ..."
# Die CT-IP ins Zert schreiben, damit der Browser die Warnung mit der
# RICHTIGEN Adresse quittieren kann und die Aufnahme (getUserMedia)
# im Secure Context läuft – über http://IP blockt Chrome das Mikrofon.
CTIP=$(ip -4 -o addr show eth0 scope global 2>/dev/null | grep -oE 'inet [0-9]{1,3}(\.[0-9]{1,3}){3}/' | head -1 | awk '{print $2}' | cut -d/ -f1 || true)
if [[ -z "$CTIP" ]]; then
    CTIP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
fi
[[ -n "$CTIP" ]] || CTIP="127.0.0.1"
mkdir -p /etc/nginx/ssl
CERT=/etc/nginx/ssl/speakr.crt
KEY=/etc/nginx/ssl/speakr.key
SAN_OK=""
if [[ -f "$CERT" ]]; then
    san_text=$(openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null || openssl x509 -in "$CERT" -noout -text 2>/dev/null || true)
    if [[ "$san_text" == *"IP Address:$CTIP"* || "$san_text" == *"IP:$CTIP"* ]]; then
        SAN_OK=1
    fi
fi
if [[ -z "$SAN_OK" ]]; then
    echo "    Zertifikat wird (neu) erzeugt für IP $CTIP ..."
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$KEY" -out "$CERT" -subj "/CN=speakr" \
        -addext "subjectAltName=IP:127.0.0.1,IP:${CTIP},DNS:speakr,DNS:localhost" >/dev/null 2>&1
fi
chmod 600 "$KEY" || true
chmod 644 "$CERT" || true

# Redirect-Ziel: Port nur anhängen, wenn es nicht der HTTPS-Standard ist
if [[ "$HTTPS_PORT" == "443" ]]; then
    REDIRECT_HOST='https://$host$request_uri'
else
    REDIRECT_HOST="https://\$host:${HTTPS_PORT}\$request_uri"
fi
cat > /etc/nginx/sites-available/speakr <<NGINXEOF
# Speakr: TLS-Terminierung vor der App (App lauscht nur auf 127.0.0.1:${UPSTREAM_PORT})
server {
    listen 80;
    server_name _;
    return 301 ${REDIRECT_HOST};
}

server {
    listen ${HTTPS_PORT} ssl;
    server_name _;

    ssl_certificate ${CERT};
    ssl_certificate_key ${KEY};
    ssl_protocols TLSv1.2 TLSv1.3;

    # Audio-Uploads sind groß (lange Sitzungen) – kein 1m-Default-Limit
    client_max_body_size 2048m;

    location / {
        proxy_pass http://127.0.0.1:${UPSTREAM_PORT};
        proxy_http_version 1.1;
        # Hostvariable MIT Port (http_host) statt ohne (host): Flask-WTF
        # vergleicht den Referer (https://IP:8899/...) mit dem Host der
        # App – ohne Port schlägt JEDER Login-POST mit "referrer does not
        # match the host" fehl (Live-Fund CT 203).
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Host \$http_host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        # Lange Aufnahmen/SSE-Streams nicht abbrechen
        proxy_read_timeout 3600;
        proxy_send_timeout 3600;
        send_timeout 3600;
        proxy_buffering off;
    }
}
NGINXEOF
ln -sf /etc/nginx/sites-available/speakr /etc/nginx/sites-enabled/speakr
rm -f /etc/nginx/sites-enabled/default
nginx -t || die "nginx -t schlägt fehl (Config in /etc/nginx/sites-available/speakr prüfen).\n  Debug: nginx -T 2>&1 | head -50"
systemctl enable nginx >/dev/null 2>&1 || true
systemctl restart nginx || systemctl start nginx

echo ">>> Docker-Images ziehen (${SPEAKR_IMAGE}) ..."
systemctl stop speakr >/dev/null 2>&1 || true
docker compose pull

echo ">>> Speakr-Stack starten (docker compose up -d) ..."
docker compose up -d

echo ">>> systemd-Service starten (oneshot, idempotentes up -d --pull=missing) ..."
systemctl start speakr || true

echo ">>> Warte auf Web-UI (https://127.0.0.1:${HTTPS_PORT}/) ..."
WEB_OK=""
code="000"
for _ in $(seq 1 60); do
    code=$(curl -ks -o /dev/null --max-time 3 -w '%{http_code}' \
           "https://127.0.0.1:${HTTPS_PORT}/" || true)
    # 2xx/3xx: die Startseite darf auf Login umleiten
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
        WEB_OK=1
        break
    fi
    # Nach ~1 bzw. ~2,5 min ohne Antwort die Container-Diagnose ins Log
    # dumpfen (Crash-Loop wie im Live-Lauf CT 203 sofort sichtbar, statt
    # 5 min blind zu warten und nur 502 zu sehen).
    if [[ "$_" == "12" || "$_" == "30" ]]; then
        echo "    App antwortet noch nicht (HTTP ${code}) – docker compose ps/logs:"
        docker compose ps -a 2>/dev/null | sed 's/^/    /' || true
        docker compose logs --tail 15 app 2>/dev/null | sed 's/^/    /' || true
    fi
    sleep 5
done
if [[ -z "$WEB_OK" ]]; then
    die "Web-UI antwortet nicht über HTTPS (letzter HTTP-Code: ${code:-keiner}).\n  Debug: cd $APP_DIR && docker compose ps -a && docker compose logs --tail 50 app && nginx -t"
fi
ok "Web-UI antwortet über HTTPS (HTTP ${code})"

echo ">>> Aufräumen ..."
rm -f /tmp/get-docker.sh

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Speakr im Container $ct_id"
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes war live unzuverlässig, siehe verify_ct_dns)
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden (Grube 14).
    pct exec "$ct_id" -- env APP_DIR="$APP_DIR" SPEAKR_IMAGE="$SPEAKR_IMAGE" \
        HTTPS_PORT="$HTTPS_PORT" UPSTREAM_PORT="$UPSTREAM_PORT" \
        ADMIN_USER="$ADMIN_USER" ADMIN_EMAIL="$ADMIN_EMAIL" \
        HOST_DNS="${HOST_DNS:-1.1.1.1}" \
        SPK_TRANSCRIPTION_KEY="$TRANSCRIPTION_KEY" \
        SPK_TRANSCRIPTION_MODEL="$TRANSCRIPTION_MODEL" \
        SPK_ASR_URL="$ASR_URL" \
        SPK_TEXT_KEY="$TEXT_KEY" SPK_TEXT_MODEL="$TEXT_MODEL" \
        SPK_TEXT_BASE_URL="$TEXT_BASE_URL" \
        SPK_EMBEDDING_URL="$EMBEDDING_URL" SPK_EMBEDDING_KEY="$EMBEDDING_KEY" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/speakr-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    # systemd-Service aktiv?
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet speakr 2>/dev/null; then
            ok "Service speakr läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service speakr läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u speakr -e && pct exec $ct_id -- systemctl status speakr"
        fi
        sleep 1
    done

    # Compose-Service oben? (lockfrei über docker ps, Grube: attached compose
    # up blockiert weitere compose-Calls – wir nutzen detached oneshot)
    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker ps --filter label=com.docker.compose.project=speakr --format '{{.Names}} {{.State}}' 2>/dev/null || true)
    if ! grep -q "speakr " <<<"$ps_out" && ! grep -q "speakr running" <<<"$ps_out"; then
        # Fallback auf compose ps (serverseitig, falls docker-ps-Filter leer lief)
        ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    fi
    if ! grep -qE '^(app|speakr)[[:space:]]+running' <<<"$ps_out"; then
        die "Speakr-Container läuft nicht (docker ps/compose ps: ${ps_out:-leer}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
    fi
    ok "Speakr-Container läuft"

    # Web-UI über HTTPS im CT antwortet?
    # (curl -w gibt bei Verbindungsfehler bereits 000 aus – NIE zusätzlich
    #  || echo 000 anhängen, sonst falsch-positiv. -k: selbstsigniertes Zert.)
    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -ks -o /dev/null --max-time 3 -w '%{http_code}' \
               "https://127.0.0.1:${HTTPS_PORT}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI antwortet über HTTPS (HTTP ${code} auf Port ${HTTPS_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 app && pct exec $ct_id -- nginx -t"
        fi
        sleep 2
    done

    # Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    # im CT-Loopback kann alles OK sein, während eine Firewall draußen blockt).
    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 \
                    "https://${ct_ip}:${HTTPS_PORT}/" || true)
        if [[ "$host_code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Vom Host erreichbar: https://${ct_ip}:${HTTPS_PORT} (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über https://${ct_ip}:${HTTPS_PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🎙️  Speakr ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    local admin_user="" admin_pass="" admin_email=""
    admin_user=$(get_admin_user "$CT_ID")
    admin_pass=$(get_admin_pass "$CT_ID")
    # Login läuft NUR über die E-Mail (find_by_email) – der Benutzername
    # wird im Login-Formular NICHT akzeptiert (Live-Fund CT 203).
    admin_email=$(pct exec "$CT_ID" -- sed -n 's/^ADMIN_EMAIL=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    https://${ct_ip}:${HTTPS_PORT}${NC}"
    echo -e "  ${GREEN}  👤 Benutzer:  ${admin_user}${NC}"
    echo -e "  ${GREEN}  ✉️  Login-E-Mail: ${admin_email:-${ADMIN_EMAIL}}${NC}"
    echo -e "  ${GREEN}  🔑 Passwort:  ${admin_pass:-(nicht ermittelbar, siehe /root/speakr-admin-pass.txt im CT)}${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Image:     ${SPEAKR_IMAGE}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. https://${ct_ip}:${HTTPS_PORT} öffnen – die Zertifikat-Warnung"
    echo "     (selbstsigniert, SAN = CT-IP) einmal akzeptieren. Erst dann"
    echo "     funktioniert auch die Mikrofon-Aufnahme im Browser."
    echo "  2. Einloggen mit der Login-E-Mail oben + Passwort (Site-Admin)."
    echo "     Achtung: Das Login-Feld erwartet die E-Mail, NICHT den"
    echo "     Benutzernamen „${admin_user}“."
    echo "  3. Provider prüfen: ohne Transkription/Text-Key in der .env"
    echo "     (siehe Warnungen unten) laufen Transkription und"
    echo "     Zusammenfassungen erst nach dem Eintragen."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Stack-Logs: pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo "  Admin-Passwort im CT: pct exec ${CT_ID} -- cat /root/speakr-admin-pass.txt"
    echo ""
    # Provider-Stand aus der .env (ohne Secrets auszugeben)
    local tkey asr_url text_key text_base=""
    tkey=$(pct exec "$CT_ID" -- sed -n 's/^TRANSCRIPTION_API_KEY=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    asr_url=$(pct exec "$CT_ID" -- sed -n 's/^ASR_BASE_URL=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    text_key=$(pct exec "$CT_ID" -- sed -n 's/^TEXT_MODEL_API_KEY=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    text_base=$(pct exec "$CT_ID" -- sed -n 's/^TEXT_MODEL_BASE_URL=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    if [[ "$tkey" == "sk-kein-api-key-gesetzt" ]]; then
        warn "Transkription: nur PLATZHALTER-Key in der .env – die App läuft, aber Aufnahmen werden erst mit einem echten Key/einer ASR-URL verarbeitet:"
        warn "  ${ONE_LINER} --update --transcription-key DEIN_KEY"
        warn "  oder lokal:  ${ONE_LINER} --update --asr-url http://HOST:9000"
    elif [[ -z "$tkey" && -z "$asr_url" ]]; then
        warn "KEINE Transkription konfiguriert – Aufnahmen werden erst verarbeitet, wenn du einen Key einträgst:"
        warn "  ${ONE_LINER} --update --transcription-key DEIN_KEY"
        warn "  oder lokal:  ${ONE_LINER} --update --asr-url http://HOST:9000"
    elif [[ -n "$asr_url" ]]; then
        ok "Transkription: lokaler ASR-Dienst ($asr_url)"
    else
        ok "Transkription: API-Key gesetzt"
    fi
    if [[ -z "$text_key" && ( -z "$text_base" || "$text_base" == "https://openrouter.ai/api/v1" ) ]]; then
        warn "Kein Text-LLM-Key in der .env – Zusammenfassung/Chat laufen erst mit Key oder lokaler API:"
        warn "  ${ONE_LINER} --update --text-key KEY --text-model MODELL"
        warn "  oder lokal (Ollama, ohne Key):  ${ONE_LINER} --update --text-base-url http://HOST:11434/v1 --text-model MODELL"
    elif [[ -n "$text_base" && "$text_base" != "https://openrouter.ai/api/v1" ]]; then
        ok "Text-LLM: lokale API ($text_base)"
    fi
    warn "Das TLS-Zertifikat ist selbstsigniert (SAN = CT-IP). Bei IP-Wechsel"
    warn "erzeugt --update ein Zertifikat für die neue IP neu."
    warn "Audio-Uploads + SQLite-DB liegen in ${APP_DIR}/{uploads,instance} –"
    warn "ein --update erhält sie, pct destroy löscht sie. Für Backups: vzdump."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – empfohlen: DHCP-Reservierung im Router (oder --ip),"
        warn "damit die https-URL (und das Zertifikat) stabil bleibt."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🎙️ Installiere Speakr (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    # Bereits vorhanden?
    local existing=""
    if [[ -n "$CT_ID" ]]; then
        existing="$CT_ID"
        if ! ct_exists "$CT_ID"; then existing=""; fi
    else
        existing=$(find_ct_id_by_hostname || true)
    fi
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    # Debian-Template sicherstellen (13 bevorzugt – Docker unterstützt trixie;
    # rV-Sortierung nimmt 13 vor 12, Fallback bleibt)
    # ARCH-BEWUSST: im Template-Cache können amd64 UND arm64 liegen –
    # sort -rV würde _arm64 vor _amd64 wählen und ein arm64-Rootfs startet
    # auf amd64-Hosts NICHT (sync_wait: Failed to spawn). Filter strikt
    # auf die Host-Architektur.
    header "🧱 Container-Template"
    local host_arch=""
    host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m || true)
    case "$host_arch" in
        x86_64|amd64)   host_arch="amd64" ;;
        aarch64|arm64)  host_arch="arm64" ;;
        *) die "Nicht unterstützte Host-Architektur: '${host_arch}' (amd64/arm64 erwartet)" ;;
    esac
    info "Host-Architektur: ${host_arch}"
    local template=""
    template=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12/13-${host_arch}-Template vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard_${host_arch}-Template gefunden (pveam available leer oder ohne diese Architektur?)."
        fi
        pveam download local "$template"
    fi
    ok "Template: $template (arch ${host_arch})"

    resolve_image

    # ID & Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="speakr-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"

    # STARTVERIFIKATION: pct create --start 1 meldet gescheiterten Spawn
    # NICHT über den Exit-Code (sync_wait-Fehler nur auf stderr) – Status
    # aktiv verifizieren, bevor es weitergeht.
    local start_ok="" i
    for i in $(seq 1 15); do
        if [[ "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')" == "running" ]]; then
            start_ok=1
            break
        fi
        sleep 1
    done
    if [[ -z "$start_ok" ]]; then
        die "Container $CT_ID startet nicht (pct create --start lief trotzdem Exit 0).\n\n  Häufigste Ursache: Template-Architektur passt nicht zum Host.\n  Prüfe: pct config $CT_ID | grep arch && dpkg --print-architecture\n  Aufräumen: pct destroy $CT_ID --purge\n  Neu (löscht den kaputten CT selbst):  ${ONE_LINER} --force"
    fi
    ok "Container $CT_ID erstellt und gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Ziel-CT auflösen (--id gewinnt, sonst Hostname-Suche) ──────────────────
resolve_target_ct() {
    local ct_id=""
    if [[ -n "$CT_ID" ]]; then
        ct_id="$CT_ID"
        if ! ct_exists "$ct_id"; then
            die "Container mit ID $ct_id existiert nicht (pct list geprüft).\n  Ohne --id sucht der Installer per Hostname '$CT_HOSTNAME'.\n  Installieren:  ${ONE_LINER}"
        fi
    else
        ct_id=$(find_ct_id_by_hostname || true)
        if [[ -z "$ct_id" ]]; then
            die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden (pct list + pct config geprüft) und keine --id angegeben.\n  Erst installieren:  ${ONE_LINER}\n  Oder mit expliziter ID:  ${ONE_LINER} --update --id <ID>"
        fi
    fi
    CT_ID="$ct_id"
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Speakr (Image ziehen, .env + Daten bleiben erhalten)"

    resolve_target_ct
    local ct_id="$CT_ID"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Image-Pin: --image/--version haben Vorrang; sonst der im Compose
    # festgehaltene Pin (kein stiller Sprung auf einen anderen Stand).
    if [[ -z "$SPEAKR_IMAGE" ]]; then
        local existing_image=""
        existing_image=$(get_compose_image "$ct_id")
        if [[ -n "$existing_image" && "$existing_image" == *:* ]]; then
            SPEAKR_IMAGE="$existing_image"
            info "Image-Pin aus Compose übernommen: ${SPEAKR_IMAGE}"
        fi
    fi
    resolve_image

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Daten (Uploads + SQLite-DB) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Speakr"

    local ct_id=""
    if [[ -n "$CT_ID" ]]; then
        ct_id="$CT_ID"
        if ! ct_exists "$ct_id"; then
            warn "Kein Container mit ID $ct_id – nichts zu tun."
            return 0
        fi
    else
        ct_id=$(find_ct_id_by_hostname || true)
    fi
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Aufnahmen, Transkripte, Nutzer (SQLite-DB),"
    warn "Konfiguration (.env mit allen Provider-Keys)."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Speakr"
    info "Installer-Version: v${INSTALLER_VERSION} | Image-Pin (Script-Default): learnedmachine/speakr:${SPEAKR_VERSION}-lite"

    local ct_id=""
    if [[ -n "$CT_ID" ]]; then
        ct_id="$CT_ID"
        if ! ct_exists "$ct_id"; then
            warn "Kein Container mit ID $ct_id gefunden."
            info "Installieren:  ${ONE_LINER}"
            return 0
        fi
    else
        ct_id=$(find_ct_id_by_hostname || true)
    fi
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    # Gestoppten CT nicht als "Service läuft nicht" fehldeklarieren
    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet speakr 2>/dev/null; then
        ok "Service:   speakr läuft (systemctl is-active)"
    else
        err "Service:   speakr läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u speakr -e"
    fi
    if pct exec "$ct_id" -- systemctl is-active --quiet nginx 2>/dev/null; then
        ok "Service:   nginx läuft (HTTPS-Terminierung)"
    else
        warn "Service:   nginx läuft NICHT – https:// nicht erreichbar, nur direkt über Loopback im CT"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    # Konfiguration (ohne Secrets auszugeben)
    local pin tkey asr_url text_name text_base reg cert_ok=""
    pin=$(get_compose_image "$ct_id")
    tkey=$(pct exec "$ct_id" -- sed -n 's/^TRANSCRIPTION_API_KEY=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    asr_url=$(pct exec "$ct_id" -- sed -n 's/^ASR_BASE_URL=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    text_name=$(pct exec "$ct_id" -- sed -n 's/^TEXT_MODEL_NAME=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    text_base=$(pct exec "$ct_id" -- sed -n 's/^TEXT_MODEL_BASE_URL=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    reg=$(pct exec "$ct_id" -- sed -n 's/^ALLOW_REGISTRATION=//p' "${APP_DIR}/.env" 2>/dev/null | head -1 || true)
    if pct exec "$ct_id" -- test -f /etc/nginx/ssl/speakr.crt 2>/dev/null; then
        cert_ok="vorhanden (selbstsigniert)"
    fi
    if [[ -n "$pin" ]]; then
        info "Image:     $pin"
    fi
    info "Admin:     $(get_admin_user "$ct_id")  (Passwort: /root/speakr-admin-pass.txt im CT)"
    if [[ -n "$asr_url" ]]; then
        info "Transkription: lokaler ASR-Dienst ($asr_url)"
    elif [[ "$tkey" == "sk-kein-api-key-gesetzt" ]]; then
        warn "Transkription: nur PLATZHALTER-Key (App läuft, Transkription braucht echten Key oder --asr-url)"
    elif [[ -n "$tkey" ]]; then
        info "Transkription: API-Key gesetzt"
    else
        warn "Transkription: NICHT konfiguriert (weder Key noch ASR-URL)"
    fi
    if [[ -n "$text_name" || -n "$text_base" ]]; then
        info "Text-LLM:  ${text_name:-Modell unset} (${text_base:-Basis-URL unset})"
    else
        warn "Text-LLM:  nicht konfiguriert"
    fi
    if [[ -n "$reg" ]]; then
        info "Registrierung: ALLOW_REGISTRATION=$reg"
    fi
    if [[ -n "$cert_ok" ]]; then
        info "TLS-Zert:  $cert_ok"
    fi

    local ip code=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        code=$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 "https://${ip}:${HTTPS_PORT}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI:    https://${ip}:${HTTPS_PORT}  (HTTP ${code})"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von https://${ip}:${HTTPS_PORT}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
