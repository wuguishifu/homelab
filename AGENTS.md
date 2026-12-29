# Homelab — Agent Guide

This repo is a GitOps homelab running on a k3s cluster of three machines: `sol`, the server, `luna`, a worker for side projects, and `terra`, a worker on the NAS's LAN. ArgoCD runs on sol and watches this repo to reconcile the cluster.

## Stack

| Component                  | Role                                                                 |
| -------------------------- | -------------------------------------------------------------------- |
| k3s                        | Lightweight Kubernetes: sol (server), luna and terra (agents)        |
| Traefik                    | Ingress controller (bundled with k3s)                                |
| cert-manager               | Automatic TLS via Let's Encrypt (Cloudflare DNS-01 challenge)        |
| ArgoCD                     | GitOps — watches this repo, syncs everything                         |
| Infisical                  | Self-hosted secrets manager                                          |
| Infisical secrets-operator | Syncs secrets from Infisical → Kubernetes `Secret` objects           |
| Authelia                   | SSO: OIDC provider and Traefik forward-auth at `auth.wuguishifu.dev` |

The server is reachable over Tailscale only — no inbound ports are open. DNS for `wuguishifu.dev` is managed by Cloudflare with a wildcard A record pointing to the server's Tailscale IP (DNS only, not proxied). The public apps are mcp-service (`mcp.wuguishifu.dev`, behind its own OAuth sign-in; see `manifests/mcp-service/README.md`) and finance-service (`finance-service.wuguishifu.dev`, behind Cloudflare Access and a Convex Auth JWT, for finance-web on Vercel; see `manifests/finance-service/README.md`) and clipper-service (`clipper-api.wuguishifu.dev`, for the Clipper desktop app and clipper-web on Vercel; every route checks a Convex Auth JWT or its API token; see `manifests/clipper-service/README.md`) and webhooks-gateway-service (`webhooks-gateway.wuguishifu.dev`, receives dev webhooks and forwards them to dev instances on the tailnet; registering needs its API token; see `manifests/webhooks-gateway-service/README.md`) and memories-service (`memories-api.wuguishifu.dev`, the memories family photo library's backend for memories-web; every library route checks a Convex Auth JWT and the user's `memories` grant; see `manifests/memories-service/README.md`). ArgoCD's UI is tailnet-only, but its GitHub webhook endpoint is public (`argocd-webhook.wuguishifu.dev`, only the path `/api/webhook`; GitHub signs each request; see "Post-install: ArgoCD webhook" in `BOOTSTRAP.md`). A `cloudflared` Deployment in the cluster runs a Cloudflare Tunnel (an outbound connection to Cloudflare's edge) for exposing an app publicly: a tunnel public hostname gets a proxied CNAME that overrides the wildcard, and routes straight to the app's Service (bypassing Traefik). The tunnel is token-managed, so its routes live in the Cloudflare dashboard, not this repo.

## Nodes

- **sol** runs the control plane and everything the rest depends on: ArgoCD, Infisical,
  cert-manager, Authelia, CoreDNS, Traefik, cloudflared, the databases, Garage and Beszel.
  notifications-service stays here too, because ArgoCD's alerts go through it: on luna, luna going
  down would take out the alert saying so. Pods land on sol by default.
- **luna** runs the side projects: analytics-service, clipper-service, finance-service,
  insights-discord-bot, jankbot, janktm-service, mcp-service, media-tools, memories-service,
  postgres-backups-service, thermo-automation, the universe-db migration Job and
  webhooks-gateway-service. It has the taint `wuguishifu.dev/projects=true:NoSchedule`, so only
  pods that opt in run there. An app opts in by listing the `manifests/components/luna` component
  in its `kustomization.yaml`, which pins every Deployment and Job in it to luna and tolerates the
  taint:

  ```yaml
  components:
    - ../components/luna
  ```

- **terra** (a 2018 Mac mini on Ubuntu Server) runs what moves a lot of data to or from the NAS:
  backups-worker. It's on the NAS's LAN, which sol and luna aren't. It has the same taint as luna,
  and apps opt in the same way with the `manifests/components/terra` component. Its disk is small
  (113 GB), so don't put anything there that stores much. It also has Docker and a WireGuard server
  (`wg0`) from before it joined.

An app's `Application` lives under `apps/<node>/` and carries a `node: <node>` label (e.g. `apps/luna/`
and `node: luna`), so the ArgoCD UI can filter by machine (**Labels** in the Applications sidebar,
e.g. `node=luna`). The folder and label only describe; the component is what places the pods, so
keep all three in step.

