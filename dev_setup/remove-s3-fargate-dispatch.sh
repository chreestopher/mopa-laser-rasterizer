#!/usr/bin/env bash
# Retire only the legacy dispatch.ready notification while preserving other bucket notifications.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
source "$SCRIPT_DIR/load-aws-env.sh"
configure_aws_deployment_credentials
MODE="${1:---check}"
case "$MODE" in
  --check|--apply) ;;
  *) echo "Usage: $0 [--check|--apply]" >&2; exit 2 ;;
esac

REGION="${AWS_REGION:-us-east-2}"
: "${S3_BUCKET_NAME:?S3_BUCKET_NAME is required}"

CURRENT_FILE="$(mktemp)"
UPDATED_FILE="$(mktemp)"
trap 'rm -f "$CURRENT_FILE" "$UPDATED_FILE"' EXIT

aws s3api get-bucket-notification-configuration --region "$REGION" \
  --bucket "$S3_BUCKET_NAME" --output json > "$CURRENT_FILE"
python3 - "$CURRENT_FILE" "$UPDATED_FILE" "$MODE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    # AWS CLI emits no output for an empty notification configuration.
    # The shell has already required a successful API response above.
    configuration = json.loads(source.read().strip() or "{}")
queues = configuration.get("QueueConfigurations", [])
if not any(item.get("Id") == "mopa-raster-fargate-dispatch" for item in queues):
    sys.exit(0)
if sys.argv[3] != "--apply":
    sys.exit("Legacy dispatch.ready notification remains; run remove-s3-fargate-dispatch.sh --apply with administrator SSO before deployment.")
configuration["QueueConfigurations"] = [
    item for item in queues if item.get("Id") != "mopa-raster-fargate-dispatch"
]
if not configuration["QueueConfigurations"]:
    configuration.pop("QueueConfigurations")
with open(sys.argv[2], "w", encoding="utf-8") as destination:
    json.dump(configuration, destination, separators=(",", ":"))
PY
if [ -s "$UPDATED_FILE" ]; then
  aws s3api put-bucket-notification-configuration --region "$REGION" \
    --bucket "$S3_BUCKET_NAME" \
    --notification-configuration "file://${UPDATED_FILE}"
fi

echo "Legacy S3 dispatch.ready notification is absent from $S3_BUCKET_NAME."
