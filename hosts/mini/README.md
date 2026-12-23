# Mac minis (`mini`)

Two Mac minis that run services natively, outside Kubernetes, for work that needs Apple Silicon
(whisper on Metal is ~30–40x faster here than on sol's CPU). They follow the same GitOps idea as the
cluster: this directory is the desired state, and each mini pulls it.

| Machine (tailnet name) | Hardware                      | Overrides            |
| ---------------------- | ----------------------------- | -------------------- |
| `bos-mac-mini`         | M4, 16GB                      | none                 |
| `ss-mini`              | M5 Pro (18 cores), 64GB       | `overrides/ss-mini/` |

Both run every service, with the settings in `services/` unless a machine overrides them (see
Per-machine overrides). The services are BullMQ workers, so the minis share the work without knowing
about each other: each job goes to whichever worker takes it first, and if one mini is down the other
keeps going. Below, "the mini" means each of them.

```plaintext
universe CI (build-server-app)     sol (mini-release-updater)     this repo                    the mini
─────────────────────────────      ──────────────────────────     ─────────                    ────────
builds <app>-vX.Y.Z image + a  ◄── every minute: newest     ──►  services/<app>/release ◄──  reconcile.sh, every minute
release bundle (.tar.gz)           <app>-v* tag, commit bump      = "<app>-vX.Y.Z"             (launchd): pull, install,
                                                                                                (re)start via launchd
```

## How it works

- **`reconcile.sh`** runs every minute (launchd job `dev.wuguishifu.homelab.reconcile`). It pulls
  this repo, and for each `services/<name>/`:
  - installs the release named in `release` from the
    [universe releases](https://github.com/wuguishifu/universe/releases) (the bundle is the app's
    Docker `/app` minus `node_modules`; it runs `pnpm install --prod`)
  - installs `Brewfile` dependencies
  - (re)starts the service as launchd job `dev.wuguishifu.homelab.svc.<name>` when anything in
    its directory changed

  Services whose directory is removed, or that this machine turns off (`ENABLED=false`), are
  stopped (their data is kept). If an install fails,
  the previous version keeps running. It only logs when it does something.

- **`run-service.sh`** is each service's launchd entrypoint: it loads secrets from Infisical,
  runs `pre-start.sh` (which can use them, plus any only it gets), then `node main.js` with the
  secrets plus `config.env` (which wins over Infisical).
- **launchd** restarts crashed services (within ~10s), starts everything at login, and on
  deploys sends SIGTERM and waits `EXIT_TIMEOUT` so in-flight work can finish.

Everything lives in `~/.homelab/` on the mini: `repo/` (this repo), `services/<name>/`
(`releases/`, `current` → the running release, `data/`), `logs/`, `credentials.env`, and `host` (the
machine's name, for its overrides).

## A service directory

| File           | Purpose                                                                                   |
| -------------- | ----------------------------------------------------------------------------------------- |
| `release`      | Release tag to run, e.g. `transcription-worker-v0.1.0`. Kept at the newest release by mini-release-updater (see Deploying) |
| `config.env`   | Non-secret app settings. Can use `$SERVICE_DATA` (the service's data dir)                 |
| `service.env`  | Host-side settings: Infisical location and secret paths (`INFISICAL_PATHS` for the app and `pre-start.sh`, `PRE_START_INFISICAL_PATHS` for `pre-start.sh` only), `EXIT_TIMEOUT`, `ENABLED=false` to not run it, `AUTO_UPDATE=false` to pin `release`, hook settings |
| `Brewfile`     | System dependencies (`brew bundle`)                                                       |
| `pre-start.sh` | Optional; runs before every start, with the secrets (both sets), `service.env` and `config.env` (transcription-worker syncs its models and diarizer here, embeddings-worker its embedder and model) |

## Per-machine overrides

`overrides/<host>/<service>/` can hold a `config.env`, a `service.env` or both, with only the
settings that differ on that machine. Each is read after the service's own file, so it wins. For
example, `overrides/ss-mini/ffmpeg-worker/config.env` has `FFMPEG_CONCURRENCY=6`, where the shared
one has 4.

- **Which machine:** `<host>` is what's in `~/.homelab/host`. `setup.sh` writes the Mac's
  `LocalHostName` there in lowercase if the file doesn't exist; edit it to change it. A machine without the
  file, or without a directory here, uses the shared settings.
- **Turning a service off on one machine:** put `ENABLED=false` in its override `service.env`.
- **Restarts:** changing an override restarts that service on that machine only.
- **Not overridable:** `release`, `AUTO_UPDATE`, `Brewfile` and `pre-start.sh`. Every machine runs the same
  release. Keep `EMBEDDING_MODEL` and the other settings that vectors depend on out of overrides too: the
  minis share a queue, so consumers would get vectors from both models.

## Deploying

Merging to universe's main is enough. Its **Build Server Apps** workflow creates the
`<app>-vX.Y.Z` release with the bundle attached, and within a minute **mini-release-updater**, a
CronJob on sol (`manifests/mini-release-updater/`), commits the new tag to each
`services/*/release` that runs that app, as `build: automatic update of <service>`. Each mini
picks the commit up within another minute. They don't take turns, so both can be restarting a service
at once; its jobs wait in the queue meanwhile.

- **Which app:** the one in the tag already in `release` (the tag minus `-vX.Y.Z`), so
  embeddings-image-worker, which runs `embeddings-worker-v*`, moves with embeddings-worker. A new
  service starts on whichever release you write there first.
- **Only forward:** it never moves a service to an older version, and ignores tags that aren't
  plain `X.Y.Z`.
- **Rolling back or pinning:** add `AUTO_UPDATE=false` to the service's `service.env` along with
  the older `release`, in the same commit; otherwise the updater moves it forward again within a
  minute. Remove the line to resume updates.
- **Credentials:** it pushes with ArgoCD Image Updater's git credentials (Infisical
  `/argocd/image-updater`, synced by `manifests/infisical-secrets/mini-release-updater.yaml`), and
  reads universe's tags with `git ls-remote`, which needs no token.
- **When it fails:** check `kubectl -n mini-release-updater logs job/<latest job>`. If a push is
  rejected because main moved, it starts over from the new main (3 tries, then the next minute's
  run). Nothing alerts on it, so if the mini stops picking up releases, look here.

## Bootstrap (once per machine)

1. **Mac settings:** FileVault off, automatic login, `sudo pmset -a sleep 0 autorestart 1`.
   `setup.sh` warns about any of these that are missing.
2. **Credentials:** create `~/.homelab/credentials.env` on the mini (`chmod 600`):

   ```sh
   # Infisical machine identity (Universal Auth), added to the project with read access to each
   # service's secrets (services fail with a 403 until it is), e.g. project `universe`, env `prod`, path `/platform/transcription/service`.
   INFISICAL_CLIENT_ID=...
   INFISICAL_CLIENT_SECRET=...
   # Fine-grained GitHub token: repository wuguishifu/universe only, Contents: read-only.
   # Used to download release bundles.
   GITHUB_TOKEN=...
   ```

   These are the only secrets not in Infisical, like the cluster's bootstrap secrets in
   `BOOTSTRAP.md`. Rotate them by editing the file; services pick them up on their next start.

3. **Run setup** on the mini:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/wuguishifu/homelab/main/hosts/mini/setup.sh | bash
   ```

   It installs `Brewfile` (Node 24, the Infisical CLI), names the machine in `~/.homelab/host`,
   clones this repo to `~/.homelab/repo`, and starts the reconciler. If the machine needs its own
   settings, add `overrides/<host>/`.

## Operating

```sh
tail -f ~/.homelab/logs/reconcile.log                  # what the reconciler did
tail -f ~/.homelab/logs/<name>.log                     # a service's output
launchctl print gui/$(id -u)/dev.wuguishifu.homelab.svc.<name> | grep -E 'state|pid'
launchctl kickstart -k gui/$(id -u)/dev.wuguishifu.homelab.svc.<name>   # restart one service
bash ~/.homelab/repo/hosts/mini/reconcile.sh           # reconcile now instead of waiting
```

## Services

- **transcription-worker**: speech-to-text (whisper.cpp on Metal) as a BullMQ worker. It takes
  jobs from sol's Redis at `redis.wuguishifu.dev:6379` (over Tailscale) and reads audio from S3
  (garage); callers use universe's transcription client. It listens on no ports. Speaker
  diarization runs pyannote (on Metal) from a uv-managed Python env that `pre-start.sh` installs
  from the release; downloading its model needs `HF_TOKEN` in Infisical at `/platform/huggingface`,
  from a Hugging Face account that has accepted the terms of
  `pyannote/speaker-diarization-community-1`.
- **ffmpeg-worker**: ffmpeg jobs (mostly VideoToolbox encodes, which sol's CPU can't do) as a
  BullMQ worker. Like transcription-worker it takes jobs from sol's Redis and listens on no ports:
  each job downloads its inputs from S3 (garage) into `$SERVICE_DATA/work`, runs its ffmpeg steps
  and uploads the outputs. Callers use universe's ffmpeg client. ffmpeg itself is Homebrew's
  `ffmpeg-full` (keg-only, so `config.env` points at its bin).
- **embeddings-worker**: text embeddings for semantic search (Qwen3-Embedding 0.6B 8-bit on MLX)
  as a BullMQ worker, in its `text` role (`embeddings-queue`). Like the others it takes jobs from
  sol's Redis and listens on no ports; it needs nothing but Redis. Callers use universe's
  embeddings client. The worker keeps the embedder (a uv-managed Python env) running as a child
  process, so the model loads once. `pre-start.sh` installs that env from the release and downloads
  the model, which is public, at `EMBEDDING_MODEL_REVISION` (`service.env`). When bumping the
  revision, change `EMBEDDING_MODEL` in `config.env` too: consumers compare it to decide when to
  re-embed, and `pre-start.sh` refuses to start if the two disagree.
- **embeddings-image-worker**: the same release as embeddings-worker, in its `image` role
  (`embeddings-image-queue`): image embeddings with Qwen3-VL-Embedding 2B (bfloat16), and the text
  queries that search them. Keep its `release` in step with embeddings-worker's, since both serve
  the one embeddings client. It reads the images from S3 (production Garage) with the shared
  universe key in `/platform/s3`, like the other workers. `pre-start.sh` installs the
  embedder with its `vision` extra and downloads the model's weights, tokenizer, image processor
  config and chat template. It holds ~4.3GB of weights, and `EMBEDDER_MEMORY_LIMIT_MB` keeps MLX's
  cache from growing past ~6GB. `EMBEDDING_IMAGE_MAX_PIXELS` is part of the model's version (the
  worker reports it in `model`), so changing it means consumers re-embed every image.

  Before its first start, create the `insights-images` bucket on production Garage and grant the
  `/platform/s3` key read and write on it (`garage bucket allow --read --write insights-images
  --key <that key>`; see `GARAGE.md` for the commands). insights-discord-bot (which makes the
  copies) and janktm-service (which signs thumbnail URLs) use the same key.
