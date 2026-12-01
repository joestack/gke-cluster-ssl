# 🐸 JFrog Platform on GKE with SSL, External Cloud SQL and External Storage Bucket

Welcome! This project provides a robust, fully automated Terraform setup to deploy the **JFrog Platform (Artifactory & Xray)** on Google Cloud Platform. 

Instead of dealing with manual secret generation or copy-pasting IP addresses, this project uses Terraform to provision the GCP infrastructure and **dynamically generate the Helm configuration files** needed to seamlessly connect the application to the cloud resources.

### ✨ Key Features
* **Google Kubernetes Engine (GKE):** Provisions the core cluster and networking.
* **External PostgreSQL (Cloud SQL):** Provisions a private Cloud SQL instance, creating dedicated databases and users for both Artifactory and Xray.
* **Dynamic Helm Values:** Automatically generates `base-values.yaml`, `db-values.yaml`, and `ingress-values.yaml` with injected database IPs, generated passwords, and Master/Join keys.
* **GCE Ingress manifests:** Generates `frontend-config.yaml` (HTTPS redirect) and `backend-config.yaml` (custom health checks) under `generated/`, so no static Kubernetes YAML lives beside the Terraform templates.

---

## ⚙️ Configuration (Variables)

Before applying the Terraform code, you need to define the required variables. The easiest way to do this is by creating a `terraform.tfvars` file in the root directory.

| NAME | DESCRIPTION | MANDATORY | DEFAULT |
| :--- | :--- | :---: | :--- |
| `project_id` | GCP Project ID | **Yes** | - |
| `gcp_dns_zone` | Cloud DNS Zone name where the record will be created (use `gcloud dns managed-zones list`) | **Yes** | - |
| `dns_hostname` | Hostname to be used for the A-Record (e.g., `artifactorytest`) | **Yes** | - |
| `jfrog_admin_password` | The initial admin password for Artifactory | **Yes** | - |
| `region` | GCP Region for the cluster and database | No | `"europe-west1"` |
| `zone` | GCP Zone for the GKE cluster | No | `"europe-west1-b"` |
| `cluster_name` | Name of the GKE Cluster | No | `"joern-gke-cluster"` |
| `cluster_instance` | Machine type to be used in the GKE cluster | No | `"e2-standard-4"` |
| `db_tier` | Cloud SQL machine size / instance tier | No | `"db-custom-4-16384"` |
| `db_availability_type` | Database availability (`REGIONAL` for HA or `ZONAL`) | No | `"ZONAL"` |
| `replica_count` | Number of RabbitMQ and Xray instances | No | `"1"` |
| `catalog_enable` | Enable JFrog Catalog/Curation feature | No | `false` |
| `distribution_enable` | Enable JFrog Distribution feature | No | `false` |
| `runtime_enable` | Enable generation of the JFrog Runtime Security values file (not working) | No | `false` |
| `worker_enable` | Enable JFrog Execution Worker (for Contextual Analysis) | No | `false` |
| `apptrust_enable` | Enable JFrog AppTrust (software supply-chain integrity verification) | No | `false` |
| `unifiedpolicy_enable` | Enable JFrog Unified Policy engine | No | `false` |
| `aiml_enable` | Enable JFrog AI/ML UI (AI Catalog); Bridge is a manual day-2 step | No | `false` |
| `mcp_enable` | Generate Wingman (JFrog MCP Server) values; install as a separate Helm chart after the platform is up | No | `false` |
---

### 🛑 A Friendly Disclaimer: Walk Before You Run

The JFrog Platform Helm chart is an incredibly powerful and well-engineered tool, but it is also highly complex. Before you flip all the advanced feature toggles to `true`, **we highly recommend starting simple.**

Deploy the basic setup first using the default variable states. It is completely normal to need a few installation trials (and teardowns) to fully grasp how the persistence, databases, and microservices wire together. Get the core platform humming first, then introduce the advanced Enterprise+ features.

Finally, keep in mind that by deploying this architecture, you are standing up the heart of a Software Supply Chain (SSC). You are quite literally dealing with the "keys to the kingdom." Please be incredibly mindful of the following:

* **Your `art.lic` File:** This is your enterprise license. Never commit this to version control.
* **Your `terraform.tfstate` File:** By design, Terraform stores generated database passwords, root credentials, and your JFrog Join Key in *plain text* inside the state file. Ensure your state is stored securely (e.g., in a locked-down GCS backend) and never pushed to GitHub.
* **Cloud Credentials & Consumption:** Advanced features like Catalog and the Execution Workers require serious compute power to process vulnerability data. Keep a close eye on your GCP billing and GKE node scaling so you don't accidentally burn through your cloud budget!


### 🚀 Advanced Enterprise+ Features

