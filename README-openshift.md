# JFrog Platform on OpenShift via Corporate Proxy

This repository contains the Helm configuration to deploy the JFrog Platform on a Red Hat OpenShift cluster.

To avoid Docker Hub rate limits and ensure an enterprise-grade, secure deployment, this setup routes **all** Helm chart and container image pulls through a central corporate Artifactory instance acting as a proxy.

> **⚠️ Reflects JFrog Platform chart `11.6.x` and above.** From chart 11.6.0 onward:
> - Images migrated from Bitnami to **Echo Distroless** (bundled PostgreSQL is now `echohq/postgres`, cache is Valkey `echohq/valkey`).
> - **`joinKey` and `masterKey` are mandatory** and must be supplied.
> - **Nginx TLS must be configured** or the install fails HTTPS validation.
> - Native air-gapped mode is available via `jfconnect.airgap.enabled: true`.
>
> If you are on chart `11.5.x` or earlier, the Bitnami-based instructions in older revisions of this doc will fail image pulls — the Bitnami public catalog on Docker Hub was retired on 29 September 2025.

> **📝 OpenShift-specific:** The chart ships an `openshift-values.yaml` file that disables all pod and container security contexts so OpenShift can assign UIDs dynamically per project. That file **must be applied last** in the `helm` command so it overrides the defaults from earlier `-f` files.

## 📋 Prerequisites
* `oc` CLI authenticated to your OpenShift cluster with sufficient privileges to create projects and secrets.
* `helm` CLI installed (v3+).
* OpenShift Container Platform `4.12` or higher (recommended for Kubernetes `1.25+`).
* An `ReadWriteMany` (RWX) storage class if deploying in HA (OpenShift Data Foundation / ODF, NFS, or cloud-native object storage via the S3-compatible filestore).
* Access to the central corporate Artifactory UI (e.g. `artifactory.example.com`) to generate an Access Token.
* A JFrog Artifactory Enterprise, Enterprise+, or Pro license key.

---

## Phase 1: Configure the Corporate Proxy (Artifactory UI)

Before deploying, ensure the central Artifactory has the following **Remote Repositories** configured. The proxy needs three separate remotes because each pull path goes to a different upstream.

1. **Remote Helm Repository — for the JFrog Platform chart itself**
   * **Package Type:** Helm
   * **Repository Key:** `helm-remote-jfrog`
   * **URL:** `https://charts.jfrog.io`

2. **Remote Docker Repository — for JFrog product images**
   * **Package Type:** Docker
   * **Repository Key:** `docker-remote-jfrog`
   * **URL:** `https://releases-docker.jfrog.io`
   * Serves the `jfrog/*` service images (Artifactory, Xray, Frontend, Router, JAS, Catalog, etc.). These images stay under the `jfrog/*` naming after the Echo Distroless migration — only the base layers changed.

3. **Remote Docker Repository — for bundled dependency images (Postgres, Valkey, RabbitMQ)**
   * **Package Type:** Docker
   * **Repository Key:** `docker-remote-dockerhub`
   * **URL:** `https://registry-1.docker.io`
   * Serves `echohq/postgres`, `echohq/valkey`, `echohq/valkey-sentinel`, and any remaining bundled dependencies from Docker Hub.

> **📝 Migration note:** Earlier chart versions used `bitnami/postgresql`, `bitnami/redis`, and `bitnami/rabbitmq` from Docker Hub. Those images were moved to `docker.io/bitnamilegacy/*` and no longer receive updates. From chart 11.6.0 the chart pulls `echohq/postgres` and `echohq/valkey*` from Docker Hub, which this same `docker-remote-dockerhub` proxy handles cleanly.
>
> **Better still — for production, skip the bundled databases entirely** and point the chart at an external managed PostgreSQL. This eliminates the dependency-image proxy question altogether and is the JFrog-recommended production pattern.

### 🔑 Generate your Credentials

1. Go to your JFrog Profile → **Generate Token**.
2. Save the token securely — it will be used for both the OpenShift image pull secret and the Helm CLI authentication.

---

## Phase 2: Prepare the OpenShift Cluster

The cluster needs four prerequisites: a project, an image pull secret linked to the service accounts, the mandatory JFrog signing keys, and — for HA — an RWX storage class.

### 2.1 Create the project

```bash
oc new-project jfrog-platform
```

### 2.2 Create the image pull secret and link it to the service accounts

