# Deployment: Server Linux + Docker Compose + Jenkins

Sisip berjalan sebagai dua container Docker di belakang Nginx host. Server
dipasang sekali dengan skrip di folder `deploy/`, lalu setiap perubahan di
branch `main` di-deploy otomatis oleh Jenkins.

```
git push main ──▶ Jenkins (cek GitHub tiap 5 menit) ──▶ salin kode ke /opt/sisip/app
                                                    ──▶ docker compose build & up ──▶ health check

Browser ──▶ Nginx host :80/:443 ──▶ 127.0.0.1:8090 [sisip-frontend] ──/api──▶ [sisip-backend]
                                                     volume sisip_sisip-data: DB + model + berkas
```

| Komponen | Lokasi |
|---|---|
| Kode yang berjalan | `/opt/sisip/app` |
| Rahasia (`.env`) | `/opt/sisip/app/.env`, hanya di server, tidak pernah di git maupun Jenkins |
| Setelan instalasi | `/etc/sisip/sisip.conf` |
| Database, model, berkas unggahan | volume Docker `sisip_sisip-data` |
| Backup harian 01:30 | `/var/backups/sisip` |

## 1. Pasang server (sekali)

OS: Ubuntu 22.04/24.04 atau Debian 12. Dari laptop, di folder repo:

```bash
bash deploy/bundle.sh
scp ~/sisip-bundle.tar.gz user@SERVER:/tmp/
```

Di server:

```bash
sudo mkdir -p /opt/sisip/app
sudo tar -xzf /tmp/sisip-bundle.tar.gz -C /opt/sisip/app
sudo bash /opt/sisip/app/deploy/install.sh
```

Installer menanyakan domain/HTTPS, akun admin, secret SSO SIA, proxy, dan NTP,
lalu memasang Docker, Nginx, aplikasi, perintah bantu `sisip-*`, dan backup
harian, diakhiri uji SSO otomatis. Aman dijalankan ulang untuk mengganti setelan.

## 2. Pasang Jenkins (sekali)

```bash
sudo bash /opt/sisip/app/deploy/install-jenkins.sh
```

Skrip memasang Java 21 dan Jenkins LTS tanpa setup wizard, lalu membuat:

- akun `admin` (password di `/etc/sisip/jenkins-admin.txt`);
- plugin Pipeline, Git, Timestamper, Stage View;
- job `sisip-program` yang menjalankan `Jenkinsfile` dari GitHub `main`;
- akses Docker untuk user `jenkins`, kepemilikan `/opt/sisip/app` untuk `jenkins`;
- port 8080 di firewall.

Buka `http://SERVER:8080`, login, lalu klik **Build Now** sekali pada job
`sisip-program` untuk build pertama.

## 3. Alur deploy

`Jenkinsfile` mengecek `main` setiap 5 menit (server kampus memakai IP
internal, jadi webhook GitHub tidak bisa masuk). Kalau ada commit baru:

1. **Cek server**: `/etc/sisip/sisip.conf` ada, `/opt/sisip/app` dan `.env` bisa diakses.
2. **Salin kode** ke `/opt/sisip/app` dengan `rsync --delete`, kecuali `.env`.
3. **Build** image dan **Deploy** dengan `docker compose up -d`.
4. **Health check** ke `/api/health`; kalau gagal, log container ditampilkan dan build merah.

Rollback: di Jenkins buka build lama yang hijau lalu **Replay**, atau
`git revert <commit> && git push origin main`.

## 4. Operasional

```bash
sudo sisip-status          # kondisi aplikasi, HTTPS, jam, disk, backup
sudo sisip-sso-test        # uji SSO SIA otomatis
sudo sisip-sso-audit -f    # pantau percobaan SSO
sudo sisip-logs            # log aplikasi
sudo sisip-backup          # backup sekarang
sudo sisip-restore         # daftar / restore backup
sudo sisip-demo-off        # matikan akun demo sebelum go-live
```

Mengubah `.env` (mis. secret SSO): jalankan ulang `deploy/install.sh`, atau edit
`/opt/sisip/app/.env` lalu `sudo sisip-restart`.

## 5. Pengembangan lokal

```bash
cd backend && python app.py      # http://localhost:5000
cd frontend && npm run dev       # http://localhost:5173 (proxy /api ke :5000)
```
