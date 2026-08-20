# JFrog Platform on GKE via Corporate Proxy

This repository contains the Terraform and Helm configurations to deploy the JFrog Platform on a dedicated Google Kubernetes Engine (GKE) cluster.

To avoid Docker Hub rate limits and ensure an enterprise-grade, secure deployment, this setup routes **all** Helm chart and container image pulls through a central corporate Artifactory instance acting as a proxy.

> **⚠️ Reflects JFrog Platform chart `11.6.x` and above.** From chart 11.6.0 onward:
> - Images migrated from Bitnami to **Echo Distroless** (bundled PostgreSQL is now `echohq/postgres`, cache is Valkey `echohq/valkey`).
> - **`joinKey` and `masterKey` are mandatory** and must be supplied.
> - **Nginx TLS must be configured** or the install fails HTTPS validation.
> - Native air-gapped mode is available via `jfconnect.airgap.enabled: true`.
>
> If you are on chart `11.5.x` or earlier, the Bitnami-based instructions in older revisions of this doc will fail image pulls — the Bitnami public catalog on Docker Hub was retired on 29 September 2025.

## 📋 Prerequisites
* `gcloud` CLI authenticated to your GCP project.
* `kubectl` authenticated to your GKE cluster.
* `helm` CLI installed (v3+).
* Kubernetes cluster version `1.23` or higher.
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
> **Better still — for production, skip the bundled databases entirely** and point the chart at an external managed PostgreSQL (Cloud SQL, RDS, Azure Flexible Server). This eliminates the dependency-image proxy question altogether and is the JFrog-recommended production pattern.

### 🔑 Generate your Credentials

1. Go to your JFrog Profile → **Generate Token**.
2. Save the token securely — it will be used for both the Kubernetes image pull secret and the Helm CLI authentication.

---

## Phase 2: Prepare the Target Cluster

The GKE cluster needs three prerequisites: a namespace, an image pull secret, and the mandatory JFrog signing keys.

### 2.1 Create the namespace
```bash
kubectl create namespace jfrog-platform
```

### 2.2 Create the image pull secret

*⚠️ **Warning:** Do not include `https://` or repository paths in the `--docker-server` flag — this must be a bare hostname.*

```bash
kubectl create secret docker-registry proxy-artifactory-secret \
  --docker-server=artifactory.example.com \
  --docker-username=<YOUR_USERNAME> \
  --docker-password=<YOUR_ACCESS_TOKEN> \
  --docker-email=<YOUR_EMAIL> \
  -n jfrog-platform
```

### 2.3 Create the mandatory master and join keys

From chart 11.6.0 onwards, `masterKey` and `joinKey` are **mandatory** — the install will fail validation without them. Generate them once and store them in a Kubernetes secret so they persist across upgrades.

```bash
# Generate two 64-character hex keys (32 random bytes each)
export MASTER_KEY=$(openssl rand -hex 32)
export JOIN_KEY=$(openssl rand -hex 32)

kubectl create secret generic jfrog-keys \
  --from-literal=master-key="${MASTER_KEY}" \
  --from-literal=join-key="${JOIN_KEY}" \
  -n jfrog-platform

# Save these values somewhere durable — losing them means a full rebuild.
echo "MASTER_KEY=${MASTER_KEY}" >> ~/.jfrog-platform-keys.env
echo "JOIN_KEY=${JOIN_KEY}"     >> ~/.jfrog-platform-keys.env
chmod 600 ~/.jfrog-platform-keys.env
```

---

## Phase 3: Helm Values Configuration (`values.yaml`)

We must override the default image registries in the Helm chart to point to our proxy, reference the mandatory keys, and configure Nginx TLS.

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
  # Let the chart pull the images it ships with — pinning older versions
  # here strands you on old Artifactory / Xray builds.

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
  # For dev/test, self-signed is sufficient. For prod, mount a real cert.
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
    # Image repository is echohq/postgres — the chart sets this by default,
    # only the registry needs overriding.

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
# Disables JFConnect calls that would otherwise fail silently.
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
>
> This is the JFrog-recommended production pattern and sidesteps the entire dependency-image proxy question.

