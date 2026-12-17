# janktm-service

janktm-service (universe `projects/janktm/service`) is the janktm photo album's backend, plus
Discord message and image search for janktm-web. It keeps the album in the `janktm_album` schema of
the `universe` database, and runs the photos library code (universe `libs/photos-library/core`)
that memories-service shares:

- Browsers upload straight into `janktm-album-incoming` in production Garage on URLs the service
  signs; a promote job checks each file and moves it into `janktm-album`.
- Each item becomes BullMQ flows in the shared Redis: an ffmpeg job that the ffmpeg worker on the
  mini runs (`hosts/mini/services/ffmpeg-worker`), writing to `janktm-album-derived`, and a backup
  of its original into AWS by backups-worker. A job back here records each result.
- Search reads the messages and images insights-discord-bot indexes (the `insights` schema), and
  embeds queries on the embeddings workers.

janktm-web's browsers call it directly, through a public Cloudflare Tunnel route (the URL in
janktm-web's `NEXT_PUBLIC_JANKTM_SERVICE_URL`) with no Cloudflare Access. The service's own auth is
the only check:

- The album, uploads and search need `Authorization: Bearer <token>`: a signed-in user's Convex
  Auth JWT (checked against `CONVEX_SITE_URL`, then their `janktm` grant). Everyone with the grant
  sees every album.
- `/api/items/reprocess` and `/api/backups/retry` need `API_TOKEN`.

It's also on the tailnet at `https://janktm.wuguishifu.dev`, and in-cluster at
`http://janktm-service.janktm-service.svc.cluster.local`.

Its queues use the `janktm-service-queue` prefix (in Bull Board); the ffmpeg and backup jobs are
under `ffmpeg-worker-queue` and `backups-worker-queue`. Live events stay in the process, so it runs
as one replica.

Image Updater pins the `janktm-service` image's digest, so publishing a new image (merging to
universe `main`, or **Deploy Server App** → `projects/janktm/service`) rolls it out. Its tables
come from universe-db's migrations (`0021_janktm_album`; wave 4).

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), plus `/platform/convex/app` for prod
Convex's URLs, each synced to its own Secret and loaded in this order, so a key in a later path
wins:

| Path                         | Secret                            | Keys                                                                                                                |
| ---------------------------- | --------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `/platform/postgres`         | `janktm-service-postgres`         | `UNIVERSE_DB_CONNECTION_STRING`                                                                                     |
| `/platform/s3`               | `janktm-service-s3`               | `S3_ENDPOINT`, `S3_PUBLIC_ENDPOINT`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_FORCE_PATH_STYLE` |
| `/platform/redis`            | `janktm-service-redis`            | `REDIS_URL`                                                                                                         |
| `/platform/analytics/client` | `janktm-service-analytics-client` | `ANALYTICS_SERVICE_API_TOKEN`                                                                                       |
| `/platform/convex/app`       | `janktm-service-convex`           | `CONVEX_URL`, `CONVEX_SITE_URL`                                                                                     |
| `/projects/janktm/service`   | `janktm-service-secrets`          | `API_TOKEN`, `JANKTM_WEB_ORIGINS`, `ALBUM_BACKUP_BUCKET`                                                            |

- `/platform/s3` is production Garage (the NAS), the same key the ffmpeg worker and backups-worker
  use, so they see the same buckets. It needs read and write on `janktm-album-incoming`,
  `janktm-album` and `janktm-album-derived`, and read on `insights-images` (image search signs
  URLs for it).
- `S3_PUBLIC_ENDPOINT` is Garage's public ingress (`https://s3-public.wuguishifu.dev`). Upload and
  media URLs for browsers are signed for it, since `S3_ENDPOINT` is only reachable on the tailnet.
- `REDIS_URL` must be the Redis the ffmpeg, backups and embeddings workers use (sol's, which the
  mini reaches as `redis.wuguishifu.dev`): flows only work within one Redis.
- `ANALYTICS_SERVICE_BASE_URL` (the in-cluster analytics-service) is set in `deployment.yaml`'s
  ConfigMap, which is loaded last and wins. The service doesn't start without it and the token.
- `CONVEX_SITE_URL` is Convex Auth's JWT issuer. It has to be the deployment janktm-web signs in
  with, or every signed-in request is a 401.
- `JANKTM_WEB_ORIGINS` is janktm-web's origins, comma-separated, for CORS.
- `ALBUM_BACKUP_BUCKET` is the AWS bucket uploaded originals are backed up into (at the same keys),
  by backups-worker (`manifests/backups-worker`). It must be in the worker's `BACKUP_BUCKETS`.
  Without it, the service falls back on local Garage's `janktm-album-backups`, which the worker
  refuses, so every backup would fail.
- `JANKTM_CONVEX_SECRET`, from when the album was in Convex, is no longer read and can be deleted.

## Using it

```sh
kubectl -n janktm-service logs -f deploy/janktm-service
curl -s https://janktm.wuguishifu.dev/api/health

# regenerate derivatives, e.g. every video's hover loop after changing its preset
curl -s -X POST -H "Authorization: Bearer $API_TOKEN" -H 'content-type: application/json' \
  -d '{"kind":"video","derivatives":["hover"]}' https://janktm.wuguishifu.dev/api/items/reprocess
curl -s -H "Authorization: Bearer $API_TOKEN" https://janktm.wuguishifu.dev/api/items/reprocess/<reprocessId>

# queue backups again: every failed one, or these items whatever their status
curl -s -X POST -H "Authorization: Bearer $API_TOKEN" -H 'content-type: application/json' \
  -d '{"failed":true}' https://janktm.wuguishifu.dev/api/backups/retry
curl -s -H "Authorization: Bearer $API_TOKEN" https://janktm.wuguishifu.dev/api/backups/retry/<retryId>
```
