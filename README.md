# basemap

Minimal SST setup that keeps a `latest.pmtiles` object synced from Protomaps on a daily schedule, served via CloudFront at `pmtiles.grupovisual.org`.

## Quickstart

```bash
pnpm install
pnpm run deploy
```

## What it does

- S3 bucket for `latest.pmtiles` and a `manifest.json`.
- CloudFront distribution on `pmtiles.grupovisual.org` with dynamic CORS handling.
- Daily ECS Fargate task downloads the latest PMTiles build, updates the bucket, and only invalidates CloudFront when the version changes.

## Configuration

All configuration is via environment variables at deploy time:

- `DOMAIN_NAME` (default `pmtiles.grupovisual.org`)
- `HOSTED_ZONE_NAME` (default `grupovisual.org`)
- `CORS_ALLOW_ORIGINS` (comma-separated, supports `*` wildcards)
  - Default: `http://localhost:*`, `https://*.groupvisual.org`, `https://*.recoveredfactory.net`
- `SOURCE_INDEX_URL` (default `https://maps.protomaps.com/builds/`)
- `SOURCE_BASE_URL` (default `SOURCE_INDEX_URL`)
- `SOURCE_FILE_REGEX` (default `href="([^"]+\.pmtiles)"`)
- `OBJECT_KEY` (default `latest.pmtiles`)
- `MANIFEST_KEY` (default `manifest.json`)

## Notes

- The scheduled task uses 200 GiB of ephemeral storage to handle large downloads. Adjust `ephemeralStorageGiB` in `stacks/BasemapStack.ts` if you want a different size.
- The bucket retains data on stack removal by default.
- If you want a US-only extract, extend `sync/sync.sh` to run the pmtiles CLI before upload and add the CLI to `sync/Dockerfile`.
