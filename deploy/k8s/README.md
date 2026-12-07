# Buzz relay on K3s (`common-dev`)

Kustomize base for the namespace `buzz`. Argo CD deploys it from `main`, path `deploy/k8s`.
The cluster and Argo CD are described in the operator repo `docs/blr-k3s-deploy.md`.

| Workload | Port | Service | Volume (`local-path`, RWO) |
|---|---|---|---|
| `relay` (Deployment, Recreate) | 3000 `http` (relay and web), 8080 `health` | none | `git-data` 1 Gi at `/data/git` |
| `postgres` (StatefulSet, `postgres:17-alpine`) | 5432 | `postgres:5432` | `data-postgres-0` 10 Gi at `/var/lib/postgresql/data` |
| `redis` (Deployment, `redis:7-alpine`, Recreate) | 6379 | `redis:6379` | `redis-data` 2 Gi at `/data` |

The relay has host ports `3080` (to 3000) and `3081` (to 8080), bound to the node address
`100.88.18.71` only. Tailscale serve on the node sends `https://vtc.taildae6a9.ts.net` to
`http://100.88.18.71:3080`. Postgres and Redis have no host port. The PVCs carry `Prune=false`, so
removing one from Git never deletes data.

The ACP bridge (`buzz-goclaw.service`, a systemd unit) stays on the host. It connects to the relay at
`wss://vtc.taildae6a9.ts.net`, so it needs no change.

Health: the relay answers `/_liveness` and `/_readiness` on port 8080
(`crates/buzz-relay/src/router.rs`, `build_health_router`). Port 8080 starts to listen only after
Postgres and Redis are up, so the startup probe waits for them.

## Deploy path

A push to `main` that changes the relay image inputs (see `paths` in
`.github/workflows/deploy-relay-k8s.yml`) builds the root `Dockerfile` for `linux/amd64` and pushes
`ghcr.io/kevinle128/buzz-relay:<short-sha>`. The job then commits `newName` and `newTag` in
`kustomization.yaml` with `[skip ci]`. Argo CD syncs the change. A change only under `deploy/k8s/**` does
not start the build.

The GHCR package `buzz-relay` must be public (set it once in the package settings), or the cluster needs
an image pull secret.

The first deploy runs the image that is already on the node: `docker.io/mbuzz/relay:vtc-mobile-261114-app-reply-to`
(the build of 2026-11-14). The first CI deploy upgrades the relay from that build to `main`.

## Secret `buzz-env`

Create it by hand from the old container (`docker inspect` or the Komodo stack env) and the OMB Vault
(`omb secrets`). Never commit a value. The relay reads all keys with `envFrom`. Postgres reads
`POSTGRES_PASSWORD`. Redis reads `REDIS_PASSWORD`.

| Key | Note |
|---|---|
| `DATABASE_URL` | `postgres://buzz:<password>@postgres:5432/buzz`, host `postgres` |
| `REDIS_URL` | `redis://:<password>@redis:6379`, host `redis` |
| `POSTGRES_PASSWORD` | same password as in `DATABASE_URL` |
| `REDIS_PASSWORD` | same password as in `REDIS_URL` |
| `BUZZ_BIND_ADDR` | `0.0.0.0:3000` |
| `BUZZ_HEALTH_PORT` | `8080` |
| `BUZZ_GIT_REPO_PATH` | `/data/git` |
| `BUZZ_AUTO_MIGRATE` | `true` (see "Database migrations") |
| `BUZZ_S3_ENDPOINT`, `BUZZ_S3_BUCKET`, `BUZZ_S3_ACCESS_KEY`, `BUZZ_S3_SECRET_KEY`, `BUZZ_S3_ADDRESSING_STYLE` | copy from the old container. A host such as `minio` only resolves inside the old Docker network: use an address that the pod can reach. |
| `BUZZ_RELAY_PRIVATE_KEY`, `BUZZ_GIT_HOOK_HMAC_SECRET` | must equal the old values |
| `RELAY_URL`, `RELAY_OWNER_PUBKEY` | copy from the old container |
| other `BUZZ_*` | copy every other key that the old container has |

## Database migrations

`BUZZ_AUTO_MIGRATE=true` (set in `buzz-env` on 2026-12-07): the relay applies pending migrations when it
starts (`crates/buzz-relay/src/main.rs`, `buzz_auto_migrate_enabled`). A merge that adds a migration
therefore changes the schema as soon as Argo CD starts the new pod.

- Before you merge a change that adds a migration, back up the database:
  `$K exec postgres-0 -- pg_dump -U buzz -Fc buzz > buzz-before-<change>.dump`.
