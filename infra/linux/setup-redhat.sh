#!/bin/bash
# SWDV 460 - RedHat instance setup. Run as root (EC2 user data runs it on first boot).
#
#   * installs gcc / g++ / make / git / libxml2-devel       (GCC Part 1)
#   * builds and runs the xmlbooks app as ec2-user          (GCC Parts 2-3)
#   * installs Jenkins LTS with the git, github and credentials-binding plugins,
#     an admin user, Nexus credentials + NEXUS_URL, and both jobs  (Jenkins, Nexus 2-3)
#
# Required environment variables:
#   GITHUB_OWNER GITHUB_REPO GITHUB_BRANCH JENKINS_ADMIN_PASSWORD
#   NEXUS_URL NEXUS_ADMIN_PASSWORD STUDENT_NAME
# Optional: INSTRUCTOR_NAME
#
# Log: /var/log/swdv460-setup.log     Proof files: /home/ec2-user/proof/
set -euo pipefail

: "${GITHUB_OWNER:?}" "${GITHUB_REPO:?}" "${GITHUB_BRANCH:?}"
: "${JENKINS_ADMIN_PASSWORD:?}" "${NEXUS_URL:?}" "${NEXUS_ADMIN_PASSWORD:?}" "${STUDENT_NAME:?}"
INSTRUCTOR_NAME="${INSTRUCTOR_NAME:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
REPO_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}.git"
PROJECT_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}/"
JENKINS_HOME=/var/lib/jenkins
STUDENT_UPPER="$(echo "$STUDENT_NAME" | tr '[:lower:]' '[:upper:]')"
MANUAL_JOB="SWDV 460 Manual - ${STUDENT_UPPER}"
AUTO_JOB="SWDV 460 Automated - ${STUDENT_UPPER}"

log() { echo "==== [swdv460] $*"; }

# ------------------------------------------------------------------ 1. packages
log "Installing gcc, g++, make, git, libxml2-devel, Java 21"
dnf install -y gcc gcc-c++ make git libxml2-devel fontconfig java-21-openjdk wget

# ------------------------------------------------------------------ 2. swap (1 GB instances)
mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
if [ "$mem_kb" -lt 3000000 ] && [ ! -f /swapfile ]; then
  log "Adding a 2 GB swap file (low-memory instance)"
  dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap defaults 0 0' >> /etc/fstab
fi

# ------------------------------------------------------------------ 3. GCC proof + app build
log "Recording gcc proof and building the app as ec2-user"
PROOF=/home/ec2-user/proof
mkdir -p "$PROOF"
{
  echo "Host: $(hostname)   Date: $(date)"
  cat /etc/redhat-release
  echo; echo '$ which gcc g++'; which gcc g++
  echo; echo '$ gcc --version'; gcc --version
} > "$PROOF/gcc-linux.txt"

APP_DIR=/home/ec2-user/${GITHUB_REPO}
rm -rf "$APP_DIR"
cp -r "$REPO_DIR" "$APP_DIR"
chown -R ec2-user:ec2-user "$APP_DIR" "$PROOF"
sudo -u ec2-user bash -c "cd '$APP_DIR' && make clean && make && ./build/xmlbooks data/catalog.xml" 2>&1 \
  | sudo -u ec2-user tee "$PROOF/xmlbooks-linux.txt" || log "WARNING: app build failed, see $PROOF/xmlbooks-linux.txt"
install -m 755 -o ec2-user -g ec2-user "$REPO_DIR/scripts/verify-gcc-linux.sh" /home/ec2-user/verify-gcc.sh

# ------------------------------------------------------------------ 4. Jenkins
log "Installing Jenkins LTS"
wget -q -O /etc/yum.repos.d/jenkins.repo https://pkg.jenkins.io/rpm-stable/jenkins.repo
dnf install -y jenkins

log "Installing Jenkins plugins"
PM_URL=$(curl -fsSL https://api.github.com/repos/jenkinsci/plugin-installation-manager-tool/releases/latest \
         | grep -o '"browser_download_url": *"[^"]*\.jar"' | head -1 | sed 's/.*"\(https[^"]*\)"/\1/')
curl -fsSL -o /opt/jenkins-plugin-manager.jar "$PM_URL"
mkdir -p "$JENKINS_HOME/plugins"
java -jar /opt/jenkins-plugin-manager.jar \
  --war /usr/share/java/jenkins.war \
  --plugin-download-directory "$JENKINS_HOME/plugins" \
  --plugins git github credentials-binding plain-credentials ws-cleanup

log "Writing Jenkins configuration"
TOKEN=$(curl -fsS -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')
PUBLIC_IP=$(curl -fsS -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)

mkdir -p /etc/systemd/system/jenkins.service.d
cat > /etc/systemd/system/jenkins.service.d/override.conf <<'EOF'
[Service]
Environment="JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false -Xmx512m"
TimeoutStartSec=900
EOF

# Values the init script reads (kept readable by the jenkins user only)
cat > "$JENKINS_HOME/swdv460.properties" <<EOF
jenkins.admin.password=${JENKINS_ADMIN_PASSWORD}
jenkins.url=http://${PUBLIC_IP}:8080/
nexus.url=${NEXUS_URL}
nexus.user=admin
nexus.password=${NEXUS_ADMIN_PASSWORD}
job.manual.name=${MANUAL_JOB}
job.automated.name=${AUTO_JOB}
EOF
chmod 600 "$JENKINS_HOME/swdv460.properties"

# Job definitions: fill the placeholders in the templates
if [ -n "$INSTRUCTOR_NAME" ]; then INSTRUCTOR_LINE="Instructor: ${INSTRUCTOR_NAME}."; else INSTRUCTOR_LINE=""; fi
mkdir -p "$JENKINS_HOME/swdv460-jobs" "$JENKINS_HOME/init.groovy.d"
for kind in manual automated; do
  sed -e "s|@@REPO_URL@@|${REPO_URL}|g" \
      -e "s|@@PROJECT_URL@@|${PROJECT_URL}|g" \
      -e "s|@@BRANCH@@|${GITHUB_BRANCH}|g" \
      -e "s|@@STUDENT_NAME@@|${STUDENT_NAME}|g" \
      -e "s|@@INSTRUCTOR_LINE@@|${INSTRUCTOR_LINE}|g" \
      "$HERE/jenkins/${kind}-job.xml" > "$JENKINS_HOME/swdv460-jobs/${kind}-job.xml"
done
cp "$HERE/jenkins/swdv460-setup.groovy" "$JENKINS_HOME/init.groovy.d/"
chown -R jenkins:jenkins "$JENKINS_HOME"

if systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-port=8080/tcp && firewall-cmd --reload
fi

log "Starting Jenkins"
systemctl daemon-reload
systemctl enable --now jenkins
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/login || true)
  [ "$code" = "200" ] && break
  sleep 10
done
log "Jenkins answered with HTTP ${code:-none} at http://${PUBLIC_IP}:8080/"
log "Done. Jobs: '${MANUAL_JOB}', '${AUTO_JOB}'"
echo DONE > /var/lib/swdv460-status   # the deploy script watches this file
