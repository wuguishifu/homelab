# insights-discord-bot

insights-discord-bot (universe `projects/insights/discord-bot`) indexes the messages of whitelisted
Discord channels for semantic search. It stores each message in the `insights` schema of the
`universe` database and embeds it through embeddings-worker on the mini (BullMQ flows over the
shared Redis), as `halfvec(1024)` vectors with pgvector. Searching is a separate app's job.

Image Updater pins the `insights-discord-bot` image's digest, so publishing a new image
(**Deploy Server App** → `projects/insights/discord-bot` in universe) rolls it out. It runs as one
replica with `Recreate` rollouts: two pods would hold two gateway connections and index everything
twice. On every start it catches up on messages sent while it was down.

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
| `/projects/insights/discord-bot` | `insights-discord-bot-secrets`          | `DISCORD_TOKEN`                 |

`REDIS_URL` has to be the Redis embeddings-worker uses, since each flow spans both apps' queues.

The ConfigMap in `deployment.yaml` is loaded last, so it wins: `ANALYTICS_SERVICE_BASE_URL` (the
in-cluster analytics-service) and `EMBEDDING_MODEL`, which must match embeddings-worker's
(`hosts/mini/services/embeddings-worker/config.env`). Change the two together: the bot refuses
vectors from any other model, and its sweep fills in the new model's vectors next to the old ones.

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

After startup it logs the catch-up (`Caught up N conversations…`), then the sweep's
`Queued N messages in M batches (K still to embed)` while there's a backlog.
