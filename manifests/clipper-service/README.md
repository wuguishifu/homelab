# clipper-service

clipper-service (universe `projects/clipper/service`) finds the moments worth posting in Medal
clips and keeps everything Clipper knows: clips, runs, clip jobs, results and cuts, in the `clipper`
schema of the `universe` database. Each clip becomes a job on the `clipper-queue:analyze` queue in
the shared Redis, and the worker (in the same pod, 6 at a time) downloads the clip's proxy from
Garage, cuts it with ffmpeg and asks Gemini for timestamps. Tracking events go to
analytics-service. Users and their `clipper` grant stay in prod Convex.

It's public at `https://clipper-api.wuguishifu.dev`, a Cloudflare Tunnel route straight to the
Service with no Cloudflare Access, since the desktop app and clipper-web (on Vercel) are both
outside the tailnet. The service's own auth is the only check:

- Every route but `/api/health` and `/api/version` needs `Authorization: Bearer <token>`: a
  signed-in user's Convex Auth JWT (checked against `CONVEX_SITE_URL`, then their `clipper` grant),
  or `API_TOKEN` for the routes services call (media-embed-service's embed lookups, the scripts'
  runs).
- Share pages and cut media also answer anonymous callers, for public cuts only.

It's also on the tailnet at `https://clipper-service.wuguishifu.dev` (for the backlog scripts in
universe `tools/scripts/media`), and in-cluster at
`http://clipper-service.clipper-service.svc.cluster.local`.

Image Updater pins the `clipper-service` image's digest, so publishing a new image (merging to
universe `main`, or **Deploy Server App** → `projects/clipper/service`) rolls it out. Its tables
come from universe-db's migrations (`0012_clipper`; wave 4).

ffmpeg comes from `media-tools` (needs libx264 and aac; the service checks on startup). Gemini
spend is capped per UTC day by `CLIPPER_DAILY_SPEND_LIMIT_USD` in the ConfigMap; once it's reached,
clip jobs wait for the next day rather than failing.

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), plus `/platform/convex/app` for prod
Convex's URLs, each synced to its own Secret and loaded in this order, so a key in a later path
wins:

| Path                         | Secret                             | Keys                                                                                                                |
| ---------------------------- | ---------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `/platform/gemini`           | `clipper-service-gemini`           | `GEMINI_API_KEY`                                                                                                    |
| `/platform/postgres`         | `clipper-service-postgres`         | `UNIVERSE_DB_CONNECTION_STRING`                                                                                     |
| `/platform/s3`               | `clipper-service-s3`               | `S3_ENDPOINT`, `S3_PUBLIC_ENDPOINT`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_FORCE_PATH_STYLE` |
| `/platform/analytics/client` | `clipper-service-analytics-client` | `ANALYTICS_SERVICE_API_TOKEN`                                                                                       |
| `/platform/redis`            | `clipper-service-redis`            | `REDIS_URL`                                                                                                         |
| `/platform/convex/app`       | `clipper-service-convex`           | `CONVEX_URL`, `CONVEX_SITE_URL`                                                                                     |
| `/projects/clipper/service`  | `clipper-service-secrets`          | `API_TOKEN`                                                                                                         |

- `S3_PUBLIC_ENDPOINT` is Garage's public ingress. Upload URLs for the desktop app and media URLs
  for browsers are signed for it, since a presigned URL only works at the host it was signed for.
- The S3 key needs read and write on the `clipper` bucket (`CLIPPER_S3_BUCKET`, default
  `clipper`; see `GARAGE.md`).
- `CONVEX_SITE_URL` is Convex Auth's JWT issuer. It has to be the deployment the desktop app and
  clipper-web sign in with, or every signed-in request is a 401.
- `API_TOKEN` is what services and scripts send; media-embed-service has it as
  `CLIPPER_API_TOKEN`.

## Setting it up

- [ ] The secrets above are in Infisical's `prod` environment.
- [ ] universe-db has run `0012_clipper` (the `universe-db-migrations` image published from the
      same universe merge).
- [ ] The `clipper` bucket exists in Garage and the `/platform/s3` key can read and write it.
- [ ] A public hostname on the tunnel (Cloudflare dashboard → Zero Trust → Networks → Tunnels →
      `sol` → Public Hostname): `clipper-api.wuguishifu.dev`, service `HTTP`,
      `clipper-service.clipper-service.svc.cluster.local:80`, with no Access application.
- [ ] `CLIPPER_SERVICE_URL=https://clipper-api.wuguishifu.dev` for clipper-web on Vercel, for the
      desktop app's build (universe's Actions variable of that name), and for media-embed-service,
      which also needs `CLIPPER_API_TOKEN`.

Clipper's data used to be in Convex. universe's `nx import-convex clipper-service` copies a Convex
export into an empty `clipper` schema and checks the copy; see the service's README in universe.

## Checking it

```sh
kubectl -n clipper-service logs -f deploy/clipper-service
curl -s https://clipper-service.wuguishifu.dev/api/health
curl -s -H "Authorization: Bearer $API_TOKEN" https://clipper-service.wuguishifu.dev/api/runs/<runId>
curl -s https://clipper-api.wuguishifu.dev/api/health
# 401: signed-in routes need a user's token
curl -si https://clipper-api.wuguishifu.dev/api/library
```
