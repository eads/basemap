#!/usr/bin/env bash
set -euo pipefail

log() {
  printf '%s %s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$*"
}

if [ -z "${BUCKET_NAME:-}" ]; then
  log "BUCKET_NAME is required"
  exit 1
fi

SOURCE_INDEX_URL="${SOURCE_INDEX_URL:-https://build-metadata.protomaps.dev/builds.json}"
SOURCE_BASE_URL="${SOURCE_BASE_URL:-}"
OBJECT_KEY="${OBJECT_KEY:-latest.pmtiles}"
MANIFEST_KEY="${MANIFEST_KEY:-manifest.json}"
TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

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
import json

index_path = os.environ.get("INDEX_PATH")
index_url = os.environ.get("INDEX_URL")
base_url = os.environ.get("SOURCE_BASE_URL") or ""
pattern = os.environ.get("SOURCE_FILE_REGEX", r'href="([^"]+\\.pmtiles)"')

with open(index_path, "r", encoding="utf-8", errors="ignore") as handle:
    text = handle.read()

text_stripped = text.lstrip()

def resolve_base_url():
    if base_url:
        return base_url
    if index_url and "build-metadata.protomaps.dev" in index_url:
        return "https://build.protomaps.com/"
    return index_url or ""

def resolve_url(name, base):
    if name.startswith("http://") or name.startswith("https://"):
        return name
    return urllib.parse.urljoin(base, name)

if text_stripped.startswith("{") or text_stripped.startswith("["):
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        sys.exit(f"Failed to parse JSON index: {exc}")

    if isinstance(data, dict):
        data = data.get("builds", [])

    if not isinstance(data, list):
        sys.exit("Unexpected JSON index format")

    candidates = []
    for item in data:
        if isinstance(item, str):
            key = item
            uploaded = ""
        else:
            key = item.get("key", "")
            uploaded = item.get("uploaded", "") or ""
        if not key or not key.endswith(".pmtiles"):
            continue
        if key == "latest.pmtiles":
            continue
        candidates.append((uploaded, key))

    if not candidates:
        sys.exit("No pmtiles entries found in JSON index")

    latest_uploaded, latest_key = max(candidates, key=lambda x: (x[0], x[1]))
    base = resolve_base_url()
    url = resolve_url(latest_key, base)

    print(latest_key)
    print(url)
    raise SystemExit(0)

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
url = resolve_url(latest, resolve_base_url())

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

LOCAL_OBJECT_PATH="$TMP_DIR/$latest_file"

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
if ! curl -fSL --http1.1 --retry 5 --retry-delay 15 --retry-connrefused -C - \
  "$latest_url" -o "$LOCAL_OBJECT_PATH"; then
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
