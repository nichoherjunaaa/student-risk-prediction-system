// Deploy otomatis Sisip ke server yang dipasang dengan deploy/install.sh.
//
// Kode terbaru dari branch main disalin ke APP_DIR (default /opt/sisip/app,
// dibaca dari /etc/sisip/sisip.conf), lalu image di-build dan container
// dijalankan ulang. Rahasia (.env) hanya ada di server dan tidak pernah
// disentuh pipeline ini; database, model, dan berkas ada di volume Docker.
//
// Prasyarat di server (dipasang oleh deploy/install-jenkins.sh):
//   - user jenkins anggota grup docker
//   - APP_DIR dan .env di dalamnya dimiliki user jenkins
//   - rsync dan curl terpasang
pipeline {
    agent any

    options {
        timeout(time: 40, unit: 'MINUTES')
        disableConcurrentBuilds()
        timestamps()
    }

    triggers {
        // Server kampus memakai IP internal sehingga webhook GitHub tidak bisa
        // masuk; Jenkins mengecek perubahan di main setiap 5 menit.
        pollSCM('H/5 * * * *')
    }

    stages {
        stage('Checkout') {
            steps {
                checkout scm
            }
        }

        stage('Cek server') {
            steps {
                sh '''
                    set -eu
                    test -f /etc/sisip/sisip.conf || { echo "Server belum dipasang dengan deploy/install.sh"; exit 1; }
                    . /etc/sisip/sisip.conf
                    test -w "$APP_DIR" || { echo "$APP_DIR tidak bisa ditulis user $(id -un)"; exit 1; }
                    test -r "$APP_DIR/.env" || { echo "$APP_DIR/.env tidak bisa dibaca user $(id -un)"; exit 1; }
                    docker info >/dev/null
                    echo "Deploy ke $APP_DIR ($BASE_URL)"
                '''
            }
        }

        stage('Salin kode') {
            steps {
                sh '''
                    set -eu
                    . /etc/sisip/sisip.conf
                    # .env (rahasia server) tidak boleh tertimpa atau terhapus.
                    rsync -a --delete --exclude '.git/' --exclude '.env' ./ "$APP_DIR/"
                    {
                        echo "commit $(git rev-parse --short HEAD) ($(git log -1 --format=%cd --date=format:'%F %H:%M'))"
                        echo "deploy Jenkins #${BUILD_NUMBER} $(date '+%F %T')"
                    } > "$APP_DIR/BUNDLE_INFO"
                '''
            }
        }

        stage('Build') {
            steps {
                sh '''
                    set -eu
                    . /etc/sisip/sisip.conf
                    docker compose -f "$APP_DIR/docker-compose.yml" build
                '''
            }
        }

        stage('Deploy') {
            steps {
                sh '''
                    set -eu
                    . /etc/sisip/sisip.conf
                    docker compose -f "$APP_DIR/docker-compose.yml" up -d --remove-orphans
                '''
            }
        }

        stage('Health check') {
            steps {
                sh '''
                    set -eu
                    . /etc/sisip/sisip.conf
                    echo "Menunggu aplikasi sehat..."
                    for i in $(seq 1 60); do
                        if curl -fsS "http://127.0.0.1:$PORT/api/health" | grep -q '"ok"'; then
                            echo "Aplikasi sehat."
                            exit 0
                        fi
                        sleep 5
                    done
                    echo "Aplikasi tidak sehat dalam 5 menit. Log terakhir:"
                    docker compose -f "$APP_DIR/docker-compose.yml" logs --tail=120
                    exit 1
                '''
            }
        }
    }

    post {
        success {
            sh 'docker image prune -f || true'
        }
        failure {
            sh '. /etc/sisip/sisip.conf && docker compose -f "$APP_DIR/docker-compose.yml" ps || true'
        }
    }
}
