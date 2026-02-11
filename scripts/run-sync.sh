#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUTS_PATH="$ROOT_DIR/.sst/outputs.json"

if [ ! -f "$OUTPUTS_PATH" ]; then
  echo "Missing $OUTPUTS_PATH. Deploy the stack first to generate outputs." >&2
  exit 1
fi

mapfile -t values < <(python3 - <<'PY' "$OUTPUTS_PATH"
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)

cluster_arn = data.get("syncClusterArn", "")
cluster_name = data.get("syncClusterName", "")
if not cluster_arn and not cluster_name:
    raise SystemExit("Missing syncClusterArn/syncClusterName in outputs.json")

if not data.get("syncTaskDefinitionArn"):
    raise SystemExit("Missing syncTaskDefinitionArn in outputs.json")

if not data.get("syncSubnets") or not data.get("syncSecurityGroups"):
    raise SystemExit("Missing syncSubnets/syncSecurityGroups in outputs.json")

subnets = ",".join(data["syncSubnets"])
security_groups = ",".join(data["syncSecurityGroups"])

print(cluster_arn)
print(cluster_name)
print(data["syncTaskDefinitionArn"])
print(subnets)
print(security_groups)
PY
)

cluster_arn="${values[0]:-}"
cluster_name="${values[1]:-}"
task_def="${values[2]:-}"
subnets="${values[3]:-}"
security_groups="${values[4]:-}"

cluster_ref="$cluster_arn"
if [ -z "$cluster_ref" ]; then
  cluster_ref="$cluster_name"
fi

if [ -z "$cluster_ref" ]; then
  echo "Unable to determine ECS cluster from outputs." >&2
  exit 1
fi

if [ -z "$task_def" ]; then
  echo "Missing task definition in outputs. Re-run 'pnpm run deploy' to refresh .sst/outputs.json." >&2
  exit 1
fi

if [ -z "$subnets" ] || [ -z "$security_groups" ]; then
  echo "Missing subnet/security group info in outputs. Re-run 'pnpm run deploy' to refresh .sst/outputs.json." >&2
  exit 1
fi

aws ecs run-task \
  --cluster "$cluster_ref" \
  --task-definition "$task_def" \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[${subnets}],securityGroups=[${security_groups}],assignPublicIp=ENABLED}" \
  --count 1
