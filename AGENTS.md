# AGENTS.md

Repo-specific notes for `ruzickap/my-oci-infra`. General lint, commit, branch
and PR conventions live in the shared `~/.config/opencode/AGENTS.md` and are
not repeated here. This file only captures what an agent would otherwise get
wrong.

## Current state

- Goal: Terraform Infrastructure as Code for Oracle Cloud Infrastructure
  (OCI), staying in **Always Free**.
- Terraform code lives in `terraform/<stack>/`, one directory per state
  (`terraform/vm` - one Ubuntu 26.04 Ampere A1 VM, the network via the
  `oracle-terraform-modules/vcn/oci` module). Run it
  locally with the mise tasks in `terraform/vm/mise.toml`
  (`mise run init|plan|apply`), see `terraform/vm/README.md`. No test or
  pre-commit config exists, so do not invent commands for them.
- **No OKE**: the tenancy is Always Free (not Pay As You Go) - its limits
  allow 0 OKE clusters / nodes and 0 NAT / service gateways. Do not add OKE,
  NAT gateways or service gateways (the upgrade to Pay As You Go can not be
  undone).
- There is **no Terraform CI workflow** - plan and apply run locally only
  (OCI API key via fnox).
- The `data "oci_identity_region_subscriptions"` conditions in
  `terraform/vm/main.tf` are the Always Free guard. Update them together
  with any compute or storage change - the VM already uses all of the free
  Ampere A1 compute (2 OCPUs, 12 GB) and block storage (200 GB: 50 GB boot
  volume and 150 GB data volume).
- SSH access comes from the VCN **default security list** of the vcn module
  (`lockdown_default_seclist = false`: SSH 22 and ICMP 3/4 from anywhere).
  Do not use `oracle-terraform-modules/compute-instance/oci` (last release
  2022) - it can not set `prevent_destroy` on the data volume, device paths,
  `ignore_changes` or the IMDS / backup settings used here.
- Data lives on the block volume `oci_core_volume.data` mounted to `/data`
  (`terraform/vm/scripts/cloud-init.sh` formats it only when it is empty -
  all zeros). Keep its `prevent_destroy` - never remove it to "fix" a destroy.
  The boot volume holds only the OS.
- Monitoring: e-mail topic `vm-alerts` and 11 alarms in `local.vm_alarms`
  (agent CPU / memory / load / down, volume throttling, egress, conntrack,
  infrastructure health, maintenance, `vm-ssh-down` on the APM network
  monitor `vm-ssh` - Always Free APM domain, TCP 22 every 10 minutes).
  Filesystem usage is not an agent metric;
  VCN Flow Logs of the public subnet in OCI Logging (30 days). Stay within the
  free limits: 50 alarms, 1,000 e-mails per month (no repeat notifications),
  10 GB of logs per month, 1 free APM domain with 10 monitor runs per hour
  (`apm_ssh_check_interval` is guarded).
- Data volume backups: custom weekly policy `vm-data-weekly` kept
  `data_backup_retention_weeks` (max. 4 - guarded) = max. 5 backups, the
  Always Free limit. Do not use Oracle bronze / silver / gold policies or add
  boot volume backups - both exceed the 5 free backups.
- `ignore_changes = [availability_domain, source_details[0].source_id,
  metadata["user_data"]]` on the VM is intentional - a newer image, a
  `scripts/cloud-init.sh` change or another `-var availability_domain`
  (`mise run apply-retry`) must not replace the VM unexpectedly (Terraform
  destroys it first, the new one may hit `Out of host capacity`). The data
  volume ignores `availability_domain` too and must not reference the VM
  (`destroy -target=oci_core_instance.this` would include it). Replace on
  purpose with
  `-replace=oci_core_instance.this` (`/data` stays).
- CI runs MegaLinter (`.github/workflows/mega-linter.yml`) on pushes to
  non-`main` branches and skips `chore/renovate/*` and `release-please--*`
  branches. PRs also run commit-check (PR title, commits, branch name) and
  CodeQL.

## Most files here are managed elsewhere

The repo, its settings and topics are managed by OpenTofu in
`ruzickap/my-git-projects`
(`opentofu/cloudflare-github/github-repositories.tf`). multi-gitter copies
`gh-repo-defaults/my-defaults/` from that repo over this one:

