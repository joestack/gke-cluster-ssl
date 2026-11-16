# Variables
variable "project_id" {
  description = "GCP Project ID"
  type        = string
}

variable "region" {
  description = "GCP Region"
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "GCP Zone"
  type        = string
  default     = "europe-west1-b"
}

variable "cluster_name" {
  description = "GKE Cluster Name"
  type        = string
  default     = "joern-gke-cluster"
}

variable "cluster_instance" {
  description = "machine type to be used in the GKE cluster"
  default     = "e2-standard-4"
}

variable "gcp_dns_zone" {
  description = "DNS Zone"
}

variable "dns_hostname" {
  description = "Hostname to be used for the A-Record (i.eg. artifactorytest)"
}

variable "jfrog_admin_password" {
  description = "The initial admin password for Artifactory"
  type        = string
  sensitive   = true
}

variable "db_tier" {
  description = "DB machine size"
  default     = "db-custom-4-16384"
}

variable "db_availability_type" {
  description = "REGIONAL for HA or ZONAL"
  default     = "ZONAL"
}

variable "replica_count" {
  description = "Amount of replicas for RabbitMQ and Xray (HA)"
  default     = "1"
}

variable "catalog_enable" {
  description = "Enble JFrog Catalog/Curation feature"
  type        = bool
  default     = false
}

variable "distribution_enable" {
  description = "Enble JFrog Distribution feature"
  type        = bool
  default     = false
}

variable "runtime_enable" {
  description = "Enable generation of the JFrog Runtime Security values file"
  type        = bool
  default     = false # Defaults to false to save resources on standard deployments
}

variable "worker_enable" {
  description = "Enable JFrog Worker"
  type        = bool
  default     = false
}

variable "apptrust_enable" {
  description = "Enable JFrog AppTrust"
  type        = bool
  default     = false
}

variable "unifiedpolicy_enable" {
  description = "Enable JFrog Unified Policy"
  type        = bool
  default     = false
}

variable "aiml_enable" {
  description = "Enable JFrog AI/ML UI (AI Catalog) in Artifactory. Bridge is installed manually after the platform is up (requires pairing token from Platform → AI/ML)."
  type        = bool
  default     = false
}

variable "mcp_enable" {
  description = "Enable generation of Wingman (JFrog MCP Server) values. Install Wingman as a separate Helm chart after the platform is up, then provision the integration via API."
  type        = bool
  default     = false
}

variable "owner" {
  description = "Resource owner (applied as GCP label; @ and . are sanitized for label compliance)"
  type        = string
  default     = "joerns@jfrog.com"
}

variable "purpose" {
  description = "Purpose of this deployment"
  type        = string
  default     = "demo"
}

variable "team" {
  description = "Owning team"
  type        = string
  default     = "solengeu"
}

# ---------------------------------------------------------------------------
# Private image mirror (post-open-ai)
# JFrog no longer serves releases-docker.jfrog.io / charts anonymously for new
# releases. With mirror_enable=true every JFrog image is pulled from a private
# registry (e.g. a local docker repo on solengeu) that scripts/jfrog-upgrade.sh
# fills from an authenticated source. false = behaviour as before.
# ---------------------------------------------------------------------------
variable "mirror_enable" {
  description = "Pull all JFrog images from a private mirror registry instead of releases-docker.jfrog.io."
  type        = bool
  default     = false
}

variable "mirror_host" {
  description = "Hostname of the mirror registry (no scheme, no trailing slash)."
  type        = string
  default     = "solengeu.jfrog.io"
}

variable "mirror_repo" {
  description = "Docker repository on the mirror host that holds the mirrored images (e.g. joern-docker-local). Required when mirror_enable=true."
  type        = string
  default     = ""
}

variable "image_pull_secret" {
  description = "Name of the Kubernetes docker-registry secret in the jfrog-platform namespace used to pull from the mirror."
  type        = string
  default     = "proxy-artifactory-secret"
}

variable "mirror_hook_kubectl_repository" {
  description = "Image repository (relative to the mirror) for the chart's preUpgradeHook kubectl job. The chart default bitnami/kubectl is no longer published upstream."
  type        = string
  default     = "echohq/kubectl"
}

variable "mirror_hook_kubectl_tag" {
  description = "Image tag for the preUpgradeHook kubectl job."
  type        = string
  default     = "1.35.6"
}

variable "nginx_tls_secret" {
  description = "Existing TLS secret for the chart's nginx. Chart versions >= 11.8 refuse to render without one. Empty = not set."
  type        = string
  default     = ""
}

variable "jfrog_chart_version" {
  description = "Target jfrog-platform chart version for scripts/jfrog-upgrade.sh. Empty = script picks the newest on the authenticated chart repo."
  type        = string
  default     = ""
}

check "mirror_repo_set" {
  assert {
    condition     = !var.mirror_enable || var.mirror_repo != ""
    error_message = "mirror_enable=true requires mirror_repo (the docker repository on the mirror host)."
  }
}

locals {
  # Registry prefix the Helm chart appends jfrog/, bitnami/ and echohq/ to.
  image_registry = var.mirror_enable ? "${var.mirror_host}/${var.mirror_repo}" : "releases-docker.jfrog.io"
}

locals {
  resource_labels = {
    owner   = replace(replace(var.owner, "@", "-"), ".", "-")
    purpose = var.purpose
    team    = var.team
  }
}