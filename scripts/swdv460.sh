#!/usr/bin/env bash
# SWDV 460 - one-command AWS environment for macOS / Linux / Git Bash / WSL.
#
#   ./scripts/swdv460.sh deploy    create or update everything, save keys, write ACCESS-INFO.md
#   ./scripts/swdv460.sh status    check Jenkins / Nexus and rewrite ACCESS-INFO.md
#   ./scripts/swdv460.sh destroy   delete the whole stack (stops all charges)
#
# Needs: AWS CLI v2 configured (aws configure), curl, python3. Settings: swdv460.config
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="$ROOT/swdv460.config"
TEMPLATE="$ROOT/infra/aws/swdv460-stack.yaml"
KEYS_DIR="$ROOT/keys"
ACCESS_FILE="$ROOT/ACCESS-INFO.md"
PW_PATTERN='^[A-Za-z0-9@#*_+=.-]{8,64}$'

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

if [ ! -f "$CONFIG" ]; then
  cp "$ROOT/swdv460.config.example" "$CONFIG"
  die "Created $CONFIG. Fill in INSTRUCTOR_IP (and anything else), save it, then run this again."
fi
# shellcheck disable=SC1090
source "$CONFIG"
: "${AWS_REGION:?}" "${STACK_NAME:?}" "${HOME_IP:?}" "${GITHUB_OWNER:?}" "${GITHUB_REPO:?}" "${GITHUB_BRANCH:?}"
STUDENT_NAME="${STUDENT_NAME:-Jordan Rashid}"
# The Windows deploy.bat resolves "auto" values itself; this simpler script uses safe defaults
[ "${REDHAT_INSTANCE_TYPE:-auto}" = auto ] && REDHAT_INSTANCE_TYPE=t3.micro
[ "${WINDOWS_INSTANCE_TYPE:-auto}" = auto ] && WINDOWS_INSTANCE_TYPE=t3.micro
[ "${AVAILABILITY_ZONE:-auto}" = auto ] && AVAILABILITY_ZONE=""
[ "${ACCEPT_NEXUS_EULA:-}" = true ] || ACCEPT_NEXUS_EULA=false
detected_ip=$(curl -fsS -m 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)
[[ "$detected_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && HOME_IP="$detected_ip"
INSTRUCTOR_NAME="${INSTRUCTOR_NAME:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
STUDENT_UPPER="$(echo "$STUDENT_NAME" | tr '[:lower:]' '[:upper:]')"

aws_() { aws --region "$AWS_REGION" "$@"; }

output() {  # output <OutputKey>
  aws_ cloudformation describe-stacks --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}

ask_password() {  # ask_password <VAR_NAME> <label>
  local var="$1" label="$2" value="${!1:-}" again
  while ! [[ "$value" =~ $PW_PATTERN ]]; do
    [ -n "$value" ] && echo "  Use 8-64 characters: letters, digits and @ # * _ + = . -"
    read -rsp "$label: " value; echo
    read -rsp "Repeat $label: " again; echo
    [ "$value" = "$again" ] || { echo "  They do not match."; value=""; }
  done
  printf -v "$var" '%s' "$value"
}

http_code() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$1" || true; }

# ------------------------------------------------------------------ deploy steps
check_prereqs() {
  command -v aws >/dev/null     || die "Install the AWS CLI v2 (https://aws.amazon.com/cli/), then run 'aws login'."
  command -v curl >/dev/null    || die "curl is required."
  command -v python3 >/dev/null || die "python3 is required (used to read JSON)."
  aws_ sts get-caller-identity --query Account --output text >/dev/null \
    || die "AWS CLI is not signed in. Run 'aws login' (or 'aws configure' with an access key)."
  [[ "${INSTRUCTOR_IP:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Set INSTRUCTOR_IP in swdv460.config."
  local raw="https://raw.githubusercontent.com/${GITHUB_OWNER}/${GITHUB_REPO}/${GITHUB_BRANCH}/infra/windows/setup-windows.ps1"
  [ "$(http_code "$raw")" = "200" ] \
    || die "Cannot read $raw. Push this kit to GitHub (public repo, branch ${GITHUB_BRANCH}) first."
}

find_rhel_ami() {
  aws_ ec2 describe-images --owners 309956199498 \
    --filters "Name=name,Values=RHEL-9.*_HVM-*-x86_64-*-Hourly2-GP3" \
              "Name=architecture,Values=x86_64" "Name=state,Values=available" \
    --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text
}

save_keys() {
  mkdir -p "$KEYS_DIR"
  local kind id file
  for kind in redhat windows; do
    if [ "$kind" = redhat ]; then id=$(output RedHatKeyPairId); else id=$(output WindowsKeyPairId); fi
    file="$KEYS_DIR/${STACK_NAME}-${kind}-key.pem"
    if [ ! -s "$file" ]; then
      aws_ ssm get-parameter --name "/ec2/keypair/$id" --with-decryption \
        --query Parameter.Value --output text > "$file"
      chmod 400 "$file"
      info "Saved key pair: $file"
    fi
  done
}

open_jenkins_to_github() {
  local sg cidr
  sg=$(output SecurityGroupId)
  info "Allowing GitHub webhook servers to reach Jenkins on port 8080"
  for cidr in $(curl -fsSL https://api.github.com/meta \
                | python3 -c 'import json,sys; print("\n".join(c for c in json.load(sys.stdin)["hooks"] if ":" not in c))'); do
    aws_ ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 8080 --cidr "$cidr" \
      >/dev/null 2>&1 && echo "    added $cidr" || echo "    $cidr already allowed"
  done
}

create_webhook() {
  local hook_url api existing
  hook_url=$(output GitHubWebhookUrl)
  api="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/hooks"
  if [ -z "$GITHUB_TOKEN" ]; then
    echo "    No GITHUB_TOKEN set. Add the webhook by hand: GitHub repo > Settings > Webhooks > Add webhook"
    echo "    Payload URL: $hook_url   Content type: application/json   Events: Just the push event"
    return
  fi
  existing=$(curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$api" \
             | HOOK_URL="$hook_url" python3 -c 'import json,os,sys; print(any(h["config"].get("url")==os.environ["HOOK_URL"] for h in json.load(sys.stdin)))')
  if [ "$existing" = "True" ]; then
    info "GitHub webhook already exists: $hook_url"
    return
  fi
  curl -fsSL -X POST -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$api" \
    -d "{\"name\":\"web\",\"active\":true,\"events\":[\"push\"],\"config\":{\"url\":\"$hook_url\",\"content_type\":\"json\",\"insecure_ssl\":\"0\"}}" \
    >/dev/null
  info "Created GitHub push webhook -> $hook_url"
}

windows_password() {
  local id key pw="" i
  id=$(output WindowsInstanceId)
  key="$KEYS_DIR/${STACK_NAME}-windows-key.pem"
  for i in $(seq 1 "${1:-1}"); do
    pw=$(aws_ ec2 get-password-data --instance-id "$id" --priv-launch-key "$key" \
           --query PasswordData --output text 2>/dev/null || true)
    [ -n "$pw" ] && [ "$pw" != "None" ] && break
    pw=""
    [ "$i" -lt "${1:-1}" ] && sleep 30
  done
  echo "${pw:-not ready yet - run: ./scripts/swdv460.sh status}"
}

write_access_info() {
  local rh_ip win_ip win_priv jenkins nexus hook win_pw jstat nstat
  rh_ip=$(output RedHatPublicIp); win_ip=$(output WindowsPublicIp); win_priv=$(output WindowsPrivateIp)
  jenkins=$(output JenkinsUrl); nexus=$(output NexusUrl); hook=$(output GitHubWebhookUrl)
  win_pw=$(windows_password "${1:-1}")
  jstat=$(http_code "${jenkins}login"); nstat=$(http_code "$nexus")
  cat > "$ACCESS_FILE" <<EOF
# SWDV 460 - access information ($(date))

> Contains passwords. Do not commit this file (it is in .gitignore). Share it privately.

| Item | Value |
|---|---|
| AWS region / stack | ${AWS_REGION} / ${STACK_NAME} |
| VPC / public subnet / private subnet | $(output VpcId) / $(output PublicSubnetId) / $(output PrivateSubnetId) |
| Public route table / security group | $(output PublicRouteTableId) / $(output SecurityGroupId) |
| Allowed source IPs | home ${HOME_IP}, instructor ${INSTRUCTOR_IP} |

## RedHat (gcc + Jenkins)
- Public IP: **${rh_ip}**  (instance $(output RedHatInstanceId))
- SSH: \`ssh -i keys/${STACK_NAME}-redhat-key.pem ec2-user@${rh_ip}\`
- gcc proof: run \`./verify-gcc.sh\` after you SSH in (also saved in ~/proof/)

## Windows Server 2016 (Cygwin gcc + Nexus), 60 GB disk
- Public IP: **${win_ip}**   Private IP: ${win_priv}
- RDP: \`mstsc /v:${win_ip}\`   user **Administrator**   password **${win_pw}**
- gcc proof: double-click **Verify gcc (Cygwin)** on the desktop (also C:\\swdv460\\proof\\)

## Jenkins
- URL: **${jenkins}**   user **admin**   password **${JENKINS_ADMIN_PASSWORD}**   (HTTP ${jstat:-none} at last check)
- Jobs: "SWDV 460 Manual - ${STUDENT_UPPER}", "SWDV 460 Automated - ${STUDENT_UPPER}"
- GitHub webhook: ${hook}

## Nexus Repository
- URL: **${nexus}**   user **admin**   password **${NEXUS_ADMIN_PASSWORD}**   (HTTP ${nstat:-none} at last check)
- Build output: ${nexus}#browse/browse:swdv460-raw
- Jenkins reaches Nexus inside the VPC at http://${win_priv}:8081/

## GitHub
- https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}

## Key pairs (saved locally)
- keys/${STACK_NAME}-redhat-key.pem
- keys/${STACK_NAME}-windows-key.pem
EOF
  info "Wrote $ACCESS_FILE"
  echo "    Jenkins: $jenkins (HTTP ${jstat:-none})   Nexus: $nexus (HTTP ${nstat:-none})"
}

wait_for() {  # wait_for <label> <url> <minutes>
  local i
  info "Waiting up to $3 minutes for $1 at $2"
  for i in $(seq 1 $(( $3 * 2 ))); do
    [ "$(http_code "$2")" = "200" ] && { echo "    $1 is up"; return 0; }
    sleep 30
  done
  echo "    $1 is not up yet. Run './scripts/swdv460.sh status' later."
}

cmd_deploy() {
  check_prereqs
  ask_password JENKINS_ADMIN_PASSWORD "Jenkins admin password"
  ask_password NEXUS_ADMIN_PASSWORD "Nexus admin password"
  local ami
  # Reuse the AMI of an existing stack: a newer AMI would replace the RedHat instance (and Jenkins)
  ami=$(aws_ cloudformation describe-stacks --stack-name "$STACK_NAME" \
          --query "Stacks[0].Parameters[?ParameterKey=='RedHatAmiId'].ParameterValue" --output text 2>/dev/null || true)
  if [[ "$ami" != ami-* ]]; then
    info "Looking up the latest RHEL 9 AMI in $AWS_REGION"
    ami=$(find_rhel_ami)
  fi
  [[ "$ami" == ami-* ]] || die "No RHEL 9 AMI found in $AWS_REGION."
  echo "    $ami"

  info "Creating/updating CloudFormation stack $STACK_NAME (about 5 minutes)"
  aws_ cloudformation deploy --stack-name "$STACK_NAME" --template-file "$TEMPLATE" \
    --no-fail-on-empty-changeset --capabilities CAPABILITY_IAM \
    --parameter-overrides \
      "HomeIp=$HOME_IP" "InstructorIp=$INSTRUCTOR_IP" \
      "GitHubOwner=$GITHUB_OWNER" "GitHubRepo=$GITHUB_REPO" "GitHubBranch=$GITHUB_BRANCH" \
      "RedHatAmiId=$ami" "AvailabilityZone=$AVAILABILITY_ZONE" \
      "RedHatInstanceType=${REDHAT_INSTANCE_TYPE:-t3.micro}" "WindowsInstanceType=${WINDOWS_INSTANCE_TYPE:-t3.micro}" \
      "JenkinsAdminPassword=$JENKINS_ADMIN_PASSWORD" "NexusAdminPassword=$NEXUS_ADMIN_PASSWORD" \
      "AcceptNexusEula=$ACCEPT_NEXUS_EULA" "StudentName=$STUDENT_NAME" "InstructorName=$INSTRUCTOR_NAME"

  save_keys
  open_jenkins_to_github
  create_webhook
  wait_for Jenkins "$(output JenkinsUrl)login" 25
  info "Waiting for the Windows Administrator password (up to 15 minutes)"
  write_access_info 30
  echo
  echo "Nexus on Windows can take 15-40 more minutes. Re-run './scripts/swdv460.sh status' to refresh ACCESS-INFO.md."
}

cmd_status() {
  ask_password JENKINS_ADMIN_PASSWORD "Jenkins admin password (for ACCESS-INFO.md)"
  ask_password NEXUS_ADMIN_PASSWORD "Nexus admin password (for ACCESS-INFO.md)"
  write_access_info 1
}

cmd_destroy() {
  read -rp "Delete stack $STACK_NAME and everything in it? Type yes: " ok
  [ "$ok" = "yes" ] || { echo "Cancelled."; exit 0; }
  aws_ cloudformation delete-stack --stack-name "$STACK_NAME"
  info "Deleting... (about 5 minutes)"
  aws_ cloudformation wait stack-delete-complete --stack-name "$STACK_NAME"
  rm -f "$KEYS_DIR/${STACK_NAME}-redhat-key.pem" "$KEYS_DIR/${STACK_NAME}-windows-key.pem"
  info "Stack deleted. Remove the old webhook in GitHub > Settings > Webhooks if you added one."
}

case "${1:-deploy}" in
  deploy)  cmd_deploy ;;
  status)  cmd_status ;;
  destroy) cmd_destroy ;;
  *) echo "Usage: $0 [deploy|status|destroy]"; exit 2 ;;
esac
