# Open-WebUI on VCF Automation

Cloud Template that deploys [Open WebUI](https://github.com/open-webui/open-webui) behind an nginx TLS reverse proxy on a Deep Learning VM (DLVM), backed by a VCF Data Services Manager Postgres cluster for chat history and RAG (pgvector).

## Files

| File | Role |
|---|---|
| `Secure-Open-WebUI-AI-Interface.yaml` | The Cloud Template (blueprint) requested from the Service Broker catalog. Provisions all infrastructure and the VM's cloud-init. |
| `Secure-Open-WebUI-AI-Interface.json` | Custom Form for the blueprint above — groups the request-time inputs into pages (Deep Learning VM / Open-Webui / Database / OIDC) and hides the OIDC detail fields unless "Enable OIDC with vIDM" is checked. |
| `docker-compose-webui-rev-proxy.yaml` | Runtime compose file `dl_app.sh` downloads and runs on the VM: the `open-webui` container plus an `nginx` reverse proxy terminating TLS. |
| `nginx.conf` | Config consumed by the `reverse-proxy` container — TLS termination, websocket/streaming headers, proxies to `open-webui:8080`. |
| `.env` | Template consumed by the compose file, with `<placeholder>` tokens that `dl_app.sh` fills in at boot (app name, DB connection, image tag, and — only if OIDC is enabled — the vIDM OAuth vars). |
| `function-pais_agent_v2.json`, `function-ocr_interceptor.json`, `function-guardrail_filter.json` | Open WebUI function/model definitions available to import once the app is running (not consumed by the blueprint automatically). |
| `Dockerfile` | Reference build for a custom Open WebUI image, if you need to rebuild rather than use the pre-built harbor image. |

## Architecture

The `.yaml` blueprint is the only thing VCF Automation itself understands. Everything else is a plain runtime artifact fetched by the deployed VM's own boot script (`dl_app.sh`, embedded in the blueprint's cloud-init) and is never touched by VCF Automation directly — it just lives in this repo so `dl_app.sh` can `wget` it from GitHub raw at boot.

**Resources provisioned by the blueprint** (`CCI.Supervisor.*`, all scoped to the target namespace):

- `cciNamespace` — the existing Supervisor namespace to deploy into.
- `dlVmService` — a `LoadBalancer` `VirtualMachineService` exposing SSH (22) and Open-WebUI (443) externally.
- `dlVmDataStorage` — a PVC for the VM's `/opt/data` disk.
- `DBConfig` + `Postgres_DB` — a tuned `PostgresCluster` (work_mem/shared_buffers/etc.) backing Open WebUI's database and its pgvector RAG store.
- `DSMDBSecret` + `PsqlJob` — reads the generated DB admin password and runs a one-shot `Job` that creates the Open WebUI database, assigns ownership, and grants privileges.
- `dlVmCloudInit` — a `Secret` holding the VM's cloud-init `user-data` (hostname, SSH key, password, vGPU license, harbor/NGC credentials, and the Postgres connection string assembled from the resources above).
- `dlVm` — the `VirtualMachine` itself, built from the DL/vGPU-enabled image, bootstrapped with that cloud-init secret.

**What the VM does at first boot** (`dl_app.sh`, guarded by `/opt/data/.file_download` so it only runs once):

1. Adds the harbor registry as an insecure registry and trusts its CA cert.
2. Parses the Postgres connection string out of the cloud-init `config-json` guestinfo.
3. Downloads `docker-compose-webui-rev-proxy.yaml`, `.env`, and `nginx.conf` from this repo.
4. Patches `.env` with the request-time inputs: app name, DB connection string, LLM gateway URL, image tag.
5. If `enableOIDC` is checked: flips `WEBUI_AUTH=True`, appends the vIDM OAuth env vars (`OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET`, `OPENID_PROVIDER_URL`, etc.) to `.env`, and fetches the OIDC provider's TLS certificate chain into `open-webui/certs/oidc-ca-chain.crt` (mounted read-only into the container so Open WebUI trusts vIDM over TLS). If OIDC is left disabled, that same file path is `touch`ed empty so the compose bind mount doesn't break.
6. Generates a self-signed cert for the nginx reverse proxy.
7. Runs `docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml up -d`.
8. On first successful start, calls Open WebUI's own admin API once to enable signup and set sane defaults (admin role, community sharing, message rating).

