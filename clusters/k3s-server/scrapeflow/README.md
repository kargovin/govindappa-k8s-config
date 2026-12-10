# ScrapeFlow — Deployment Runbook

## Prerequisites

Before pushing this directory to the GitOps repo, create the following secrets manually on the cluster.
These are **never stored in git** — only `secretKeyRef` references appear in the manifests.

---

## 1. Create Secrets

> **Note:** The `scrapeflow` namespace is managed by `namespace.yaml` and created automatically by Flux.
> However, secrets must exist before the HelmReleases reconcile, so bootstrap the namespace manually first:
> ```bash
> kubectl create namespace scrapeflow
> ```
> Then create the secrets below, then push to git.

### Database credentials

```bash
PG_PASS="your-password-here"

kubectl create secret generic scrapeflow-db-credentials \
  --namespace scrapeflow \
  --from-literal=postgres-password="$PG_PASS" \
  --from-literal=postgres-user=scrapeflow \
  --from-literal=postgres-db=scrapeflow \
  --from-literal=database-url="postgresql+asyncpg://scrapeflow:${PG_PASS}@scrapeflow-postgresql:5432/scrapeflow"
```

### Temporal database credentials

Temporal gets its **own Postgres instance** (`infrastructure/temporal-postgres.yaml`), not databases
on the app one — its schema is owned by `temporal-sql-tool`, not Alembic, and its data is in-flight
work (ScrapeFlow ADR-009 §2a). The Secret holds only user and password; the database names
(`temporal`, `temporal_visibility`) are fixed in the manifest because the Temporal server is
configured with them by name.

```bash
TEMPORAL_PG_PASS="your-password-here"

kubectl create secret generic scrapeflow-temporal-db-credentials \
  --namespace scrapeflow \
  --from-literal=postgres-user=temporal \
  --from-literal=postgres-password="$TEMPORAL_PG_PASS"
```

> ⚠️ **Create this Secret before pushing the manifest.** Flux applies within a minute; without it
> the pod sits in `CreateContainerConfigError` (harmless, recovers once the Secret exists).
>
> ⚠️ **Both databases are created on first boot only**, by the postgres image's entrypoint against an
> empty `PGDATA`. If the pod ever starts with the init ConfigMap missing, `temporal_visibility` is
> never created and mounting it later does nothing. The PVC outlives the StatefulSet, so the reset is
> explicit: `kubectl -n scrapeflow delete pvc data-scrapeflow-temporal-postgresql-0`, then let the
> StatefulSet recreate the pod.
>
> Verify: `kubectl -n scrapeflow exec sts/scrapeflow-temporal-postgresql -- psql -U temporal -l`
> lists both databases; each has 0 tables until the Temporal server's schema init container runs.

### Temporal server

`infrastructure/temporal.yaml` — no Secret of its own; it reads `scrapeflow-temporal-db-credentials`
above. One `temporalio/server` process (all four services, SQL visibility) behind ClusterIP
`scrapeflow-temporal:7233`. A `schema` **init container** (`temporalio/admin-tools`, **same tag as
the server — bump both lines together**) runs `temporal-sql-tool setup-schema`/`update-schema` on
every pod start; it is a no-op once the databases are at the image's version, which is what makes a
tag bump safe. The manifest is `strategy: Recreate` so the old server is gone before the new pod
migrates the schema.

