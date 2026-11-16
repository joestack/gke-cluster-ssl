# Upgrades after the OpenAI incident (authenticated releases)

JFrog no longer serves new releases anonymously. `releases-docker.jfrog.io` answers
401 and `charts.jfrog.io` stays on the last public version. New versions come from an
authenticated source (repo21 / `entplus.jfrog.io`, token valid 30 days), which the
GKE cluster cannot reach (firewall). This branch adds a mirror workflow:

```
repo21 --(Mac, token)--> private docker repo on solengeu --(pull secret)--> GKE
```

## One-time setup

1. In `terraform.tfvars` (see `terraform.tfvars.example`):
   ```hcl
   mirror_enable    = true
   mirror_repo      = "joern-docker-local"      # must exist on solengeu, writable
   nginx_tls_secret = "jfrog-platform-artifactory-nginx-certificate"   # chart >= 11.8
   ```
2. `terraform apply`. This regenerates `generated/*-values.yaml` (images now come from
   the mirror) and writes `generated/upgrade.env` (cluster, project, SQL instance...).
3. Credentials: `cp scripts/credentials.env.example scripts/credentials.env`, fill in,
   `chmod 600`. Or export `REL_USER`, `REL_TOKEN`, `SOLENGEU_USER`, `SOLENGEU_TOKEN`.
   `REL_USER` is the repo21 login name, not the e-mail address.

## Upgrade

```bash
scripts/jfrog-upgrade.sh all        # preflight, chart, images, mirror, secret, backup, upgrade, verify
scripts/jfrog-upgrade.sh cleanup    # after you confirmed the upgrade: delete the SQL backup
```

Every step also runs alone (`scripts/jfrog-upgrade.sh` without arguments lists them).
`CHART_VERSION=11.6.13` pins a version instead of taking the newest; use it to climb
version by version if a big jump fails. `DRY_RUN=1` prints instead of changing.
Images already on the mirror are skipped, so a re-run after a failure is cheap.

## Behaviour with `mirror_enable = false`

The generated values are identical to before this branch.

## Not covered

- Bridge (`aiml_enable = true`) and Wingman (`mcp_enable = true`) are covered as separate charts: `chart`/`images`/`mirror` include their charts and images (Bridge: bridge, router, observability, echo-mini; Wingman: wingman, router, observability, echo-mini, postgres). The steps `scripts/jfrog-upgrade.sh bridge` and `... wingman` upgrade the existing releases from the mirror; `all` does not touch them. Wingman gets a `pg_dump` of its bundled PostgreSQL (`generated/upgrade-work/wingman-backup.sql`) first and its own pull secret in the `wingman` namespace. Both steps drop an `image.tag` pin of the running release so the chart's own tag is used. First installs (Bridge pairing token, Wingman) stay manual.
- Token renewal every 30 days is manual.
- `rollback` restores pods only. The database stays migrated; keep the SQL backup until
  the new version is confirmed good.
