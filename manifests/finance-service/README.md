# finance-service

finance-service (universe `projects/finance/service`) is the backend for finance-web, the finance
dashboard, which runs on Vercel. It links institutions through Plaid, keeps their access tokens
(AES-256-GCM encrypted with `PLAID_TOKEN_KEY`), balances and transactions in the `finance` schema of
the `universe` database, and syncs every item every 6 hours. How it works is in the service's README
in universe.

finance-web's server calls it at `https://finance-service.wuguishifu.dev`. That hostname is a
Cloudflare Tunnel route straight to the Service, with no Ingress and no Authelia:

```plaintext
browser ─► finance-web (Vercel) ─► finance-service.wuguishifu.dev ─► Cloudflare Tunnel
              server actions          Cloudflare Access (service token)   ─► finance-service:80
```

Every route but `/api/health` and `/api/version` needs `Authorization: Bearer <Convex Auth JWT>`
from a user with the `finance` grant: the service checks the JWT against prod Convex's JWKS, then
asks Convex about the grant. finance-web forwards the signed-in user's token, so even finance-web's
server can't act as a user without their session. Cloudflare Access in front is a second layer:
finance-web sends a service token (`CF_ACCESS_CLIENT_ID` / `CF_ACCESS_CLIENT_SECRET` in universe
`/projects/finance/web`).

Image Updater pins the `finance-service` image's digest, so publishing a new image (merging to
universe `main`, or **Deploy Server App** → `projects/finance/service`) rolls it out. It runs as one
replica with `Recreate` rollouts, since the scheduled sync runs in the pod.

Its tables are created by universe-db's migrations (`0007_finance`, `0008_finance_transactions`;
wave 4), which is why this app is in wave 5.

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), plus `/platform/convex/app` for prod
Convex's URLs, each synced to its own Secret and loaded in this order, so a key in a later path
wins:

| Path                        | Secret                     | Keys                                                  |
| --------------------------- | -------------------------- | ----------------------------------------------------- |
| `/platform/postgres`        | `finance-service-postgres` | `UNIVERSE_DB_CONNECTION_STRING`                       |
| `/projects/finance/common`  | `finance-service-common`   | `PLAID_CLIENT_ID`, `PLAID_CLIENT_SECRET`, `PLAID_ENV` |
| `/platform/convex/app`      | `finance-service-convex`   | `CONVEX_URL`, `CONVEX_SITE_URL`                       |
| `/projects/finance/service` | `finance-service-secrets`  | `PLAID_TOKEN_KEY`                                     |

- `PLAID_ENV` must match the secret: Plaid issues a different `PLAID_CLIENT_SECRET` per environment.
- `PLAID_TOKEN_KEY` is 32 random bytes, base64 (`openssl rand -base64 32`), different from `dev`'s.
  Losing or changing it makes every stored access token unreadable, and every institution has to
  be linked again. Keep a copy outside Infisical (e.g. Vaultwarden), and never next to the database
  backups, which hold the ciphertexts.
- `CONVEX_SITE_URL` is Convex Auth's JWT issuer. It has to be the deployment finance-web signs in
  with, or every request is a 401.

## Before the first deploy

- [ ] The secrets above are in Infisical's `prod` environment.
- [ ] universe-db has run the finance migrations (the `universe-db-migrations` image published from
      the same universe merge).
- [ ] The image has been built (universe merged to `main`, or **Deploy Server App** →
      `projects/finance/service`). Until then the pod is in `ImagePullBackOff`.
- [ ] A public hostname on the tunnel (Cloudflare dashboard → Zero Trust → Networks → Tunnels →
      the tunnel → Public Hostname): `finance-service.wuguishifu.dev`, service `HTTP`,
      `finance-service.finance-service.svc.cluster.local:80`. Its proxied CNAME overrides the
      tailnet wildcard.
- [ ] A Cloudflare Access application for `finance-service.wuguishifu.dev` with a **Service Auth**
      policy for finance-web's service token, so nothing else reaches the service.
- [ ] finance-web on Vercel has `FINANCE_SERVICE_URL=https://finance-service.wuguishifu.dev` and
      the service token.

## Checking it

```sh
kubectl -n finance-service logs -f deploy/finance-service
# 401 from the service, or Access's 403 if the policy is on and no token is sent
curl -si https://finance-service.wuguishifu.dev/api/overview \
  -H "CF-Access-Client-Id: $CF_ACCESS_CLIENT_ID" -H "CF-Access-Client-Secret: $CF_ACCESS_CLIENT_SECRET"
# in-cluster, past Access
kubectl -n finance-service exec deploy/finance-service -- \
  node -e "fetch('http://localhost:3013/api/version').then(r => r.text()).then(console.log)"
```

A failed sync is logged with the item, and sets its status in the app (`login_required` means it
needs reconnecting in Settings).
