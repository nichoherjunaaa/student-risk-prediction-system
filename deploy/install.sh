#!/usr/bin/env bash
# =============================================================================
#  Instalasi Sisip Program di server Linux kampus
#  OS yang didukung: Ubuntu 22.04 / 24.04 LTS, Debian 12
#
#  Pakai (di server):
#      sudo bash /opt/sisip/app/deploy/install.sh
#
#  Skrip menanyakan beberapa hal di awal, lalu mengerjakan semuanya:
#  paket sistem, jam (NTP), swap, firewall, Docker, Nginx + HTTPS, .env,
#  build & jalankan aplikasi, perintah bantu sisip-*, backup harian, dan uji SSO.
#
#  Aman dijalankan ulang (mis. setelah gagal di tengah, atau untuk mengganti
#  domain/sertifikat/secret): setelan dan secret yang sudah ada dipertahankan.
#
#  Jawaban juga bisa diisi lewat environment supaya tanpa pertanyaan, mis.
#      sudo SISIP_DOMAIN=sisip.kampus.ac.id SISIP_TLS=le ... bash install.sh
#  (lihat daftar variabel di fungsi tanya_semua).
# =============================================================================
set -Eeuo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$APP_DIR/deploy/lib/common.sh"
ENV_FILE="$APP_DIR/.env"
LOG=/var/log/sisip-install.log

trap 'mati "Gagal di baris $LINENO: $BASH_COMMAND
   Log lengkap: $LOG
   Perbaiki penyebabnya lalu jalankan ulang skrip ini (aman diulang)."' ERR

export DEBIAN_FRONTEND=noninteractive
# needrestart (Ubuntu) bisa memunculkan dialog yang membuat instalasi menggantung.
export NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
# Server baru sering sedang menjalankan unattended-upgrades: tunggu kunci apt, jangan gagal.
apt_get() {
    apt-get -y -q -o DPkg::Lock::Timeout=600 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

acak_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

# ---------------------------------------------------------------------------
# Pertanyaan
# ---------------------------------------------------------------------------
# tanya VAR "Pertanyaan" "default"  — dilewati kalau VAR sudah terisi.
tanya() {
    local var=$1 prompt=$2 def=${3-} ans=''
    [[ -n ${!var-} ]] && return 0
    if [[ -n $def ]]; then read -rp "    $prompt [$def]: " ans || true
    else read -rp "    $prompt: " ans || true; fi
    printf -v "$var" '%s' "${ans:-$def}"
}

# tanya_rahasia VAR "Pertanyaan" "nilai lama"  — input tidak tampil di layar.
tanya_rahasia() {
    local var=$1 prompt=$2 lama=${3-} ans=''
    [[ -n ${!var-} ]] && return 0
    if [[ -n $lama ]]; then prompt="$prompt (Enter = pakai yang lama)"; fi
    read -rsp "    $prompt: " ans || true
    echo
    printf -v "$var" '%s' "${ans:-$lama}"
}

# ya_tidak "Pertanyaan" y|n  -> status 0 bila ya
ya_tidak() {
    local ans='' def=$2 hint='y/N'
    [[ $def == y ]] && hint='Y/n'
    read -rp "    $1 [$hint]: " ans || true
    ans=${ans:-$def}
    [[ $ans =~ ^[YyJj] ]]
}

ip_server() {
    local ip
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n1) || true
    [[ -n $ip ]] || ip=$(hostname -I 2>/dev/null | awk '{print $1}') || true
    printf '%s' "$ip"
}

