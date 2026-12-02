# shellcheck shell=bash
# Fungsi bersama untuk deploy/install.sh dan perintah sisip-* di server.
# Di server dipasang ke /usr/local/lib/sisip/common.sh.

SISIP_CONF=/etc/sisip/sisip.conf
SISIP_VOLUME=sisip_sisip-data
SISIP_BACKUP_DIR=/var/backups/sisip

if [[ -t 1 ]]; then
    c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_b=$'\e[1m'; c_0=$'\e[0m'
else
    c_ok=''; c_warn=''; c_err=''; c_b=''; c_0=''
fi

langkah() { printf '\n%s==> %s%s\n' "$c_b" "$*" "$c_0"; }
info()    { printf '    %s\n' "$*"; }
ok()      { printf '    %s✔ %s%s\n' "$c_ok" "$*" "$c_0"; }
warn()    { printf '    %s! %s%s\n' "$c_warn" "$*" "$c_0"; }
mati()    { printf '\n%s✘ %s%s\n' "$c_err" "$*" "$c_0" >&2; exit 1; }

butuh_root() {
    [[ $EUID -eq 0 ]] || mati "Jalankan dengan sudo, mis: sudo $(basename "$0") $*"
}

# Memuat /etc/sisip/sisip.conf (dibuat oleh install.sh): APP_DIR, BASE_URL, ADDR, PORT, ...
muat_conf() {
    [[ -f $SISIP_CONF ]] || mati "Sisip belum diinstal ($SISIP_CONF tidak ada). Jalankan deploy/install.sh dulu."
    # shellcheck source=/dev/null
    . "$SISIP_CONF"
    ENV_FILE="$APP_DIR/.env"
}

# Nilai KEY dari file .env (default: $ENV_FILE). Tanda kutip tunggal dibuang.
env_get() {
    local key=$1 file=${2:-$ENV_FILE} v
    v=$(grep -E "^${key}=" "$file" 2>/dev/null | tail -n1 | cut -d= -f2-) || true
    v=${v#\'}; v=${v%\'}
    printf '%s' "$v"
}

# Mengganti/menambah KEY='nilai' di .env.
env_set() {
    local key=$1 val=$2 file=${3:-$ENV_FILE} tmp
    tmp=$(mktemp)
    grep -vE "^${key}=" "$file" > "$tmp" 2>/dev/null || true
    printf "%s='%s'\n" "$key" "$val" >> "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

dc() { docker compose -f "$APP_DIR/docker-compose.yml" "$@"; }

# Menunggu /api/health di container (lewat port lokal) sampai ok.
tunggu_sehat() {
    local batas=${1:-300} i
    for ((i = 0; i < batas; i += 5)); do
        if curl -fsS "http://127.0.0.1:${PORT}/api/health" 2>/dev/null | grep -q '"ok"'; then
            return 0
        fi
        sleep 5
    done
    return 1
}

# curl ke BASE_URL tetapi diarahkan ke server ini sendiri, jadi tetap jalan
# walau DNS domain belum diarahkan. -k: sertifikat internal kampus belum tentu
# dipercaya oleh curl di server.
curl_lokal() {
    local p=80
    [[ $BASE_URL == https://* ]] && p=443
    curl -k --resolve "${ADDR}:${p}:127.0.0.1" "$@"
}

norm_nip() { printf '%s' "$1" | tr -d ' .-' | tr '[:lower:]' '[:upper:]'; }

# sig = hex(HMAC_SHA256(secret, "v1|id|ts|nonce"))
sso_sign() {
    printf 'v1|%s|%s|%s' "$1" "$2" "$3" | openssl dgst -sha256 -hmac "$4" | awk '{print $NF}'
}

# Menjalankan kode Python di container backend terhadap database Sisip.
# Pakai: db_py <<'PY' ... PY   (variabel `c` = koneksi sqlite3)
db_py() {
    docker exec -i sisip-backend python -c '
import sqlite3, sys
c = sqlite3.connect("/data/sisip_database.db")
exec(sys.stdin.read())
c.commit()
' "$@"
}