---

## Phase 4: Execute the Deployment

Configure your local Helm CLI to pull the installation charts from the proxy, then execute the deployment.

**1. Add the Proxy Repository:**

*(Use your short username and your Access Token from Phase 1.)*

```bash
helm repo add my-jfrog-proxy https://artifactory.example.com/artifactory/helm-remote-jfrog/ \
  --username <YOUR_USERNAME> \
  --password <YOUR_ACCESS_TOKEN>
```

**2. Update the local index:**

```bash
helm repo update my-jfrog-proxy
```

**3. Install the Chart:**

```bash
helm upgrade --install jfrog-platform my-jfrog-proxy/jfrog-platform \
  --version 11.6.1 \
  --namespace jfrog-platform \
  -f values.yaml
```

**4. Apply your Artifactory license** — see the [chart README license methods](https://github.com/jfrog/charts/blob/master/stable/jfrog-platform/README.md#-license-management). The Kubernetes-secret method (`artifactory-cluster-license`) is the cleanest for CI/CD.

---

## 🛠️ Troubleshooting & Known Gotchas

* **Pods stuck in `Init:InvalidImageName`:** Double-check your `values.yaml`. You likely left `https://` or a trailing `/` in an `imageRegistry` string.

* **`401 Unauthorized` during `helm repo add`:** Ensure you are using an **Access Token** (not a Refresh Token) and try dropping the domain from your username (e.g. use `alice` instead of `alice@example.com`).

* **`404 Not Found` during `helm repo add`:** Ensure the remote repository in Artifactory is explicitly set to the **Helm** package type, not Generic or Docker.

* **PostgreSQL / Valkey pods `ImagePullBackOff` with `bitnami/*` not found:** You are on a values file from before the Echo Distroless migration. Either upgrade to chart 11.6.x with the values structure above (which uses `echohq/*`), or as an emergency stopgap point the `docker-remote-dockerhub` upstream at `bitnamilegacy` images — but those receive no updates and are not a long-term option.

* **Filebeat pod fails to pull image:** From chart 11.6.x, `global.imageRegistry` no longer overrides the Filebeat sidecar. Set `artifactory.filebeat.image.registry` explicitly (see values above).

* **Chart install fails with "masterKey and joinKey are mandatory":** You are on 11.6.x without the keys secret. Create `jfrog-keys` (see Phase 2.3) and reference it via `global.masterKeySecretName` / `global.joinKeySecretName`.

* **Nginx pod fails HTTPS handshake / chart install fails validation:** From 11.6.0, TLS must be configured. Use `nginx.generateSelfSignedCert: true` for dev/test or supply a real cert via `nginx.tlsSecretName`.

* **Terraform stuck destroying `google_compute_managed_ssl_certificate`:** If tearing down the environment, GKE Ingress controllers often leave orphaned `TargetHttpsProxies` in GCP that hold SSL certificates hostage. Manually delete the proxy in the GCP Console (or via `gcloud compute target-https-proxies delete ...`) before Terraform can destroy the cert.

* **Kubernetes Ingress `hosts` bug:** `hosts` entries must be **bare hostnames**, not URLs. `artifactory.example.com` is valid; `https://artifactory.example.com` is not. If your Terraform prepends `https://` for use in `jfrogUrl`, strip it before passing to the ingress template.

---

## 📎 Related Documentation

* [JFrog Platform Helm Chart README](https://github.com/jfrog/charts/blob/master/stable/jfrog-platform/README.md)
* [Artifactory sub-chart CHANGELOG](https://github.com/jfrog/charts/blob/master/stable/artifactory/CHANGELOG.md) — authoritative source for breaking changes
* [Filestore Configuration](https://jfrog.com/help/r/jfrog-installation-setup-documentation/filestore-configuration)
* [JFrog Platform Reference Architecture](https://jfrog.com/reference-architecture/)
* [Echo Distroless migration notice (JFrog charts repo)](https://github.com/jfrog/charts) — image-provider migration reference