- `.checkov.yml`, `.mega-linter.yml`, `.rumdl.toml`, `lychee.toml`,
  `SECURITY.md`, `.github/**` (workflows, `actionlint.yaml`, `CODEOWNERS`,
  issue templates) are **overwritten** on the next run. Make lasting changes
  upstream in `my-git-projects`: either edit `my-defaults/` (affects about 30
  repos) or add a `ruzickap/my-oci-infra)` case to
  `multi-gitter/multi-gitter-run-script.sh` (`checkout_files` keeps a local
  file, `megalinter_flavor` switches the image).
- multi-gitter also bumps action SHAs (`actions-up`) and runs `rumdl fmt .`.
  Do not hand-bump pinned actions in the copied workflows.
- `AGENTS.md` is never overwritten. Keep it repo-specific and do not reset it
  to the template.
- Repo-specific workflows can be added here. Only
  files that also exist in `my-defaults/` are overwritten.

## MegaLinter flavor

- This repo uses the full MegaLinter image (`all` flavor), set by the
  `ruzickap/my-oci-infra)` case (`megalinter_flavor all`) in
  `my-git-projects/multi-gitter/multi-gitter-run-script.sh`. The default
  `documentation` flavor has no Terraform linters, and
  `FAIL_IF_MISSING_LINTER_IN_FLAVOR: true` in `.mega-linter.yml` makes
  MegaLinter fail on `.tf` files.
- Change the flavor only in `my-git-projects` - editing
  `uses: oxsecurity/megalinter...` here gets reverted by multi-gitter.

## Conventions to follow when adding Terraform code

Copy the patterns from the sibling `my-git-projects/opentofu/oci` module
(same owner, same OCI tenancy - but that one is OpenTofu):

- Use **Terraform** (`terraform`), not OpenTofu - only Terraform has the
  native `oci` backend (state in OCI without static keys, see
  `terraform/vm/README.md`). Do not use OpenTofu-only features (e.g. the
  `encryption` block). Pin versions with `mise.toml` (`terraform`, `fnox`)
  and pin provider versions **exactly** in `required_providers` (Renovate
  bumps them).
- Load secrets with `fnox` (`fnox.toml`) from AWS SSM Parameter Store, using
  profile `my-aws` in region `eu-central-1`. Wrap them in mise tasks
  (`mise run init|plan|apply`, which run `fnox exec -- terraform ...`). Never
  commit secrets or `*.tfvars` that contain them.
- OCI API private key: SSM `/account/oci/ruzickap/api-key/oci_private_key`
  is exposed as `OCI_PRIVATE_KEY` (provider) and `OCI_private_key` (backend
  - it reads `OCI_<attribute>` case-sensitively). It is a one-line PEM with
  literal `\n`.
- Remote state: Terraform `oci` backend, bucket
  `ruzickap-my-oci-infra-state-files` (namespace `frnru5nyqqw4`,
  `eu-frankfurt-1`, `my-git-projects/opentofu/oci`). **Free tier only, no
  extra static secrets**: no Customer Secret Keys, no passphrase, no KMS key.
  Terraform has no client-side state encryption - never add resources that
  store secrets (passwords, private keys, tokens) in the state.
- Stay inside **OCI Always Free**. The tenancy home region is
  `eu-frankfurt-1`, and Always Free resources exist only there.
- Keep `checkov:skip` and `trivy:ignore` inline comments that carry a reason.
  Do not delete them to "fix" a scan.

## CI notes

- New jobs should use `ubuntu-26.04-arm` (declared in
  `.github/actionlint.yaml`). Use `ubuntu-latest` only for actions that lack
  arm64 support (CodeQL, Scorecard) or need the bigger x86 disk (MegaLinter).
- Changed Markdown files have their `bash`/`shell`/`sh` code blocks extracted
  into `bash_commands_from_md.sh` and linted. Write those blocks as valid,
  shellcheck-clean scripts, or use another fence language for examples that
  are not meant to run.
- `CHANGELOG.md` is generated by release-please (`release-type: simple`) and
  excluded from all linters. Never hand-edit it.
