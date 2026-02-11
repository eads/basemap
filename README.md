# basemap

Minimal SST v3 setup that keeps a `latest.pmtiles` object synced from Protomaps on a daily schedule, served via CloudFront at `pmtiles.grupovisual.org`.

## Quickstart

```bash
pnpm install
pnpm run deploy
```

## What it does

- S3 bucket for `latest.pmtiles` and a `manifest.json`.
- CloudFront distribution on `pmtiles.grupovisual.org` with dynamic CORS handling.
- Daily ECS Fargate task downloads the latest PMTiles build, updates the bucket, and only invalidates CloudFront when the version changes.
- `pnpm run sync` triggers the ECS task immediately using the latest SST outputs.
- `pnpm run logs` tails the CloudWatch log group for the sync task.
- `pnpm run status` shows the last ECS task status, exit code, and log stream name.

## Configuration

All configuration is via environment variables at deploy time:

- `DOMAIN_NAME` (default `pmtiles.grupovisual.org`)
- `HOSTED_ZONE_NAME` (default `grupovisual.org`)
- `CORS_ALLOW_ORIGINS` (comma-separated, supports `*` wildcards)
  - Default: `http://localhost:*`, `https://vsr.recoveredfactory.net`, `https://staging.vsr.recoveredfactory.net`, `https://*.recoveredfactory.net`
- `SOURCE_INDEX_URL` (default `https://build-metadata.protomaps.dev/builds.json`)
- `SOURCE_BASE_URL` (default `https://build.protomaps.com/` when using the default index)
- `SOURCE_FILE_REGEX` (default `href="([^"]+\.pmtiles)"`)
- `OBJECT_KEY` (default `latest.pmtiles`)
- `MANIFEST_KEY` (default `manifest.json`)
- `SYNC_IMAGE_NO_CACHE` (`1` forces the sync container image to rebuild on deploy)

## Notes

- The scheduled task uses 200 GiB of ephemeral storage to handle large downloads. Adjust `storage` in `sst.config.ts` if you want a different size.
- The bucket retains data on stack removal by default (`forceDestroy: false`).
- If you want a US-only extract, extend `sync/sync.sh` to run the pmtiles CLI before upload and add the CLI to `sync/Dockerfile`.
- SST commands use a repo-local Docker config at `.docker-sst/config.json` to avoid WSL credential helper issues.
