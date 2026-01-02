#!/usr/bin/env bash
set -euo pipefail

log() {
  printf '%s %s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$*"
}

if [ -z "${BUCKET_NAME:-}" ]; then
  log "BUCKET_NAME is required"
  exit 1
fi

SOURCE_INDEX_URL="${SOURCE_INDEX_URL:-https://maps.protomaps.com/builds/}"
SOURCE_BASE_URL="${SOURCE_BASE_URL:-$SOURCE_INDEX_URL}"
OBJECT_KEY="${OBJECT_KEY:-latest.pmtiles}"
MANIFEST_KEY="${MANIFEST_KEY:-manifest.json}"
LOCAL_OBJECT_PATH=""

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
LOCAL_OBJECT_PATH="$TMP_DIR/$(basename "$OBJECT_KEY")"

INDEX_PATH="$TMP_DIR/index.html"
log "Fetching index $SOURCE_INDEX_URL"
if ! curl -fsSL --retry 3 --retry-delay 5 "$SOURCE_INDEX_URL" -o "$INDEX_PATH"; then
  log "Failed to fetch index"
  exit 1
fi

export INDEX_PATH
export INDEX_URL="$SOURCE_INDEX_URL"
export SOURCE_BASE_URL

latest_result=$(python3 - <<'PY'
import os
import re
import sys
import urllib.parse

index_path = os.environ.get("INDEX_PATH")
index_url = os.environ.get("INDEX_URL")
base_url = os.environ.get("SOURCE_BASE_URL", index_url)
pattern = os.environ.get("SOURCE_FILE_REGEX", r'href="([^"]+\\.pmtiles)"')

with open(index_path, "r", encoding="utf-8", errors="ignore") as handle:
    text = handle.read()

matches = re.findall(pattern, text)
files = []
for match in matches:
    if isinstance(match, tuple):
        match = match[0]
    if not match:
        continue
    match = match.split("?")[0]
    files.append(match)

candidates = []
for item in files:
    base = item.split("/")[-1]
    if base == "latest.pmtiles":
        continue
    candidates.append(item)

if not candidates:
    sys.exit("No pmtiles links found in index")


def semver_tuple(value: str):
    parts = value.split(".")
    result = []
    for part in parts:
        if part.isdigit():
            result.append(int(part))
        else:
            result.append(0)
    return tuple(result)


def sort_key(name: str):
    base = name.split("/")[-1]
    date_match = re.search(r"(\\d{4}-\\d{2}-\\d{2})", base)
    if date_match:
        return (3, date_match.group(1))
    compact_match = re.search(r"(\\d{8})", base)
    if compact_match:
        return (2, compact_match.group(1))
    semver_match = re.search(r"(\\d+\\.\\d+\\.\\d+)", base)
    if semver_match:
        return (1, semver_tuple(semver_match.group(1)))
    return (0, base)

latest = max(candidates, key=sort_key)
base = latest.split("/")[-1]
if latest.startswith("http://") or latest.startswith("https://"):
    url = latest
else:
    url = urllib.parse.urljoin(base_url, latest)

print(base)
print(url)
PY
)

latest_file=$(printf '%s\n' "$latest_result" | head -n1 | tr -d '\r')
latest_url=$(printf '%s\n' "$latest_result" | tail -n1 | tr -d '\r')

if [ -z "$latest_file" ] || [ -z "$latest_url" ]; then
  log "Failed to determine latest pmtiles artifact"
  exit 1
fi

current_version=""
if aws s3api head-object --bucket "$BUCKET_NAME" --key "$MANIFEST_KEY" >/dev/null 2>&1; then
  aws s3api get-object --bucket "$BUCKET_NAME" --key "$MANIFEST_KEY" "$TMP_DIR/manifest.json" >/dev/null
  current_version=$(python3 - <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    data = json.load(handle)
print(data.get("version", ""))
PY
"$TMP_DIR/manifest.json")
fi

if [ "$current_version" = "$latest_file" ]; then
  log "Already synced $latest_file"
  exit 0
fi

log "Downloading $latest_url"
if ! curl -fSL --retry 3 --retry-delay 10 "$latest_url" -o "$LOCAL_OBJECT_PATH"; then
  log "Failed to download $latest_url"
  exit 1
fi

log "Uploading to s3://$BUCKET_NAME/$OBJECT_KEY"
aws s3 cp "$LOCAL_OBJECT_PATH" "s3://$BUCKET_NAME/$OBJECT_KEY" \
  --only-show-errors \
  --cache-control "public, max-age=31536000" \
  --content-type "application/octet-stream"

updated_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
cat > "$TMP_DIR/manifest.json" <<JSON
{
  "version": "$latest_file",
  "source_url": "$latest_url",
  "updated_at": "$updated_at"
}
JSON

log "Updating manifest"
aws s3api put-object \
  --bucket "$BUCKET_NAME" \
  --key "$MANIFEST_KEY" \
  --body "$TMP_DIR/manifest.json" \
  --content-type "application/json" \
  --cache-control "no-cache"

if [ -n "${CLOUDFRONT_DISTRIBUTION_ID:-}" ]; then
  log "Creating CloudFront invalidation"
  aws cloudfront create-invalidation \
    --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" \
    --paths "/$OBJECT_KEY" "/$MANIFEST_KEY" >/dev/null
fi

log "Sync complete"