tanya_semua() {
    # Nilai lama (kalau skrip pernah dijalankan)
    local o_domain='' o_tls='' o_email='' o_proxy='' o_ntp='' o_port=''
    if [[ -f $SISIP_CONF ]]; then
        # shellcheck source=/dev/null
        o_domain=$(. "$SISIP_CONF"; printf '%s' "${DOMAIN-}")
        # shellcheck source=/dev/null
        o_tls=$(. "$SISIP_CONF"; printf '%s' "${TLS-}")
        # shellcheck source=/dev/null
        o_email=$(. "$SISIP_CONF"; printf '%s' "${LE_EMAIL-}")
        # shellcheck source=/dev/null
        o_proxy=$(. "$SISIP_CONF"; printf '%s' "${PROXY-}")
        # shellcheck source=/dev/null
        o_ntp=$(. "$SISIP_CONF"; printf '%s' "${NTP-}")
        # shellcheck source=/dev/null
        o_port=$(. "$SISIP_CONF"; printf '%s' "${PORT-}")
    fi
    local o_nip o_pw o_sso o_demo o_key
    o_nip=$(env_get SISIP_ADMIN_NIP)
    o_pw=$(env_get SISIP_ADMIN_PASSWORD)
    o_sso=$(env_get SISIP_SIA_SSO_SECRET)
    o_demo=$(env_get SISIP_SEED_DEMO_USERS)
    o_key=$(env_get SISIP_SECRET_KEY)

    langkah "Pertanyaan (Enter = pakai nilai di dalam [kurung])"

    # 1. Alamat
    if [[ -z ${SISIP_DOMAIN+x} ]]; then
        info "1) Domain untuk Sisip, mis. sisip.kampus.ac.id"
        info "   Kosongkan (ketik '-') kalau belum punya domain; Sisip dibuka lewat IP server."
        tanya SISIP_DOMAIN "Domain" "${o_domain:--}"
    fi
    SISIP_DOMAIN=${SISIP_DOMAIN#http://}; SISIP_DOMAIN=${SISIP_DOMAIN#https://}
    SISIP_DOMAIN=${SISIP_DOMAIN%%/*}; SISIP_DOMAIN=${SISIP_DOMAIN,,}
    [[ $SISIP_DOMAIN == '-' ]] && SISIP_DOMAIN=''
    if [[ $SISIP_DOMAIN =~ ^[0-9.]+$ ]]; then SISIP_DOMAIN=''; fi
    if [[ -n $SISIP_DOMAIN && ! $SISIP_DOMAIN =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        mati "Domain tidak valid: $SISIP_DOMAIN"
    fi

    # 2. HTTPS
    if [[ -z $SISIP_DOMAIN ]]; then
        SISIP_TLS=http
        warn "Tanpa domain: Sisip berjalan di HTTP (tanpa enkripsi). Cukup untuk uji coba,"
        warn "jangan untuk go-live. Jalankan ulang skrip ini setelah domain tersedia."
    elif [[ -z ${SISIP_TLS-} ]]; then
        local def=1
        case $o_tls in kampus) def=2 ;; http) def=3 ;; esac
        info ""
        info "2) Sertifikat HTTPS untuk $SISIP_DOMAIN:"
        info "   1 = Let's Encrypt (gratis, otomatis; domain harus bisa diakses dari INTERNET di port 80)"
        info "   2 = Sertifikat dari kampus (file sertifikat .crt/.pem dan kunci .key sudah ada di server ini)"
        info "   3 = Tanpa HTTPS dulu (HTTP saja, untuk uji coba)"
        local pilih=''
        tanya pilih "Pilihan" "$def"
        case $pilih in 1) SISIP_TLS=le ;; 2) SISIP_TLS=kampus ;; 3) SISIP_TLS=http ;; *) mati "Pilihan tidak dikenal: $pilih" ;; esac
    fi
    case $SISIP_TLS in le|kampus|http) ;; *) mati "SISIP_TLS harus le, kampus, atau http" ;; esac

    if [[ $SISIP_TLS == le ]]; then
        tanya SISIP_LE_EMAIL "Email untuk pemberitahuan sertifikat (boleh kosong, ketik '-')" "${o_email:--}"
        [[ $SISIP_LE_EMAIL == '-' ]] && SISIP_LE_EMAIL=''
    fi
    if [[ $SISIP_TLS == kampus ]]; then
        if [[ -z ${SISIP_CERT_FILE-} && -f /etc/sisip/tls/fullchain.pem ]]; then
            info "   Sertifikat lama ada di /etc/sisip/tls/. Kosongkan (ketik '-') untuk memakainya."
        fi
        tanya SISIP_CERT_FILE "Path file sertifikat (mis. /root/sisip.crt)" "-"
        if [[ $SISIP_CERT_FILE != '-' ]]; then
            tanya SISIP_CHAIN_FILE "Path file intermediate/chain (ketik '-' kalau sudah satu file dengan sertifikat)" "-"
            tanya SISIP_KEY_FILE "Path file private key (mis. /root/sisip.key)" ""
        fi
    fi

    # 3. Admin
    info ""
    info "3) Akun admin Sisip (hanya dipakai kalau database masih kosong)"
    tanya SISIP_ADMIN_NIP "NIP admin" "${o_nip:-235314122}"
    SISIP_ADMIN_NIP=$(norm_nip "$SISIP_ADMIN_NIP")
    if [[ -z ${SISIP_ADMIN_PASSWORD-} ]]; then
        if [[ -n $o_pw && $o_pw != change-me* ]]; then
            tanya_rahasia SISIP_ADMIN_PASSWORD "Password admin" "$o_pw"
        else
            tanya_rahasia SISIP_ADMIN_PASSWORD "Password admin (Enter = buatkan otomatis)" ""
            if [[ -z $SISIP_ADMIN_PASSWORD ]]; then
                SISIP_ADMIN_PASSWORD="Sisip-$(acak_hex 6)"
                PASSWORD_DIBUAT=1
            fi
        fi
    fi
    [[ ${#SISIP_ADMIN_PASSWORD} -ge 8 ]] || mati "Password admin minimal 8 karakter."
    [[ $SISIP_ADMIN_PASSWORD != *"'"* && $SISIP_ADMIN_PASSWORD != *$'\n'* ]] || mati "Password admin tidak boleh berisi tanda kutip tunggal (')."

    # 4. Secret SSO
    info ""
    info "4) Secret SSO yang disepakati dengan tim SIA (64 karakter hex). Tidak tampil saat diketik."
    tanya_rahasia SISIP_SIA_SSO_SECRET "Secret SSO" "$o_sso"
    [[ -n $SISIP_SIA_SSO_SECRET ]] || mati "Secret SSO wajib diisi (untuk mematikan SSO, kosongkan SISIP_SIA_SSO_SECRET di .env setelah instalasi)."
    [[ $SISIP_SIA_SSO_SECRET != *"'"* && $SISIP_SIA_SSO_SECRET != *[[:space:]]* ]] || mati "Secret SSO tidak boleh berisi spasi atau tanda kutip."
    if [[ ! $SISIP_SIA_SSO_SECRET =~ ^[0-9a-f]{64}$ ]]; then
        warn "Secret SSO bukan 64 karakter hex huruf kecil. Pastikan nilainya PERSIS sama dengan di SIA."
    fi

    # 5. Akun demo
    if [[ -z ${SISIP_DEMO-} ]]; then
        info ""
        info "5) Akun demo per role (NIP 900000000000000001-4) untuk uji coba SSO."
        info "   Matikan sebelum go-live dengan: sudo sisip-demo-off"
        local d=y
        [[ $o_demo == 0 ]] && d=n
        if ya_tidak "Buat akun demo?" "$d"; then SISIP_DEMO=1; else SISIP_DEMO=0; fi
    fi

    # 6. Jaringan
    info ""
    info "6) Jaringan (Enter saja kalau tidak tahu / tidak ada)"
    tanya SISIP_PROXY "Proxy internet kampus, mis. http://proxy.kampus.ac.id:3128 (ketik '-' bila tidak ada)" "${o_proxy:--}"
    [[ $SISIP_PROXY == '-' ]] && SISIP_PROXY=''
    tanya SISIP_NTP "Server NTP kampus, mis. ntp.kampus.ac.id (ketik '-' bila tidak ada)" "${o_ntp:--}"
    [[ $SISIP_NTP == '-' ]] && SISIP_NTP=''

    # Turunan
    SERVER_IP=$(ip_server)
    ADDR=${SISIP_DOMAIN:-$SERVER_IP}
    [[ -n $ADDR ]] || mati "IP server tidak terdeteksi. Isi domain secara manual."
    PORT=${o_port:-}
    SECRET_KEY=${o_key:-}
    [[ -n $SECRET_KEY && $SECRET_KEY != change-me* && $SECRET_KEY != dev-insecure* ]] || SECRET_KEY=$(acak_hex 48)

    langkah "Ringkasan"
    info "Alamat        : $ADDR"
    info "HTTPS         : $SISIP_TLS"
    info "Admin NIP     : $SISIP_ADMIN_NIP"
    info "Akun demo     : $([[ $SISIP_DEMO == 1 ]] && echo ya || echo tidak)"
    info "Proxy         : ${SISIP_PROXY:-(tidak ada)}"
    info "NTP kampus    : ${SISIP_NTP:-(bawaan OS)}"
    info "Folder aplikasi: $APP_DIR"
    if [[ -z ${SISIP_YES-} ]]; then
        ya_tidak "Lanjutkan instalasi?" y || mati "Dibatalkan."
    fi
}

# ---------------------------------------------------------------------------
# Langkah instalasi
# ---------------------------------------------------------------------------
cek_awal() {
    butuh_root
    [[ -f $APP_DIR/docker-compose.yml && -d $APP_DIR/backend && -d $APP_DIR/frontend ]] \
        || mati "Folder aplikasi tidak lengkap: $APP_DIR (docker-compose.yml/backend/frontend tidak ada)."
    # shellcheck source=/dev/null
    . /etc/os-release
    OS_ID=$ID
    OS_CODENAME=${VERSION_CODENAME-}
    if [[ $OS_ID != ubuntu && $OS_ID != debian ]]; then
        if [[ ${ID_LIKE-} == *ubuntu* ]]; then OS_ID=ubuntu; OS_CODENAME=${UBUNTU_CODENAME-}
        elif [[ ${ID_LIKE-} == *debian* ]]; then OS_ID=debian
        else mati "OS $PRETTY_NAME belum didukung skrip ini. Gunakan Ubuntu 22.04/24.04 atau Debian 12."
        fi
    fi
    [[ $(uname -m) == x86_64 || $(uname -m) == aarch64 ]] || mati "Arsitektur $(uname -m) tidak didukung."
}

siapkan_proxy() {
    [[ -n $SISIP_PROXY ]] || { rm -f /etc/apt/apt.conf.d/95sisip-proxy; return 0; }
    export http_proxy=$SISIP_PROXY https_proxy=$SISIP_PROXY HTTP_PROXY=$SISIP_PROXY HTTPS_PROXY=$SISIP_PROXY
    export no_proxy=localhost,127.0.0.1,::1 NO_PROXY=localhost,127.0.0.1,::1
    cat > /etc/apt/apt.conf.d/95sisip-proxy <<EOF
Acquire::http::Proxy "$SISIP_PROXY";
Acquire::https::Proxy "$SISIP_PROXY";
EOF
    ok "Proxy apt/curl: $SISIP_PROXY"
}

paket_sistem() {
    langkah "Paket sistem"
    apt_get update
    apt_get upgrade
    apt_get install ca-certificates curl gnupg git openssl ufw chrony cron iproute2 tzdata
    ok "Paket dasar terpasang"

    local mem_kb disk_g
    mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
    disk_g=$(df -BG --output=avail / | tail -n1 | tr -dc '0-9')
    info "RAM: $((mem_kb / 1024)) MB, disk kosong: ${disk_g} GB, CPU: $(nproc) core"
    (( mem_kb >= 3500000 )) || warn "RAM di bawah 4 GB; training model bisa sangat lambat atau gagal."
    (( disk_g >= 15 )) || warn "Disk kosong di bawah 15 GB; build image bisa gagal."
}

atur_jam() {
    langkah "Zona waktu & sinkronisasi jam (wajib untuk SSO: link berlaku 120 detik)"
    timedatectl set-timezone Asia/Jakarta 2>/dev/null || ln -sf /usr/share/zoneinfo/Asia/Jakarta /etc/localtime
    mkdir -p /etc/chrony/conf.d
    if [[ -n $SISIP_NTP ]]; then
        printf 'server %s iburst prefer\n' "$SISIP_NTP" > /etc/chrony/conf.d/sisip.conf
    else
        rm -f /etc/chrony/conf.d/sisip.conf
    fi
    if ! grep -qE '^\s*confdir\s+/etc/chrony/conf.d' /etc/chrony/chrony.conf 2>/dev/null; then
        echo 'confdir /etc/chrony/conf.d' >> /etc/chrony/chrony.conf
    fi
    systemctl enable chrony >/dev/null 2>&1 || true
    systemctl restart chrony
    chronyc -a makestep >/dev/null 2>&1 || true
    if chronyc waitsync 9 1 >/dev/null 2>&1; then
        ok "Jam tersinkron: $(date '+%F %T %Z')"
    else
        warn "Jam BELUM tersinkron. Kemungkinan port NTP (UDP 123) diblokir."
        warn "Minta alamat server NTP ke Tim IT, lalu jalankan ulang skrip ini dan isi di pertanyaan NTP."
    fi
}

atur_swap() {
    langkah "Swap"
    local mem_kb
    mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
    if swapon --noheadings --show | grep -q .; then
        ok "Swap sudah ada: $(swapon --noheadings --show=SIZE | paste -sd+ -)"
    elif (( mem_kb >= 7800000 )); then
        ok "RAM ≥ 8 GB, swap tidak dibuat"
    else
        if [[ ! -f /swapfile ]]; then
            fallocate -l 4G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=4096 status=none
            chmod 600 /swapfile
            mkswap /swapfile >/dev/null
        fi
        swapon /swapfile
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        ok "Swap 4 GB dibuat di /swapfile"
    fi
}

atur_firewall() {
    langkah "Firewall (ufw)"
    local ports p
    ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -u) || true
    for p in 22 $ports; do ufw allow "$p/tcp" >/dev/null; done
    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
    ufw --force enable >/dev/null
    ok "Port terbuka: SSH ($(echo 22 $ports | tr ' ' '\n' | sort -u | paste -sd, -)), 80, 443"
    info "Port aplikasi 8090 hanya untuk lokal (127.0.0.1), tidak dibuka ke luar."
}

pasang_docker() {
    langkah "Docker"
    if docker compose version >/dev/null 2>&1; then
        ok "Docker sudah ada: $(docker --version | cut -d, -f1), $(docker compose version --short)"
    else
        local p
        for p in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
            apt-get remove -y -q "$p" >/dev/null 2>&1 || true
        done
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL "https://download.docker.com/linux/$OS_ID/gpg" -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$OS_ID $OS_CODENAME stable" \
            > /etc/apt/sources.list.d/docker.list
        apt_get update
        apt_get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        ok "Docker terpasang: $(docker --version | cut -d, -f1)"
    fi

    local restart=0
    if [[ ! -f /etc/docker/daemon.json ]]; then
        mkdir -p /etc/docker
        cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "20m", "max-file": "5" }
}
EOF
        restart=1
        ok "Ukuran log container dibatasi (5 × 20 MB)"
    fi

    local dropin=/etc/systemd/system/docker.service.d/sisip-proxy.conf
    if [[ -n $SISIP_PROXY ]]; then
        mkdir -p "$(dirname "$dropin")" /root/.docker
        cat > "$dropin" <<EOF
[Service]
Environment="HTTP_PROXY=$SISIP_PROXY"
Environment="HTTPS_PROXY=$SISIP_PROXY"
Environment="NO_PROXY=localhost,127.0.0.1,::1"
EOF
        # Proxy untuk pip/npm di dalam proses build image
        cat > /root/.docker/config.json <<EOF
{
  "proxies": {
    "default": {
      "httpProxy": "$SISIP_PROXY",
      "httpsProxy": "$SISIP_PROXY",
      "noProxy": "localhost,127.0.0.1,::1"
    }
  }
}
EOF
        restart=1
        ok "Proxy Docker: $SISIP_PROXY"
    elif [[ -f $dropin ]]; then
        rm -f "$dropin"
        restart=1
    fi

    systemctl daemon-reload
    systemctl enable docker >/dev/null 2>&1
    if (( restart )); then systemctl restart docker; else systemctl start docker; fi
    docker info >/dev/null || mati "Docker tidak berjalan. Cek: systemctl status docker"
}

pilih_port() {
    if [[ -n $PORT ]]; then return 0; fi
    local p
    for p in $(seq 8090 8099); do
        if ! ss -ltnH "sport = :$p" | grep -q .; then PORT=$p; return 0; fi
    done
    mati "Port 8090–8099 terpakai semua."
}

tulis_conf() {
    if [[ $SISIP_TLS == http ]]; then BASE_URL="http://$ADDR"; else BASE_URL="https://$ADDR"; fi
    mkdir -p /etc/sisip
    chmod 755 /etc/sisip
    {
        echo "# Dibuat oleh deploy/install.sh — jalankan ulang skrip itu untuk mengubah."
        printf 'APP_DIR=%q\n'  "$APP_DIR"
        printf 'DOMAIN=%q\n'   "$SISIP_DOMAIN"
        printf 'ADDR=%q\n'     "$ADDR"
        printf 'BASE_URL=%q\n' "$BASE_URL"
        printf 'TLS=%q\n'      "$SISIP_TLS"
        printf 'LE_EMAIL=%q\n' "${SISIP_LE_EMAIL-}"
        printf 'PORT=%q\n'     "$PORT"
        printf 'PROXY=%q\n'    "$SISIP_PROXY"
        printf 'NTP=%q\n'      "$SISIP_NTP"
    } > "$SISIP_CONF"
    chmod 644 "$SISIP_CONF"
}

# --- Nginx -----------------------------------------------------------------
NGX_SITE=/etc/nginx/conf.d/sisip.conf
NGX_SNIP=/etc/nginx/snippets/sisip-proxy.conf

ngx_listen() { # port [ssl]
    local extra=${2:+ $2}
    printf '    listen %s%s default_server;\n' "$1" "$extra"
    [[ -f /proc/net/if_inet6 ]] && printf '    listen [::]:%s%s default_server;\n' "$1" "$extra"
    return 0
}

ngx_lokasi() {
    cat <<EOF
    client_max_body_size 55m;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;

    # Link SSO dari SIA membawa sig di query string: jangan dicatat di log.
    location = /sso/sia {
        access_log off;
        proxy_pass http://127.0.0.1:$PORT;
        include $NGX_SNIP;
    }

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        include $NGX_SNIP;
    }
EOF
}

ngx_acme() {
    cat <<'EOF'
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
        default_type text/plain;
    }
EOF
}

tulis_nginx_http() {
    local sn=${SISIP_DOMAIN:-_}
    {
        echo "# Sisip Program — dibuat oleh deploy/install.sh (jangan diedit manual; jalankan ulang skrip)"
        echo "server {"
        ngx_listen 80
        echo "    server_name $sn;"
        echo
        ngx_acme
        echo
        ngx_lokasi
        echo "}"
    } > "$NGX_SITE"
}

tulis_nginx_https() { # cert key
    {
        echo "# Sisip Program — dibuat oleh deploy/install.sh (jangan diedit manual; jalankan ulang skrip)"
        echo "server {"
        ngx_listen 80
        echo "    server_name $SISIP_DOMAIN;"
        echo
        ngx_acme
        echo
        echo "    location / {"
        echo "        return 301 https://\$host\$request_uri;"
        echo "    }"
        echo "}"
        echo
        echo "server {"
        ngx_listen 443 ssl
        echo "    server_name $SISIP_DOMAIN;"
        echo
        echo "    ssl_certificate     $1;"
        echo "    ssl_certificate_key $2;"
        echo "    ssl_protocols TLSv1.2 TLSv1.3;"
        echo "    ssl_session_cache shared:SisipSSL:10m;"
        echo "    ssl_session_timeout 1d;"
        echo
        echo "    add_header Strict-Transport-Security \"max-age=31536000\" always;"
        ngx_lokasi
        echo "}"
    } > "$NGX_SITE"
}

muat_ulang_nginx() {
    nginx -t 2>&1 | sed 's/^/    /' || mati "Konfigurasi Nginx tidak valid (lihat pesan di atas)."
    systemctl reload nginx 2>/dev/null || systemctl restart nginx
}

pasang_nginx() {
    langkah "Nginx"
    local pemakai
    pemakai=$(ss -ltnpH '( sport = :80 or sport = :443 )' 2>/dev/null | grep -v nginx || true)
    if [[ -n $pemakai ]]; then
        echo "$pemakai" | sed 's/^/    /'
        mati "Port 80/443 sudah dipakai program lain (lihat di atas). Hentikan dulu, mis: sudo systemctl disable --now apache2"
    fi
    apt_get install nginx
    mkdir -p /etc/nginx/snippets /var/www/certbot
    rm -f /etc/nginx/sites-enabled/default
    cat > "$NGX_SNIP" <<'EOF'
# Dipakai oleh /etc/nginx/conf.d/sisip.conf
proxy_http_version 1.1;
proxy_set_header Host              $host;
proxy_set_header X-Real-IP         $remote_addr;
proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;

# Training model dan prediksi batch bisa berjalan beberapa menit
proxy_connect_timeout 60s;
proxy_send_timeout    1800s;
proxy_read_timeout    1800s;
EOF
    systemctl enable nginx >/dev/null 2>&1
    systemctl start nginx
    tulis_nginx_http
    muat_ulang_nginx
    ok "Nginx aktif (HTTP)"

    case $SISIP_TLS in
        le)     pasang_letsencrypt ;;
        kampus) pasang_sertifikat_kampus ;;
        http)   ok "Mode HTTP saja" ;;
    esac
}

pasang_letsencrypt() {
    langkah "Sertifikat Let's Encrypt untuk $SISIP_DOMAIN"
    apt_get install certbot
    local live=/etc/letsencrypt/live/$SISIP_DOMAIN
    local email_opt=(--register-unsafely-without-email)
    [[ -n ${SISIP_LE_EMAIL-} ]] && email_opt=(-m "$SISIP_LE_EMAIL")
    if certbot certonly --webroot -w /var/www/certbot -d "$SISIP_DOMAIN" \
            --non-interactive --agree-tos --keep-until-expiring "${email_opt[@]}"; then
        mkdir -p /etc/letsencrypt/renewal-hooks/deploy
        printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/sisip-reload-nginx.sh
        chmod 755 /etc/letsencrypt/renewal-hooks/deploy/sisip-reload-nginx.sh
        tulis_nginx_https "$live/fullchain.pem" "$live/privkey.pem"
        muat_ulang_nginx
        ok "HTTPS aktif; perpanjangan otomatis lewat certbot.timer"
    else
        warn "Let's Encrypt GAGAL. Penyebab umum:"
        warn "  - DNS $SISIP_DOMAIN belum mengarah ke IP publik server ini"
        warn "  - Port 80 dari internet ke server ini diblokir firewall kampus"
        warn "  - Domain hanya bisa diakses dari jaringan internal (pakai pilihan 2: sertifikat kampus)"
        warn "Instalasi dilanjutkan dengan HTTP. Setelah masalahnya beres, jalankan ulang skrip ini."
        SISIP_TLS=http
    fi
}

pasang_sertifikat_kampus() {
    langkah "Sertifikat dari kampus"
    local dir=/etc/sisip/tls
    mkdir -p "$dir"
    chmod 700 "$dir"
    if [[ ${SISIP_CERT_FILE:--} != '-' ]]; then
        [[ -f $SISIP_CERT_FILE ]] || mati "File sertifikat tidak ditemukan: $SISIP_CERT_FILE"
        [[ -f $SISIP_KEY_FILE ]]  || mati "File private key tidak ditemukan: $SISIP_KEY_FILE"
        openssl x509 -in "$SISIP_CERT_FILE" -noout 2>/dev/null || mati "$SISIP_CERT_FILE bukan sertifikat PEM. Kalau formatnya .pfx/.p12/.der, minta versi PEM ke Tim IT."
        openssl pkey -in "$SISIP_KEY_FILE" -noout 2>/dev/null || mati "$SISIP_KEY_FILE bukan private key PEM (atau terkunci password)."
        local tmp
        tmp=$(mktemp)
        cat "$SISIP_CERT_FILE" > "$tmp"
        if [[ ${SISIP_CHAIN_FILE:--} != '-' ]]; then
            [[ -f $SISIP_CHAIN_FILE ]] || mati "File chain tidak ditemukan: $SISIP_CHAIN_FILE"
            echo >> "$tmp"
            cat "$SISIP_CHAIN_FILE" >> "$tmp"
        fi
        install -m 644 "$tmp" "$dir/fullchain.pem"
        install -m 600 "$SISIP_KEY_FILE" "$dir/privkey.pem"
        rm -f "$tmp"
    fi
    [[ -f $dir/fullchain.pem && -f $dir/privkey.pem ]] || mati "Sertifikat belum ada di $dir. Jalankan ulang dan isi path file sertifikat."

    if [[ $(openssl x509 -in "$dir/fullchain.pem" -noout -pubkey | openssl sha256) != \
          $(openssl pkey -in "$dir/privkey.pem" -pubout | openssl sha256) ]]; then
        mati "Sertifikat dan private key TIDAK berpasangan. Minta file yang benar ke Tim IT."
    fi
    if ! openssl x509 -in "$dir/fullchain.pem" -noout -checkhost "$SISIP_DOMAIN" 2>/dev/null | grep -q 'does match'; then
        warn "Sertifikat tidak mencakup nama $SISIP_DOMAIN; browser akan memberi peringatan."
    fi
    if ! openssl x509 -in "$dir/fullchain.pem" -noout -checkend 0 >/dev/null; then
        warn "Sertifikat SUDAH KEDALUWARSA."
    fi
    info "Berlaku sampai: $(openssl x509 -in "$dir/fullchain.pem" -noout -enddate | cut -d= -f2)"
    tulis_nginx_https "$dir/fullchain.pem" "$dir/privkey.pem"
    muat_ulang_nginx
    ok "HTTPS aktif dengan sertifikat kampus"
}

# --- Aplikasi --------------------------------------------------------------
tulis_env() {
    langkah "Konfigurasi aplikasi (.env)"
    umask 077
    cat > "$ENV_FILE" <<EOF
# Dibuat oleh deploy/install.sh pada $(date '+%F %T'). Simpan rahasia; jangan di-commit.
# Untuk mengubah: jalankan ulang install.sh, atau edit lalu: sudo sisip-restart

# Container hanya bisa diakses dari server ini; Nginx host yang melayani dari luar.
SISIP_HTTP_PORT='127.0.0.1:$PORT'

# Akun admin utama, dibuat hanya saat database masih kosong.
SISIP_ADMIN_NIP='$SISIP_ADMIN_NIP'
SISIP_ADMIN_PASSWORD='$SISIP_ADMIN_PASSWORD'

# Kunci penandatangan token login (acak, khusus server ini).
SISIP_SECRET_KEY='$SECRET_KEY'
SISIP_TOKEN_MAX_AGE='43200'

SISIP_CORS_ORIGINS='$BASE_URL'

# 1 = akun demo NIP 900000000000000001-4. Matikan: sudo sisip-demo-off
SISIP_SEED_DEMO_USERS='$SISIP_DEMO'

# Secret bersama dengan SIA. Kosong = SSO mati.
SISIP_SIA_SSO_SECRET='$SISIP_SIA_SSO_SECRET'
EOF
    umask 022
    chmod 600 "$ENV_FILE"
    # Kalau Jenkins sudah dipasang (deploy/install-jenkins.sh), dialah yang menjalankan docker compose.
    if id jenkins >/dev/null 2>&1; then
        chown -R jenkins:jenkins "$APP_DIR"
        ok "$ENV_FILE ditulis (hanya bisa dibaca root dan user jenkins)"
    else
        ok "$ENV_FILE ditulis (hanya bisa dibaca root)"
    fi
}

jalankan_aplikasi() {
    langkah "Build & jalankan aplikasi (pertama kali bisa 5–20 menit)"
    if docker volume inspect "$SISIP_VOLUME" >/dev/null 2>&1; then
        DB_SUDAH_ADA=1
        info "Volume data lama ditemukan: database dan model tetap dipakai."
    fi
    dc build
    dc up -d --remove-orphans
    info "Menunggu aplikasi siap..."
    if tunggu_sehat 300; then
        ok "Aplikasi sehat: http://127.0.0.1:$PORT/api/health"
    else
        dc ps
        dc logs --tail=80
        mati "Aplikasi tidak sehat dalam 5 menit (lihat log di atas)."
    fi
}

pasang_perintah() {
    langkah "Perintah bantu sisip-* dan backup harian"
    install -d -m 755 /usr/local/lib/sisip
    install -m 644 "$APP_DIR/deploy/lib/common.sh" /usr/local/lib/sisip/common.sh
    local f
    for f in "$APP_DIR"/deploy/bin/sisip-*; do
        install -m 755 "$f" "/usr/local/bin/$(basename "$f")"
    done
    install -d -m 700 "$SISIP_BACKUP_DIR"
    cat > /etc/cron.d/sisip <<'EOF'
# Backup harian Sisip (database, model, berkas unggahan) pukul 01:30
30 1 * * * root /usr/local/bin/sisip-backup >> /var/log/sisip-backup.log 2>&1
EOF
    chmod 644 /etc/cron.d/sisip
    systemctl enable --now cron >/dev/null 2>&1 || true
    ok "Terpasang: $(cd /usr/local/bin && ls sisip-* | paste -sd' ' -)"
    ok "Backup harian 01:30 ke $SISIP_BACKUP_DIR (disimpan 14 hari)"
}

verifikasi() {
    langkah "Verifikasi"
    local h kode
    h=$(curl_lokal -fsS "$BASE_URL/api/health" 2>/dev/null || true)
    [[ $h == *'"ok"'* ]] && ok "$BASE_URL/api/health lewat Nginx: ok" || warn "Health lewat Nginx gagal: $h"
    kode=$(curl_lokal -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' "$BASE_URL/api/sso/sia" || true)
    [[ $kode == 400 ]] && ok "Endpoint SSO aktif" || warn "Endpoint SSO membalas $kode (harusnya 400)"
    kode=$(curl_lokal -s -o /dev/null -w '%{http_code}' "$BASE_URL/" || true)
    [[ $kode == 200 ]] && ok "Halaman utama: 200" || warn "Halaman utama membalas $kode"
    echo
    /usr/local/bin/sisip-sso-test || warn "Ada uji SSO yang gagal (lihat di atas)."
}

ringkasan() {
    local f=/etc/sisip/ringkasan.txt
    {
        echo "================================================================"
        echo " SISIP PROGRAM TERPASANG"
        echo "================================================================"
        echo " Alamat aplikasi   : $BASE_URL"
        echo " Link SSO untuk SIA: $BASE_URL/sso/sia?id=<NIP>&ts=<ts>&nonce=<nonce>&sig=<sig>"
        echo
        if [[ -n ${DB_SUDAH_ADA-} ]]; then
            echo " Login admin       : pakai akun admin yang SUDAH ADA di database lama"
        else
            echo " Login admin       : NIP $SISIP_ADMIN_NIP"
            if [[ -n ${PASSWORD_DIBUAT-} ]]; then
                echo "                     password $SISIP_ADMIN_PASSWORD   <-- CATAT, lalu ganti setelah login"
            else
                echo "                     password sesuai yang Anda isi"
            fi
        fi
        [[ $SISIP_DEMO == 1 ]] && echo " Akun demo         : AKTIF (matikan sebelum go-live: sudo sisip-demo-off)"
        [[ $SISIP_TLS == http ]] && echo " PERINGATAN        : masih HTTP. Jalankan ulang install.sh setelah domain/sertifikat siap."
        echo
        echo " Perintah:"
        echo "   sudo sisip-status                  cek kondisi server & aplikasi"
        echo "   sudo sisip-sso-test                uji otomatis SSO"
        echo "   sudo sisip-sso-link <NIP>          buat link SSO untuk dicoba di browser"
        echo "   sudo sisip-sso-audit [-f]          lihat log percobaan SSO (-f = pantau terus)"
        echo "   sudo sisip-backup                  backup sekarang"
        echo "   sudo sisip-update <bundle.tar.gz>  update aplikasi"
        echo "   sudo sisip-logs                    log aplikasi"
        echo
        echo " Ringkasan ini tersimpan di $f"
        echo "================================================================"
    } | tee "$f"
    chmod 600 "$f"
}

main() {
    cek_awal
    touch "$LOG"; chmod 600 "$LOG"
    tanya_semua
    exec > >(tee -a "$LOG") 2>&1
    echo "---- $(date '+%F %T') mulai instalasi ----" >> "$LOG"
    siapkan_proxy
    paket_sistem
    atur_jam
    atur_swap
    atur_firewall
    pasang_docker
    pilih_port
    pasang_nginx      # bisa mengubah SISIP_TLS ke http kalau Let's Encrypt gagal
    tulis_conf
    tulis_env
    pasang_perintah
    jalankan_aplikasi
    verifikasi
    ringkasan
}

main "$@"
