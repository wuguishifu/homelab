# webhooks-gateway-service

webhooks-gateway-service (universe `platform/webhooks-gateway/service`) gets development webhooks
to dev instances. Providers are pointed at
`https://webhooks-gateway.wuguishifu.dev/webhooks/<service>/<endpoint>`, each dev instance registers
the URL it can be reached at, and the gateway forwards every webhook, byte for byte, to every
instance registered for `<service>`. How it works is in the service's README in universe.

It's public, because webhook providers call it from the internet: a Cloudflare Tunnel route straight
to the Service, with no Ingress, Authelia or Cloudflare Access (providers can't sign in). The
webhooks themselves need no token, since providers sign their own payloads. Registering does:

```plaintext
provider ─► webhooks-gateway.wuguishifu.dev/webhooks/finance-service/... ─► Cloudflare Tunnel
                                                                          ─► webhooks-gateway-service:80
dev instance ─► POST /register   { serviceName, serviceBaseUrl, uid }    every 30s, Bearer API_TOKEN
                POST /deregister { serviceName, uid }                     on shutdown (optional)

webhooks-gateway-service ─► <serviceBaseUrl>/<endpoint>   (from the pod, over the tailnet)
```

Registrations and the forward queue (`webhooks-gateway-queue:webhooks-gateway-forward`, in Bull
Board) are in the shared Redis, so the pod is stateless. A registration expires 35 seconds after
its last heartbeat.

Image Updater pins the `webhooks-gateway-service` image's digest, so publishing a new image (merging
to universe `main`, or **Deploy Server App** → `platform/webhooks-gateway/service`) rolls it out.

## Secrets

Infisical `universe` project, `prod` environment. The app reads the same paths as its
`secretsPaths` in universe (`environment-config.json`), each synced to its own Secret and loaded in
this order, so a key in a later path wins:

| Path                                 | Secret                             | Keys        |
| ------------------------------------ | ---------------------------------- | ----------- |
| `/platform/redis`                    | `webhooks-gateway-service-redis`   | `REDIS_URL` |
| `/platform/webhooks-gateway/service` | `webhooks-gateway-service-secrets` | `API_TOKEN` |

`API_TOKEN` is what dev instances send to `/register` and `/deregister` (e.g. `openssl rand -hex 32`).
Anyone with it can register an address and receive webhooks, or make the gateway send requests to
anything the pod can reach, so treat it like a password. Put it in `dev` too, for running the
gateway locally and for dev instances to register with.

## Before the first deploy

- [ ] `API_TOKEN` is in Infisical's `prod` environment at `/platform/webhooks-gateway/service`.
- [ ] The image has been built (universe merged to `main`, or **Deploy Server App** →
      `platform/webhooks-gateway/service`). Until then the pod is in `ImagePullBackOff`.
- [ ] A public hostname on the tunnel (Cloudflare dashboard → Zero Trust → Networks → Tunnels →
      the tunnel → Public Hostname): `webhooks-gateway.wuguishifu.dev`, service `HTTP`,
      `webhooks-gateway-service.webhooks-gateway-service.svc.cluster.local:80`. Its proxied CNAME
      overrides the tailnet wildcard, so the name resolves to Cloudflare from everywhere, the
      tailnet included; dev instances register through it too.
- [ ] Bull Board restarted to pick up the new `webhooks-gateway-queue` prefix:
      `kubectl -n bull-board rollout restart deploy/bull-board`.

## Registering a dev instance

`serviceBaseUrl` is fetched from the pod, so it has to be reachable from inside the cluster:

- **Use the machine's Tailscale IP** (`http://100.x.y.z:<port>`, from `tailscale ip -4`). Pods reach
  tailnet IPs through their node's Tailscale: luna's for this app, sol's for the hourly database
  backup, which reaches the NAS this way.
- **MagicDNS names (`<machine>.<tailnet>.ts.net`) may not resolve.** CoreDNS forwards to sol's
  upstream resolver, not Tailscale's `100.100.100.100`. To use names, add a server block to
  `manifests/coredns-config/` (untested here):

  ```yaml
  tailnet.server: |
    <tailnet>.ts.net:53 {
      errors
      cache 30
      forward . 100.100.100.100
    }
  ```

- The dev server has to listen on `0.0.0.0` (or the Tailscale interface), not just `localhost`, and
  the machine's firewall has to let tailnet traffic in on that port.

```sh
curl -s -X POST https://webhooks-gateway.wuguishifu.dev/register \
  -H "Authorization: Bearer $API_TOKEN" -H 'Content-Type: application/json' \
  -d '{"serviceName":"finance-service","serviceBaseUrl":"http://100.x.y.z:3013","uid":"my-laptop"}'
# {"ttlSeconds":35}; repeat every 30s to stay registered
```

## Checking it

```sh
kubectl -n webhooks-gateway-service logs -f deploy/webhooks-gateway-service
# "Fanning out POST /finance-service/... to my-laptop", then "Forwarded ..." or the failed attempt
curl -si -X POST https://webhooks-gateway.wuguishifu.dev/webhooks/finance-service/ping -d '{}'
# always 200 once queued, even with nothing registered ("Dropping ...: no instances registered")
curl -si -X POST https://webhooks-gateway.wuguishifu.dev/register   # 401 without the token
# whether the pod can resolve a MagicDNS name
kubectl -n webhooks-gateway-service exec deploy/webhooks-gateway-service -- \
  node -e "require('dns').lookup(process.argv[1], console.log)" <machine>.<tailnet>.ts.net
```

Registrations are the `webhooks-gateway:service-registry:<serviceName>:<uid>` keys in Redis
(RedisInsight); deleting one unregisters that instance until its next heartbeat.
