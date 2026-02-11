#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUTS_PATH="$ROOT_DIR/.sst/outputs.json"

if [ ! -f "$OUTPUTS_PATH" ]; then
  echo "Missing $OUTPUTS_PATH. Deploy the stack first to generate outputs." >&2
  exit 1
fi

cluster_ref="$(jq -r '.syncClusterArn // .syncClusterName // ""' "$OUTPUTS_PATH")"
if [ -z "$cluster_ref" ] || [ "$cluster_ref" = "null" ]; then
  echo "Missing syncClusterArn/syncClusterName in outputs." >&2
  exit 1
fi

task_def="$(jq -r '.syncTaskDefinitionArn // ""' "$OUTPUTS_PATH")"
if [ -z "$task_def" ] || [ "$task_def" = "null" ]; then
  echo "Missing syncTaskDefinitionArn in outputs." >&2
  exit 1
fi

log_group="$(aws ecs describe-task-definition \
  --task-definition "$task_def" \
  --query 'taskDefinition.containerDefinitions[0].logConfiguration.options."awslogs-group"' \
  --output text)"

if [ -z "$log_group" ] || [ "$log_group" = "None" ]; then
  echo "Could not determine CloudWatch log group for the task." >&2
  exit 1
fi

aws logs tail "$log_group" --since 1h --follow
