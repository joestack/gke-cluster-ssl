output "next_steps" {
  description = "Instructions and prerequisites to run before deploying the JFrog Helm chart."
  value       = <<EOT

====================================================================
🚀 PREREQUISITES & NEXT STEPS FOR JFROG HELM DEPLOYMENT
====================================================================

Because Terraform is now managing your Master Key and Join Key securely 
in the state file and injecting them into your base-values.yaml, your 
deployment process is significantly simpler!

Execute the following commands in your terminal:

# 1. Authenticate to the GKE Cluster
gcloud container clusters get-credentials ${google_container_cluster.primary.name} --zone ${var.zone} --project ${var.project_id}

# 2. Create the target namespace
kubectl create namespace jfrog-platform

# 3. Apply the GKE FrontendConfig (required for the GCE Ingress)
kubectl apply -f frontend-config.yaml

# 4. Create the License secret
# NOTE: Ensure your 'art.lic' file is located in your current working directory!
kubectl create secret generic artifactory-cluster-license --from-file=./art.lic -n jfrog-platform

# 5. Deploy the JFrog Platform via Helm
# This automatically applies your Terraform-generated configurations, 
# including the Master/Join keys, Admin password, and Database settings!
helm upgrade --install jfrog-platform jfrog/jfrog-platform \
  --namespace jfrog-platform \
  -f generated/base-values.yaml \
  -f generated/ingress-values.yaml \
  -f generated/db-values.yaml \
  -f generated/xtra-values.yaml

# 6. (Optional) If aiml_enable=true:
#    After the platform is healthy, open Platform → AI/ML, download the
#    wizard values.yaml (remote URL + tunnel token), then install Bridge
#    manually in namespace jfrog-platform — see README aiml_enable section.
#    Internal URL: http://jfrog-platform-artifactory:8082
#    Requires outbound access to https://grpc.qwak.ai and AI Catalog entitlement.
%{if var.mcp_enable}
# 7. JFrog MCP Server (Wingman) — mcp_enable=true
#    After the platform is healthy, install Wingman (separate chart), then
#    provision the integration with a Platform Admin access token.
helm upgrade --install wingman jfrog/wingman \
  --namespace wingman --create-namespace \
  -f generated/wingman-values.yaml

#    Generate an admin access token in the UI
#    (Administration → User Management → Access Tokens), then:
curl -i -X POST "https://${trimsuffix(google_dns_record_set.artifactory.name, ".")}/mcp/admin/platform-integrations/provision" \
  -H "Authorization: Bearer <ADMIN_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"platform_url": "https://${trimsuffix(google_dns_record_set.artifactory.name, ".")}"}'

#    Expect HTTP 200 with "status": "ACTIVATED" and remote_mcp_url .../mcp
#    Docs: https://docs.jfrog.com/installation/docs/enable-mcp-integration
%{endif}
# n. Delete the helm chart
helm uninstall jfrog-platform -n jfrog-platform


====================================================================
Your deployment will begin! You can monitor the pods using:
kubectl get pods -n jfrog-platform -w

wait..
     listen to Tom Paz -- thanks mate
        and get familiar with "k9s" 
====================================================================
EOT
}
