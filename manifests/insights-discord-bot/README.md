# insights-discord-bot

insights-discord-bot (universe `projects/insights/discord-bot`) indexes the messages of whitelisted
Discord channels for semantic search. It stores each message in the `insights` schema of the
`universe` database and embeds it through embeddings-worker on the mini (BullMQ flows over the
shared Redis), as `halfvec(1024)` vectors with pgvector. The images people post are copied to the
`insights-images` bucket in production Garage (a WebP master and thumbnail each, under
`discord/<message id>/<image id>/`) and embedded from there by embeddings-image-worker on the mini,
as `halfvec(2048)` vectors. Searching is a separate app's job.

Merging a change to universe's `main` rolls it out: the release workflow there pins the new
`insights-discord-bot` image's digest here (see "Deploying universe apps" in `AGENTS.md`). It runs
as one replica with `Recreate` rollouts: two pods would hold two gateway connections and index
everything twice. On every start it catches up on messages sent while it was down.

Nothing has inbound traffic: the HTTP server (3015) only serves the kubelet's health probes, so
there's no Service. Its queue prefix, `insights-discord-bot-queue`, is in Bull Board.

## Before the first deploy

1. **pgvector**: create the extension in the `universe` database as `postgres` (see
   `manifests/universe-db/README.md`), then publish the migrations image so `0009_insights` runs.
2. **Discord application**: a separate application from jankbot. In the developer portal, under
   Bot, switch on the **Message Content** and **Server Members** privileged intents (the bot can't
   log in without them). Invite it with View Channels and Read Message History, plus Manage Threads
   if archived private threads should be indexed.
3. **Infisical**: add `DISCORD_TOKEN` at `/projects/insights/discord-bot`.

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), each synced to its own Secret and loaded in
that order, so a key in a later path wins:

| Path                             | Secret                                  | Keys                            |
| -------------------------------- | --------------------------------------- | ------------------------------- |
| `/platform/analytics/client`     | `insights-discord-bot-analytics-client` | `ANALYTICS_SERVICE_API_TOKEN`   |
| `/platform/postgres`             | `insights-discord-bot-postgres`         | `UNIVERSE_DB_CONNECTION_STRING` |
| `/platform/redis`                | `insights-discord-bot-redis`            | `REDIS_URL`                     |
| `/platform/s3`                   | `insights-discord-bot-s3`               | `S3_*` (production Garage)      |
| `/projects/insights/discord-bot` | `insights-discord-bot-secrets`          | `DISCORD_TOKEN`                 |

`REDIS_URL` has to be the Redis the embeddings workers use, since each flow spans both apps' queues.
The `insights-images` bucket has to exist and `/platform/s3`'s key has to be able to read and write
it; embeddings-image-worker reads the copies with the same key.

The ConfigMap in `deployment.yaml` is loaded last, so it wins: `ANALYTICS_SERVICE_BASE_URL` (the
in-cluster analytics-service), `IMAGES_BUCKET`, `EMBEDDING_MODEL`, which must match
embeddings-worker's (`hosts/mini/services/embeddings-worker/config.env`), and
`IMAGE_EMBEDDING_MODEL`, which must match what embeddings-image-worker reports: its
`EMBEDDING_MODEL` plus `#px<EMBEDDING_IMAGE_MAX_PIXELS>`
(`hosts/mini/services/embeddings-image-worker/config.env`). Change each pair together: the bot
refuses vectors from any other model, and its sweep fills in the new model's vectors next to the
old ones. The bot won't start without `IMAGE_EMBEDDING_MODEL`.

## The whitelist and backfill

Nothing is indexed until a channel is added. The bot's scripts ship in its image, so they can run
in the pod with its environment:

```sh
kubectl -n insights exec deploy/insights-discord-bot -- node channels.js add <channel id>
kubectl -n insights exec deploy/insights-discord-bot -- node channels.js list
# history; resumes where it stopped if interrupted. The running bot's sweep embeds what it stores.
kubectl -n insights exec deploy/insights-discord-bot -- node backfill.js --channel=<channel id>
```

The backfill takes a while for a big channel, so for a long one run it from a laptop instead
(`nx backfill insights-discord-bot` in universe, pointed at the tailnet Postgres and Redis), or in
the pod under `nohup` so a dropped `kubectl exec` doesn't stop it. A `Recreate` rollout kills an
in-pod backfill; rerunning it resumes.

## Checking it

```sh
kubectl -n insights logs -f deploy/insights-discord-bot
```

After startup it logs the catch-up (`Caught up N conversations…`), the image copier's
`Copied N of M images (… still to copy)` and the sweep's
`Queued N messages, N windows and N images in M batches (… still to embed)` while there's a
backlog. The first start after images were added finds every stored message's images
(`Found the images of N messages for image extractor v1`), then copies and embeds them all: about
half an hour of copying and a couple of hours of image embedding for the current channels. Images
that couldn't be copied or embedded keep their reason in `insights.images` (`copy_error`,
`embed_error`).
