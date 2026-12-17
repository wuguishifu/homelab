# memories-service

memories-service (universe `projects/memories/service`) is the backend of memories, a family photo
library with shared albums: someone sees the albums they made or were added to. It keeps the
library in the `memories` schema of the `universe` database, and runs the same photos library code
as janktm-service (universe `libs/photos-library/core`) on its own buckets and queues:

- Browsers upload straight into `memories-incoming` in production Garage on URLs the service signs;
  a promote job checks each file and moves it into `memories`.
- Each item becomes BullMQ flows in the shared Redis: an ffmpeg job that the ffmpeg worker on the
  mini runs (`hosts/mini/services/ffmpeg-worker`), writing to `memories-derived`, and a backup of
  its original into AWS by backups-worker. A job back here records each result.

It's public at `https://memories-api.wuguishifu.dev`, a Cloudflare Tunnel route straight to the
Service with no Cloudflare Access, since memories-web's browsers call it directly. The service's own
auth is the only check:

- The library's routes need `Authorization: Bearer <token>`: a signed-in user's Convex Auth JWT
  (checked against `CONVEX_SITE_URL`, then their `memories` grant). Each user only gets the albums
  they own or were added to.
- `/api/items/reprocess` and `/api/backups/retry` need `API_TOKEN`.

It's also on the tailnet at `https://memories-service.wuguishifu.dev`, and in-cluster at
`http://memories-service.memories-service.svc.cluster.local`.

Its queues use the `memories-service-queue` prefix (in Bull Board); the ffmpeg and backup jobs are
under `ffmpeg-worker-queue` and `backups-worker-queue`. Live events stay in the process, so it runs
as one replica.

Image Updater pins the `memories-service` image's digest, so publishing a new image (merging to
universe `main`, or **Deploy Server App** → `projects/memories/service`) rolls it out. Its tables
come from universe-db's migrations (`0022_memories`; wave 4).

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), plus `/platform/convex/app` for prod
Convex's URLs, each synced to its own Secret and loaded in this order, so a key in a later path
wins:

| Path                         | Secret                              | Keys                                                                                                                |
| ---------------------------- | ----------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `/platform/postgres`         | `memories-service-postgres`         | `UNIVERSE_DB_CONNECTION_STRING`                                                                                     |
| `/platform/s3`               | `memories-service-s3`               | `S3_ENDPOINT`, `S3_PUBLIC_ENDPOINT`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_FORCE_PATH_STYLE` |
| `/platform/redis`            | `memories-service-redis`            | `REDIS_URL`                                                                                                         |
| `/platform/analytics/client` | `memories-service-analytics-client` | `ANALYTICS_SERVICE_API_TOKEN`                                                                                       |
| `/platform/convex/app`       | `memories-service-convex`           | `CONVEX_URL`, `CONVEX_SITE_URL`                                                                                     |
| `/projects/memories/service` | `memories-service-secrets`          | `API_TOKEN`, `MEMORIES_WEB_ORIGINS`, `MEMORIES_BACKUP_BUCKET`                                                       |

- `/platform/s3` is production Garage (the NAS), the same key the ffmpeg worker and backups-worker
  use, so they see the same buckets. It needs read and write on `memories-incoming`, `memories`
  and `memories-derived`.
- `S3_PUBLIC_ENDPOINT` is Garage's public ingress. Upload and media URLs for browsers are signed
  for it, since a presigned URL only works at the host it was signed for.
- `REDIS_URL` must be the Redis the ffmpeg worker and backups-worker use: flows only work within
  one Redis.
- `ANALYTICS_SERVICE_BASE_URL` (the in-cluster analytics-service) is set in `deployment.yaml`'s
  ConfigMap, which is loaded last and wins. The service doesn't start without it and the token.
- `CONVEX_SITE_URL` is Convex Auth's JWT issuer. It has to be the deployment memories-web signs in
  with, or every signed-in request is a 401.
- `API_TOKEN` is a random string (`openssl rand -hex 32`), for the admin routes.
- `MEMORIES_WEB_ORIGINS` is memories-web's origins, comma-separated, for CORS. The service doesn't
  start without it.
- `MEMORIES_BACKUP_BUCKET` is the AWS bucket originals are backed up into (at the same keys), by
  backups-worker (`manifests/backups-worker`). It must be in the worker's `BACKUP_BUCKETS`.
  Without it, the service falls back on local Garage's `memories-backups`, which the worker
  refuses, so every backup would fail.

## Setting it up

- [ ] universe-db has run `0022_memories` (the `universe-db-migrations` image published from the
      same universe merge).
- [ ] Production Garage (NAS) has `memories-incoming`, `memories` and `memories-derived`, the
      `/platform/s3` key can read and write all three, and `memories-incoming` has CORS for
      memories-web's origins (`PUT`, `POST`, `DELETE`; exposing `ETag`) and expires what's left in
      it, like `janktm-album-incoming`.
- [ ] The AWS backup bucket exists and is added to backups-worker's `BACKUP_BUCKETS`
      (`/platform/backups/worker`).
- [ ] `convex-app` is deployed to prod with the `memories` app, and the people who should use it
      have its grant (admin-web).
- [ ] The secrets above are in Infisical's `prod` environment.
- [ ] A public hostname on the tunnel (Cloudflare dashboard → Zero Trust → Networks → Tunnels →
      `sol` → Public Hostname): `memories-api.wuguishifu.dev`, service `HTTP`,
      `memories-service.memories-service.svc.cluster.local:80`, with no Access application.
- [ ] The image has been built (universe merged to `main`, or **Deploy Server App** →
      `projects/memories/service`). Until then the pod is in `ImagePullBackOff`.

## Checking it

```sh
kubectl -n memories-service logs -f deploy/memories-service
curl -s https://memories-service.wuguishifu.dev/api/health
curl -s https://memories-api.wuguishifu.dev/api/health
# 401: the library's routes need a signed-in user's token
curl -si https://memories-api.wuguishifu.dev/api/albums

# regenerate derivatives, e.g. every video's hover loop after changing its preset
curl -s -X POST -H "Authorization: Bearer $API_TOKEN" -H 'content-type: application/json' \
  -d '{"kind":"video","derivatives":["hover"]}' https://memories-service.wuguishifu.dev/api/items/reprocess

# queue backups again: every failed one
curl -s -X POST -H "Authorization: Bearer $API_TOKEN" -H 'content-type: application/json' \
  -d '{"failed":true}' https://memories-service.wuguishifu.dev/api/backups/retry
```