The nodes talk to each other over Tailscale (each node's `node-ip` is its Tailscale IP and flannel
runs on `tailscale0`), because terra isn't on sol's LAN and luna isn't always. That leaves pods an MTU of 1230,
which is too small for QUIC, so anything in a pod that speaks QUIC (cloudflared) has to use TCP. Ingress stays on sol: Traefik and
cloudflared don't tolerate the taint, so traffic for an app on luna or terra goes through sol and then
over Tailscale to the node. That's one extra hop, which costs very little. A `hostPath` is per node, so an
app that mounts one has to run on the same node as whatever fills it (media-tools and its users are
all on luna). Joining a node is in `BOOTSTRAP.md`, "Adding a node".

## Repo Structure

```plaintext
apps/                        # ArgoCD Application resources (App-of-Apps pattern, recursive)
  root.yaml                  # Applied once manually — discovers all apps/ recursively
  sol/                       # Apps whose pods run on sol (see Nodes)
    certs/
      cert-manager.yaml
      cert-manager-config.yaml
    infisical/
      infisical.yaml
      infisical-operator.yaml
      infisical-secrets.yaml # Deploys InfisicalSecret CRDs from manifests/infisical-secrets/
    databases/
      postgresql.yaml        # Shared Bitnami PostgreSQL (namespace: databases); tailnet: postgres.wuguishifu.dev:5432
      redis.yaml             # Shared Bitnami Redis (namespace: databases); tailnet: redis.wuguishifu.dev:6379
      redis-dev.yaml         # Development Redis for dev machines (namespace: databases); tailnet: redis-dev.wuguishifu.dev:6380
      postgresql-dev.yaml    # Development PostgreSQL for dev machines (namespace: databases); tailnet: pg-dev.wuguishifu.dev:5433; pgAdmin: `dev`
      pgadmin.yaml
      bull-board.yaml        # Bull Board UI for the BullMQ queues in the shared Redis at bull.wuguishifu.dev
      databases-backup.yaml
    system/
      argocd-config.yaml
      coredns-config.yaml
      authelia.yaml          # SSO at auth.wuguishifu.dev (uses the `authelia` database)
    homelab/
      notifications-service.yaml # universe notifications-service (push notifications to phones; notifications.wuguishifu.dev)
      cloudflared.yaml       # Cloudflare Tunnel connector
      redash.yaml            # Redash at redash.wuguishifu.dev (uses the `redash` database)
      beszel.yaml            # Beszel resource monitoring for sol at beszel.wuguishifu.dev
      forgejo.yaml           # Forgejo private git hosting at git.wuguishifu.dev (uses the `forgejo` database)
  luna/                      # Apps whose pods run on luna; same cluster, so also destination: kubernetes.default.svc
    databases/
      universe-db.yaml       # Runs universe monorepo drizzle migrations on the `universe` database
    homelab/
      thermo-automation.yaml # universe thermo-automation-service (Daikin thermostats; uses the `universe` database)
      jankbot.yaml           # jankbot Discord bot (core, stitcher, and one gateway per voice bot)
      media-tools.yaml       # ffmpeg/ffprobe/yt-dlp in /opt/media-tools on luna, for other apps to mount
      analytics-service.yaml # universe analytics-service (uses the `universe` database)
      clipper-service.yaml   # universe clipper-service (finds moments in Medal clips with Gemini; uses the `universe` database)
      janktm-service.yaml    # universe janktm-service (janktm photo album and search for janktm-web; uses the `universe` database; public through the Cloudflare Tunnel)
      memories-service.yaml  # universe memories-service (memories family photo library with shared albums; uses the `universe` database; public at memories-api.wuguishifu.dev)
      postgres-backups-service.yaml # universe postgres-backups-service (hourly and daily dumps of the universe database to R2; postgres-backups.wuguishifu.dev; namespace `backups`)
      mcp-service.yaml       # universe mcp-service (MCP server for claude.ai/Claude Code; public at mcp.wuguishifu.dev)
      finance-service.yaml   # universe finance-service (Plaid; finance-web's backend; uses the `universe` database)
      webhooks-gateway-service.yaml # universe webhooks-gateway-service (fans dev webhooks out to registered dev instances; public at webhooks-gateway.wuguishifu.dev)
      insights-discord-bot.yaml # universe insights-discord-bot (indexes Discord messages for semantic search; namespace `insights`; uses the `universe` database)
  terra/                     # Apps whose pods run on terra, on the NAS's LAN
    homelab/
      backups-worker.yaml    # universe backups-worker (copies Garage objects into AWS Deep Archive; namespace `backups`)

manifests/                   # Kubernetes manifests applied by ArgoCD apps
  components/luna/           # Kustomize component that puts an app's Deployments and Jobs on luna
  components/terra/          # The same for terra
  argocd-config/             # ArgoCD ingress, insecure mode, SSO (argocd-cm, argocd-rbac-cm), health checks and alerts (argocd-notifications-cm)
  coredns-config/            # coredns-custom: in-cluster rewrites for *.wuguishifu.dev names (redis, postgres, auth)
  authelia/                  # Authelia config, Deployment, tailnet Ingress and the forward-auth Middleware
  cert-manager-config/       # ClusterIssuer (letsencrypt-prod, Cloudflare DNS-01)
  infisical-secrets/         # InfisicalSecret CRDs — one file per secret group
  thermo-automation/         # Deployment, Service and tailnet Ingress for thermo-automation
  jankbot/                   # jankbot-core, jankbot-stitcher and the jankbot-gateway Deployments
  media-tools/               # media-tools Deployment (hostPath /opt/media-tools on luna) and how to mount it
  analytics-service/         # Deployment, Service and tailnet Ingress for analytics-service
  clipper-service/           # Deployment, Service and tailnet Ingress for clipper-service (public through the Cloudflare Tunnel)
  janktm-service/            # Deployment, Service and tailnet Ingress for janktm-service (public through the Cloudflare Tunnel)
  memories-service/          # Deployment, Service and tailnet Ingress for memories-service (public through the Cloudflare Tunnel)
  backups-worker/            # Deployment + ConfigMap for backups-worker (no HTTP server)
  postgres-backups-service/  # Deployment, Service, tailnet Ingress (behind Authelia) and backup-config.yaml for postgres-backups-service
  notifications-service/     # Deployment, Service and tailnet Ingress for notifications-service
  mcp-service/               # Deployment and Service for mcp-service (public through the Cloudflare Tunnel)
  finance-service/           # Deployment and Service for finance-service (Cloudflare Tunnel, behind Access)
  webhooks-gateway-service/  # Deployment and Service for webhooks-gateway-service (public through the Cloudflare Tunnel)
  insights-discord-bot/      # Deployment + ConfigMap for insights-discord-bot (no HTTP server beyond probes)
  cloudflared/               # Cloudflare Tunnel connector Deployment
  redash/                    # Redash server, scheduler and worker, Service and tailnet Ingress
  beszel/                    # Beszel hub (UI + metric history) and the agent on sol's host network
  forgejo/                   # Forgejo and its backup CronJob (to the NAS's Garage)
  bull-board/                # Bull Board Deployment, Service and tailnet Ingress (queue prefixes in its ConfigMap)
  databases-backup/          # Daily encrypted backup CronJob for the sensitive databases (the universe database is postgres-backups-service's)
  universe-db/               # Migration Job for the `universe` database (see its README)

hosts/                       # Machines outside Kubernetes, managed with their own pull-based reconciler
  mini/                      # The two Mac minis (M4, and `ss-mini`, an M5 Pro): services run natively under launchd (see its README)
  linux/wifi-watchdog/       # systemd service for sol that resets a stuck Wi-Fi card, then reboots; installed by hand (see its README)
```