> ⚠️ **`NUM_HISTORY_SHARDS` (4) is immutable after the first start** — it is persisted in
> `cluster_metadata_info`. Changing it means wiping the Temporal database (PVC delete above).
>
> The `temporal` CLI ships in admin-tools, not the server image. Health check from a one-off pod:
>
> ```bash
> kubectl -n scrapeflow run tcli --restart=Never --image=temporalio/admin-tools:1.31.0 --command -- \
>   temporal operator cluster health --address scrapeflow-temporal:7233
> kubectl -n scrapeflow logs tcli      # SERVING
> kubectl -n scrapeflow delete pod tcli
> ```
>
> (`kubectl run --rm -i` loses the output to the pod's own teardown.)
>
> Verify after a bump: `kubectl -n scrapeflow logs deploy/scrapeflow-temporal -c schema` — on an
> up-to-date database it reads `found zero updates from current version <n>` for both databases.
>
> ⚠️ **Do not `kubectl rollout restart` a Flux-managed Deployment** — Flux strips the `restartedAt`
> annotation on its next reconcile, which rolls the Deployment a second time. Use
> `kubectl -n scrapeflow delete pod -l app=scrapeflow-temporal`.
>
> ⚠️ **A replacement pod may exit once with `failed to start ringpop`** (exit 1) and come back on the
> kubelet's restart: it bootstraps the ring from `cluster_membership`, which still lists the previous
> pod's IP. Self-healing, ~90 s. Only investigate if it loops.
> The dynamic config (`scrapeflow-temporal-dynamicconfig`) is re-read live; editing it needs no restart.

### Temporal namespace

`app/temporal-init-job.yaml` — Job `scrapeflow-temporal-init` registers the Temporal namespace
`scrapeflow` (a row in the `temporal` database, not the k8s namespace) with **30-day retention**, or
resets the retention on an existing one — the manifest is the source of truth for it. No Secret; it
talks to `scrapeflow-temporal:7233`. Same admin-tools tag as the server.

> Verify: the tcli pod above with `temporal operator namespace describe --namespace scrapeflow
> --address scrapeflow-temporal:7233` → `WorkflowExecutionRetentionTtl 720h0m0s`.
>
> **Re-run it after the Temporal database is wiped** (or to re-apply retention):
> `kubectl -n scrapeflow delete job scrapeflow-temporal-init`; Flux recreates it on the next reconcile.

### Temporal Web UI

`infrastructure/temporal-ui.yaml` — `temporalio/ui` behind ClusterIP `scrapeflow-temporal-ui:8080`.
**No Ingress, deliberately:** the UI can cancel, terminate, signal and reset any workflow and has no
auth of its own, and every tenant's runs share the one `scrapeflow` namespace. Reach it with:

```bash
kubectl -n scrapeflow port-forward svc/scrapeflow-temporal-ui 8081:8080
# → http://localhost:8081 (opens on the scrapeflow namespace)
```

> The UI image has its own version line (2.x) — it is **not** bumped with the server/admin-tools
> tag. Local port 8081 because the app repo's local compose UI holds 8080; any free port works —
> reads and writes (CSRF-token protected) both verified on a port other than 8080.

### API

`app/api.yaml` — Deployment `scrapeflow-api`: **2 replicas, `RollingUpdate`** (`maxSurge: 1`,
`maxUnavailable: 0`) behind Service `scrapeflow-api` and the ingress. Each pod runs `alembic upgrade
head` on startup under a Postgres advisory lock, so pods that start together migrate one at a time
(a waiter logs `Another process holds the migration lock; waiting for it`).

> ⚠️ **During a rollout an old pod and a new pod serve side by side**, with the new pod's migration
> already applied. A migration that drops or renames a column the running code still reads must be
> split across two releases: stop reading it, then drop it.
>
> Each pod keeps its own WebSocket count, so `WS_MAX_CONNECTIONS_PER_USER` (25) is per pod — a user
> can hold up to 2 × that. Live status reaches every pod (`pg_notify` goes to each listener).
>
> `preStop` sleeps 5 s so Traefik stops routing to a pod before it gets SIGTERM.

### Workflow worker

`app/workflow-worker.yaml` — Deployment `scrapeflow-workflow-worker`: the **api image** (same
`ImagePolicy`, so it follows the api's tag) running `/app/.venv/bin/python -m app.workflows.worker_main`,
polling Temporal task queue `workflow`. No Service — it only dials out to `scrapeflow-temporal:7233`.
No new Secret: it reuses the DB, MinIO and app secrets.

> ⚠️ **`/app/.venv/bin/python`, never bare `python` and not `uv run`** — the image's system
> interpreter has none of the app's packages, and `uv run` as PID 1 ignores a SIGTERM that arrives
> during its own startup, so a stop then waits out the grace period and ends in a SIGKILL. The pod
> also needs the three Fernet keys and `PUBLIC_BASE_URL`: `app.settings` refuses to load without
> them (so does the cleanup CronJob, which runs the same image).
>
> `terminationGracePeriodSeconds: 30` must stay above the worker's 20 s drain on SIGTERM.
>
> Verify: `kubectl -n scrapeflow logs deploy/scrapeflow-workflow-worker` → `Workflow worker started
> … task_queue=workflow`; the Web UI's task queue `workflow` lists the poller.

### HTTP worker (Temporal)

`app/http-worker-temporal.yaml` — Deployment `scrapeflow-http-worker-temporal`: the **http-worker
image** (`ImagePolicy` `scrapeflow-http-worker-policy`) polling task
queue `scrape-http` for the `Scrape` activity. The image's only Deployment since H.1 removed the
NATS-mode one. No Service, no new Secret; **no NATS and no DB env** — Temporal + MinIO only.

> `terminationGracePeriodSeconds: 30` must stay above the worker's 20 s drain on SIGTERM.
>
> Verify: `kubectl -n scrapeflow logs deploy/scrapeflow-http-worker-temporal` → `Temporal worker
> started … task_queue=scrape-http`; the Web UI's task queue `scrape-http` lists the poller.

### LLM worker (Temporal)

`app/llm-worker-temporal.yaml` — Deployment `scrapeflow-llm-worker-temporal`: the **llm-worker
image** (`ImagePolicy` `scrapeflow-llm-worker-policy`) polling task
queues `llm` (`LLMExtract`) and `content` (Clean, Validate). The image's only Deployment since H.1
removed the NATS-mode one. No Service, no new Secret; **no NATS and no DB env** — Temporal + MinIO
+ the LLM-key Fernet key only.

> ⚠️ **`terminationGracePeriodSeconds: 420` must stay above the worker's 400 s drain on SIGTERM**
> (`LLM_GRACEFUL_SHUTDOWN_SECONDS`, sized to one warm-up + request). A rollout with a call in flight
> can take ~7 minutes; a shorter grace period cancels the call and the retry re-bills the user's key.
>
> Verify: `kubectl -n scrapeflow logs deploy/scrapeflow-llm-worker-temporal` →
> `temporal_worker_started … task_queue=llm`; the Web UI's task queue `llm` lists the poller.

### Playwright worker (Temporal)

`app/playwright-worker-temporal.yaml` — Deployment `scrapeflow-playwright-worker-temporal`: the
**playwright-worker image** (`ImagePolicy` `scrapeflow-playwright-worker-policy`) with
polling task queues `scrape-playwright` (`Scrape`) and `crawl` (the crawl's
robots/sitemap/link activities). Headed Chrome under Xvfb. The image's only Deployment since H.1
removed the NATS-mode one. No Service, no new Secret; **no NATS and no DB env** — Temporal + MinIO
+ the credentials Fernet key only.

> ⚠️ **`terminationGracePeriodSeconds: 660` must stay above the worker's 630 s drain on SIGTERM**
> (`PLAYWRIGHT_GRACEFUL_SHUTDOWN_SECONDS`, sized to the 300 s `timeout_seconds` maximum twice over +
> upload). A rollout with a render in flight can take ~11 minutes; an idle pod exits at once.
>
> The container's start is `entrypoint.sh`: Xvfb, then `exec python` as PID 1 — never `xvfb-run` as
> the entrypoint (a dead worker would look healthy).
>
> Verify: `kubectl -n scrapeflow logs deploy/scrapeflow-playwright-worker-temporal` →
> `temporal_worker_started … task_queue=scrape-playwright`; the Web UI's task queue
> `scrape-playwright` lists the poller.

### Delivery worker

`app/delivery-worker.yaml` — Deployment `scrapeflow-delivery-worker`: the **delivery-worker image**
(`ImagePolicy` `scrapeflow-delivery-worker-policy`) polling task queue `delivery` — bucket
deliveries and their undos, email sends, destination tests (ScrapeFlow ADR-015 §4). No Service.
**No DB env and no app secrets** — Temporal, the read-only MinIO user and the destinations key, each
listed explicitly. The NetworkPolicy above applies to it from its first pod.

> ⚠️ **First deploy needs a tag that exists**: a new image has none until a ScrapeFlow `main` push
> builds it (CI job `build-delivery-worker`). The order is: the Secrets, MinIO user, NetworkPolicy
> and the api/workflow-worker env first; then the ScrapeFlow `main` push; then this Deployment and
> its image policy, with `main-STEP2-TAG` replaced by the tag CI just pushed
> (`k4rth/scrapeflow-delivery-worker:main-<ts>-<sha>`). Between the last two steps a delivery
> finds no poller and fails at its 60 s `schedule_to_start`.
>
> `terminationGracePeriodSeconds: 90` must stay above the worker's 75 s drain on SIGTERM.
>
> Verify: `kubectl -n scrapeflow logs deploy/scrapeflow-delivery-worker` → `temporal_worker_started
> … task_queue=delivery`; the Web UI's task queue `delivery` lists the poller;
> `kubectl -n scrapeflow get deploy scrapeflow-delivery-worker -o yaml | grep -c DATABASE_URL` → `0`.

### MinIO credentials

> **Note:** The MinIO official chart requires keys named `rootUser` and `rootPassword` (not `root-user`/`root-password`).

```bash
MINIO_PASS="your-password-here"

kubectl create secret generic scrapeflow-minio-credentials \
  --namespace scrapeflow \
  --from-literal=rootUser=scrapeflow \
  --from-literal=rootPassword="$MINIO_PASS"
```

### App secrets

`scrapeflow-app-secrets` holds **three** keys:

| Key | Purpose | Rotatable? |
|-----|---------|------------|
| `clerk-secret-key` | Clerk backend secret (`sk_test_…` dev / `sk_live_…` prod) — JWT verification + Clerk API calls | Yes — see "Rotating the Clerk secret" below |
| `llm-key-encryption-key` | Fernet key — encrypts users' stored **LLM API keys** at rest (Postgres) | **No** — rotating orphans all existing ciphertext |
| `credentials-encryption-key` | Fernet key — encrypts stored **proxy URLs / cookies** at rest (Postgres) | **No** — rotating orphans all existing ciphertext |

> The two Fernet keys must be **distinct** values, each generated with:
> ```bash
> python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"
> ```
> Once data has been encrypted with them, **never regenerate them** — the ciphertext becomes permanently undecryptable and stored LLM keys / proxy creds are lost.

```bash
CLERK_SECRET="your-clerk-secret-key"          # sk_test_… (dev) or sk_live_… (prod)
LLM_FERNET_KEY="your-llm-fernet-key"          # Fernet key #1
CREDS_FERNET_KEY="your-credentials-fernet-key" # Fernet key #2 (must differ from #1)

kubectl create secret generic scrapeflow-app-secrets \
  --namespace scrapeflow \
  --from-literal=clerk-secret-key="$CLERK_SECRET" \
  --from-literal=llm-key-encryption-key="$LLM_FERNET_KEY" \
  --from-literal=credentials-encryption-key="$CREDS_FERNET_KEY"
```

#### Rotating the Clerk secret (e.g. dev → production instance)

Only `clerk-secret-key` changes when moving Clerk instances — **do not** re-create the secret
from scratch (that would force re-supplying the two Fernet keys, which must not change). Patch just
the one key, then restart the API to pick it up:

```bash
NEW_SK="sk_live_..."   # from the Clerk production instance

kubectl patch secret scrapeflow-app-secrets -n scrapeflow \
  --type merge \
  -p "{\"data\":{\"clerk-secret-key\":\"$(printf %s "$NEW_SK" | base64 -w0)\"}}"

kubectl rollout restart deployment/scrapeflow-api -n scrapeflow
```

> The frontend's Clerk **publishable** key is baked into the API image at build time
> (`VITE_CLERK_PUBLISHABLE_KEY` build-arg, sourced from the GitHub Actions secret below), **not**
> from this Kubernetes secret. Swapping instances therefore also requires updating that GitHub secret
> and rebuilding/redeploying the `scrapeflow-api` image — the `pk_live_…` and `sk_live_…` must come
> from the same Clerk instance or every request 401s. `CLERK_AUTHORIZED_PARTIES` in `app/api.yaml`
> is already the prod origin (`https://scrapeflow.govindappa.com`) and needs no change.

### Destinations key

`scrapeflow-destination-secrets` holds one key, `destination-encryption-key`: the Fernet key that
encrypts users' saved **destination secrets** (bucket keys, logins, webhook signing secrets) in
Postgres. It is its own Secret because the delivery worker reads it and nothing else (ScrapeFlow
ADR-015 §4) — that pod must never reference `scrapeflow-app-secrets`. The api, the workflow worker
and the cleanup CronJob read it too: `app.settings` refuses to load without it, so **create it
before pushing any manifest that references it** (an api pod without it crash-loops; with
`maxUnavailable: 0` the old pods keep serving).

> **Not rotatable** — like the two keys above, regenerating it makes every saved destination's
> secret undecryptable. Generate it once:

```bash
DEST_FERNET_KEY="$(python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())")"

kubectl create secret generic scrapeflow-destination-secrets \
  --namespace scrapeflow \
  --from-literal=destination-encryption-key="$DEST_FERNET_KEY"
```

`PUBLIC_BASE_URL` (`https://scrapeflow.govindappa.com`) is a plain value in the manifests: its host
names email Message-IDs and it is the base of links in messages.

### Delivery worker's MinIO user

The delivery worker reads ScrapeFlow's own copies of results and nothing more: MinIO user
`scrapeflow-delivery` with policy `delivery-read` — `s3:GetObject` on `scrapeflow-results/*` and
`s3:GetBucketLocation` on the bucket; no list, no write, no delete. Both are declared in
`infrastructure/minio.yaml` (`policies`, `users`); the chart's post-install/post-upgrade Job
creates them. The password lives in its own Secret, which **must exist before the HelmRelease
upgrades** — the Job mounts it; without it the Job's pod cannot start and the upgrade fails.

```bash
DELIVERY_MINIO_PASS="$(openssl rand -hex 24)"

kubectl create secret generic scrapeflow-minio-delivery-credentials \
  --namespace scrapeflow \
  --from-literal=password="$DELIVERY_MINIO_PASS"
```

> ⚠️ **The chart creates a user once and never changes its password.** To rotate: patch the
> Secret, then `mc admin user add m scrapeflow-delivery <new password>` by hand (it replaces the
> password and keeps the policy — checked on compose's MinIO) and restart the delivery worker.
>
> ⚠️ **The chart's default `users` value is a `console` user, password `console123`, policy
> `consoleAdmin`** (chart 5.4.0's `values.yaml`). This HelmRelease never set `users` before, so that
> user was most likely created at install. Declaring `users` stops the chart re-creating it; it
> does **not** remove it. Check `mc admin user list` below; removing it is
> `mc admin user remove m console`.

Verify (port-forward + an `mc` container on your machine; the root password never leaves your shell):

```bash
kubectl -n scrapeflow port-forward svc/scrapeflow-minio 19000:9000 &
# exported: `docker run -e VAR` copies only exported variables — unexported, mc runs anonymous and gets Access Denied
export ROOT_USER="$(kubectl -n scrapeflow get secret scrapeflow-minio-credentials -o jsonpath='{.data.rootUser}' | base64 -d)"
export ROOT_PASS="$(kubectl -n scrapeflow get secret scrapeflow-minio-credentials -o jsonpath='{.data.rootPassword}' | base64 -d)"
export DELIVERY_PASS="$(kubectl -n scrapeflow get secret scrapeflow-minio-delivery-credentials -o jsonpath='{.data.password}' | base64 -d)"
echo "lengths: ${#ROOT_USER} ${#ROOT_PASS} ${#DELIVERY_PASS}"   # none may be 0
docker run --rm --network host -e ROOT_USER -e ROOT_PASS -e DELIVERY_PASS --entrypoint sh minio/mc -c '
  mc alias set m http://127.0.0.1:19000 "$ROOT_USER" "$ROOT_PASS" >/dev/null || exit 1
  mc admin user list m                       # scrapeflow-delivery enabled, delivery-read
  mc admin policy info m delivery-read
  P=scrapeflow-results/delivery-check/probe.txt
  echo probe | mc pipe "m/$P" >/dev/null || exit 1
  mc alias set d http://127.0.0.1:19000 scrapeflow-delivery "$DELIVERY_PASS" >/dev/null || exit 1
  mc cat "d/$P" >/dev/null && echo "read: ok" || echo "read: FAILED"
  mc ls d/scrapeflow-results >/dev/null 2>&1 && echo "list: ALLOWED (wrong)" || echo "list: refused"
  echo x | mc pipe d/scrapeflow-results/delivery-check/write.txt >/dev/null 2>&1 && echo "write: ALLOWED (wrong)" || echo "write: refused"
  mc rm "d/$P" >/dev/null 2>&1 && echo "delete: ALLOWED (wrong)" || echo "delete: refused"
  mc rm --recursive --force m/scrapeflow-results/delivery-check/ >/dev/null'
kill %1
unset ROOT_USER ROOT_PASS DELIVERY_PASS
```

> Expected: `read: ok`, then `refused` three times (the script was run against compose's MinIO,
> which creates the same user and policy). The probe is written and removed with the root
> user under `delivery-check/`, so no user's object is touched.

### Delivery worker NetworkPolicy

`app/delivery-worker-networkpolicy.yaml` — `NetworkPolicy` `scrapeflow-delivery-worker`, selecting
`app: scrapeflow-delivery-worker` (ScrapeFlow ADR-015 §3–§4). **No ingress.** Egress: CoreDNS
(`kube-system`, `k8s-app: kube-dns`, 53 UDP/TCP); the Temporal pod on 7233; the MinIO pod
(`app: minio, release: scrapeflow-minio`) on 9000; and `0.0.0.0/0` on any port **except** the pod
and service CIDRs, RFC 1918, `100.64.0.0/10`, link-local, loopback and **the node's own address**.
IPv4 only: an IPv6 destination address is refused by the policy.

> ⚠️ **The node's address is hardcoded** (`139.99.121.44/32` — the node's InternalIP, which is its
> public IP; CoreDNS's `NodeHosts` lists the same). The code-level address check admits a public
> IP, and a pod reaching its own node arrives from inside the machine, where the host trusts it
> (ScrapeFlow BUG-032). If the node's address changes, or `kubectl get nodes -o wide` shows another
> node or address, add it to the `except` list.
>
> ⚠️ **Enforcement is unproven on this cluster**: k3s enforces NetworkPolicy through its embedded
> controller unless it was disabled. Until the delivery worker exists the policy selects no pod.
> The proof is ScrapeFlow's Release M gate, run from the delivery worker pod: TCP to
> `scrapeflow-postgresql:5432`, `scrapeflow-redis-master:6379`, the node's address and the node's
> cni0 address (`10.42.0.1` — the pod's default gateway) **fails**, to a public host **succeeds**.

Before the first push, confirm the values the policy assumes (read-only):

```bash
kubectl get nodes -o wide                                              # INTERNAL-IP / EXTERNAL-IP
kubectl get nodes -o jsonpath='{.items[*].spec.podCIDRs}'; echo        # inside 10.42.0.0/16
kubectl get svc kubernetes -n default -o jsonpath='{.spec.clusterIP}'; echo   # 10.43.0.1
kubectl -n kube-system get pods -l k8s-app=kube-dns
kubectl -n scrapeflow get pods -l app=scrapeflow-temporal
kubectl -n scrapeflow get pods -l app=minio,release=scrapeflow-minio
```

### Scrape workers NetworkPolicy

`app/scrape-workers-networkpolicy.yaml` — `NetworkPolicy` `scrapeflow-scrape-workers`, selecting
the http, playwright and LLM worker pods (ScrapeFlow BUG-032). The delivery worker's rules,
unchanged: CoreDNS, Temporal 7233, MinIO 9000, and `0.0.0.0/0` except the same private ranges and
the node's address. **No ingress** — nothing listens on these pods (no ports, no probes, no metrics).
The workflow worker has its own policy (next section): it also reaches Postgres and Redis.

> ⚠️ **Apply it only after the delivery worker's gate has passed** (ScrapeFlow M.12): until then
> enforcement on this cluster is unproven. It takes effect on the running pods, no restart.
> A target or LLM endpoint whose address is the node's — anything this cluster serves through
> Traefik on 80/443 — is unreachable from then on, as for the delivery worker.
>
> ⚠️ **Keep the `except` list equal to the delivery worker's** — the node's address is in both.
>
> Rollback: `git revert` the commit and push (Flux prunes the policy).

Run the probe before the push and after it. Before, the node answers (k3s API 6443 on its address,
the kubelet 10250 on the cni0 address `10.42.0.1`) — if it does not, pick a port that does, or the
"after" proves nothing. After, the same calls fail (timeout) and a public host still answers. The
http worker's image is Alpine (busybox `nc`, `wget`); the other two have `python`:

```bash
PY='import socket,sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)'
for hp in 139.99.121.44:6443 10.42.0.1:10250; do h=${hp%:*}; p=${hp#*:}
  kubectl -n scrapeflow exec deploy/scrapeflow-http-worker-temporal -- nc -z -w 5 $h $p \
    && echo "http $hp open" || echo "http $hp blocked"
  for w in playwright llm; do
    kubectl -n scrapeflow exec deploy/scrapeflow-$w-worker-temporal -- python -c "$PY" $h $p 2>/dev/null \
      && echo "$w $hp open" || echo "$w $hp blocked"
  done
done
kubectl -n scrapeflow exec deploy/scrapeflow-http-worker-temporal -- \
  wget -q -T 10 -O /dev/null https://example.com && echo "http public ok"
for w in playwright llm; do
  kubectl -n scrapeflow exec deploy/scrapeflow-$w-worker-temporal -- python -c \
    "import urllib.request; urllib.request.urlopen('https://example.com', timeout=10); print('$w public ok')"
done
```

### Egress proxy

`infrastructure/egress.yaml` — ConfigMap, Deployment (2 replicas) and Service `scrapeflow-egress:4750`
running Stripe Smokescreen (ScrapeFlow BUG-010 part 2), plus `app/egress-networkpolicy.yaml`. The
http, playwright and LLM workers send every fetch of a user-chosen address through it
(`EGRESS_PROXY_URL`): it resolves each name once, refuses an address that is not public unicast
(a `407` with `X-Smokescreen-Error`; the run fails `address refused: <host> is not a public address`,
not retried) and connects to the address it checked — redirects included. A job's own proxy is
reached through it too (Go: a CONNECT tunnel; Chrome: given the proxy's checked IP).

> ⚠️ **Release order: this push first, then the app's `main`.** The new worker images refuse to start
> without `EGRESS_PROXY_URL`; the current ones ignore it. Rollback: the app first (re-tag), then
> `git revert` this commit.
>
> ⚠️ **The ConfigMap is a copy of the app repo's `docker/egress/smokescreen.yaml`** — keep them equal,
> and bump the Deployment's `scrapeflow/egress-config` annotation with any change (pods read the file
> at start). `--deny-address 139.99.121.44` (the node) is the production-only addition.
>
> ⚠️ **Keep `app/egress-networkpolicy.yaml`'s `except` list equal to the scrape workers'.**

Check after the push (Flux applied; before the app release):

```bash
kubectl -n scrapeflow get pods -l app=scrapeflow-egress          # 2/2 Running, Ready
# from the http worker (busybox wget): public through the proxy, MinIO and the node refused
kubectl -n scrapeflow exec deploy/scrapeflow-http-worker-temporal -- \
  env http_proxy=http://scrapeflow-egress:4750 wget -q -T 10 -O /dev/null http://example.com && echo "public ok"
for u in http://scrapeflow-minio:9000/ http://139.99.121.44:6443/ http://169.254.169.254/; do
  kubectl -n scrapeflow exec deploy/scrapeflow-http-worker-temporal -- \
    env http_proxy=http://scrapeflow-egress:4750 wget -q -T 10 -O /dev/null "$u" 2>&1 | head -1
done   # expect each: "... 407 Proxy Authentication Required"
kubectl -n scrapeflow logs -l app=scrapeflow-egress --tail=20 | grep -o '"decision_reason":"[^"]*"'
```

### Workflow worker NetworkPolicy

`app/workflow-worker-networkpolicy.yaml` — `NetworkPolicy` `scrapeflow-workflow-worker`, selecting
`app: scrapeflow-workflow-worker` (ScrapeFlow BUG-032, its webhook half: the workflow worker sends every
job, batch, crawl and pipeline webhook and alert). The scrape workers' rules plus **Postgres**
(`app: scrapeflow-postgresql`, 5432) and **Redis** (`app: scrapeflow-redis`, 6379) by pod and port. **No
ingress** — nothing listens on the pod (no ports, no probes). A webhook to the node's address (or to
anything this cluster serves through Traefik, when its name resolves to the node) times out and is retried
until it fails, like any unreachable receiver.

> ⚠️ **Keep the `except` list equal to the delivery and scrape workers'.**
>
> ⚠️ **Everything the worker reaches inside the cluster must be listed** — a database or Redis moved
> to another host, port or label is dropped by this policy and every workflow stalls. Rollback:
> `git revert` the commit and push (Flux prunes the policy); it takes effect on the running pod, no
> restart either way.

Before the push, confirm the in-cluster hosts the worker uses (read-only; prints host names only):

```bash
kubectl -n scrapeflow exec deploy/scrapeflow-workflow-worker -- /app/.venv/bin/python -c \
  "import os, urllib.parse as u; print(u.urlsplit(os.environ['DATABASE_URL']).hostname, u.urlsplit(os.environ['REDIS_URL']).hostname)"
# expect: scrapeflow-postgresql scrapeflow-redis-master
kubectl -n scrapeflow get pods -l app=scrapeflow-postgresql
kubectl -n scrapeflow get pods -l app=scrapeflow-redis
```

Probe before the push and after it. Before, the node answers; after, the node is blocked, the four
in-cluster services and a public host still answer:

```bash
PY='import socket,sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)'
for hp in 139.99.121.44:6443 10.42.0.1:10250 scrapeflow-postgresql:5432 scrapeflow-redis-master:6379 \
          scrapeflow-temporal:7233 scrapeflow-minio:9000 example.com:443; do h=${hp%:*}; p=${hp#*:}
  kubectl -n scrapeflow exec deploy/scrapeflow-workflow-worker -- /app/.venv/bin/python -c "$PY" $h $p \
    2>/dev/null && echo "$hp open" || echo "$hp blocked"
done
```

> Expected after: the first two `blocked`, the other five `open`. Then one job with a `webhook_url`
> to a receiver you control (a public request bin) completes and its webhook is delivered
> (`GET /admin/webhooks/deliveries` → `delivered`).

### Nightly cleanup CronJob

`app/cleanup-cronjob.yaml` — `scrapeflow-cleanup`, 03:00 UTC, runs the api image's
`scripts/cleanup_old_runs.py` as `/app/.venv/bin/python -m scripts.cleanup_old_runs` with the
three Fernet keys and `PUBLIC_BASE_URL` (`app.settings` refuses to load without them). Retention
(`SCHEDULE_RUN_RETENTION_DAYS`, 90): **finished runs of scheduled jobs** (active or paused) older than
that, **except each job's newest run**, with their objects (through the storage ledger) and webhook
rows. One-off jobs, batches, crawls and pipelines are never touched. Until ScrapeFlow BUG-019 (2026-11-26) it
had never succeeded, so the first good run is the whole backlog.

> ⚠️ **Order:** the scheduled-only rule ships in the **api image** (ScrapeFlow `main`); the CronJob runs
> whatever api image Flux has set. Push this repo only after the api image carrying BUG-019's script is
> deployed — an older image deletes **every** run past 90 days. Check before the manual run:
> `kubectl -n scrapeflow get cronjob scrapeflow-cleanup -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}'`.

What the first run will delete (read-only):

```bash
kubectl -n scrapeflow exec -i sts/scrapeflow-postgresql -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<'SQL'
select count(distinct r.id) as runs, coalesce(sum(s.bytes), 0) as bytes
from job_runs r join jobs j on j.id = r.job_id
left join storage_objects s on s.job_run_id = r.id
where r.created_at < now() - interval '90 days' and j.schedule_status is not null
  and r.status in ('completed', 'failed', 'cancelled')
  and exists (select 1 from job_runs n where n.job_id = r.job_id and n.created_at > r.created_at);
SQL
```

Run the first one by hand instead of meeting it at 03:00, and read its log:

```bash
kubectl -n scrapeflow create job --from=cronjob/scrapeflow-cleanup cleanup-manual
kubectl -n scrapeflow wait --for=condition=complete job/cleanup-manual --timeout=10m
kubectl -n scrapeflow logs job/cleanup-manual -c cleanup     # "cleanup: batch done" lines, then "cleanup: finished"
kubectl -n scrapeflow delete job cleanup-manual
```

> Expected: the `deleted` totals add up to the query's `runs`; the query then returns 0.

### Postgres backups

`app/postgres-backup-cronjob.yaml` — `scrapeflow-postgres-backup`, 02:30 UTC (before the 03:00 cleanup),
image `k4rth/scrapeflow-backup` (ScrapeFlow `backup/`). It dumps `temporal`, `temporal_visibility`,
then the app DB (`pg_dump --format=custom`), encrypts each to an **age public key**, and uploads
`scrapeflow-backups/<YYYYMMDDTHHMMSSZ>/` to Cloudflare R2: `temporal.dump.age`,
`temporal_visibility.dump.age`, `app.dump.age`, `info.txt`, then `SHA256SUMS` — **a stamp without
`SHA256SUMS` is incomplete**. Retention is the bucket's lifecycle rule (30 days). Egress is fenced by
`app/postgres-backup-networkpolicy.yaml` (DNS, both Postgres pods, public IPv4 on 443).

> ⚠️ **The two Postgres restore as a pair, from one stamp.** Temporal is dumped first: every workflow
> starts after its app row commits, so no workflow in the Temporal dump lacks its row. A Temporal DB
> restored older or newer than the app DB on its own resurrects finished work or loses running work.
>
> ⚠️ **MinIO is not backed up.** Objects written after the stamp stay in the bucket without ledger rows;
> after a node loss the ledger holds rows for objects that are gone.

#### One-time setup

The bucket, its lifecycle rule and the job's credentials are **OpenTofu, applied by Flux**:
`terraform/scrapeflow-backups/` (repo root) is applied by tofu-controller (`infrastructure/tofu-controller.yaml`)
through the `Terraform` object `clusters/k3s-server/scrapeflow-tofu/scrapeflow-backups.yaml`, in its own Flux
Kustomization `scrapeflow-tofu` (it waits for `infrastructure`, which installs the CRD). It creates:

- bucket `scrapeflow-backups` (location hint `apac`) + a lifecycle rule: objects deleted at 30 days,
  unfinished multipart uploads at 1 day;
- token `scrapeflow-backup-writer` — Workers R2 Storage Bucket Item Write on that bucket only, **usable only
  from the node's IP** (`writer_ips`);
- token `scrapeflow-backup-reader` — Bucket Item Read on that bucket, from anywhere (for fetching a backup on
  your machine; the dumps are age-encrypted, so it reads nothing on its own);
- Secret `scrapeflow-backup-credentials` (tofu-controller's `writeOutputsToSecret`): `age-recipient`,
  `r2-endpoint`, `r2-access-key-id`, `r2-secret-access-key`, `r2-reader-access-key-id`,
  `r2-reader-secret-access-key`. R2's S3 keys for a token are its id and the SHA-256 of its value.

The age public key is in the `Terraform` object (`age_recipient`); the private key stays on your machine — keep
the file in a password manager plus one more place, without it no backup can be read:
`docker run --rm k4rth/scrapeflow-backup:<tag> age-keygen > scrapeflow-backup.agekey`.

**The one manual step — the bootstrap token** tofu-controller uses. Dashboard → *Manage account* → *Account API
Tokens* → *Create Token* → *Custom token*: permissions **Account · Workers R2 Storage · Edit** and **Account ·
Account API Tokens · Edit**, this account only, *Client IP Address Filtering* = `139.99.121.44` (the node). Then:

```bash
kubectl create secret generic scrapeflow-backup-tofu \
  --namespace scrapeflow \
  --from-literal=cloudflare_api_token='…' \
  --from-literal=cloudflare_account_id='<ACCOUNT_ID>'
```

After the push, watch it apply (the first run downloads OpenTofu's provider, ~1 min):

```bash
flux get helmreleases -n flux-system tofu-controller        # Ready
flux get kustomizations scrapeflow-tofu                     # Ready
kubectl -n scrapeflow get terraform scrapeflow-backups      # READY True, "Outputs written"
kubectl -n scrapeflow get secret scrapeflow-backup-credentials -o jsonpath='{.data}' | jq 'keys'
cf r2 buckets lifecycle get scrapeflow-backups              # optional, from your machine
```

> ⚠️ **State is the Secret `tfstate-default-scrapeflow-backups` (this namespace), on the node it describes.**
> After a node loss the next apply finds no state: the bucket already exists and creating it fails. Recover by
> importing it once (`tofu import cloudflare_r2_bucket.backups '<ACCOUNT_ID>/scrapeflow-backups/default'` against
> that Secret — tofu-controller docs, *Backup and restore a Terraform state*); the lifecycle rule and the tokens
> are created afresh (delete the old two tokens in the dashboard). Then the reader token works for fetching.
>
> ⚠️ **Deleting the `Terraform` object leaves everything in Cloudflare** (`destroyResourcesOnDeletion: false`).
> Removing a resource from `terraform/scrapeflow-backups/` destroys it on the next apply; R2 refuses to delete a
> non-empty bucket.

**Order:** ScrapeFlow `main` first (CI builds `scrapeflow-backup`), then set the CronJob's image tag to that
build's tag by hand, then create the bootstrap Secret, then push this repo.

First run by hand:

```bash
kubectl -n scrapeflow create job --from=cronjob/scrapeflow-postgres-backup backup-manual
kubectl -n scrapeflow wait --for=condition=complete job/backup-manual --timeout=10m
kubectl -n scrapeflow logs job/backup-manual     # three "dumped" lines, "0 differences found", "uploaded r2:…"
kubectl -n scrapeflow delete job backup-manual
```

A failed night shows as a failed job in `kubectl -n scrapeflow get jobs | grep postgres-backup`. Nothing alerts.

#### Fetching a backup (on your machine)

With the reader token (works from anywhere):

```bash
sec() { kubectl -n scrapeflow get secret scrapeflow-backup-credentials -o jsonpath="{.data.$1}" | base64 -d; }
export RCLONE_CONFIG_R2_ENDPOINT=$(sec r2-endpoint) \
       RCLONE_CONFIG_R2_ACCESS_KEY_ID=$(sec r2-reader-access-key-id) \
       RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=$(sec r2-reader-secret-access-key)
mkdir -p restore
# as you (the key is yours, mode 600); fetch's scratch space inside restore/
docker run --rm --user "$(id -u):$(id -g)" -e TMPDIR=/work/out \
  -v "$PWD/restore:/work/out" -v "$PWD/scrapeflow-backup.agekey:/key:ro" \
  -e AGE_IDENTITY_FILE=/key -e BACKUP_REMOTE=r2:scrapeflow-backups \
  -e RCLONE_CONFIG_R2_TYPE=s3 -e RCLONE_CONFIG_R2_PROVIDER=Cloudflare -e RCLONE_CONFIG_R2_REGION=auto \
  -e RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true -e RCLONE_CONFIG_R2_ENDPOINT -e RCLONE_CONFIG_R2_ACCESS_KEY_ID \
  -e RCLONE_CONFIG_R2_SECRET_ACCESS_KEY \
  k4rth/scrapeflow-backup:<tag> fetch.sh latest /work/out     # or a stamp instead of latest
```

`fetch.sh` refuses a stamp without `SHA256SUMS` or with a file that does not match it, and writes
`app.dump`, `temporal.dump`, `temporal_visibility.dump`, `info.txt` (stamp, start/finish, versions).

#### Restore drill (non-destructive — once after setup, and after any Postgres major bump)

```bash
docker run -d --name rs-app -e POSTGRES_USER=scrapeflow -e POSTGRES_PASSWORD=x -e POSTGRES_DB=scrapeflow -v "$PWD/restore:/r:ro" postgres:16
docker run -d --name rs-tmp -e POSTGRES_USER=temporal -e POSTGRES_PASSWORD=x -e POSTGRES_DB=temporal -v "$PWD/restore:/r:ro" postgres:16
sleep 8
docker exec rs-tmp psql -U temporal -qc 'create database temporal_visibility owner temporal'
docker exec rs-app pg_restore -U scrapeflow -d scrapeflow --exit-on-error --single-transaction /r/app.dump
docker exec rs-tmp pg_restore -U temporal -d temporal --exit-on-error --single-transaction /r/temporal.dump
docker exec rs-tmp pg_restore -U temporal -d temporal_visibility --exit-on-error --single-transaction /r/temporal_visibility.dump
docker exec rs-app psql -U scrapeflow -XAtc 'select version_num from alembic_version' -c 'select count(*) from users' -c 'select count(*) from job_runs'
docker rm -f rs-app rs-tmp
```

> Expected: all three restores exit 0, `alembic_version` is the deployed head, the counts are near prod's.

#### Restoring production (destructive — replaces both databases)

1. Fetch the stamp (above). Pick one, and use its three dumps together.
2. Stop every writer. Flux would scale them straight back, so suspend it first:
   ```bash
   flux suspend kustomization flux-system
   kubectl -n scrapeflow patch cronjob scrapeflow-cleanup -p '{"spec":{"suspend":true}}'
   kubectl -n scrapeflow patch cronjob scrapeflow-postgres-backup -p '{"spec":{"suspend":true}}'
   kubectl -n scrapeflow scale deploy scrapeflow-api scrapeflow-workflow-worker scrapeflow-http-worker-temporal \
     scrapeflow-playwright-worker-temporal scrapeflow-llm-worker-temporal scrapeflow-delivery-worker \
     scrapeflow-temporal scrapeflow-temporal-ui --replicas=0
   kubectl -n scrapeflow get pods                     # only the two Postgres, Redis, MinIO and egress left
   ```
3. Replace both databases:
   ```bash
   kubectl -n scrapeflow cp restore/app.dump scrapeflow-postgresql-0:/tmp/app.dump
   kubectl -n scrapeflow exec scrapeflow-postgresql-0 -- sh -c 'dropdb -U "$POSTGRES_USER" --force "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" "$POSTGRES_DB" && pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --exit-on-error --single-transaction /tmp/app.dump && rm /tmp/app.dump'
   kubectl -n scrapeflow cp restore/temporal.dump scrapeflow-temporal-postgresql-0:/tmp/temporal.dump
   kubectl -n scrapeflow cp restore/temporal_visibility.dump scrapeflow-temporal-postgresql-0:/tmp/temporal_visibility.dump
   kubectl -n scrapeflow exec scrapeflow-temporal-postgresql-0 -- sh -c 'for db in temporal temporal_visibility; do dropdb -U temporal --force --if-exists $db && createdb -U temporal -O temporal $db && pg_restore -U temporal -d $db --exit-on-error --single-transaction /tmp/$db.dump && rm /tmp/$db.dump || exit 1; done'
   ```
4. Start again: `flux resume kustomization flux-system` (every Deployment pins `replicas`, so Flux scales them
   back), then un-suspend both CronJobs (`"suspend":false`) — Flux does not own `suspend`, so it stays as
   you left it.
5. After: runs in flight at the stamp resume on Temporal (an activity may run again). Run the storage
   ledger reconcile (`/app/.venv/bin/python -m scripts.reconcile_storage_ledger` in the api pod) dry-run,
   then `--apply`, so objects written after the stamp are recorded or removed.

### Alerts (email, via Healthchecks.io)

`terraform/scrapeflow-alerts/`, applied by tofu-controller through `clusters/k3s-server/scrapeflow-tofu/scrapeflow-alerts.yaml`.
Two checks on healthchecks.io, both emailing the account's address (its default email integration):

- **`scrapeflow-postgres-backup`** — the backup's dead man's switch. The job pings `/start`, then `/<exit code>`
  with the last 10 KB of its log (`HEALTHCHECK_URL`, from the Secret `scrapeflow-backup-healthcheck`). Schedule
  `30 2 * * *` UTC, grace 2 h: **down** when a night fails (the email shows the log) **or no success arrives by
  04:30 UTC** — the CronJob never ran, the node is down, R2 refused. Up again on the next success.
- **`scrapeflow-flux`** — `clusters/k3s-server/scrapeflow-tofu/flux-alerts.yaml`: Flux error events (Kustomizations,
  HelmReleases, sources, image automation in `flux-system`; HelmReleases in `scrapeflow`) POST to `/fail`;
  "Reconciliation finished" / "Helm … succeeded" POST to the plain URL. Down on the first failure, up on the next
  success. A failed `Terraform` apply shows as the `scrapeflow-tofu` Kustomization failing (`wait: true`).
  ⚠️ While one thing stays broken, an unrelated success flips it up and the next retry down again — two emails.
  An image scan that Docker Hub answers with a 5xx is excluded (`exclusionList`): it happens a few times a day and
  the next scan, a minute later, succeeds. Any other scan failure (401, 404, 429, DNS) still alerts.

The module writes three Secrets in `scrapeflow` itself (the runner's role allows Secrets in its own namespace):
`scrapeflow-backup-healthcheck` (`ping-url`), `flux-alert-fail` and `flux-alert-ok` (`address`, what a Flux
`Provider` reads).

**Bootstrap (manual, once):** sign up at healthchecks.io. In the project the checks live in (its own, e.g.
`scrapeflow` — an API key reaches one project only): **Integrations → Email → add the address** (the API cannot
create integrations, and only the signup's first project gets one automatically; without it the apply fails with
*"The Healthchecks project has no Email integration"*). Then *Project Settings* → *API Access* → **Create API key**
(read-write — read-only cannot create checks). Then:

```bash
kubectl create secret generic scrapeflow-alerts-tofu \
  --namespace scrapeflow \
  --from-literal=healthchecksio_api_key='…'
```

Check after the push:

```bash
kubectl -n scrapeflow get terraform scrapeflow-alerts                 # READY True
kubectl -n scrapeflow get secret scrapeflow-backup-healthcheck flux-alert-fail flux-alert-ok
kubectl -n scrapeflow get providers,alerts                            # READY True
```

Test the email path once (the URL is the Flux check's): ping `/fail`, wait for the "down" email, then the plain
URL for the "up" one:

```bash
URL=$(kubectl -n scrapeflow get secret flux-alert-ok -o jsonpath='{.data.address}' | base64 -d)
curl -fsS -X POST -d 'test from the runbook' "$URL/fail"; sleep 90; curl -fsS -X POST "$URL"
```

### k3s certificates (yearly)

k3s issues its leaf certificates (kubelet, controller-manager, scheduler, supervisor, etcd, admin) for **365 days**
and renews them only when k3s starts within 90 days of expiry. Without a restart in that window they all expire
together: on 2026-12-10 at 08:36 UTC they did, and `scrapeflow-flux` flapped down/up (some reconciles failed,
e.g. a cert-manager webhook call `401 Unauthorized` proxying to the kubelet) while `kubectl` refused the
local kubeconfig. **Current expiry: 2027-12-10 09:52 UTC** — restart k3s (or upgrade it) between September and
early December 2027. The CA certificates run to 2035.

On the node:

```bash
sudo k3s certificate check --output table   # leaf certs and their expiry
sudo systemctl restart k3s                  # renews expired/near-expiry certs; pods keep running
```

Then refresh the local kubeconfig (its admin certificate is renewed too):

```bash
ssh -p 1994 ubuntu@139.99.121.44 'sudo cat /etc/rancher/k3s/k3s.yaml' \
  | sed 's/127.0.0.1/139.99.121.44/' > ~/.kube/config && chmod 600 ~/.kube/config
flux get all -A --status-selector ready=false   # expect nothing
```

---

## 3. GitHub Actions secrets (ScrapeFlow repo)

Add these in the ScrapeFlow GitHub repo under **Settings → Secrets → Actions**:

| Secret | Value |
|--------|-------|
| `DOCKER_USERNAME` | DockerHub username (`k4rth`) |
| `DOCKER_PASSWD` | DockerHub access token (not account password) |
| `VITE_CLERK_PUBLISHABLE_KEY` | Clerk **publishable** key (`pk_test_…` dev / `pk_live_…` prod) — baked into the frontend bundle at api-image build time. Must match the instance of `clerk-secret-key` above. |

> **Note:** the api image only rebuilds on changes under `api/**` or `frontend/**`. After changing
> `VITE_CLERK_PUBLISHABLE_KEY` alone, trigger a rebuild via **Actions → Build & Push → Run workflow**
> (`workflow_dispatch`) so the new key gets baked in.

---

## 4. Push and reconcile

```bash
git add . && git commit -m "chore: add scrapeflow deployment" && git push
flux reconcile kustomization flux-system --with-source
flux get kustomizations -A
flux get helmreleases -A -n scrapeflow
```

---

## Service DNS (in-cluster)

| Service    | Hostname                          |
|------------|-----------------------------------|
| PostgreSQL | `scrapeflow-postgresql:5432`      |
| Redis      | `scrapeflow-redis-master:6379`    |
| MinIO      | `scrapeflow-minio:9000`           |
| Temporal PG| `scrapeflow-temporal-postgresql:5432` |
| Temporal   | `scrapeflow-temporal:7233`        |
| Temporal UI| `scrapeflow-temporal-ui:8080` (port-forward only) |
