#!/usr/bin/env bash
# =============================================================================
#  🎙️ Speakr-Proxmox – Mock-Harness
#  Testet install/speakr.sh End-to-End gegen gemockte Proxmox-/Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/curl/apt/docker/systemctl/nginx/ip/hostname/getent als Mocks
#   - Inner-Script läuft ECHT (nur Pfade auf Mock-Root umgeschrieben, Docker,
#     systemctl & nginx gemockt; openssl läuft echt → Zert wird erzeugt) –
#     inkl. Bootstrap-Reihenfolge (nacktes Debian: kein curl, kein docker)
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="/home/phil/Proxmox-Scripts/Speakr-Proxmox/install/speakr.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/speakr-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"                       # Mock-Status (ct_list, Calls, Hebel)
HOSTBIN="$MK/bin-host"               # Mocks für das HOST-Script
INNERBIN="$MK/bin-inner"             # Mocks für pct-exec (im CT)
CASES="$MK/cases"; mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"
VER="0.12.2"                         # Image-Pin (wie im Installer als Default)
SEED_PASS="aaaabbbbccccdddd11112222"  # Seed-Admin-Passwort (32 Hex-Zeichen)

echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"                    # Zeilen: "VMID Status Lock-Name(=Name letztes Feld)"
echo "getent_mode=ok" > "$HS/getent_mode"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: $1"
    else fail "Datei fehlt: $1"; fi
}
# shellcheck disable=SC2329  # Debug-Helfer, absichtlich in Reserve
assert_no_file() {
    if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"
    else pass "Datei fehlt (korrekt): $1"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$1 enthält: $2"
    else fail "$1 enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$1 matcht: $2"
    else fail "$1 matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$1 enthält (sollte nicht): $2"
    else pass "$1 enthält nicht (korrekt): $2"; fi
}
assert_calls() { # COUNT needle in mock-calls log (host-mocks: pct/systemctl/apt)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_docker() { # COUNT needle in docker_calls.log (docker compose …)
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_out_re() { # Regex gegen Installer-Ausgabe (z. B. Passwort-Format in Summary)
    if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
    else fail "Ausgabe matcht NICHT: $1"; fi
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() { # echte Binaries per Symlink verfügbar halten (Shadowing via PATH-Reihenfolge)
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id uname hostname
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"
ln -sf "$MK/mock-sleep" "$INNERBIN/sleep"

# ── Inner-Fakebin: nacktes Debian simulieren (KEIN curl, KEIN docker, KEIN nginx) ──
# PATH im Inner ist AUSSCHLIESSLICH $INNERBIN (kein /usr/bin!) – sonst würde
# ein echtes curl/docker/nginx des Desktops das Bootstrap-Design aushebeln.
# openssl läuft ECHT (Zert-Erzeugung im Mock-Root wird mitgetestet).
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname test \
    tee openssl wc ln base64
# `test` ist ein bash-Builtin – command -v liefert kein Pfad-Symbol, daher explizit:
[[ -x /usr/bin/test ]] && ln -sf /usr/bin/test "$INNERBIN/test"
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"

seed_inner_tools() { # simuliert bereits installiertes curl+docker+nginx (Update-Pfad)
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
    ln -sf "$MK/mock-nginx"  "$INNERBIN/nginx"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/docker" "$INNERBIN/nginx"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
# pct-Mock: State in $HARNESS_STATE, Mock-Root = dirname davon
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        # pct create ID TEMPLATE --flags...
        echo "pct $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        # spawn_fail: pct create --start meldet gescheiterten Spawn NICHT über
        # den Exit-Code – CT existiert, bleibt aber gestoppt, Exit trotzdem 0.
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script: /tmp → /etc → /root auf Mock-Root umschreiben.
        # Reihenfolge WICHTIG: /tmp zuerst – die /etc-Ersetzung injiziert selbst
        # ein /tmp/ (Mock-Root liegt unter /tmp) und würde doppelt umgeschrieben.
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" -e "s|/root/|$MK/root/|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        # pct exec ID -- env K=V... cmd...   (gestoppter CT → Exit 255)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        # Pfad-Umschreibung: Kommando-Args UND env-Args (Mock-Root).
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/speakr/$MK/opt/speakr}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    config)
        # find_ct_id_by_hostname-Fallback: echten Hostnamen aus der Fixture liefern
        name=$(awk -v i="$id" '$1==i {print $NF}' "$HS/ct_list" 2>/dev/null)
        [[ -n "$name" ]] && echo "hostname: $name"
        exit 0 ;;
    enter|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
TMPL="local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
TMPL_ARM="local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst"
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            echo "$TMPL  123456789"
            # Decoy: Cache kann BEIDE Archs halten (amd64-Host!)
            [[ -f "$HS/pveam_both_arch" ]] && echo "$TMPL_ARM  123456789"
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            echo "system          $TMPL  123456789"
            [[ -f "$HS/pveam_both_arch" ]] && echo "system          $TMPL_ARM  123456789"
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
        touch "$HS/templates/debian-13-standard_13.6-1_arm64.tar.zst"
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
# curl-Mock: Health-/HTTPS-Checks → 200/302/000; Downloads → Stub-Dateien
set -u
HS="${HARNESS_STATE:?}"
url=""; outfile=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "-o" ]]; then outfile="$a"; fi
    case "$a" in http://*|https://*) url="$a" ;; esac
    prev="$a"