*⚠️ **Warning:** Do not include `https://` or repository paths in the `--docker-server` flag — this must be a bare hostname.*

```bash
oc create secret docker-registry proxy-artifactory-secret \
  --docker-server=artifactory.example.com \
  --docker-username=<YOUR_USERNAME> \
  --docker-password=<YOUR_ACCESS_TOKEN> \
  --docker-email=<YOUR_EMAIL> \
  -n jfrog-platform
```

Unlike vanilla Kubernetes, OpenShift service accounts do **not** automatically consume secrets referenced via `imagePullSecrets` in the pod spec unless the secret is also linked to the service account. Link it to both `default` and any custom SAs the chart creates:

```bash
oc secrets link default proxy-artifactory-secret --for=pull -n jfrog-platform
```

The chart will additionally create service accounts (e.g. `jfrog-platform-artifactory`) once installed. If image pulls still fail after the first install attempt, link the secret to those as well:

```bash
oc secrets link jfrog-platform-artifactory proxy-artifactory-secret --for=pull -n jfrog-platform
```

### 2.3 Create the mandatory master and join keys

From chart 11.6.0 onwards, `masterKey` and `joinKey` are **mandatory** — the install will fail validation without them. Generate them once and store them in a secret so they persist across upgrades.

```bash
export MASTER_KEY=$(openssl rand -hex 32)
export JOIN_KEY=$(openssl rand -hex 32)

oc create secret generic jfrog-keys \
  --from-literal=master-key="${MASTER_KEY}" \
  --from-literal=join-key="${JOIN_KEY}" \
  -n jfrog-platform

# Save these values somewhere durable — losing them means a full rebuild.
echo "MASTER_KEY=${MASTER_KEY}" >> ~/.jfrog-platform-keys.env
echo "JOIN_KEY=${JOIN_KEY}"     >> ~/.jfrog-platform-keys.env
chmod 600 ~/.jfrog-platform-keys.env
```

### 2.4 Verify a suitable storage class exists (HA only)

For an HA installation with `replicaCount > 1`, the filestore must be `ReadWriteMany` or use S3-compatible object storage. Check what's available:

```bash
oc get storageclass
```

Common OpenShift-friendly options:
- **OpenShift Data Foundation (ODF)** — `ocs-storagecluster-cephfs` provides RWX
- **NFS-backed storage class** — many customer environments have one for shared workloads
- **S3-compatible object storage** (AWS S3, MinIO, Ceph RGW, Azure Blob, GCS) — configured via Artifactory's filestore rather than a PVC; preferred for large-scale deployments

### 2.5 Pull the chart locally to get `openshift-values.yaml`

The OpenShift overlay ships inside the chart. Pull the chart once so you can reference the file by path:

```bash
helm repo add my-jfrog-proxy https://artifactory.example.com/artifactory/helm-remote-jfrog/ \
  --username <YOUR_USERNAME> \
  --password <YOUR_ACCESS_TOKEN>

helm repo update my-jfrog-proxy

helm pull my-jfrog-proxy/jfrog-platform --version 11.6.1 --untar
# Produces ./jfrog-platform/ — the OpenShift overlay is at
# ./jfrog-platform/openshift-values.yaml
```

---

## Phase 3: Helm Values Configuration (`values.yaml`)

We must override the default image registries in the chart to point to our proxy, reference the mandatory keys, and configure Nginx TLS. **Do not** set pod or container security contexts in this file — leave that to `openshift-values.yaml`, which is applied last.

*⚠️ **Warning:** Kubernetes will throw an `Init:InvalidImageName` error if you include `https://` or a trailing slash `/` in any registry string.*

