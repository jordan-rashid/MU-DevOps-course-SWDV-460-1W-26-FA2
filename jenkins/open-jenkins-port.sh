set -euo pipefail

REGION="us-east-2"                 # region of the lab2 VPC
SG_NAME="lab2-public-sg"           # security group created
WIN_NAME="lab2-windows*"           # Name tag of the Windows instance
INSTRUCTOR_IP="3.139.83.28"
HOME_IP="$(curl -s https://checkip.amazonaws.com)"
PORT=8080
# -----------------------------------------------------------------------------

export AWS_DEFAULT_REGION="$REGION"
[[ "$INSTRUCTOR_IP" == "3.139.83.28" ]] && { echo "Set INSTRUCTOR_IP first."; exit 1; }

SG_ID=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [[ -z "$SG_ID" || "$SG_ID" == "None" ]]; then
  echo "Security group $SG_NAME not found in $REGION. Check REGION and SG_NAME."; exit 1
fi
echo "Security group: $SG_NAME ($SG_ID) in $REGION"

# IPv4 webhook ranges from GitHub (IPv6 is skipped: the lab VPC has no IPv6).
HOOK_CIDRS=$(curl -s https://api.github.com/meta | tr -d ' \n' \
  | sed -E 's/.*"hooks":\[([^]]*)\].*/\1/' | tr ',' '\n' | tr -d '"' | grep -v ':' || true)
if [[ -z "$HOOK_CIDRS" ]]; then
  echo "Could not read api.github.com/meta; using the ranges published in Nov 2026."
  HOOK_CIDRS=$'192.30.252.0/22\n185.199.108.0/22\n140.82.112.0/20\n143.55.64.0/20'
fi

add_rule() {   # add_rule <cidr> <description>
  local cidr=$1 desc=$2 out
  local perm="[{\"IpProtocol\":\"tcp\",\"FromPort\":$PORT,\"ToPort\":$PORT,\"IpRanges\":[{\"CidrIp\":\"$cidr\",\"Description\":\"$desc\"}]}]"
  if out=$(aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
             --ip-permissions "$perm" 2>&1 >/dev/null); then
    printf '  added    %-20s %s\n' "$cidr" "$desc"
  elif grep -q 'InvalidPermission.Duplicate' <<<"$out"; then
    printf '  exists   %-20s %s\n' "$cidr" "$desc"
  else
    echo "$out" >&2; exit 1
  fi
}

echo "Opening TCP $PORT:"
add_rule "$HOME_IP/32"       "Jenkins UI - home"
add_rule "$INSTRUCTOR_IP/32" "Jenkins UI - instructor"
while read -r cidr; do
  if [[ -n "$cidr" ]]; then add_rule "$cidr" "GitHub webhooks"; fi
done <<<"$HOOK_CIDRS"

WIN_IP=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=$WIN_NAME" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].PublicIpAddress' --output text)

echo
echo "================ JENKINS ENDPOINTS (copy into your documentation) ================"
echo "Jenkins web UI     : http://${WIN_IP:-<Windows public IP>}:$PORT/"
echo "GitHub webhook URL : http://${WIN_IP:-<Windows public IP>}:$PORT/github-webhook/"
echo "Note: the public IP changes if the instance is stopped and started again."