done
echo "curl $*" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://get.docker.com)
        # get.docker.com-Stub: "installiert" docker + compose-plugin (Mock)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: installiert docker-CLI + compose-plugin
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
esac

# Health-/HTTP-Checks (Web-UI über HTTPS; 2xx/3xx zählen beide als "antwortet")
code="200"
if [[ -f "$HS/host_curl_fail" && -z "${MKROOT:-}" ]]; then
    code="000"
fi
if [[ -n "${MKROOT:-}" ]]; then
    # Inner-Ebene (Setup-Health-Checks + Verifikation über pct exec)
    [[ -f "$HS/fail_web"  ]] && code="000"
    [[ -f "$HS/web_302"   ]] && code="302"
fi
echo "$code"
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    ps)
        # docker ps (Names State) – Verifikation des laufenden Containers
        if [[ -f "$HS/stack_up" && ! -f "$HS/app_down" ]]; then
            printf 'speakr running\n'
        fi
        exit 0 ;;
    compose)
        shift  # "compose"
        # globale Flags mit Werten überspringen (--project-directory DIR, --file F, -f F)
        while [[ "${1:-}" == --* || "${1:-}" == -f ]]; do
            case "$1" in
                --project-directory|--file|-f) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            pull)   exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop)   rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" && ! -f "$HS/app_down" ]]; then
                    printf 'app running\n'
                elif [[ -f "$HS/stack_up" ]]; then
                    printf 'app restarting\n'
                fi
                exit 0 ;;
            logs)   echo "mock-compose-log-line"; exit 0 ;;
            *)      exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"; svc="${2:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "$svc" >> "$HS/enabled_units"; exit 0 ;;
    start|restart)
        case "$svc" in
            speakr)
                [[ -f "$unitdir/speakr.service" ]] || { echo "mock: speakr.service fehlt" >&2; exit 1; }
                touch "$HS/spk_active" ;;
            nginx)    touch "$HS/nginx_active" ;;
            docker)   touch "$HS/docker_active" ;;
        esac
        exit 0 ;;
    stop)
        case "$svc" in
            speakr) rm -f "$HS/spk_active" ;;
            nginx)  rm -f "$HS/nginx_active" ;;
        esac
        exit 0 ;;
    is-active)
        s="${3:-$svc}"
        if [[ "$s" == "speakr" && -f "$HS/spk_active" ]]; then exit 0; fi
        if [[ "$s" == "nginx" && -f "$HS/nginx_active" ]]; then exit 0; fi
        if [[ "$s" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: $svc active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-nginx" <<'EOF'
#!/usr/bin/env bash
# nginx-Mock: -t prüft (grob), Rest ignoriert. Hebel: nginx_fail → Exit 1 bei -t
set -u
HS="${HARNESS_STATE:?}"
echo "nginx $*" >> "$HS/calls.log"
if [[ "${1:-}" == "-t" ]]; then
    [[ -f "$HS/nginx_fail" ]] && { echo "mock: nginx -t fehlgeschlagen" >&2; exit 1; }
    exit 0
fi
exit 0
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_hostname_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "speakr"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
# DNS-Mock: ok | fail | flaky (jeder 4. failt) | fail_then_ok (9x fail, dann ok)
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    flaky)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        if [[ $((n % 4)) -eq 0 ]]; then exit 2; fi
        exit 0 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        # 9x fail → Loop bricht bei Try 10 ab → Fallback → Post-Check (Call 10) erfolgreich
        [[ "$n" -le 9 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
# apt-Mock: installiert curl/docker/nginx real in der Inner-Fakebin (Bootstrap)
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ "${1:-}" == "install" ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then
            ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"
        fi
        if [[ "$a" == docker* && ! -e "$INNERBIN_DIR/docker" ]]; then
            ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker"
        fi
        if [[ "$a" == "nginx" && ! -e "$INNERBIN_DIR/nginx" ]]; then
            ln -sf "$MK/mock-nginx" "$INNERBIN_DIR/nginx"
        fi
    done
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "$MK/opt/speakr" "$MK/etc/systemd/system" "$MK/etc/nginx" "$MK/root"
    mkdir -p "$HS" "$HS/templates" \
        "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    unseed_inner_tools   # Inner-Fakebin wieder auf "nacktes Debian" zurücksetzen
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() { # ECHTES bash -c-Muster: Option wird als $0 geliefert
    # Wie `bash -c "$(wget -qLO - URL)" --status`: der Script-TEXT ist der -c-String,
    # "--status" belegt $0 (nicht $1!) – genau das muss der $0-Fallback erkennen.
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_ct() { # laufender CT mit installiertem Stack
    reset_state
    echo "200 running speakr" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "speakr" > "$HS/ct_200.hostname"
    mkdir -p "$MK/opt/speakr" "$MK/etc/systemd/system" "$MK/etc/nginx/ssl" "$MK/etc" "$MK/var/log" "$MK/root"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/spk_active" "$HS/nginx_active" "$HS/template_downloaded"
    touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
    touch "$MK/etc/systemd/system/speakr.service"
    touch "$MK/etc/nginx/ssl/speakr.crt" "$MK/etc/nginx/ssl/speakr.key"
    cat > "$MK/opt/speakr/docker-compose.yaml" <<COMPOSESEED
name: speakr

services:
  app:
    image: learnedmachine/speakr:${VER}-lite
    ports:
      - "127.0.0.1:18899:8899"
COMPOSESEED
    cat > "$MK/opt/speakr/.env" <<ENVSEED
ADMIN_USERNAME=admin
ADMIN_EMAIL=admin@speakr.local
ADMIN_PASSWORD=${SEED_PASS}
ALLOW_REGISTRATION=false
TRANSCRIPTION_API_KEY=sk-seed-1234
TRANSCRIPTION_BASE_URL=https://api.openai.com/v1
TRANSCRIPTION_MODEL=gpt-4o-transcribe-diarize
TEXT_MODEL_API_KEY=or-seed-5678
TEXT_MODEL_BASE_URL=https://openrouter.ai/api/v1
TEXT_MODEL_NAME=openai/gpt-4o-mini
ENVSEED
    printf 'BENUTZER=admin\nPASSWORT=%s\n' "$SEED_PASS" > "$MK/root/speakr-admin-pass.txt"
}

ENV_PATH="$MK/opt/speakr/.env"
COMPOSE_PATH="$MK/opt/speakr/docker-compose.yaml"
UNIT_PATH="$MK/etc/systemd/system/speakr.service"
NGINX_PATH="$MK/etc/nginx/sites-available/speakr"
CERT_PATH="$MK/etc/nginx/ssl/speakr.crt"
PASS_PATH="$MK/root/speakr-admin-pass.txt"

echo "════════════════════════════════════════════════════════════"
echo " 🎙️ Speakr-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Speakr – Proxmox-Installer"
assert_out "--update"
assert_out "--transcription-key"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--port == interner Upstream-Port (18899 reserviert)"
ec=$(run_installer --port 18899); assert_exit 1 "$ec"
assert_out "identisch sein"

t "--version ungültig (kein Semver)"
ec=$(run_installer --version "abc"); assert_exit 1 "$ec"
assert_out "Ungültige Versions-Pin-Angabe"

t "--image ungültig (Sonderzeichen)"
ec=$(run_installer --image "x; rm -rf /"); assert_exit 1 "$ec"
assert_out "Ungültige --image-Angabe"

t "--admin-email mit .local → die() (Live-Fund CT 203: Crash-Loop sonst)"
ec=$(run_installer --admin-email admin@test.local); assert_exit 1 "$ec"
assert_out "Ungültige --admin-email"
assert_out "Special-Use-Domain"

t "--admin-email ohne @/Domain → die()"
ec=$(run_installer --admin-email "keinemail"); assert_exit 1 "$ec"
assert_out "Ungültige --admin-email"

t "--admin-user zu lang (>20) → die() (Upstream-Limit)"
ec=$(run_installer --admin-user " diesernameistvielzulang"); assert_exit 1 "$ec"
assert_out "Ungültiger --admin-user"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status Speakr"

t "--Trenner in echter Einzeiler-Form (bash -c ... -- --status)"
( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
    HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
    bash -c "$(cat "$SCRIPT")" -- --status > "$CUR_DIR/out.log" 2>&1 )
ec=$?; assert_exit 0 "$ec"
assert_out "Status Speakr"
assert_no_out "Unbekannte Option"

t "nächste freie CT-ID (200-202 belegt)"
reset_state
printf '200 running foo\n201 running bar\n202 running baz\n' > "$HS/ct_list"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 203"
assert_fcontains "$HS/ct_203.create" "hostname speakr"

t "pct list ohne Lock-Spalte (Name \$NF)"
reset_state
printf '200 running speakr' > "$HS/ct_list"   # keine Lock-Spalte, doppelte Leerzeichen möglich
echo "running" > "$HS/ct_200.status"
seed_inner_tools
touch "$HS/stack_up" "$HS/spk_active" "$HS/nginx_active" "$HS/template_downloaded"
mkdir -p "$MK/opt/speakr" "$MK/etc/systemd/system" "$MK/etc/nginx/ssl"
touch "$MK/etc/systemd/system/speakr.service" "$MK/etc/nginx/ssl/speakr.crt"
printf 'ADMIN_USERNAME=admin\n' > "$MK/opt/speakr/.env"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – speakr"

# ════════════════ B. Install End-to-End ════════════════
t "Install End-to-End (nacktes Debian: curl+docker+nginx bootstrappen)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "debian-13-standard_13.2"
assert_fcontains "$HS/ct_200.create" "unprivileged"
assert_fcontains "$HS/ct_200.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "memory 2048"
assert_fcontains "$HS/ct_200.create" "swap 1024"
assert_fregex "$HS/ct_200.create" "rootfs local-lvm:20"
assert_fcontains "$HS/ct_200.create" "firewall=0"
assert_calls 1 "apt-get install"
assert_calls 1 "https://get.docker.com"
assert_docker 1 "pull"
assert_docker 1 "up"
assert_out "🎙️  Speakr ist bereit!"
assert_out "https://$CT_IP:8899"
assert_out "Benutzer:  admin"
assert_out "Login-E-Mail: admin@example.com"
assert_out_re 'Passwort:  [0-9a-f]{32}'
assert_out "Service speakr läuft (systemctl is-active)"
assert_out "Speakr-Container läuft"
assert_out "Web-UI antwortet über HTTPS (HTTP 200 auf Port 8899)"
assert_out "Vom Host erreichbar: https://$CT_IP:8899 (HTTP 200)"
assert_out "Status:    bash -c"
assert_out "Update:    bash -c"
assert_out "Deinstall: bash -c"
assert_out "nur PLATZHALTER-Key in der .env"
# Summary muss das echte (generierte) Passwort aus der Datei zeigen
e2e_pass=$(/bin/sed -n 's/^PASSWORT=//p' "$PASS_PATH" 2>/dev/null | head -1)
if [[ -n "$e2e_pass" ]] && /bin/grep -qF "Passwort:  $e2e_pass" "$CUR_DIR/out.log"; then
    pass "Summary zeigt das echte Passwort aus der Datei"
else
    fail "Summary zeigt Passwort aus Datei NICHT"
fi

t "Admin-Passwort-Datei: Format + .env identisch"
assert_file "$PASS_PATH"
assert_fregex "$PASS_PATH" '^BENUTZER=admin$'
assert_fregex "$PASS_PATH" '^PASSWORT=[0-9a-f]{32}$'
pass_mode=$(/bin/stat -c '%a' "$PASS_PATH" 2>/dev/null || echo "?")
if [[ "$pass_mode" == "600" ]]; then pass "Pass-Datei chmod 600"
else fail "Pass-Datei chmod 600 (ist $pass_mode)"; fi
file_pass=$(/bin/sed -n 's/^PASSWORT=//p' "$PASS_PATH" | head -1)
env_pass=$(/bin/sed -n 's/^ADMIN_PASSWORD=//p' "$ENV_PATH" | head -1)
if [[ "$file_pass" == "$env_pass" && -n "$file_pass" ]]; then pass "Passwort in Datei und .env identisch"
else fail "Passwort Datei/.env abweichend ('$file_pass' vs '$env_pass')"; fi

t "Compose-Datei: Lite-Pin, Loopback-only, Bind-Mounts"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "name: speakr"
assert_fcontains "$COMPOSE_PATH" "image: learnedmachine/speakr:${VER}-lite"
assert_fcontains "$COMPOSE_PATH" '"127.0.0.1:18899:8899"'
assert_no_fcontains "$COMPOSE_PATH" '"8899:8899"'   # App NICHT direkt exponiert
assert_fregex "$COMPOSE_PATH" '^    restart: unless-stopped$'
assert_fcontains "$COMPOSE_PATH" './uploads:/data/uploads'
assert_fcontains "$COMPOSE_PATH" './instance:/data/instance'
assert_fcontains "$COMPOSE_PATH" 'env_file:'

t ".env: Admin-Bootstrap, Boot-Platzhalter statt Upstream-Platzhalter, chmod 600"
assert_file "$ENV_PATH"
assert_fcontains "$ENV_PATH" "ADMIN_USERNAME=admin"
assert_fregex "$ENV_PATH" '^ADMIN_PASSWORD=[0-9a-f]{32}$'
assert_fcontains "$ENV_PATH" "ADMIN_EMAIL=admin@example.com"
assert_fcontains "$ENV_PATH" "ALLOW_REGISTRATION=false"
assert_no_fcontains "$ENV_PATH" "your_openai_api_key"
assert_no_fcontains "$ENV_PATH" "your_openrouter_api_key"
# BOOT-PFLICHT (Live-Fund CT 203): ohne Transkriptions-Key startet die App
# gar nicht (sys.exit) – der Installer schreibt einen Platzhalter-Key,
# damit die UI hochkommt; Summary/Status warnen davor.
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_API_KEY=sk-kein-api-key-gesetzt"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_BASE_URL=https://api.openai.com/v1"
assert_fcontains "$ENV_PATH" "SESSION_COOKIE_SECURE=true"
assert_fcontains "$ENV_PATH" "TRUSTED_PROXIES=127.0.0.1,172.16.0.0/12"
env_mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$env_mode" == "600" ]]; then pass ".env chmod 600"
else fail ".env chmod 600 (ist $env_mode)"; fi

t "nginx-HTTPS: TLS auf 8899 → Loopback, Zert mit CT-IP-SAN"
assert_file "$NGINX_PATH"
assert_fcontains "$NGINX_PATH" "listen 8899 ssl;"
assert_fcontains "$NGINX_PATH" "proxy_pass http://127.0.0.1:18899;"
# Host MIT Port ($http_host) – sonst schlägt Flask-WTFs Referer-Check
# auf dem Login-POST fehl ("referrer does not match the host", Live-Fund CT 203)
# shellcheck disable=SC2016  # Absicht: Literal – $http_host ist eine nginx-Variable
assert_fcontains "$NGINX_PATH" 'proxy_set_header Host $http_host;'
# shellcheck disable=SC2016  # Absicht: Literal – $http_host ist eine nginx-Variable
assert_fcontains "$NGINX_PATH" 'proxy_set_header X-Forwarded-Host $http_host;'
# (im gerenderten Mock-Inner zeigt der Pfad auf den Mock-Root – daher Regex)
assert_fregex "$NGINX_PATH" 'ssl_certificate .*speakr\.crt;'
assert_fcontains "$NGINX_PATH" "client_max_body_size 2048m;"
assert_fcontains "$NGINX_PATH" "return 301 https://"
assert_calls 1 "nginx -t"
assert_file "$CERT_PATH"
if /bin/grep -q "speakr" "$NGINX_PATH"; then pass "nginx-Config nennt speakr"; else fail "nginx-Config ohne speakr"; fi
# Zert-SAN muss die CT-IP enthalten (openssl ist im Inner echt gelaufen –
# die Pfade im gerenderten Inner zeigen auf den Mock-Root)
if env -i PATH="$HOSTBIN:/usr/bin:/bin" openssl x509 -in "$CERT_PATH" -noout -ext subjectAltName 2>/dev/null | /bin/grep -q "$CT_IP"; then
    pass "Zert-SAN enthält CT-IP $CT_IP"
else
    fail "Zert-SAN enthält CT-IP NICHT"
    env -i PATH="$HOSTBIN:/usr/bin:/bin" openssl x509 -in "$CERT_PATH" -noout -ext subjectAltName 2>&1 | sed 's/^/      /'
fi
key_mode=$(/bin/stat -c '%a' "$MK/etc/nginx/ssl/speakr.key" 2>/dev/null || echo "?")
if [[ "$key_mode" == "600" ]]; then pass "TLS-Key chmod 600"
else fail "TLS-Key chmod 600 (ist $key_mode)"; fi

t "systemd-Unit: detached oneshot (kein Compose-Lock)"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Type=oneshot"
assert_fcontains "$UNIT_PATH" "RemainAfterExit=yes"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose --project-directory /opt/speakr up -d --pull=missing"
assert_no_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"

t "Install mit --port 8443 (HTTPS-Port wechselt, Upstream bleibt)"
reset_state
ec=$(run_installer --port 8443); assert_exit 0 "$ec"
assert_fcontains "$NGINX_PATH" "listen 8443 ssl;"
assert_fcontains "$COMPOSE_PATH" '"127.0.0.1:18899:8899"'
assert_out "https://$CT_IP:8443"
assert_out "Web-UI antwortet über HTTPS (HTTP 200 auf Port 8443)"

t "Install mit --image (Voll-Image statt Lite)"
reset_state
ec=$(run_installer --image learnedmachine/speakr:latest); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "image: learnedmachine/speakr:latest"
assert_out "Image:     learnedmachine/speakr:latest"

t "Install mit --transcription-key (OpenAI-Rezept in .env)"
reset_state
ec=$(run_installer --transcription-key sk-test-4242); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_API_KEY=sk-test-4242"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_MODEL=gpt-4o-transcribe-diarize"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_BASE_URL=https://api.openai.com/v1"
assert_no_out "nur PLATZHALTER-Key in der .env"

t "Install mit --asr-url (lokaler WhisperX-Dienst)"
reset_state
ec=$(run_installer --asr-url http://whisperx.local:9000); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "ASR_BASE_URL=http://whisperx.local:9000"
assert_fregex "$ENV_PATH" '^TRANSCRIPTION_API_KEY=$'
assert_out "Transkription: lokaler ASR-Dienst"

t "Install mit --text-* (lokales Ollama als Text-LLM)"
reset_state
ec=$(run_installer --text-base-url http://ollama.local:11434/v1 --text-model llama3.1); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "TEXT_MODEL_BASE_URL=http://ollama.local:11434/v1"
assert_fcontains "$ENV_PATH" "TEXT_MODEL_NAME=llama3.1"
assert_no_out "Kein Text-LLM-Key"

t "Install mit --embedding-url (semantische Suche extern)"
reset_state
ec=$(run_installer --embedding-url http://embed.local:18080/v1); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "EMBEDDING_BASE_URL=http://embed.local:18080/v1"

t "Install mit statischer IP (--ip) → Zert-SAN + URL passen"
reset_state
echo "192.168.178.77" > "$HS/ct_ip"   # mock-ip liefert die statische IP
ec=$(run_installer --ip 192.168.178.77/24 --gateway 192.168.178.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "ip=192.168.178.77/24,gateway=192.168.178.1"
assert_out "https://192.168.178.77:8899"
if env -i PATH="$HOSTBIN:/usr/bin:/bin" openssl x509 -in "$CERT_PATH" -noout -ext subjectAltName 2>/dev/null | /bin/grep -q "192.168.178.77"; then
    pass "Zert-SAN enthält statische IP"
else
    fail "Zert-SAN enthält statische IP NICHT"
fi

t "Install: Web-UI antwortet mit 302 (Redirect auf Login) – auch ok"
reset_state
touch "$HS/web_302"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Web-UI antwortet über HTTPS (HTTP 302 auf Port 8899)"

t "Install: App-Container unten → die() mit Debug-Kette"
reset_state
touch "$HS/app_down"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Speakr-Container läuft nicht"
assert_out "--project-directory /opt/speakr ps -a"

t "Install: Web-UI tot (Inner-Die) → komplette Fehlerkette"
reset_state
touch "$HS/fail_web"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nicht über HTTPS"
assert_out "docker compose logs --tail 50 app"

t "Install: nginx -t schlägt fehl → die() mit Diagnose"
reset_state
touch "$HS/nginx_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "nginx -t schlägt fehl"

t "Install: CT existiert bereits → die() mit Update-Hinweis"
reset_state
echo "200 running speakr" > "$HS/ct_list"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
reset_state
echo "200 running speakr" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "speakr" > "$HS/ct_200.hostname"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "neu an"
assert_fcontains "$HS/ct_200.create" "hostname speakr"

t "Install: pct create schlägt fehl → komplette Fehlerkette + --debug-Hinweis"
reset_state
touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler – Exit-Code 255"
assert_out "Fehlgeschlagener Befehl"
assert_out "--debug"
assert_out "Neu ausführen mit vollem bash -x-Trace"

t "Install: arm64-Template im Cache (Decoy) → Arch-Filter wählt amd64"
reset_state
touch "$HS/pveam_both_arch"      # pveam list/available liefern amd64 + arm64
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Host-Architektur: amd64"
assert_out "Template: debian-13-standard_13.2-1_amd64.tar.zst (arch amd64)"
assert_fcontains "$HS/ct_200.create" "local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
if /bin/grep -q "arm64" "$HS/ct_200.create"; then fail "arm64-Rootfs angelegt (sollte amd64 sein)"
else pass "create nur mit amd64-Template"; fi

t "Install: pct create Exit 0 trotz Spawn-Fail → die() mit --force-Hinweis"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 startet nicht (pct create --start lief trotzdem Exit 0)"
assert_out "Template-Architektur passt nicht zum Host"
assert_out "Aufräumen: pct destroy 200 --purge"
assert_out "--force"

t "Install: DNS tot ohne Fallback-Erfolg → die() mit Diagnose"
reset_state
# getent_mode=fail lässt ALLE getent-Calls fehlschlagen → Fallback → Post-Check fail
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"
assert_out "Port 53"

# ════════════════ C. Update ════════════════
t "--update: Admin-Passwort + Keys bleiben erhalten, Image wird neu gezogen"
seed_ct
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_docker 1 "pull"
assert_fcontains "$ENV_PATH" "ADMIN_PASSWORD=${SEED_PASS}"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_API_KEY=sk-seed-1234"
assert_fcontains "$ENV_PATH" "TEXT_MODEL_API_KEY=or-seed-5678"
assert_fcontains "$PASS_PATH" "PASSWORT=${SEED_PASS}"
assert_out "Update abgeschlossen – Daten (Uploads + SQLite-DB) blieben erhalten."
assert_out "Passwort:  ${SEED_PASS}"

t "--update auf gestopptem CT → startet ihn selbst"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 200"
assert_out "läuft nicht (Status: stopped) – starte ihn"

t "--update --image learnedmachine/speakr:latest → Compose mit neuem Pin"
seed_ct
ec=$(run_installer --update --image learnedmachine/speakr:latest); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "image: learnedmachine/speakr:latest"

t "--update ohne --image → Pin aus Compose übernommen (kein stiller Wechsel)"
seed_ct
/bin/sed -i 's|image: .*|image: learnedmachine/speakr:0.11.0-lite|' "$COMPOSE_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "image: learnedmachine/speakr:0.11.0-lite"
assert_out "Image-Pin aus Compose übernommen: learnedmachine/speakr:0.11.0-lite"

t "--update --transcription-key → Key gesetzt, Admin-Passwort unverändert"
seed_ct
ec=$(run_installer --update --transcription-key sk-neu-9999); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "TRANSCRIPTION_API_KEY=sk-neu-9999"
assert_fcontains "$ENV_PATH" "ADMIN_PASSWORD=${SEED_PASS}"

t "--update: Nutzer-Edit an ALLOW_REGISTRATION bleibt erhalten"
seed_ct
/bin/sed -i 's/^ALLOW_REGISTRATION=.*/ALLOW_REGISTRATION=true/' "$ENV_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "ALLOW_REGISTRATION=true"

t "--update: ADMIN_EMAIL @speakr.local (v1.0.0-Altlast) → migriert zu example.com"
seed_ct
assert_fcontains "$ENV_PATH" "ADMIN_EMAIL=admin@speakr.local"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$ENV_PATH" "ADMIN_EMAIL=admin@example.com"
assert_no_fcontains "$ENV_PATH" "@speakr.local"
assert_out "ADMIN_EMAIL korrigiert"

t "--update mit --id 200 (explizit) → Ziel gefunden"
seed_ct
ec=$(run_installer --update --id 200); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"

t "--update mit unbekannter --id 999 → die() mit Diagnose"
seed_ct
ec=$(run_installer --update --id 999); assert_exit 1 "$ec"
assert_out "Container mit ID 999 existiert nicht"

t "--update ohne CT → die() mit Install-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'speakr' gefunden"
assert_out "Erst installieren"

# ════════════════ D. Uninstall ════════════════
t "--uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
if /bin/grep -q "200" "$HS/ct_list" 2>/dev/null; then fail "CT noch in ct_list"
else pass "CT aus ct_list entfernt"; fi

t "--uninstall ohne CT → nichts zu tun (exit 0)"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne --yes, stdin 'nein' → Abbruch, CT bleibt"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"
assert_calls 0 "pct destroy 200"

t "--uninstall ohne --yes, kein stdin → die() mit --yes-Hinweis"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_out "--uninstall --yes"

# ════════════════ E. Status ════════════════
t "--status (laufend): Service, Stack, Pin, Provider, Web-UI 200 (https)"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – speakr"
assert_out "Service:   speakr läuft (systemctl is-active)"
assert_out "Service:   nginx läuft (HTTPS-Terminierung)"
assert_out "Stack:     app running"
assert_out "Admin:     admin"
assert_out "Transkription: API-Key gesetzt"
assert_out "Text-LLM:  openai/gpt-4o-mini"
assert_out "TLS-Zert:  vorhanden (selbstsigniert)"
assert_out "Image:     learnedmachine/speakr:${VER}-lite"
assert_out "Web-UI:    https://10.120.5.42:8899  (HTTP 200)"

t "--status: keine Transkription konfiguriert → Warnung"
seed_ct
/bin/sed -i 's/^TRANSCRIPTION_API_KEY=.*/TRANSCRIPTION_API_KEY=/' "$ENV_PATH"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Transkription: NICHT konfiguriert"

t "--status: nur Platzhalter-Key → Warnung (Live-Fund CT 203)"
seed_ct
/bin/sed -i 's/^TRANSCRIPTION_API_KEY=.*/TRANSCRIPTION_API_KEY=sk-kein-api-key-gesetzt/' "$ENV_PATH"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Transkription: nur PLATZHALTER-Key"

t "--status: Host_curl_fail → Warnung mit HTTP 000"
seed_ct
touch "$HS/host_curl_fail"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "HTTP-Code 000 von https://10.120.5.42:8899"

t "--status: gestoppter CT → Start-Hinweis, keine falschen Fehler"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet (stopped)"
assert_out "Starten:    pct start 200"

t "--status ohne CT → Hinweis + Install-Befehl (exit 0)"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'speakr' gefunden"

# ════════════════ Zusammenfassung ════════════════
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
if [[ "$FAILED" -gt 0 ]]; then
    KEEP=1   # Trap überlebt lassen – Artefakte für Fehlersuche
    echo "(Behalten für Fehlersuche: $MK)"
    exit 1
fi
exit 0