```yaml
# ----------------------------------------------------------------------
# Global: image registry proxy + mandatory keys
# ----------------------------------------------------------------------
global:
  # Route JFrog product images (Artifactory, Xray, Frontend, Router, JAS, etc.)
  # through the JFrog Docker proxy. No https://, no trailing /.
  imageRegistry: "artifactory.example.com/docker-remote-jfrog"

  # Attach the image pull secret created in Phase 2.
  imagePullSecrets:
    - proxy-artifactory-secret

  # Mandatory from chart 11.6.0 — reference the secret created in Phase 2.
  masterKeySecretName: jfrog-keys
  joinKeySecretName: jfrog-keys

  # NOTE: do NOT pin global.versions unless you have a specific reason.
  # Let the chart pull the images it ships with.

# ----------------------------------------------------------------------
# Filebeat sidecar — needs its own registry override from 11.6.x
# (global.imageRegistry no longer overrides this one)
# ----------------------------------------------------------------------
artifactory:
  filebeat:
    image:
      registry: "artifactory.example.com/docker-remote-jfrog"

  # ---- Nginx TLS — mandatory from 11.6.0 ----
  # Fresh install fails HTTPS validation unless you configure TLS.
  # For dev/test, self-signed is sufficient. For prod, mount a real cert
  # or terminate TLS at an OpenShift Route (see Phase 5).
  nginx:
    generateSelfSignedCert: true
    # For production, replace the block above with:
    # tlsSecretName: <your-tls-secret>

# ----------------------------------------------------------------------
# Bundled PostgreSQL (echohq/postgres from chart 11.6.0)
# Route through the Docker Hub proxy.
# Omit this entire block if using an external managed Postgres.
# ----------------------------------------------------------------------
postgresql:
  image:
    registry: "artifactory.example.com/docker-remote-dockerhub"

# ----------------------------------------------------------------------
# Valkey (Redis-compatible) — used by Catalog
# Only relevant if Catalog / Curation is enabled.
# ----------------------------------------------------------------------
catalog:
  enabled: false   # set true if you have the Curation entitlement
  valkey:
    image:
      registry: "artifactory.example.com/docker-remote-dockerhub"

# ----------------------------------------------------------------------
# RabbitMQ — required if Xray is enabled
# ----------------------------------------------------------------------
xray:
  enabled: false   # flip to true if licensed
rabbitmq:
  image:
    registry: "artifactory.example.com/docker-remote-dockerhub"

# ----------------------------------------------------------------------
# Optional: enable native air-gapped mode
# Set true if this cluster has no outbound internet at all.
# ----------------------------------------------------------------------
jfconnect:
  airgap:
    enabled: false
```

> **📝 Note on external managed PostgreSQL (recommended for production):** Instead of the `postgresql:` block above, disable the bundled sub-chart and point the platform at your managed database:
>
> ```yaml
> postgresql:
>   enabled: false
>
> artifactory:
>   artifactory:
>     database:
>       type: postgresql
>       driver: org.postgresql.Driver
>       url: "jdbc:postgresql://<managed-db-host>:5432/artifactory"
>       user: "artifactory"
>       password: "<db-password>"
> ```

---

## Phase 4: Execute the Deployment

Install the chart with **both** value files: your custom `values.yaml` first, `openshift-values.yaml` last so its security-context disables override any defaults.

```bash
helm upgrade --install jfrog-platform my-jfrog-proxy/jfrog-platform \
  --version 11.6.1 \
  --namespace jfrog-platform \
  -f values.yaml \
  -f ./jfrog-platform/openshift-values.yaml
```

*⚠️ **Order matters.** Later `-f` files override earlier ones in Helm. If `openshift-values.yaml` is applied before `values.yaml`, the security-context disables will be silently overridden and pods will fail to start with SCC errors.*

