#!/usr/bin/env bash
# Dijalankan di LAPTOP (folder repo): membuat paket kode untuk dikirim ke server.
# Pakai: bash deploy/bundle.sh            -> ~/sisip-bundle.tar.gz
#
# Isi paket = file yang di-track git + file baru yang tidak di-ignore (termasuk
# folder deploy/ walau belum di-commit). .env, data Excel, database, model,
# venv, dan node_modules TIDAK ikut (semua di .gitignore).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
OUT=${1:-$HOME/sisip-bundle.tar.gz}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
{
    echo "commit $(git rev-parse --short HEAD) ($(git log -1 --format=%cd --date=format:'%F %H:%M'))"
    echo "dibuat $(date '+%F %T')"
    if [[ -n $(git status --porcelain) ]]; then echo "ada perubahan yang belum di-commit"; fi
} > "$TMP/BUNDLE_INFO"

# Hanya file yang benar-benar ada (file yang dihapus tapi belum di-commit dilewati)
git ls-files -co --exclude-standard -z | while IFS= read -r -d '' f; do
    [[ -f $f ]] && printf '%s\0' "$f"
done > "$TMP/list"

tar -czf "$OUT" --null -T "$TMP/list" -C "$TMP" BUNDLE_INFO
tar -tzf "$OUT" > "$TMP/isi"
for wajib in docker-compose.yml deploy/install.sh backend/Dockerfile frontend/Dockerfile frontend/package-lock.json; do
    grep -qx "$wajib" "$TMP/isi" || { echo "GAGAL: $wajib tidak ada di paket" >&2; exit 1; }
done

echo "Paket siap: $OUT ($(du -h "$OUT" | cut -f1), $(wc -l < "$TMP/isi") file)"
cat "$TMP/BUNDLE_INFO"