**Outputs**: `outputs.__deploymentOverview` renders the post-deploy summary — the app URL, exposed services, the OIDC redirect URI to register in vIDM (only shown when OIDC is enabled), and SSH access info.

## Deploying from VCF Automation

### Prerequisites

Sections in the blueprint yaml must be updated to match your environment.  Ensure the namespace is updated along with creating a new property group `vpaif_dlvm_properties`  and updating the DSM deployment policy.
- The Open WebUI image. **As currently written, the blueprint pulls `ghcr.io/open-webui/open-webui:latest` directly** (the `<owui_image>` sed in the cloud-init). That requires the VM to reach ghcr.io and makes every new deployment float to whatever `latest` is that day. For air-gapped environments or reproducible deployments, mirror a pinned version into harbor (e.g. `paif-n/open-webui:v0.11.1`) and point the blueprint at it — see [Upgrading Open WebUI](#upgrading-open-webui).
- These property groups populated for the target project: `vpaif_dlvm_properties` (harbor host, storage class, NGC API key, DLVM image name), `paif_dl_vgpu_ai_workshop_9w4np` (vGPU license/URL).
- A VCF Data Services Manager `workshop-infra-policy` infrastructure policy available for the Postgres cluster.
- The blueprint and its custom form imported as a catalog item in Service Broker (`Secure-Open-WebUI-AI-Interface.yaml` + `.json`).

### Requesting the catalog item

The request form is grouped into four pages:

1. **Deep Learning VM Configuration** — target namespace, VM class, extra data disk size, the `vmware` user's password and SSH public key.
2. **Open-Webui Configuration** — the application name and the LLM/API gateway FQDN Open WebUI should call out to.
3. **Database Configuration** — the Open WebUI database name plus the Postgres cluster's storage policy, VM class, and disk size.
4. **OIDC Configuration** — check "Enable OIDC with vIDM" to reveal the vIDM discovery URL, OAuth client ID, and client secret fields; leave it unchecked to skip SSO entirely.

> **Known limitation:** the `namespaceName` input is currently pinned to a single value (`ai-workshop2-g5pxh`) via a static `oneOf` left over from testing. For a real live dropdown of available namespaces you need a Service Broker Custom Form field bound to an external data source — the platform doesn't support that purely from the Cloud Template YAML. Until that's wired up, either edit the `oneOf` list to the namespace(s) you actually want offered, or remove it entirely so requesters can type a namespace name directly.

### After deployment

- The `__deploymentOverview` output gives you the app URL and, if OIDC is enabled, the exact redirect URI to register as an OAuth client in vIDM (Workspace ONE Access): `https://<load-balancer-ip>/oauth/oidc/callback`.
- SSH access: `ssh vmware@<load-balancer-ip>` using the password/key supplied at request time.
- Data persists at `/opt/data` on the VM across redeploys of the compose stack (but not across VM deletion).

### Upgrading Open WebUI

The Open WebUI version is controlled by one variable, `OWUI_IMAGE`, in `.env`; `docker-compose-webui-rev-proxy.yaml` consumes it as `image: ${OWUI_IMAGE}`. Upgrading therefore means (1) getting the new image somewhere the VM can pull it, (2) changing `OWUI_IMAGE` on existing deployments, and (3) changing the blueprint so new deployments get the same version.

#### 1. Pull the new image and push it to harbor

Run this from a workstation that can reach both ghcr.io and harbor. Pick the version from the [Open WebUI releases page](https://github.com/open-webui/open-webui/releases) and read the release notes first — pin a specific `vX.Y.Z` tag rather than `latest` or `main` so you know exactly what you are deploying.

```bash
export OWUI_VERSION=v0.11.1          # <-- the new version
export HARBOR=<harbor-fqdn>          # same value as vpaif_dlvm_properties.harbor

# pull from the upstream registry (force amd64 if you're on an Apple Silicon Mac — the DLVM is x86_64)
docker pull --platform linux/amd64 ghcr.io/open-webui/open-webui:${OWUI_VERSION}

# retag for harbor
docker tag ghcr.io/open-webui/open-webui:${OWUI_VERSION} ${HARBOR}/paif-n/open-webui:${OWUI_VERSION}

# log in and push (the paif-n project must already exist in harbor, and the account needs push rights)
docker login ${HARBOR}
docker push ${HARBOR}/paif-n/open-webui:${OWUI_VERSION}
```

If harbor uses a self-signed or private-CA certificate, your workstation's Docker also needs to trust it (add the CA to Docker's certs, or list the host under `insecure-registries` in Docker's daemon config) or the login/push will fail with an x509 error. The deployed VMs already do this at first boot.

#### 2. Upgrade an existing deployment

**Back up first.** Open WebUI runs its database migrations automatically when the new container starts, and migrations generally cannot be rolled back by simply starting the old image. Take a snapshot/backup of the Postgres cluster in VCF Data Services Manager and copy the data directory:

```bash
ssh vmware@<load-balancer-ip>
sudo cp -a /opt/data/open-webui /opt/data/open-webui.bak-$(date +%Y%m%d)
```

Then point `OWUI_IMAGE` at the new image and recreate the container:

```bash
cd /opt/data
export OWUI_VERSION=v0.11.1          # <-- the new version
export HARBOR=<harbor-fqdn>

# change only the image line; leave the rest of the live .env alone
sed -i "s|^OWUI_IMAGE=.*|OWUI_IMAGE=${HARBOR}/paif-n/open-webui:${OWUI_VERSION}|" open-webui/.env
grep '^OWUI_IMAGE' open-webui/.env

# pull the new image and recreate just the open-webui container
# (docker login ${HARBOR} first if the paif-n project is private)
docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml pull open-webui
docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml up -d open-webui

# watch it come up and finish migrations
docker logs -f open-webui
```

Chat history, RAG data and settings live in Postgres and `/opt/data`, so they survive the container being recreated.

> **Do not re-download `.env` from this repo onto a live deployment.** The repo copy is a template full of `<placeholder>` tokens; the live copy on the VM has had your database connection string, API keys and OIDC settings substituted in by `dl_app.sh`. Overwriting it would wipe those. Edit the single `OWUI_IMAGE` line as above.

**If the compose file itself changed** in the repo (new volumes, env vars, nginx settings, etc.), refresh just that file — back up the old one, download the new one, and re-run `up -d`:

```bash
cd /opt/data
cp open-webui/docker-compose-webui-rev-proxy.yaml open-webui/docker-compose-webui-rev-proxy.yaml.bak
wget -O open-webui/docker-compose-webui-rev-proxy.yaml \
  https://raw.githubusercontent.com/vcf-asa-team/asa-vpaif-n/refs/heads/main/workshop/open-webui/docker-compose-webui-rev-proxy.yaml

docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml config >/dev/null   # validate before applying
docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml up -d
```

`nginx.conf` is handled the same way if it changed (`wget -O open-webui/nginx.conf ...`, then `docker compose ... restart reverse-proxy`). If the new compose file needs new variables in `.env`, add those lines to the live `.env` by hand.

**Rolling back:** set `OWUI_IMAGE` back to the previous tag and run `up -d open-webui` again. If the new version already migrated the database, restore the Postgres backup and the `/opt/data/open-webui.bak-*` copy taken above before starting the old image.

#### 3. Update the blueprint for new deployments

Existing deployments are not touched by blueprint changes, so do this in addition to step 2.

1. In `Secure-Open-WebUI-AI-Interface.yaml`, find the `<owui_image>` substitution in the cloud-init (`dl_app.sh` section) and set it to the harbor image and tag you just pushed. The harbor host comes from the existing property group, so no hostname is hard-coded:

   ```bash
   # before
   sed -i "s|<owui_image>|ghcr.io\/open-webui\/open-webui:latest|g" open-webui/.env
   # after
   sed -i "s|<owui_image>|${propgroup.vpaif_dlvm_properties.harbor}/paif-n/open-webui:v0.11.1|g" open-webui/.env
   ```

   Using `|` as the sed delimiter means the slashes in the image path need no escaping.
2. If you changed `docker-compose-webui-rev-proxy.yaml`, `.env` or `nginx.conf`, commit and push them to `main` first — `dl_app.sh` downloads them from `raw.githubusercontent.com/.../refs/heads/main/` at first boot, so new deployments pick up whatever is on `main` at that moment.
3. Re-import the updated `.yaml` (and `.json` custom form, if it changed) into VCF Automation: update the Cloud Template, create a new **version** and release it, then update/re-publish the catalog item in Service Broker so requesters get that version.
4. Request a test deployment and confirm the version in Open WebUI under *Settings → About*, or on the VM with `docker inspect open-webui --format '{{.Config.Image}}'`.

> Because the first-boot script only runs once (guarded by `/opt/data/.file_download`), changing the blueprint never upgrades a VM that has already been deployed — use step 2 for those.

### Troubleshooting OIDC login (`CERTIFICATE_VERIFY_FAILED`)

If logging in via vIDM fails with an error like:

```
httpx.ConnectError: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: unable to get local issuer certificate
```

the automatic cert-fetch step in `dl_app.sh` only captures whatever certs vIDM happens to present live during the TLS handshake (`openssl s_client -showcerts`). In practice that has not been a complete trust chain — in one VCF environment with multiple VMCA root CAs (one per vCenter/domain), the live handshake didn't present the actual issuing root at all, and it took **all three certs from vIDM** added manually to resolve it.

To fix it on an already-deployed VM:

1. SSH to the VM and append vIDM's full certificate chain to the bundle (don't just replace what's there — append to it):
   ```bash
   sudo nano /opt/data/open-webui/certs/oidc-ca-chain.crt
   # paste in the additional PEM cert(s) vIDM provides
   ```
2. Restart just the `open-webui` container so it re-reads the file — it builds its SSL context once at startup, so editing the file alone isn't picked up live:
   ```bash
   cd /opt/data && docker compose -f open-webui/docker-compose-webui-rev-proxy.yaml restart open-webui
   ```
3. Verify the bundle parses and shows the certs you expect (look for an entry where `Issuer` equals its own `Subject` — that's the root terminating the chain):
   ```bash
   openssl crl2pkcs7 -nocrl -certfile /opt/data/open-webui/certs/oidc-ca-chain.crt | openssl pkcs7 -print_certs -noout
   ```
4. If you're not sure which cert(s) vIDM actually needs, check its live issuer chain directly and compare against what you have:
   ```bash
   openssl s_client -connect <vidm-fqdn>:443 -servername <vidm-fqdn> </dev/null 2>/dev/null | openssl x509 -noout -issuer -subject
   ```

Because `/opt/data/.file_download` already exists after first boot, `dl_app.sh`'s own cert-fetch step won't re-run and overwrite this manual fix on subsequent reboots of the same deployment — but a **fresh** deployment of this blueprint will hit the same gap again, since the automated fetch still only grabs whatever's served live during the handshake rather than the full chain. Until that logic is reworked (or the blueprint is changed to accept the CA chain as an input instead of scraping it), expect to repeat this manual step for each new OIDC-enabled deployment.

### Known caveats

- `AIOHTTP_CLIENT_SESSION_SSL=False` and `REQUEST_VERIFY=False` are already set in `.env`, which disables TLS verification for some of Open WebUI's own outbound calls regardless of the fetched CA chain — worth confirming the cert bundle is actually the thing enforcing trust for the OIDC token exchange before relying on it.