**Apply your Artifactory license** — see the [chart README license methods](https://github.com/jfrog/charts/blob/master/stable/jfrog-platform/README.md#-license-management). The Kubernetes-secret method (`artifactory-cluster-license`) is the cleanest for GitOps-style OpenShift deployments.

---

## Phase 5: Expose the Platform via an OpenShift Route

OpenShift uses `Route` objects rather than standard Kubernetes Ingress. The chart's bundled Nginx handles Docker sub-domain routing and TLS termination internally; a Route in front of Nginx gives you a stable, cluster-exposed hostname.

**Simplest pattern — passthrough Route with self-signed cert from Phase 3:**

```bash
oc create route passthrough jfrog-platform \
  --service=jfrog-platform-artifactory-nginx \
  --port=https \
  --hostname=artifactory.apps.<your-cluster-domain> \
  -n jfrog-platform
```

**Production pattern — edge Route with a real cert:**

```bash
oc create route edge jfrog-platform \
  --service=jfrog-platform-artifactory-nginx \
  --port=http \
  --hostname=artifactory.apps.<your-cluster-domain> \
  --cert=./tls.crt --key=./tls.key --ca-cert=./ca.crt \
  -n jfrog-platform
```

**Docker subdomain access** (needed for `docker login <subdomain>.artifactory.apps.<cluster-domain>`) requires a wildcard Route or a per-registry Route. The chart's Nginx already knows how to rewrite `docker.<host>` → `/artifactory/api/docker/<repo>/`, so a wildcard Route in front of it works:

```bash
oc create route passthrough jfrog-docker-wildcard \
  --service=jfrog-platform-artifactory-nginx \
  --port=https \
  --hostname="*.artifactory.apps.<your-cluster-domain>" \
  -n jfrog-platform
```

Note: cluster admin permission is required for wildcard Routes, and the cluster must be configured with `routeAdmissionPolicy.wildcardPolicy: WildcardsAllowed` in the IngressController.

---

## 🛠️ Troubleshooting & Known Gotchas

* **Pods stuck in `Init:InvalidImageName`:** Double-check your `values.yaml`. You likely left `https://` or a trailing `/` in an `imageRegistry` string.

* **Pods fail with `unable to validate against any security context constraint`:** Either `openshift-values.yaml` wasn't applied, or it was applied *before* `values.yaml` and got overridden. Confirm the `helm` command lists `-f ./jfrog-platform/openshift-values.yaml` last.

* **Image pulls fail with `ImagePullBackOff` even though the pull secret exists:** In OpenShift, service accounts need the secret **linked**, not just referenced in the pod spec. Run `oc secrets link <sa-name> proxy-artifactory-secret --for=pull` for each SA the chart creates.

* **`401 Unauthorized` during `helm repo add`:** Ensure you are using an **Access Token** (not a Refresh Token) and try dropping the domain from your username (e.g. use `alice` instead of `alice@example.com`).

* **`404 Not Found` during `helm repo add`:** Ensure the remote repository in Artifactory is explicitly set to the **Helm** package type, not Generic or Docker.

* **PostgreSQL / Valkey pods `ImagePullBackOff` with `bitnami/*` not found:** You are on a values file from before the Echo Distroless migration. Either upgrade to chart 11.6.x with the values structure above (which uses `echohq/*`), or as an emergency stopgap point the `docker-remote-dockerhub` upstream at `bitnamilegacy` images — but those receive no updates and are not a long-term option.

* **Filebeat pod fails to pull image:** From chart 11.6.x, `global.imageRegistry` no longer overrides the Filebeat sidecar. Set `artifactory.filebeat.image.registry` explicitly (see values above).

* **Chart install fails with "masterKey and joinKey are mandatory":** You are on 11.6.x without the keys secret. Create `jfrog-keys` (see Phase 2.3) and reference it via `global.masterKeySecretName` / `global.joinKeySecretName`.

* **Nginx pod fails HTTPS handshake / chart install fails validation:** From 11.6.0, TLS must be configured. Use `nginx.generateSelfSignedCert: true` for dev/test or supply a real cert via `nginx.tlsSecretName`.

* **Persistent volume mount failures (`fsGroup` / permission denied):** Usually a mismatch between the storage backend and OpenShift's dynamic UID assignment. Confirm the storage class supports `fsGroupChangePolicy: OnRootMismatch` or use an RWX class like CephFS (ODF). Do **not** re-enable pod security contexts to "fix" this — that reintroduces the SCC problem.

* **Docker sub-domain login fails:** The Route must accept the sub-domain hostname. Either use a wildcard Route (needs cluster admin) or create an explicit Route per Docker repository sub-domain.

* **Router / Route not reachable outside the cluster:** Check the OpenShift IngressController's default hostname (`*.apps.<cluster-domain>`) matches what you set with `--hostname`, and that any corporate firewall allows the resulting FQDN.

---

## 📎 Related Documentation

* [JFrog Platform Helm Chart README](https://github.com/jfrog/charts/blob/master/stable/jfrog-platform/README.md)
* [JFrog Platform on OpenShift — chart overlay](https://github.com/jfrog/charts/blob/master/stable/jfrog-platform/openshift-values.yaml)
* [Artifactory sub-chart CHANGELOG](https://github.com/jfrog/charts/blob/master/stable/artifactory/CHANGELOG.md) — authoritative source for breaking changes
* [Filestore Configuration](https://jfrog.com/help/r/jfrog-installation-setup-documentation/filestore-configuration)
* [JFrog Platform Reference Architecture](https://jfrog.com/reference-architecture/)
* [OpenShift Route documentation](https://docs.openshift.com/container-platform/latest/networking/routes/route-configuration.html)
* [Echo Distroless migration notice (JFrog charts repo)](https://github.com/jfrog/charts) — image-provider migration reference