This Terraform project natively supports deploying JFrog's advanced DevSecOps and Enterprise+ microservices. By default, these are set to `false` to save compute resources. 

You can enable them in your `terraform.tfvars` file.

* **`catalog_enable` (JFrog Catalog & Curation):** Deploys the central intelligence database for global packages and CVEs. This is required to power JFrog Curation, acting as a firewall to actively block malicious or highly vulnerable open-source packages from entering your proxy caches.
* **`worker_enable` (JFrog Execution Worker):** Enables the dedicated scanning engine for Contextual Analysis, Infrastructure as Code (IaC) scanning, and Secrets detection. It works by dynamically spinning up temporary Kubernetes Batch Jobs to perform deep scans on your containers.
* **`distribution_enable` (JFrog Distribution):** Spins up the Distribution microservice, allowing you to package immutable Release Bundles and distribute them securely to remote edge nodes. *(Note: Terraform automatically provisions the required dedicated Cloud SQL database for this when enabled).*
* **`runtime_enable` (JFrog Runtime Security):** Generates a dedicated `runtime-values.yaml` file and provides the exact Helm command needed to deploy Runtime K8s sensors. These lightweight DaemonSets monitor live cluster traffic and match running workloads against your Xray vulnerability database.
* **`apptrust_enable` (JFrog AppTrust):** Enables the AppTrust microservice, which provides software supply-chain integrity verification by signing and verifying artifacts throughout their lifecycle. When enabled, Terraform injects the `apptrust` block into `base-values.yaml`, pointing it at your external JFrog URL so it can verify artifact provenance end-to-end.
* **`unifiedpolicy_enable` (JFrog Unified Policy):** Activates the Unified Policy engine, which allows you to define and enforce a single, consistent set of security and compliance policies across Artifactory, Xray, Curation, and Distribution from one place.
* **`aiml_enable` (JFrog AI/ML & AI Catalog):** Makes **Platform → AI/ML** visible in the UI (`frontend.ml.jfrogMlAppState: VISIBLE`). AI Catalog is hybrid: the UI runs on your JPD while the ML control plane is cloud-hosted. Your cluster needs **direct outbound access to `https://grpc.qwak.ai`** (proxies are not supported) and an **Enterprise+** license with AI Catalog entitlement.

  **Bridge is not installed by Terraform.** The `jfrogml` tunnel needs a pairing token issued only after the platform is registered via the AI/ML wizard (chicken-and-egg). After the platform is healthy:

  1. Open **Platform → AI/ML** and complete the in-UI setup.
  2. Download the generated `values.yaml` / Helm snippet (includes remote URL + tunnel token).
  3. Install Bridge in the **same namespace** as the platform, e.g.:

  ```bash
  helm upgrade --install jfrog-bridge jfrog/bridge \
    --namespace jfrog-platform \
    --set jfrogUrl="https://<your-hostname>" \
    --set tunnel.client.bridges.jfrogml.local.url="http://jfrog-platform-artifactory:8082" \
    --set joinKey="<JOIN_KEY>" \
    -f values.yaml   # from the AI/ML wizard
  ```

  Internal Artifactory URL for same-namespace installs: `http://jfrog-platform-artifactory:8082`.

  **Agent-plugin scanning (Xray `aiscanner`).** Plugins in an `agentplugins` repository are indexed by Xray and handed to the RabbitMQ queue `aiscanner`. With chart 11.8.x the consumer (`xray-aiscanner`) is only rendered as its own Deployment when `xray.splitXraytoSeparateDeployments.fullSplit` is `true`; otherwise the scan stays on `SCANNING` forever because nothing consumes the queue. `templates/base-values.yaml.tftpl` therefore sets `fullSplit: true` and `gradualUpgrade: true` (the old Xray StatefulSet keeps running next to the new Deployments; set `gradualUpgrade: false` in a later upgrade once everything is Ready). Consequences:

  * Xray runs as separate Deployments (server, indexer, persist, analysis, policyenforcer, sbom, aiscanner) with more memory than the single pod.
  * With `mirror_enable = true` the image `jfrog/xray-aiscanner:<xray version>` must be on the mirror; `scripts/jfrog-upgrade.sh images` and `mirror` pick it up from the rendered chart.
  * The license needs the **AI Addendum**. Without it Xray reports the plugin as `NOT_SCANNED` / `AI Addendum is not approved on your platform`, even though the aiscanner is running. Check `GET https://<your-hostname>/ui/api/v1/jfconnect/entitlements` (browser session as admin); JFConnect refreshes entitlements about every 30 minutes.
  * Verify: `POST /xray/api/v1/artifact/status` with `{"repo":"<repo>","path":"/<plugin>/<version>/<file>.zip"}` should leave `SCANNING`; the RabbitMQ queue `aiscanner` needs at least one consumer.

