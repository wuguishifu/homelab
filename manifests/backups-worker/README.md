# backups-worker

backups-worker (universe `platform/backups/worker`) copies objects from production Garage (the NAS)
into AWS S3, written straight into Deep Archive. Apps queue one BullMQ job per object as a flow
child in the shared Redis (prefix `backups-worker-queue`, queue `backup-queue`, in Bull Board), and
their own parent job records the result. janktm-service and memories-service back up every
uploaded original once it's an item, and keep where its copy is (their `item_backups` tables).

Each copy is checked end to end by a full-object CRC64NVME, and backups are append-only: the IAM
user can't delete anything, and a copy that's already there is skipped rather than uploaded again.

It runs on terra, which is on the NAS's LAN: objects come off Garage over the LAN and cross the
internet once, on their way to AWS. `s3.wuguishifu.dev` is the NAS's Tailscale IP, and Tailscale
connects the two directly (`tailscale ping nas` on terra shows a `192.168.4.x` address). Postgres
(`pg.wuguishifu.dev`) is on the NAS too; Redis is still sol's, over Tailscale.

It runs in the `backups` namespace, which is meant for every backups service (backup-manager moves
here once it's part of universe's `platform/backups/`). It has no HTTP server, so no Service,
Ingress or probes.

Image Updater pins the `backups-worker` image's digest, so publishing a new image (merging to
universe `main`, or **Deploy Server App** → `platform/backups/worker`) rolls it out.

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), each synced to its own Secret and loaded in
this order, so a key in a later path wins (and the ConfigMap's settings win over all of them):

| Path                       | Secret                    | Keys                                                                                          |
| -------------------------- | ------------------------- | --------------------------------------------------------------------------------------------- |
| `/platform/redis`          | `backups-worker-redis`    | `REDIS_URL`                                                                                   |
| `/platform/s3`             | `backups-worker-s3`       | `S3_ENDPOINT`, `S3_REGION`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_FORCE_PATH_STYLE` |
| `/platform/postgres`       | `backups-worker-postgres` | `UNIVERSE_DB_CONNECTION_STRING`                                                               |
| `/platform/backups/worker` | `backups-worker-secrets`  | `BACKUP_S3_REGION`, `BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY`, `BACKUP_BUCKETS` |

- `REDIS_URL` must be the Redis every app that queues backups uses (sol's): flows only work within
  one Redis. Dead letter notifications go through it too, straight onto notifications-service's
  queue.
- `/platform/s3` is production Garage, the key janktm-service, memories-service and the ffmpeg
  worker use. It needs read on every bucket backups come from (`janktm-album`, `memories`).
- `/platform/postgres`'s `universe` role owns the database, so it can write
  `queue.dead_letter_jobs`. A `universe_app` connection string in `/platform/backups/worker` would
  win over it, but that role would need grants on the `queue` schema first (universe-db's README
  only grants it `public`).
- `BACKUP_S3_REGION` is the AWS bucket's region, and `BACKUP_BUCKETS` the comma-separated buckets
  jobs may write to (the AWS bucket's name). Leave `BACKUP_S3_ENDPOINT` unset for AWS.

## Before the first deploy

- [ ] The AWS bucket has versioning on, and a lifecycle rule that aborts incomplete multipart
      uploads after a few days (for an upload cut off by a restart).
- [ ] An IAM user for the worker with only this policy (with the real bucket name), and its access
      key in `/platform/backups/worker`:
      ```json
      {
        "Version": "2012-10-17",
        "Statement": [
          {
            "Effect": "Allow",
            "Action": ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"],
            "Resource": "arn:aws:s3:::<bucket>/*"
          },
          {
            "Effect": "Allow",
            "Action": "s3:ListBucket",
            "Resource": "arn:aws:s3:::<bucket>"
          }
        ]
      }
      ```
      `s3:ListBucket` matters: without it, S3 answers the worker's check for an existing copy with
      403 instead of 404, and every new backup fails as a permissions error.
- [ ] janktm-service's `/projects/janktm/service` has `ALBUM_BACKUP_BUCKET` set to a bucket in
      `BACKUP_BUCKETS` (see `manifests/janktm-service/README.md`), and memories-service's
      `/projects/memories/service` has `MEMORIES_BACKUP_BUCKET` (see
      `manifests/memories-service/README.md`). Their defaults are only local Garage's.
- [ ] universe-db has applied migration `0006_dead_letter_jobs` (the `queue` schema). It runs by
      itself once the `universe-db-migrations` image is published from universe `main`. Until then,
      dead letters are only logged.

## Dead letters

A backup that fails for good (3 attempts, or at once for a missing source, a refused bucket or
missing permissions) lands in `queue.dead_letter_jobs` and sends a notification. They're flow
children, so retry them through the app that queued them (janktm-service or memories-service),
then dismiss them:

```sh
curl -s -X POST -H "Authorization: Bearer $API_TOKEN" -H 'content-type: application/json' \
  -d '{"failed":true}' https://janktm.wuguishifu.dev/api/backups/retry

# from universe, with a port-forward to postgres for UNIVERSE_DB_CONNECTION_STRING
node tools/scripts/dead-letters/dead-letters.mjs list
node tools/scripts/dead-letters/dead-letters.mjs dismiss <id...> --reason retried

kubectl -n backups logs -f deploy/backups-worker
```