- Rollback of the relay image after a migration works only when the change is backward compatible
  (`docs/database.md`, rule 5). If it is not, restore the dump.
- A migration that fails stops the relay at start (CrashLoopBackOff, log line
  `Failed to run database migrations`). Compare `_sqlx_migrations` (version, checksum) with the files in
  `migrations/` before you change anything, and test a fix on a restored copy.
- To run a migration by hand (for example with `BUZZ_AUTO_MIGRATE=false`), use `buzz-admin migrate`
  (`crates/buzz-admin/src/main.rs`, `Command::Migrate`) from the relay image; it reads only `DATABASE_URL`:

  ```sh
  IMG=ghcr.io/kevinle128/buzz-relay:<sha>
  $K run buzz-migrate --rm -i --restart=Never --image="$IMG" --overrides='{"spec":{"enableServiceLinks":false,"containers":[{"name":"buzz-migrate","image":"'"$IMG"'","command":["/usr/local/bin/buzz-admin","migrate"],"env":[{"name":"DATABASE_URL","valueFrom":{"secretKeyRef":{"name":"buzz-env","key":"DATABASE_URL"}}}]}]}}'
  ```

  The workflow `Build and deploy relay to K3s` run by hand with `deploy` off
  (`gh workflow run deploy-relay-k8s.yml -f deploy=false`) builds an image without deploying it.

The first upgrade on 2026-12-07 failed once: the 2026-11-14 build had the two fork migrations as 56 and
57, and commit d5f2e54ab later renamed them to 0089 and 0090 with the same content. The fix was to
renumber those two rows in `_sqlx_migrations` (56 to 89, 57 to 90); the relay then applied 56 to 88.

## Cutover (Komodo to K3s)

Run on the node as root, with `K="k3s kubectl -n buzz"`.

1. Import the first image into containerd (the pod uses `IfNotPresent`):
   `docker save docker.io/mbuzz/relay:vtc-mobile-261114-app-reply-to | k3s ctr -n k8s.io images import -`.
2. Back up on the old stack: `pg_dump -Fc` of the database `buzz`, a tar of the Redis volume and a tar of
   the `git-data` volume.
3. Create the namespace and the Secret `buzz-env` (table above).
4. Stop the Komodo stack `vtc-mobile` (stop, do not remove; keep the volumes). Ports `3080` and `3081` on
   `100.88.18.71` must be free.
5. Start Postgres alone: `$K apply -f deploy/k8s/postgres.yaml`; wait until `postgres-0` is Ready.
6. Restore the database: `$K exec -i postgres-0 -- pg_restore -U buzz -d buzz --no-owner < buzz.dump`.
7. Create the PVCs and stop the pods: `$K apply -f deploy/k8s/redis.yaml -f deploy/k8s/relay.yaml`, then
   `$K scale deploy/redis deploy/relay --replicas=0` so no pod starts on empty data. Copy the old
   volumes into the PVC folders (for example `cp -a <old volume>/_data/. /var/lib/rancher/k3s/storage/pvc-*_buzz_redis-data/`).
   `git-data` must belong to uid and gid 1000: `chown -R 1000:1000` on its folder.
8. Retarget Tailscale serve: `tailscale serve --bg --https=443 http://100.88.18.71:3080`. Check with
   `tailscale serve status`.
9. Register the Argo CD app with auto-sync on: `kubectl apply -f deploy/k8s/argocd-application.yaml`.
   Argo CD sets the replica count back to 1 (self-heal).

## Check list

- Argo CD app `buzz` is Healthy and Synced; pods `relay`, `postgres-0`, `redis` are Ready.
- `curl -fsS http://100.88.18.71:3081/_readiness` on the node answers `200`.
- `curl -fsS https://vtc.taildae6a9.ts.net/` answers; the web app loads and an old channel shows its messages.
- A git clone of an old repository works (checks `git-data`).
- A media upload and download works (checks the S3 settings).
- Restart `buzz-goclaw.service` and send one message: the ACP bridge reconnects.
- A merge to `main` that changes the relay changes `newName` and `newTag`, and the pod runs the new image.

## Rollback

1. Pause Argo CD: `argocd app set buzz --sync-policy none` (or revert the Git change).
2. `$K scale deploy/relay --replicas=0`; wait until `ss -ltnp | grep -E ':(3080|3081)'` prints nothing.
3. Retarget Tailscale serve to the old port and start the Komodo stack `vtc-mobile` with its original
   volumes. Data written on K3s after the cutover is not in the old volumes.
