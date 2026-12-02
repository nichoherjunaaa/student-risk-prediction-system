#!/usr/bin/env bash
# =============================================================================
#  Memasang Jenkins untuk deploy otomatis Sisip (setelah deploy/install.sh)
#
#  Pakai (di server):  sudo bash /opt/sisip/app/deploy/install-jenkins.sh
#
#  Yang dikerjakan:
#   - Java 21 + Jenkins LTS dari repo resmi pkg.jenkins.io
#   - tanpa setup wizard: akun admin, plugin, dan job "sisip-program" dibuat otomatis
#   - user jenkins boleh memakai Docker dan menulis ke APP_DIR (/opt/sisip/app)
#   - port 8080 dibuka di firewall
#   - job mengecek GitHub branch main setiap 5 menit dan menjalankan Jenkinsfile
#  Aman dijalankan ulang. Password admin Jenkins tersimpan di /etc/sisip/jenkins-admin.txt
# =============================================================================
set -Eeuo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SELF_DIR/lib/common.sh"
trap 'mati "Gagal di baris $LINENO: $BASH_COMMAND  (aman dijalankan ulang)"' ERR

butuh_root
muat_conf

REPO_URL=${SISIP_REPO_URL:-https://github.com/nichoherjunaaa/student-risk-prediction-system.git}
BRANCH=${SISIP_BRANCH:-main}
JOB=sisip-program
JPORT=8080
JHOME=/var/lib/jenkins
CRED_FILE=/etc/sisip/jenkins-admin.txt
JURL="http://${ADDR}:${JPORT}/"
CLI_JAR=/var/lib/jenkins/jenkins-cli.jar

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
apt_get() {
    apt-get -y -q -o DPkg::Lock::Timeout=600 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

tunggu_jenkins() {
    local i
    for ((i = 0; i < 180; i += 3)); do
        # 403 = sudah jalan dan meminta login
        case $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$JPORT/login") in
            200|403) return 0 ;;
        esac
        sleep 3
    done
    journalctl -u jenkins --no-pager -n 60 || true
    mati "Jenkins tidak menyala dalam 3 menit (log di atas)."
}

# CLI harus memakai URL resmi Jenkins: Jenkins menolak koneksi CLI yang asalnya
# (mis. 127.0.0.1) berbeda dengan URL yang dikonfigurasi.
cli() { java -jar "$CLI_JAR" -s "$JURL" -auth "@$CRED_FILE.auth" "$@"; }

# ---------------------------------------------------------------------------
langkah "Java 21, rsync, Jenkins LTS"
apt_get update
apt_get install fontconfig openjdk-21-jre-headless rsync curl git
if [[ ! -f /etc/apt/sources.list.d/jenkins.list ]]; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key -o /etc/apt/keyrings/jenkins-keyring.asc
    echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
        > /etc/apt/sources.list.d/jenkins.list
    apt_get update
fi
apt_get install jenkins
ok "$(java -version 2>&1 | head -n1); Jenkins $(dpkg-query -W -f='${Version}' jenkins)"

# ---------------------------------------------------------------------------
langkah "Akses Docker dan folder aplikasi untuk user jenkins"
usermod -aG docker jenkins
chown -R jenkins:jenkins "$APP_DIR"
chmod 600 "$APP_DIR/.env"
ok "jenkins di grup docker; $APP_DIR (termasuk .env) milik jenkins"

# ---------------------------------------------------------------------------
langkah "Konfigurasi Jenkins (tanpa setup wizard)"
mkdir -p /etc/systemd/system/jenkins.service.d
cat > /etc/systemd/system/jenkins.service.d/sisip.conf <<EOF
[Service]
Environment="JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false"
Environment="JENKINS_PORT=$JPORT"
Environment="TZ=Asia/Jakarta"
EOF

if [[ ! -s $CRED_FILE ]]; then
    umask 077
    printf 'Jenkins %s\nuser: admin\npassword: %s\n' "$JURL" "Jenkins-$(openssl rand -hex 8)" > "$CRED_FILE"
    umask 022
fi
chmod 600 "$CRED_FILE"
JPASS=$(awk '/^password:/ {print $2}' "$CRED_FILE")
printf 'admin:%s' "$JPASS" > "$CRED_FILE.auth"
chmod 600 "$CRED_FILE.auth"

# Skrip init dijalankan Jenkins sekali saat start: membuat/memperbarui admin,
# mewajibkan login, dan mengisi URL Jenkins. Dihapus lagi setelah dipakai.
install -d -o jenkins -g jenkins "$JHOME/init.groovy.d"
cat > "$JHOME/init.groovy.d/sisip-admin.groovy" <<EOF
import jenkins.model.*
import hudson.security.*
def j = Jenkins.get()
def realm = (j.getSecurityRealm() instanceof HudsonPrivateSecurityRealm) ? j.getSecurityRealm() : new HudsonPrivateSecurityRealm(false)
def u = realm.getUser('admin')
if (u == null) { realm.createAccount('admin', '${JPASS}') }
else { u.addProperty(HudsonPrivateSecurityRealm.Details.fromPlainPassword('${JPASS}')); u.save() }
j.setSecurityRealm(realm)
def strat = new FullControlOnceLoggedInAuthorizationStrategy()
strat.setAllowAnonymousRead(false)
j.setAuthorizationStrategy(strat)
def loc = JenkinsLocationConfiguration.get()
loc.setUrl('${JURL}')
loc.save()
j.save()
EOF
chown jenkins:jenkins "$JHOME/init.groovy.d/sisip-admin.groovy"
chmod 600 "$JHOME/init.groovy.d/sisip-admin.groovy"

systemctl daemon-reload
systemctl enable jenkins >/dev/null 2>&1
systemctl restart jenkins
tunggu_jenkins
rm -f "$JHOME/init.groovy.d/sisip-admin.groovy"
ok "Jenkins menyala, admin dibuat, login wajib"

# ---------------------------------------------------------------------------
langkah "Plugin"
curl -fsS -o "$CLI_JAR" "http://127.0.0.1:$JPORT/jnlpJars/jenkins-cli.jar"
PLUGINS=(workflow-aggregator git timestamper pipeline-stage-view)
cli install-plugin "${PLUGINS[@]}" -deploy >/dev/null
systemctl restart jenkins
tunggu_jenkins
for p in "${PLUGINS[@]}"; do
    cli list-plugins "$p" 2>/dev/null | grep -q "^$p " || mati "Plugin $p gagal terpasang."
done
ok "Terpasang: ${PLUGINS[*]}"

# ---------------------------------------------------------------------------
langkah "Job $JOB (GitHub $BRANCH, cek setiap 5 menit)"
cli groovy = <<EOF
import jenkins.model.*
import hudson.plugins.git.*
import hudson.triggers.SCMTrigger
import org.jenkinsci.plugins.workflow.job.WorkflowJob
import org.jenkinsci.plugins.workflow.job.properties.PipelineTriggersJobProperty
import org.jenkinsci.plugins.workflow.cps.CpsScmFlowDefinition
def j = Jenkins.get()
def job = j.getItem('${JOB}') ?: j.createProject(WorkflowJob, '${JOB}')
def scm = new GitSCM(GitSCM.createRepoList('${REPO_URL}', null),
                     [new BranchSpec('*/${BRANCH}')], null, null, [])
def def_ = new CpsScmFlowDefinition(scm, 'Jenkinsfile')
def_.setLightweight(true)
job.setDefinition(def_)
job.setDescription('Deploy otomatis Sisip ke ${APP_DIR} (${BASE_URL}). Dibuat oleh deploy/install-jenkins.sh.')
// Trigger juga dipasang di sini supaya polling jalan sebelum build pertama.
job.removeProperty(PipelineTriggersJobProperty)
job.addProperty(new PipelineTriggersJobProperty([new SCMTrigger('H/5 * * * *')]))
job.save()
println "job ok"
EOF
ok "Job $JOB siap"

# ---------------------------------------------------------------------------
langkah "Firewall"
ufw allow "$JPORT/tcp" >/dev/null
ok "Port $JPORT dibuka"

echo
echo "================================================================"
echo " JENKINS TERPASANG"
echo "================================================================"
echo " Alamat   : $JURL"
echo " Login    : admin / $JPASS"
echo " Job      : $JOB  (cek GitHub $BRANCH setiap 5 menit, deploy ke $APP_DIR)"
echo " Kredensial tersimpan di $CRED_FILE (hanya root)"
echo " Jalankan build pertama: buka job $JOB lalu klik 'Build Now'"
echo "================================================================"