Not everything runs in k3s: `hosts/mini/` describes services that run natively on two Mac minis
(e.g. transcription-worker, which needs Apple Silicon's GPU). Each mini pulls this repo every
minute and applies it, the same GitOps model as ArgoCD. Both run the same services, sharing the
BullMQ queues; settings for just one go in `hosts/mini/overrides/<host>/`. Their services are
deployed by universe releases too (see below). See `hosts/mini/README.md`.

## Deploying universe apps

Merging to universe's `main` is enough. Once its **Build Server Apps** workflow has published every
app in a release, it pushes one commit here, `build: deploy wuguishifu/universe#<PR>`, that updates:

- the image digests in `manifests/*/.argocd-source-*.yaml`, which ArgoCD applies on top of each
  app's `kustomization.yaml`
- the release tags in `hosts/mini/services/*/release`

It pushes with this repo's `universe releases` deploy key. It only updates images that are already
pinned, so a new app needs its first `.argocd-source-<app>.yaml` written by hand (copy another
app's); without one it runs `:latest` and releases don't roll it out. The apps in a release sync
independently, so a service can start before the migrations released with it have run.

A GitHub webhook tells ArgoCD about each push here, so it syncs right away rather than at its next
poll (see "Post-install: ArgoCD webhook" in `BOOTSTRAP.md`).

To roll back, revert the commit. The next release that includes the app moves it forward again.

Image Updater still updates the images that aren't built in universe (media-tools and
backup-manager), through the annotations on their `Application`s.

`hosts/linux/wifi-watchdog/` is a systemd service for sol, whose Wi-Fi card sometimes gets stuck and
takes the whole cluster offline. Nothing syncs it: after changing it, run its install command again
(see its README).

## Sync Wave Order

Apps deploy in waves to respect dependencies:

| Wave | Apps                                                                                                                                                                                                                                                                                                 |
| ---- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0    | cert-manager                                                                                                                                                                                                                                                                                         |
| 1    | cert-manager-config, coredns-config, postgresql, redis                                                                                                                                                                                                                                               |
| 2    | argocd-config, infisical, infisical-operator                                                                                                                                                                                                                                                         |
| 3    | infisical-secrets, media-tools                                                                                                                                                                                                                                                                       |
| 4    | jankbot, cloudflared, universe-db, redash, beszel, authelia, forgejo, notifications-service, bull-board, webhooks-gateway-service, redis-dev, postgresql-dev                                                                                                                                         |
| 5    | garage-webui (depends on garage), analytics-service, clipper-service, janktm-service, memories-service, backups-worker, postgres-backups-service, thermo-automation, finance-service, insights-discord-bot, and other apps that use the `universe` database, mcp-service (signs in through authelia) |

## Secrets Architecture

Secrets follow a strict hierarchy:

```plaintext
Infisical UI  →  InfisicalSecret CRD  →  Kubernetes Secret  →  App
```

**Two secrets are created manually and never stored in Git:**

- `database-credentials` in `databases` namespace — holds `POSTGRES_ADMIN_PASSWORD`, `POSTGRES_PASSWORD`, and `REDIS_PASSWORD`; used by the Bitnami PostgreSQL and Redis Helm charts for auth
- `infisical-secrets` in `infisical` namespace — bootstraps Infisical itself (ENCRYPTION_KEY, AUTH_SECRET, DB_CONNECTION_URI, REDIS_URL, SITE_URL); uses cross-namespace DNS to reach postgres and redis in `databases`

See `BOOTSTRAP.md` for how these are created.

Everything else goes through Infisical:

1. Add the secret value in the Infisical UI at `https://infisical.wuguishifu.dev`
2. Add an `InfisicalSecret` YAML to `manifests/infisical-secrets/`
3. Push — ArgoCD syncs the CRD and the operator creates the Kubernetes `Secret`

Credentials several apps share live in shared Infisical groups under `/platform/` (e.g.
`/platform/redis`, `/platform/analytics/client`) rather than being copied into each app's path. An
app lists the paths it reads in `secretsPaths` in its universe `environment-config.json`; mirror that
here with one `InfisicalSecret` per path, synced into the app's namespace, and load them with
`envFrom` in the same order (later wins). See `manifests/thermo-automation/` for an example.

The machine identity that allows the operator to authenticate with Infisical is stored in `kubectl secret generic infisical-machine-identity -n infisical-operator-system` (also manually created, never in Git).

## Adding a New App

1. Add a Kubernetes `Application` manifest to `apps/sol/`, `apps/luna/` or `apps/terra/` (by where it runs), using `destination.server: https://kubernetes.default.svc` either way
2. Add manifests to `manifests/<app-name>/` if using files from this repo, or point directly at a Helm chart
3. If the app needs secrets, add an `InfisicalSecret` to `manifests/infisical-secrets/` and the secret value to Infisical
4. Label the `Application` with `node: sol`, `node: luna` or `node: terra`, and if it's luna or terra, add that node's component (see Nodes above)
5. Push — ArgoCD handles the rest

## Alerts

ArgoCD Notifications pushes to the phones through notifications-service (universe's `alerts`
channel) when an app stays Degraded or Missing for 3 minutes, or a sync fails. It covers every
Application through `defaultTriggers`, so a new app needs nothing. The triggers and templates are in
`manifests/argocd-config/argocd-notifications-cm.yaml`; the token comes from
`manifests/infisical-secrets/argocd-notifications.yaml`.

A Deployment or StatefulSet that finished rolling out and then lost pods (a crash loop, a failing
probe) is Degraded because of the health checks in `manifests/argocd-config/argocd-cm.yaml`; the
built-in checks call it Progressing. A rollout that never becomes available is Degraded after its
`progressDeadlineSeconds` (10 minutes by default), so a bad deploy alerts about 13 minutes in. If
notifications-service itself is down, nothing is sent.

To check a trigger or template without waiting for a real outage (the `.json` is an `Application`,
e.g. from `kubectl -n argocd get application <app> -o json` with `.status.health` edited):

```sh
argocd admin notifications trigger run on-unhealthy <app or app.json> \
  --config-map manifests/argocd-config/argocd-notifications-cm.yaml
argocd admin settings resource-overrides health <deployment.json> \
  --argocd-cm-path manifests/argocd-config/argocd-cm.yaml
```
