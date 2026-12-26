# Bootstrap

Everything in this repo is managed by ArgoCD via GitOps. These are the one-time manual steps to get the cluster running from scratch.

## 1. Install k3s

```sh
curl -sfL https://get.k3s.io | sh -
```

## 2. Set up kubeconfig

**On the server:**

```sh
mkdir -p ~/.kube
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config

# Verify the node is ready
kubectl get nodes
```

**On your Mac (remote access via Tailscale):**

```sh
# Copy the kubeconfig from the server
scp user@<tailscale-ip>:~/.kube/config ~/.kube/config-homelab

# Replace the loopback address with the server's Tailscale IP
sed -i '' 's/127.0.0.1/<tailscale-ip>/g' ~/.kube/config-homelab

export KUBECONFIG=~/.kube/config-homelab
kubectl get nodes
```

## 3. Install ArgoCD

```sh
kubectl create namespace argocd
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.3.19/manifests/install.yaml

# Wait for ArgoCD to be ready
kubectl -n argocd wait --for=condition=available deployment/argocd-server --timeout=120s
```

ArgoCD isn't managed by ArgoCD: its version is whatever was last applied here, so it's pinned rather
than `stable`. To upgrade, run the same `kubectl apply` with the new version (and update it here),
then restart argocd-server once `argocd-config` is Synced again:

```sh
kubectl -n argocd get application argocd-config   # wait for Synced
kubectl -n argocd rollout restart deploy/argocd-server
```

The apply empties the `data` that `argocd-config` sets in `argocd-cm`, `argocd-rbac-cm` and
`argocd-cmd-params-cm` (SSO, RBAC, `server.insecure`) until ArgoCD's self-heal writes it back, about
20 seconds later. Everything else picks the settings up live, but argocd-server reads
`server.insecure` only at startup, so if it started in that gap it serves TLS behind Traefik and the
UI fails with `ERR_TOO_MANY_REDIRECTS` until it's restarted.

