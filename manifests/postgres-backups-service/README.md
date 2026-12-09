# postgres-backups-service

postgres-backups-service (universe `platform/postgres/backups-service`) dumps the `universe`
database to R2's `homelab-backups` bucket: hourly under `hourly/` and daily under `daily/`. Every
dump has the whole schema, but only the rows of the tables
[`backup-config.yaml`](backup-config.yaml) allows, so the embeddings and other data that can be
rebuilt stay out. It replaces the old `db-backup-hourly` CronJob in `databases-backup`, which dumped
everything.

Its page is at https://postgres-backups.wuguishifu.dev, behind Authelia. It shows the bucket's size
against the warning, each schedule's latest and next backup with a "Run now" button, recent runs,
and which tables are backed up. Its jobs are in Bull Board under `postgres-backups-queue`.

Image Updater pins the `postgres-backups-service` image's digest, so publishing a new image (merging
to universe `main`, or **Deploy Server App** → `platform/postgres/backups-service`) rolls it out.

## Config

[`backup-config.yaml`](backup-config.yaml) holds the tables, schedules and alerts. It's generated
into a ConfigMap whose name hashes its contents, so pushing a change restarts the pod with it. A bad
file stops the pod at startup, and ArgoCD alerts on the crash loop.

Retention isn't in the config: R2's lifecycle rules on `homelab-backups` delete `hourly/` after 1
day and `daily/` after 7. They're set in the Cloudflare dashboard, so keep them in step with the
schedules' prefixes.

The service alerts on the `alerts` channel when:

- the bucket reaches `totalSizeWarning`;
- a schedule's latest backup is older than its `alertAfter`;
- a table is in neither `tables.include` nor `tables.exclude`, e.g. after a migration adds one.
  Add it to one of them.

A backup that fails 3 times lands in `queue.dead_letter_jobs`, and that sends its own alert.

## Secrets

Infisical `universe` project, `prod` environment, synced in `secretsPaths` order (a key in a later
path wins, and the ConfigMap's settings win over all of them):

| Path                         | Secret                      | Keys                                                                                               |
| ---------------------------- | --------------------------- | -------------------------------------------------------------------------------------------------- |
| `/platform/redis`            | `postgres-backups-redis`    | `REDIS_URL`                                                                                        |
| `/platform/postgres`         | `postgres-backups-postgres` | `UNIVERSE_DB_CONNECTION_STRING`                                                                    |
| `/platform/postgres/backups` | `postgres-backups-secrets`  | `BACKUP_S3_ENDPOINT`, `BACKUP_S3_BUCKET`, `BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY` |

- `REDIS_URL` must be notifications-service's Redis (sol's): alerts go straight onto its queue.
- `/platform/postgres`'s `universe` role owns the database, so `pg_dump` can read every table and
  dead letters can be written.
- `BACKUP_S3_ENDPOINT` is `https://<account id>.r2.cloudflarestorage.com`. Leave
  `BACKUP_S3_REGION` unset (it defaults to R2's `auto`). The key needs Object Read & Write on the
  bucket, which includes listing it.

## Restoring

From universe, with `/platform/postgres/backups` in `platform/postgres/utils/.env.local`
(`nx setup environment`):

```sh
nx db:restore-backup postgres-utils --args="--list"
nx db:restore-backup postgres-utils                      # the newest backup, into the local database
RESTORE_TARGET_DB_CONNECTION_STRING=<empty database> nx db:restore-backup postgres-utils
```

Tables whose rows aren't backed up come back empty.

```sh
kubectl -n backups logs -f deploy/postgres-backups-service
```
