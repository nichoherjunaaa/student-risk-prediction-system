#!/usr/bin/env bash
# Export data Sisip dari server LAMA (database + model + berkas unggahan) ke stdout.
# Dijalankan dari LAPTOP tanpa perlu menyalin skrip ke server lama:
#   ssh root@43.133.144.108 'bash -s' < deploy/export-data-lama.sh > ~/sisip-data-export.tar.gz
# Lalu di server baru: sudo sisip-import-data /tmp/sisip-data-export.tar.gz
set -euo pipefail
{
    docker inspect sisip-backend >/dev/null 2>&1 || { echo "Container sisip-backend tidak ada di server ini." ; exit 1; }
    docker exec sisip-backend sh -c 'rm -rf /tmp/export && mkdir -p /tmp/export'
    docker exec sisip-backend python -c "
import sqlite3
s = sqlite3.connect('/data/sisip_database.db')
d = sqlite3.connect('/tmp/export/sisip_database.db')
s.backup(d)
d.close()"
} >&2
docker exec sisip-backend sh -c 'cd /data && tar -czf - -C /tmp/export sisip_database.db -C /data $(ls -d saved_models files 2>/dev/null)'
docker exec sisip-backend rm -rf /tmp/export >&2
echo "Export selesai." >&2
