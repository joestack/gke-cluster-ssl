# FAQ: Xray Docker Image Scans Stuck Forever

## Symptom

A Docker image scan in Artifactory / Xray never finishes. The UI stays on **Pending** / **Scanning** indefinitely (for example `joern-docker-local/myapp-image`).

Indexer, Analysis (SCA / Contextual / Exposures), Policy Enforcer, and even SBOM FileApi may all show progress — but the overall scan status never reaches **Done**.

This commonly appears right after enabling the SBOM microservice (`xray.sbom.enabled: true` and related `system.yaml` flags).

---

## Root cause

After SBOM is enabled, the scan pipeline publishes messages to the RabbitMQ **`postScan`** queue. If **PostScan worker counts are `0`**, nothing consumes those messages, so the scan never completes.

This matches known issue **XRAY-147006**: artifacts remain in Scanning when PostScan worker counts are initialized to zero.

Typical config (broken):

```json
"postscan": {
  "new_content": 0,
  "existing_content": 0
}
```

---

## How to identify

### 1. Support bundle / RabbitMQ queue counts

In an Xray support bundle, check `effective-msg_queues_count.json` (under server / other microservices). Look for non-zero:

| Queue | Meaning |
| ----- | ------- |
| `postScan` | New-content PostScan backlog |
| `postScanExistingContent` | Existing-content PostScan backlog |

Example from a real incident: `postScan = 18`, `postScanExistingContent = 3`, while other scan queues were empty.

### 2. SBOM service logs

In `xray-sbom-service.log` at SBOM startup:

```text
PostScanDispatcher.Start
PostScan startNewContentWorker
PostScan New content Workers number is 0
PostScan Existing Content Workers number is 0
```

You will also see many lines publishing *to* PostScan:

```text
Sbom worker id N publishing msg to exchange: postScan
```

…but **no** PostScan worker “processing / completed” lines.

### 3. Workers Count API

```bash
jf api --server-id <YOUR_SERVER_ID> \
  /xray/api/v1/configuration/workersCount | jq '.postscan'
```

Broken:

```json
{
  "new_content": 0,
  "existing_content": 0
}
```

Also check flat keys in support-bundle `effective-general_configuration.json` → `general_settings`:

```text
post_scan_workers = 0
post_scan_existing_content_workers = 0
```

### 4. What is *not* the primary hang

These may appear in logs but did **not** block scan completion in the PostScan=0 case:

- Indexer warnings about empty `package.json` metadata in layers
- SBOM: `Could not find manifest content for docker image …/manifest.json`

Fix PostScan workers first; revisit secondary errors only if scans still stick.

---

## How to fix

### Step 1 — Raise PostScan workers

The Update Workers Count API expects a **full** payload (same shape as GET). A partial body with only `postscan` returns **400**:

```text
Request payload is invalid as invalid/missing workers count specifications
```

Use this pattern:

```bash
# 1) GET current config, set postscan to non-zero, save
jf api --server-id <YOUR_SERVER_ID> \
  /xray/api/v1/configuration/workersCount \
  | jq '.postscan = {new_content: 4, existing_content: 4}' \
  > /tmp/workers.json

# 2) PUT full body
jf api --server-id <YOUR_SERVER_ID> \
  /xray/api/v1/configuration/workersCount \
  -X PUT \
  -H "Content-Type: application/json" \
  --input /tmp/workers.json
```

Expected:

```text
Http Status: 200
{"info":"Successfully updated workers count, restart is needed"}
```

Verify:

```bash
jf api --server-id <YOUR_SERVER_ID> \
  /xray/api/v1/configuration/workersCount | jq '.postscan'
```

### Step 2 — Restart Xray

Worker count changes require a restart so the SBOM PostScan dispatcher starts consumers:

```bash
kubectl rollout restart statefulset jfrog-platform-xray -n jfrog-platform
kubectl rollout status statefulset jfrog-platform-xray -n jfrog-platform
```

(Use your actual StatefulSet / Deployment name if you use pod-split mode.)

### Step 3 — Confirm recovery

1. Re-check queue depth → `postScan` / `postScanExistingContent` should drain toward `0`.
2. Re-scan the Docker image (or wait for the backlog to process).
3. UI / scan status should reach **Done**.
4. Optional: SBOM logs should no longer warn `PostScan … Workers number is 0` after restart.

---

## Prevention / related setup

When enabling SBOM / Advanced Remediation prerequisites:

1. **Helm** — deploy the SBOM container (`jfrog-platform`):

   ```yaml
   xray:
     sbom:
       enabled: true
   ```

2. **system.yaml** (via `extraSystemYaml`) — not under Helm `xray.sbom`:

   ```yaml
   xray:
     xray:
       extraSystemYaml:
         sbom:
           enabled: true
           dependenciesEnabled: true
   ```

3. **Catalog** access (required for Advanced Remediation).

4. After enabling SBOM, **always verify** `postscan` workers are non-zero via `/xray/api/v1/configuration/workersCount`. Do not leave them at `0`.

---

## Quick checklist

| Check | Healthy | Broken |
| ----- | ------- | ------ |
| `workersCount.postscan` | `≥ 1` / `≥ 1` | `0` / `0` |
| Queue `postScan` | ~0 | Growing / stuck |
| SBOM log at startup | PostScan workers start | `Workers number is 0` |
| Scan overall status | Done | Pending / Scanning forever |

---

## References

- [Update Workers Count](https://docs.jfrog.com/security/reference/configuring-the-workers-count)
- [Get Workers Count](https://docs.jfrog.com/security/reference/get-the-workers-count) (same API family)
- [How to Enable and Monitor SBOM Migration](https://docs.jfrog.com/security/docs/how-to-enable-and-monitor-sbom-migration-in-xray)
- [Advanced Remediation](https://docs.jfrog.com/security/docs/advanced-remediation) (Catalog + SBOM `system.yaml` flags)
- XRAY-147006 — scans stuck in Scanning when PostScan workers initialize to zero
