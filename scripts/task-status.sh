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

task_arn="$(aws ecs list-tasks \
  --cluster "$cluster_ref" \
  --desired-status RUNNING \
  --max-results 1 \
  --no-paginate \
  --query 'taskArns[0]' \
  --output text)"

if [ -z "$task_arn" ] || [ "$task_arn" = "None" ]; then
  task_arn="$(aws ecs list-tasks \
    --cluster "$cluster_ref" \
    --desired-status STOPPED \
    --max-results 1 \
    --no-paginate \
    --query 'taskArns[0]' \
    --output text)"
fi

if [ -z "$task_arn" ] || [ "$task_arn" = "None" ]; then
  echo "No ECS tasks found for cluster $cluster_ref." >&2
  exit 1
fi

aws ecs describe-tasks \
  --cluster "$cluster_ref" \
  --tasks "$task_arn" \
  --query 'tasks[0].{taskArn:taskArn,lastStatus:lastStatus,exitCode:containers[0].exitCode,stoppedReason:stoppedReason,startedAt:startedAt,stoppedAt:stoppedAt,logStream:containers[0].logStreamName}' \
  --output table