* **`mcp_enable` (JFrog MCP Server / Wingman):** MCP is **not** a subchart of `jfrog-platform`. When enabled, Terraform generates `generated/wingman-values.yaml` with your public `jfrogUrl`, `joinKey`, and `masterKey` (plus the required beta consent flag). After the platform is healthy:

  1. Install the Wingman chart (bundled PostgreSQL 17 by default — fine for evaluation):

  ```bash
  helm upgrade --install wingman jfrog/wingman \
    --namespace wingman --create-namespace \
    -f generated/wingman-values.yaml
  ```

  2. Generate a Platform Admin access token (**Administration → User Management → Access Tokens**), then provision the integration using your **public** JPD URL (not an internal service URL):

  ```bash
  curl -i -X POST "https://<your-hostname>/mcp/admin/platform-integrations/provision" \
    -H "Authorization: Bearer <ADMIN_TOKEN>" \
    -H "Content-Type: application/json" \
    -d '{"platform_url": "https://<your-hostname>"}'
  ```

  Success returns `"status": "ACTIVATED"` and a `remote_mcp_url` (typically `https://<your-hostname>/mcp`) for MCP clients. See [MCP Helm](https://docs.jfrog.com/installation/docs/mcp-platform-helm) and [Enable integration](https://docs.jfrog.com/installation/docs/enable-mcp-integration).

> **⚠️ Compute & License Warning:** Enabling these features (especially Catalog, Worker, and AI/ML) requires significant CPU and memory. If you set these to `true`, ensure your `cluster_instance` variable is set to a robust machine type (e.g., `e2-standard-8`) and your cluster can autoscale. These features also require an active **Enterprise X** or **Enterprise+** license.


## 🛠️ Prerequisites

Before you begin, ensure you have the following installed and configured:
* [Terraform](https://www.terraform.io/downloads)
* [Google Cloud CLI (`gcloud`)](https://cloud.google.com/sdk/docs/install) authenticated to your GCP project.
  * `brew install gcloud-cli`
  * `gcloud components install gke-gcloud-auth-plugin`
  * `gcloud auth application-default login`
* [Kubernetes CLI (`kubectl`)](https://kubernetes.io/docs/tasks/tools/)
* [Helm](https://helm.sh/docs/intro/install/)
* A valid JFrog Artifactory license file named `art.lic` located in the root of this repository.
* optional but highly recommended [k9s](https://github.com/derailed/k9s) -- many thanks to Tom for this tip!
---

## 🚀 Deployment Guide

### 1. Provision the Infrastructure
Initialize and apply the Terraform configuration. This will spin up the GKE cluster, Cloud SQL database, network peering, and generate the Helm values plus GCE Ingress manifests in the `generated/` directory.

```bash
terraform init
terraform apply
```

### 2. Configure Kubernetes
Once Terraform completes, it will output a set of instructions. Run the following commands to authenticate your local terminal to the new GKE cluster and prepare the environment:

```bash
# Authenticate to the cluster (replace with your actual output values)
gcloud container clusters get-credentials <your-cluster-name> --zone <your-zone> --project <your-project-id>

# Create the namespace
kubectl create namespace jfrog-platform

# Apply the GKE FrontendConfig + BackendConfigs (required for GCP Ingress)
# Terraform writes these into generated/ alongside the Helm values files.
kubectl apply -f generated/frontend-config.yaml
kubectl apply -f generated/backend-config.yaml
```

### 3. Apply the JFrog License
Create a Kubernetes secret containing your Artifactory license so the application can boot successfully:

```bash
kubectl create secret generic artifactory-cluster-license \
  --from-file=./art.lic \
  -n jfrog-platform
```

### 4. Deploy the Helm Chart
Deploy the JFrog Platform using the official Helm chart, passing in the configuration files that Terraform dynamically generated for you:

```bash
helm repo add jfrog https://charts.jfrog.io
helm repo update

helm upgrade --install jfrog-platform jfrog/jfrog-platform \
  --namespace jfrog-platform \
  -f generated/base-values.yaml \
  -f generated/ingress-values.yaml \
  -f generated/db-values.yaml \
  -f generated/xtra-values.yaml
```

You can monitor the deployment progress by watching the pods:
```bash
kubectl get pods -n jfrog-platform -w
```

You can also delete the workload to redeploy the Helm Chart:
```bash
helm uninstall jfrog-platform -n jfrog-platform
kubectl delete pvc --all -n jfrog-platform
```

---

## 🧹 Cleanup and Teardown

To completely destroy the environment and avoid incurring further cloud costs, simply run:

```bash
terraform destroy
```
*Note: The Terraform state is configured to gracefully drop the PostgreSQL databases before deleting the users, and to abandon the VPC peering connection to prevent GCP backend deletion timeouts.*