# Terraform - OCI Virtual Machine

Terraform code managing one Always Free virtual machine in the Oracle Cloud
Infrastructure (OCI) `ruzickap` tenancy. Everything stays in the OCI
[Always Free](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm)
tier.

## Overview

- **VM** - `vm`, `VM.Standard.A1.Flex` (Ampere A1, aarch64) with 2 OCPUs,
  12 GB memory and a 50 GB boot volume, Ubuntu 26.04 (the newest platform
  image at creation), public IP
- **Data volume** - `vm-data`, 150 GB block volume mounted to `/data`
  (ext4), independent of the VM, weekly incremental backup kept 4 weeks (see
  [Data Volume](#data-volume-data))
- **Monitoring** - Oracle Cloud Agent metrics (CPU, memory, disk I/O,
  network), APM availability check of SSH from the internet and 11 e-mail
  alarms (see [Monitoring](#monitoring-and-alarms))
- **VCN Flow Logs** - accepted / rejected traffic of the public subnet in
  OCI Logging (log group `vm`, log `vm-public-flow-logs`, 30 days)
- **Network** - module
  [`oracle-terraform-modules/vcn/oci`](https://registry.terraform.io/modules/oracle-terraform-modules/vcn/oci):
  VCN `vm` (`10.0.0.0/16`), public subnet `vm-public` (`10.0.0.0/24`),
  internet gateway and its route table. The VCN default security list
  (`lockdown_default_seclist = false`) allows SSH (22) and ICMP
  "fragmentation needed" from anywhere and all egress - nothing else

## Why a VM and Not OKE

The tenancy is Always Free (not Pay As You Go): its service limits allow
**0** OKE clusters and nodes, and **0** NAT and service gateways. OKE needs
a Pay As You Go upgrade, which can not be undone. The VM uses only resources
allowed in Always Free.

## Never paying - OCI Always Free tier

- The VM uses the whole Always Free Ampere A1 allowance (2 OCPUs, 12 GB
  memory = 1,500 OCPU hours and 9,000 GB hours per month) and all of the
  200 GB free block storage (50 GB boot + 150 GB data volume) - no other
  block or boot volume fits
- A guard in `main.tf` fails the plan if the VM uses another shape, more
  than 2 OCPUs / 12 GB, more than 200 GB of boot + data volume, volumes
  below the OCI minimums (boot 47 GB, block 50 GB), backups kept longer than
  4 weeks (more than the 5 Always Free volume backups), or the region is not
  the tenancy home region (`eu-frankfurt-1`)
- VCN, internet gateway, route table, subnet and security list are free
  (max. 2 VCNs in Always Free)
- Monitoring (500 million data points), 50 alarms and 1,000 e-mail
  notifications per month are free - the 11 alarms send an e-mail only on a
  state change
- APM: 1 Always Free domain with 10 availability monitor runs per hour - the
  SSH check runs 6 times per hour (guarded: max. 10)
- OCI Logging (incl. VCN Flow Logs) is free up to 10 GB per month shared by
  all logs
- The first 10 TB per month of outbound internet traffic are free
- The state file is in the Always Free Object Storage (20 GB) of the home
  region
- The budget alert in `my-git-projects/opentofu/oci` e-mails on any actual
  cost

## Backend

- **Type**: native Terraform
  [`oci` backend](https://developer.hashicorp.com/terraform/language/backend/oci)
  (Terraform >= 1.12) - OCI Object Storage bucket
  `ruzickap-my-oci-infra-state-files` (namespace `frnru5nyqqw4`,
  `eu-frankfurt-1`), key `ruzickap-my-oci-infra.tfstate`, lock file
  `ruzickap-my-oci-infra.tfstate.lock`, managed by
  [`my-git-projects/opentofu/oci`](https://github.com/ruzickap/my-git-projects/tree/main/opentofu/oci)
- **Credentials**: the OCI API key (`fnox.toml`) - no S3 Customer Secret
  Key
- **No client-side state encryption** - Terraform has none (an OpenTofu
  feature). The state is encrypted at rest by Object Storage (Oracle-managed
  key) and holds no passwords or tokens. Never add resources with secrets
  (passwords, private keys, tokens) to this state.

## Secrets Management

[fnox](https://github.com/jdx/fnox) (`fnox.toml`) reads the OCI API key
from AWS SSM Parameter Store (`eu-central-1`) using the `my-aws` profile -
twice, because the `oci` provider and the `oci` backend read different
environment variables (the backend reads `OCI_<attribute>`
case-sensitively):

| Environment variable | Used by        | SSM parameter                                   |
|----------------------|----------------|-------------------------------------------------|
| `OCI_PRIVATE_KEY`    | `oci` provider | `/account/oci/ruzickap/api-key/oci_private_key` |
| `OCI_private_key`    | `oci` backend  | `/account/oci/ruzickap/api-key/oci_private_key` |

The SSH public key (`ssh_public_key` in `main.tf`) is the ed25519 key
`petr.ruzicka@gmail.com` of the KeePassXC SSH agent - the private key never
leaves the Mac.

## Run Terraform

```bash
cd terraform/vm || exit
mise run init
mise run plan
mise run apply
mise run destroy
mise run terraform output
```

If the apply fails with `Out of host capacity`, there is no free Ampere A1
capacity at the moment. `mise run apply-retry` launches only the VM
(`-target`) in availability domains 1, 2 and 3 until it works, then applies
everything else (the data volume in the availability domain of the VM). It
retries only when all errors are `Out of host capacity`. An existing VM or
data volume never moves to another availability domain (`ignore_changes`).
Set the default of `variable "availability_domain"` (`main.tf`) to the
availability domain it prints - a later `-replace=oci_core_instance.this`
creates the VM there, next to the data volume.

`mise run destroy` fails on the data volume (`prevent_destroy`). Destroy
everything except the data, or delete the data on purpose:

```bash
cd terraform/vm || exit
# Everything except the data volume (the VM, its boot volume and the network)
# (the volume attachment, alarms, APM monitor and flow log depend on them)
mise run terraform destroy -target=oci_core_instance.this -target=module.vcn
```

To delete the data volume too, remove `prevent_destroy` from `main.tf` first.

## Connect

```bash
cd terraform/vm || exit
eval "$(mise run --quiet terraform output -raw ssh_command)"
```

## Updates

- **OS packages** - Ubuntu installs security updates automatically
  (`unattended-upgrades`); reboot when `/var/run/reboot-required` exists
- **New Ubuntu image** - ignored by Terraform
  (`ignore_changes = [source_details[0].source_id]`): a new image would
  replace the VM. Upgrade the OS inside the VM instead, or replace the VM on
  purpose (`mise run terraform apply -replace=oci_core_instance.this`) - only
  the boot volume is recreated, `/data` stays.
- **Changing `scripts/cloud-init.sh` is ignored** for the existing VM
  (`ignore_changes`, it runs only on the first boot anyway) - Terraform would
  destroy the VM first and the new one may fail with `Out of host capacity`.
  It applies to the next VM (`-replace=oci_core_instance.this`)

## Monitoring and Alarms

E-mail alarms (topic `vm-alerts`, subscription `petr.ruzicka@gmail.com`) on
the Oracle Cloud Agent metrics (`oci_computeagent`, plugin "Compute Instance
Monitoring"), the volume (`oci_blockstore`), VNIC (`oci_vcn`), infrastructure
health (`oci_compute_infrastructure_health`) and APM
(`oracle_apm_synthetics`) metrics:

| Alarm                      | Severity | Fires when                                                                         |
|----------------------------|----------|------------------------------------------------------------------------------------|
| `vm-down`                  | CRITICAL | no agent metrics for 5 minutes (stopped, hung, agent not running)                  |
| `vm-ssh-down`              | CRITICAL | SSH (TCP 22) not reachable from the internet for 20 minutes (APM)                  |
| `vm-infrastructure-down`   | CRITICAL | OCI infrastructure issue - the running instance is down (5 minutes)                |
| `vm-cpu-high`              | WARNING  | CPU utilization > 90 % for 15 minutes                                              |
| `vm-memory-high`           | WARNING  | memory utilization > 90 % for 15 minutes                                           |
| `vm-load-high`             | WARNING  | load average > 2x OCPUs (4) for 15 minutes - incl. I/O waits                       |
| `vm-boot-io-throttled`     | WARNING  | boot volume I/O throttled (performance limit) for 15 minutes                       |
| `vm-data-io-throttled`     | WARNING  | data volume (`/data`) I/O throttled (performance limit) for 15 minutes             |
| `vm-egress-high`           | WARNING  | > 12.5 GB sent per hour for 2 hours (300 GB/day) - 10 TB/month free egress at risk |
| `vm-conntrack-high`        | WARNING  | VNIC connection tracking table > 80 % full for 5 minutes (new connections dropped) |
| `vm-maintenance-scheduled` | INFO     | OCI scheduled an infrastructure maintenance of the instance                        |

- `vm-ssh-down` uses APM Availability Monitoring (Always Free APM domain
  `vm`): the network monitor `vm-ssh` opens a TCP connection to the public IP
  on port 22 every 10 minutes from the external vantage point
  `OraclePublicExternal-eu-frankfurt-1` (outside of OCI, like a real user).
  It checks the security list, the public IP and `sshd` - not the SSH login.
  Results: Console → Observability & Management → Application Performance
  Monitoring → Availability Monitoring.
- OCI sends a **confirmation e-mail** after the first apply - no alarm is
  delivered until the subscription is confirmed
- A stopped VM fires `vm-down` - expected
- **Disk space** of `/` and `/data` is not an Oracle Cloud Agent metric -
  check it with `df -h` (an alarm would need a custom metric posted from the
  VM with an instance principal: dynamic group + policy)

## VCN Flow Logs

The log `vm-public-flow-logs` (log group `vm`) records all accepted and
rejected connections of the public subnet - Console: Observability &
Management → Logging → Logs. Retention is 30 days (the minimum). Internet
scanners hitting SSH make most of the entries - check the log size in the
Console (Logging → Log Groups) to stay below the 10 GB per month.

## Data Volume (`/data`)

- `oci_core_volume.data` (150 GB) has `prevent_destroy` - it survives a VM
  replacement and `terraform destroy`
- Attached as `paravirtualized` (no iSCSI commands in the VM) with the
  consistent device path `/dev/oracleoci/oraclevdb` and in-transit
  encryption
- `scripts/cloud-init.sh` (first boot of every new VM) waits for the volume, formats
  it as ext4 (label `data`) **only if it is empty (all zeros)**, adds it to
  `/etc/fstab` by UUID with `nofail` (the VM boots even without the volume)
  and mounts it to `/data` - an existing volume keeps its data
- `/data` missing after the first boot (the volume was attached more than
  30 minutes after the VM, e.g. an interrupted apply) - run the script again,
  it is safe to repeat: `sudo bash /var/lib/cloud/instance/scripts/part-001`
- The boot volume holds only the OS - keep all data in `/data`

### Backups

- **Weekly incremental backup** of the data volume (custom policy
  `vm-data-weekly`, Sunday 03:00 UTC), kept **4 weeks**
  (`data_backup_retention_weeks`) - at most 5 backups exist at a time, the
  Always Free limit (boot + block volume backups together). The first backup
  of the chain is a full one.
- The guard fails the plan for a retention above 4 weeks. Oracle's bronze /
  silver / gold policies keep more backups and would cost money. Do not
  create manual backups or back up the boot volume - they count towards the
  same 5 backups.
- Backups are crash-consistent (like a power loss) - stop databases or
  freeze the file system (`fsfreeze`) around 03:00 UTC on Sunday if needed
- **Restore** creates a **new** volume from a backup (Console: Block Storage
  → Block Volume Backups → Create Block Volume). Two 150 GB volumes exceed
  the 200 GB Always Free block storage - the extra volume is billed (per
  hour) until the old one is deleted. To stay free, delete the current
  volume first (remove `prevent_destroy`), then restore.

## Why Terraform, not OpenTofu

The state should be in OCI without an extra static S3 key:

- OpenTofu has **no OCI Object Storage backend** - the supported
  [backends](https://opentofu.org/docs/language/settings/backends/configuration/)
  are `azure`, `consul`, `cos`, `gcs`, `http`, `kubernetes`, `oss`, `pg` and
  `s3`. The only way to OCI Object Storage is the `s3` backend with the
  [S3 Compatibility API](https://docs.oracle.com/en-us/iaas/Content/Object/Tasks/s3compatibleapi.htm),
  which accepts only **Customer Secret Keys** - long-lived access key + secret
  of an OCI user that can read and write every bucket of the tenancy.
- Terraform (>= 1.12) has a native `oci` backend with OCI authentication
  (API key, Instance / Resource Principal, ...) - no S3 keys, no AWS
  dependency
- OpenTofu state encryption would not help either: its key providers are
  `pbkdf2` (a static passphrase), `aws_kms`, `gcp_kms`, `azure_vault`,
  `openbao` and `external` - no OCI Vault, and the cloud KMS keys are not
  free