Stay on v3.3.7 or later: before that, the repo-server's `copyutil` init container ran `ln -s`, which
fails when sol reboots (the pod's volumes survive, so the link already exists), leaving
`argocd-repo-server` crashlooping and every app showing `connection refused` on port 8081.

## 4. Create bootstrap secrets

These are the only secrets ever created manually. Everything else will be managed by Infisical after it is running.

### Cloudflare API token (for cert-manager)

In the Cloudflare dashboard go to **My Profile → API Tokens → Create Token** with these permissions:

- `Zone > Zone > Read` — All zones (or specific: `wuguishifu.dev`)
- `Zone > DNS > Edit` — Specific zone: `wuguishifu.dev`

```sh
kubectl create namespace cert-manager

kubectl create secret generic cloudflare-api-token \
  --namespace cert-manager \
  --from-literal=api-token=<YOUR_TOKEN_HERE>
```

> This secret is temporary. Once Infisical is running it will be replaced by the `InfisicalSecret` in `manifests/infisical-secrets/cloudflare.yaml`.

### Database credentials

Used by the Bitnami PostgreSQL and Redis Helm charts for auth. Both charts live in the `databases` namespace.

```sh
kubectl create namespace databases

POSTGRES_PASS=$(openssl rand -base64 24 | tr -d '=+/')
POSTGRES_ADMIN_PASS=$(openssl rand -base64 24 | tr -d '=+/')
REDIS_PASS=$(openssl rand -base64 24 | tr -d '=+/')

kubectl create secret generic database-credentials \
  --namespace databases \
  --from-literal=POSTGRES_ADMIN_PASSWORD="${POSTGRES_ADMIN_PASS}" \
  --from-literal=POSTGRES_PASSWORD="${POSTGRES_PASS}" \
  --from-literal=REDIS_PASSWORD="${REDIS_PASS}"
```

> Save the generated values in a password manager. They cannot be recovered if lost.

### Infisical bootstrap credentials

Uses the passwords generated above. The connection strings use cross-namespace DNS to reach postgres and redis in the `databases` namespace.

```sh
kubectl create namespace infisical

kubectl create secret generic infisical-secrets \
  --namespace infisical \
  --from-literal=ENCRYPTION_KEY=$(openssl rand -hex 16) \
  --from-literal=AUTH_SECRET=$(openssl rand -base64 32) \
  --from-literal=DB_CONNECTION_URI="postgresql://infisical:${POSTGRES_PASS}@postgresql.databases.svc.cluster.local:5432/infisicalDB" \
  --from-literal=REDIS_URL="redis://:${REDIS_PASS}@redis-master.databases.svc.cluster.local:6379/0" \
  --from-literal=SITE_URL="https://infisical.wuguishifu.dev"
```

## 5. Add a DNS record in Cloudflare

Add an **A record** in Cloudflare for `wuguishifu.dev`:

- Name: `*` (wildcard, covers all subdomains)
- IPv4: your machine's Tailscale IP (`tailscale ip -4`)
- Proxy status: **DNS only** (grey cloud — Cloudflare cannot proxy Tailscale IPs)

## 6. Push the repo and apply the root app

```sh
git add -A && git commit -m "bootstrap homelab" && git push

kubectl apply -f apps/root.yaml
```

ArgoCD will discover all `apps/*.yaml` files and reconcile everything in sync-wave order:

| Wave | Apps                                                                            |
| ---- | ------------------------------------------------------------------------------- |
| 0    | cert-manager                                                                    |
| 1    | cert-manager-config (ClusterIssuer), postgresql, redis                          |
| 2    | argocd-config (ingress + TLS), infisical, infisical-operator (secrets-operator) |
| 3    | infisical-secrets (InfisicalSecret CRDs)                                        |

## 7. Get the initial ArgoCD admin password

```sh
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d && echo
```

Log in at `https://argocd.wuguishifu.dev` with username `admin` and the password above. Change it immediately via **User Info → Update Password**.

---

## Post-install: Configure Infisical machine identity

Once `https://infisical.wuguishifu.dev` is up and you have created your admin account:

1. Create a project named `homelab`
2. Go to **Access Control → Machine Identities → Create**
3. Name it `k8s-operator`, choose **Universal Auth**
4. Copy the **Client ID** and **Client Secret**
5. In the project, grant the machine identity **Secrets → Read** permission
6. Add the Cloudflare token as a secret:
   - Environment: `prod`
   - Path: `/cert-manager`
   - Key: `api-token`
   - Value: your Cloudflare API token

Then create the machine identity secret in Kubernetes:

```sh
kubectl create secret generic infisical-machine-identity \
  --namespace infisical-operator-system \
  --from-literal=clientId=<CLIENT_ID> \
  --from-literal=clientSecret=<CLIENT_SECRET>
```

Once the `InfisicalSecret` is syncing (verify with `kubectl get infisicalsecret -A`), delete the temporary Cloudflare secret:

```sh
kubectl delete secret cloudflare-api-token -n cert-manager
```

The operator will recreate it from Infisical within 60 seconds. From this point on, all new secrets go into Infisical — add an `InfisicalSecret` manifest to `manifests/infisical-secrets/` and ArgoCD handles the rest.

---

## Post-install: Private ghcr images

Some images (e.g. `ghcr.io/wuguishifu/universe/*`) are private. Two things need to authenticate with ghcr, both using the same GitHub **classic** PAT with only the `read:packages` scope (fine-grained tokens do not work for ghcr registry auth). Create it at **GitHub → Settings → Developer settings → Personal access tokens (classic)**.

### 1. Node pull auth (k3s)

Lets the kubelet pull private images. On the server:

```sh
sudo tee /etc/rancher/k3s/registries.yaml > /dev/null <<EOF
configs:
  ghcr.io:
    auth:
      username: wuguishifu
      password: <PAT>
EOF

sudo systemctl restart k3s
```

> `registries.yaml` is node-local config and never stored in Git. Restarting k3s does not disrupt running pods.

### 2. argocd-image-updater registry auth

Lets the image updater query ghcr for new digests of the images that aren't built in universe (without this, auto-update of private images silently does nothing). In Infisical, add:

- Environment: `prod`
- Path: `/ghcr`
- Key: `creds`
- Value: `wuguishifu:<PAT>`

The `InfisicalSecret` in `manifests/infisical-secrets/ghcr-credentials.yaml` syncs this into the `argocd` namespace, and the image updater reads it via the `registries` config in `apps/sol/system/argocd-image-updater.yaml`.

---

## Post-install: ArgoCD webhook

GitHub tells ArgoCD about every push to this repo, so it syncs right away. Without this, or if a
delivery fails, ArgoCD still notices by polling every few minutes.

Do these in order. Until step 3, ArgoCD accepts webhooks without checking them, so the endpoint
shouldn't be public yet.

1. **Secret:** copy a new one with `openssl rand -hex 32 | tr -d '\n' | pbcopy`, and add it in
   Infisical:

   - Project: `homelab`
   - Environment: `prod`
   - Path: `/argocd/webhook`
   - Key: `GITHUB_WEBHOOK_SECRET`

2. **Check it synced** (`manifests/infisical-secrets/argocd-webhook.yaml`):

   ```sh
   kubectl get secret argocd-webhook -n argocd
   ```

3. **Point ArgoCD at it.** ArgoCD only looks in `argocd-secret`, which it creates itself and isn't in
   Git. The value is a reference that ArgoCD resolves, so keep the single quotes:

   ```sh
   kubectl patch secret argocd-secret -n argocd --type merge \
     -p '{"stringData":{"webhook.github.secret":"$argocd-webhook:GITHUB_WEBHOOK_SECRET"}}'
   ```

4. **Make the endpoint public.** Add a public hostname on the tunnel (Cloudflare dashboard → Zero
   Trust → Networks → Tunnels → `sol` → Public Hostname). The path is what keeps the rest of ArgoCD
   private:

   - Hostname: `argocd-webhook.wuguishifu.dev`
   - Path: `^/api/webhook$`
   - Service: `HTTP`, `argocd-server.argocd.svc.cluster.local:80`

   The first of these should print 404 and the second 400:

   ```sh
   curl -s -o /dev/null -w '%{http_code}\n' https://argocd-webhook.wuguishifu.dev/
   curl -s -o /dev/null -w '%{http_code}\n' -X POST https://argocd-webhook.wuguishifu.dev/api/webhook
   ```

5. **Add the webhook on GitHub**, with the same secret:

   ```sh
   SECRET=$(kubectl get secret argocd-webhook -n argocd -o jsonpath='{.data.GITHUB_WEBHOOK_SECRET}' | base64 -d)
   gh api repos/wuguishifu/homelab/hooks -f name=web -F active=true -f 'events[]=push' \
     -f 'config[url]=https://argocd-webhook.wuguishifu.dev/api/webhook' \
     -f 'config[content_type]=json' -f "config[secret]=$SECRET" --jq .id
   ```

   Its deliveries are listed under the repo's Settings → Webhooks.

To change the secret, update it in Infisical and in the GitHub webhook. ArgoCD picks up the new value
by itself.

---

## Adding a node

The cluster has one server (sol) and agents: luna for side projects, and terra on the
NAS's LAN. The nodes talk over Tailscale, not the LAN, because the agents aren't all on sol's LAN: each node's
`node-ip` is its Tailscale IP and flannel's VXLAN runs on `tailscale0`. If the tailnet has ACLs,
the nodes need to reach each other on TCP 6443 (agent → server), TCP 10250 (kubelet) and UDP 8472
(flannel VXLAN).

### 1. Move the server onto Tailscale (once)

Skip this if `kubectl get node sol -o wide` already shows the Tailscale IP as `INTERNAL-IP`.

On sol, add to `/etc/rancher/k3s/config.yaml` (next to the existing `tls-san`):

```yaml
node-ip: 100.110.46.33
flannel-iface: tailscale0
```

Then make k3s start after Tailscale, since `tailscale0` has to exist for flannel to start (k3s
retries every few seconds until it does):

```sh
sudo mkdir -p /etc/systemd/system/k3s.service.d
sudo tee /etc/systemd/system/k3s.service.d/tailscale.conf > /dev/null <<EOF2
[Unit]
After=tailscaled.service
Wants=tailscaled.service
EOF2
sudo systemctl daemon-reload
sudo reboot
```

Reboot rather than restarting k3s: the pod MTU drops from 1450 to 1230 (`tailscale0`'s 1280 minus
VXLAN's 50), and pods only pick up the new MTU when they're recreated. QUIC doesn't work from a pod
at that MTU (its first packets are 1280 bytes), which is why cloudflared uses `--protocol http2`. Afterwards, check that
`kubectl get node sol -o wide` shows `100.110.46.33` and that ArgoCD apps come back Healthy. If
`argocd-repo-server` crashloops, delete its pod.

### 2. Join the agent

On sol, get the join token:

```sh
sudo cat /var/lib/rancher/k3s/server/node-token
```

On the new node (luna shown; use its own Tailscale IP from `tailscale ip -4`), write the config
before installing so the taint is there from the start. Without it, the scheduler could move any
unpinned pod onto the node before it's tainted:

```sh
sudo mkdir -p /etc/rancher/k3s
sudo tee /etc/rancher/k3s/config.yaml > /dev/null <<EOF2
node-ip: 100.127.52.37
flannel-iface: tailscale0
node-taint:
  - wuguishifu.dev/projects=true:NoSchedule
EOF2

sudo mkdir -p /etc/systemd/system/k3s-agent.service.d
sudo tee /etc/systemd/system/k3s-agent.service.d/tailscale.conf > /dev/null <<EOF2
[Unit]
After=tailscaled.service
Wants=tailscaled.service
EOF2

# Match the server's version (kubectl get nodes).
curl -sfL https://get.k3s.io | K3S_URL=https://100.110.46.33:6443 K3S_TOKEN=<token> \
  INSTALL_K3S_VERSION=v1.34.6+k3s1 sh -
```

The images are public, so the agent needs no `registries.yaml`. If an app uses a private image,
copy sol's `/etc/rancher/k3s/registries.yaml` (see "Private ghcr images") to the node and run
`sudo systemctl restart k3s-agent`.

Check it:

```sh
kubectl get nodes -o wide                   # luna Ready, INTERNAL-IP its Tailscale IP
kubectl describe node luna | grep Taints    # wuguishifu.dev/projects=true:NoSchedule
kubectl -n media-tools get pods -o wide     # media-tools running on luna
```

A new node also needs its own component (copy `manifests/components/luna` and change the name) and
`apps/<node>/` folder. If it already runs its own firewall rules (terra's are in
`/etc/iptables/rules.v4`, for WireGuard), don't run `netfilter-persistent save` once k3s is on it: that
would save k3s's rules too and restore stale ones at boot.

To put an app on the node, see "Nodes" in `AGENTS.md`.
