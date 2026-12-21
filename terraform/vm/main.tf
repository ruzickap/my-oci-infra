terraform {
  # Native Terraform "oci" backend (Terraform >= 1.12) - bucket from my-git-projects/opentofu/oci, no S3 keys:
  # API key auth, the private key comes from OCI_private_key (fnox.toml)
  # No client-side state encryption (Terraform has none) - the state holds no secrets
  backend "oci" {
    bucket       = "ruzickap-my-oci-infra-state-files"
    namespace    = "frnru5nyqqw4"
    key          = "ruzickap-my-oci-infra.tfstate"
    region       = "eu-frankfurt-1"
    tenancy_ocid = "ocid1.tenancy.oc1..aaaaaaaaim45jmjy2ne6opt7mj63ketzhvyazvs34fioepeab4hkbw4i5meq"
    user_ocid    = "ocid1.user.oc1..aaaaaaaavhm5q3vgf54fcrxnoawvwlcdexr7h27ksy4we2z6g5gx6ksgqymq"
    fingerprint  = "91:da:e3:83:a6:b5:45:8a:98:4d:93:0a:94:53:4d:88"
  }
  required_version = "~> 1.17"
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "10.0.0"
    }
  }
}

locals {
  # keep-sorted start
  # Weekly incremental backups of the data volume kept this many weeks - max. 5 volume backups are Always Free
  data_backup_retention_weeks = 4
  # User email address used for ownership
  my_email = "petr.ruzicka@gmail.com"
  # OCI API key auth (not secrets) - the private key comes from OCI_PRIVATE_KEY (fnox.toml)
  oci_fingerprint  = "91:da:e3:83:a6:b5:45:8a:98:4d:93:0a:94:53:4d:88"
  oci_region       = "eu-frankfurt-1"
  oci_tenancy_ocid = "ocid1.tenancy.oc1..aaaaaaaaim45jmjy2ne6opt7mj63ketzhvyazvs34fioepeab4hkbw4i5meq"
  oci_user_ocid    = "ocid1.user.oc1..aaaaaaaavhm5q3vgf54fcrxnoawvwlcdexr7h27ksy4we2z6g5gx6ksgqymq"
  # SSH public key (KeePassXC SSH agent) - the private key never leaves the Mac
  ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIF58juRs3gDSCFXARSXBBSegOmmBxXln9MVk2Zcq3HGh petr.ruzicka@gmail.com"
  tags = {
    managed-by = "terraform"
    owner      = local.my_email
    repository = "https://github.com/ruzickap/my-oci-infra"
  }
  # Ampere A1 Always Free (since 2026-06-15): 2 OCPUs, 12 GB memory, 200 GB block storage (boot + block volumes) in total
  # Minimum sizes: boot volume 47 GB, block volume 50 GB
  vm_shape = {
    shape            = "VM.Standard.A1.Flex"
    ocpus            = 2
    memory           = 12
    boot_volume_size = 50
    data_volume_size = 150
  }
  # keep-sorted end
}

# Private key from the OCI_PRIVATE_KEY environment variable (fnox.toml) - one line, the provider converts literal \n to line breaks
provider "oci" {
  fingerprint  = local.oci_fingerprint
  region       = local.oci_region
  tenancy_ocid = local.oci_tenancy_ocid
  user_ocid    = local.oci_user_ocid
}

# Always Free guard - the plan fails before anything billable is created

# tflint-ignore: terraform_unused_declarations
data "oci_identity_region_subscriptions" "this" {
  tenancy_id = local.oci_tenancy_ocid

  lifecycle {
    precondition {
      condition     = local.vm_shape.shape == "VM.Standard.A1.Flex"
      error_message = "Only the \"VM.Standard.A1.Flex\" shape is Always Free"
    }
    precondition {
      condition     = local.vm_shape.ocpus <= 2 && local.vm_shape.memory <= 12
      error_message = "The VM exceeds the Always Free Ampere A1 limit of 2 OCPUs and 12 GB memory"
    }
    precondition {
      condition     = local.vm_shape.boot_volume_size >= 47 && local.vm_shape.data_volume_size >= 50
      error_message = "The boot volume must have at least 47 GB and the block volume at least 50 GB (OCI minimums)"
    }
    precondition {
      condition     = local.vm_shape.boot_volume_size + local.vm_shape.data_volume_size <= 200
      error_message = "The boot + data volumes exceed the Always Free limit of 200 GB block storage"
    }
    precondition {
      condition     = 3600 / local.apm_ssh_check_interval <= 10
      error_message = "The APM SSH monitor would run more than the 10 Always Free monitor runs per hour"
    }
    # A weekly backup kept N weeks means up to N + 1 backups while the oldest one expires
    precondition {
      condition     = local.data_backup_retention_weeks >= 1 && local.data_backup_retention_weeks <= 4
      error_message = "Weekly data volume backups kept more than 4 weeks exceed the 5 Always Free volume backups"
    }
    postcondition {
      condition     = contains([for r in self.region_subscriptions : r.region_name if r.is_home_region], local.oci_region)
      error_message = "Region \"${local.oci_region}\" is not the home region of the tenancy - Always Free Ampere A1 is available only there"
    }
  }
}

data "oci_identity_availability_domains" "this" {
  compartment_id = local.oci_tenancy_ocid
}

# Newest Ubuntu 26.04 platform image for Ampere A1 (aarch64) - the exact version excludes the "Minimal" images
data "oci_core_images" "ubuntu" {
  compartment_id           = local.oci_tenancy_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "26.04"
  shape                    = local.vm_shape.shape
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

# Network - VCN with a public subnet (Always Free: max. 2 VCNs, no NAT / service gateway)

# VCN, internet gateway + route table, public subnet. The default security list (lockdown_default_seclist = false)
# allows SSH (22) and ICMP "fragmentation needed" from anywhere and all egress
module "vcn" {
  # checkov:skip=CKV_TF_1:Registry module pinned to an exact version (bumped by Renovate)
  source  = "oracle-terraform-modules/vcn/oci"
  version = "4.0.0"

  compartment_id                = local.oci_tenancy_ocid
  tenancy_id                    = local.oci_tenancy_ocid
  vcn_name                      = "vm"
  vcn_dns_label                 = "vm"
  vcn_cidrs                     = ["10.0.0.0/16"]
  create_internet_gateway       = true
  internet_gateway_display_name = "vm"
  lockdown_default_seclist      = false
  freeform_tags                 = local.tags

  subnets = {
    public = {
      name = "vm-public"
      # Only ipv4cidr_blocks - with cidr_block the module sends both and OCI rejects the subnet
      ipv4cidr_blocks = ["10.0.0.0/24"]
      dns_label       = "public"
      type            = "public"
      # The module defaults it to true without IPv6 - OCI then rejects public IPs in the subnet
      prohibit_internet_ingress = false
    }
  }
}

# VM - Ubuntu 26.04, Ampere A1 (all of the Always Free compute and block storage)

# `mise run apply-retry` tries all ADs (-var). Used only for a new VM (ignore_changes) - set the default to the
# AD of the VM, so -replace=oci_core_instance.this keeps it in the AD of the data volume
variable "availability_domain" {
  description = "Availability domain (1-3) of the VM and the data volume"
  type        = number
  default     = 1

  validation {
    condition     = contains([1, 2, 3], var.availability_domain)
    error_message = "The availability domain must be 1, 2 or 3"
  }
}

locals {
  availability_domain = data.oci_identity_availability_domains.this.availability_domains[var.availability_domain - 1].name
}

resource "oci_core_instance" "this" {
  compartment_id      = local.oci_tenancy_ocid
  availability_domain = local.availability_domain
  display_name        = "vm"
  shape               = local.vm_shape.shape
  freeform_tags       = local.tags

  shape_config {
    ocpus         = local.vm_shape.ocpus
    memory_in_gbs = local.vm_shape.memory
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu.images[0].id
    boot_volume_size_in_gbs = local.vm_shape.boot_volume_size
  }

  create_vnic_details {
    subnet_id        = module.vcn.subnet_id["vm-public"]
    assign_public_ip = true
    hostname_label   = "vm"
  }

  # Ubuntu user "ubuntu"; OS updates by unattended-upgrades (Ubuntu default)
  # scripts/cloud-init.sh formats (only if empty) and mounts the data volume to /data on the first boot
  metadata = {
    ssh_authorized_keys = local.ssh_public_key
    user_data           = filebase64("${path.module}/scripts/cloud-init.sh")
  }

  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  # Oracle Cloud Agent metrics (CPU, memory, disk I/O, network) for the alarms - Monitoring is Always Free
  agent_config {
    is_monitoring_disabled = false
    is_management_disabled = false

    plugins_config {
      name          = "Compute Instance Monitoring"
      desired_state = "ENABLED"
    }
  }

  # Encrypt the boot volume traffic between the VM and the storage (free); OCI requires network_type with launch_options
  launch_options {
    network_type                        = "PARAVIRTUALIZED"
    is_pv_encryption_in_transit_enabled = true
  }

  lifecycle {
    # A newer Ubuntu image or a cloud-init.sh change must not replace the VM - the old one is destroyed first and
    # the new one may fail with "Out of host capacity". Replace on purpose: -replace=oci_core_instance.this
    # A different var.availability_domain (apply-retry) must not move an existing VM either
    ignore_changes = [availability_domain, source_details[0].source_id, metadata["user_data"]]
  }
}

# Data volume - /data, survives the VM (replacement, rebuild)

resource "oci_core_volume" "data" {
  # checkov:skip=CKV_OCI_2:Backups come from the custom policy oci_core_volume_backup_policy.data (assignment below)
  # checkov:skip=CKV_OCI_3:Personal account - Oracle-managed encryption key is sufficient, Vault key not needed
  compartment_id = local.oci_tenancy_ocid
  # No reference to the VM - "destroy -target=oci_core_instance.this" must not include the volume
  availability_domain = local.availability_domain
  display_name        = "vm-data"
  size_in_gbs         = local.vm_shape.data_volume_size
  freeform_tags       = local.tags

  lifecycle {
    # The data must survive "terraform destroy" - remove this line to delete the volume on purpose
    prevent_destroy = true
    # Like the VM - another var.availability_domain must not replace the existing volume
    ignore_changes = [availability_domain]
  }
}

# Paravirtualized (no iSCSI setup in the VM) with a consistent device path for scripts/cloud-init.sh
resource "oci_core_volume_attachment" "data" {
  attachment_type                     = "paravirtualized"
  instance_id                         = oci_core_instance.this.id
  volume_id                           = oci_core_volume.data.id
  display_name                        = "vm-data"
  device                              = "/dev/oracleoci/oraclevdb"
  is_pv_encryption_in_transit_enabled = true
}

# Weekly incremental backup (Sunday 03:00 UTC) - Oracle bronze / silver / gold policies keep more than the
# 5 Always Free volume backups; the first backup of the chain is a full one
resource "oci_core_volume_backup_policy" "data" {
  compartment_id = local.oci_tenancy_ocid
  display_name   = "vm-data-weekly"
  freeform_tags  = local.tags

  schedules {
    backup_type       = "INCREMENTAL"
    period            = "ONE_WEEK"
    offset_type       = "STRUCTURED"
    day_of_week       = "SUNDAY"
    hour_of_day       = 3
    time_zone         = "UTC"
    retention_seconds = local.data_backup_retention_weeks * 7 * 24 * 60 * 60
  }
}

resource "oci_core_volume_backup_policy_assignment" "data" {
  asset_id  = oci_core_volume.data.id
  policy_id = oci_core_volume_backup_policy.data.id
}

# Monitoring - e-mail alarms (Always Free: 50 alarms, 1,000 e-mail notifications per month)

resource "oci_ons_notification_topic" "alerts" {
  compartment_id = local.oci_tenancy_ocid
  name           = "vm-alerts"
  description    = "Alarms of the vm instance (terraform/vm)"
  freeform_tags  = local.tags
}

# OCI sends a confirmation e-mail after the first apply - no alarms are delivered until it is confirmed
resource "oci_ons_subscription" "alerts_email" {
  compartment_id = local.oci_tenancy_ocid
  topic_id       = oci_ons_notification_topic.alerts.id
  protocol       = "EMAIL"
  endpoint       = local.my_email
  freeform_tags  = local.tags
}

locals {
  vm_alarms = {
    vm-down = {
      namespace = "oci_computeagent"
      severity  = "CRITICAL"
      query     = "CpuUtilization[1m]{resourceId = \"${oci_core_instance.this.id}\"}.absent()"
      pending   = "PT5M"
      body      = "The vm instance sends no metrics for 5 minutes - it is stopped, hung or the Oracle Cloud Agent does not run"
    }
    vm-cpu-high = {
      namespace = "oci_computeagent"
      severity  = "WARNING"
      query     = "CpuUtilization[5m]{resourceId = \"${oci_core_instance.this.id}\"}.mean() > 90"
      pending   = "PT15M"
      body      = "CPU utilization of the vm instance is above 90 % for 15 minutes"
    }
    vm-memory-high = {
      namespace = "oci_computeagent"
      severity  = "WARNING"
      query     = "MemoryUtilization[5m]{resourceId = \"${oci_core_instance.this.id}\"}.mean() > 90"
      pending   = "PT15M"
      body      = "Memory utilization of the vm instance is above 90 % for 15 minutes"
    }
    # Load (runnable + I/O waiting processes) above 2x the number of OCPUs - also catches I/O waits that CPU misses
    vm-load-high = {
      namespace = "oci_computeagent"
      severity  = "WARNING"
      query     = "LoadAverage[5m]{resourceId = \"${oci_core_instance.this.id}\"}.mean() > ${local.vm_shape.ocpus * 2}"
      pending   = "PT15M"
      body      = "Load average of the vm instance is above ${local.vm_shape.ocpus * 2} (2x OCPUs) for 15 minutes"
    }
    # OCI infrastructure problem (not the OS) - the instance is running, but down
    vm-infrastructure-down = {
      namespace = "oci_compute_infrastructure_health"
      severity  = "CRITICAL"
      query     = "instance_status[1m]{resourceId = \"${oci_core_instance.this.id}\"}.max() > 0"
      pending   = "PT5M"
      body      = "OCI reports an infrastructure issue of the vm instance (instance_status = 1) - contact support after 30 minutes"
    }
    vm-maintenance-scheduled = {
      namespace = "oci_compute_infrastructure_health"
      severity  = "INFO"
      query     = "maintenance_status[1h]{resourceId = \"${oci_core_instance.this.id}\"}.max() > 0"
      pending   = "PT1M"
      body      = "OCI scheduled an infrastructure maintenance of the vm instance - see the maintenance time in the Console"
    }
    # The volumes hit their performance limit (Balanced, 10 VPUs/GB) - "huge I/O"
    vm-boot-io-throttled = {
      namespace = "oci_blockstore"
      severity  = "WARNING"
      query     = "VolumeThrottledIOs[5m]{resourceId = \"${oci_core_instance.this.boot_volume_id}\"}.sum() > 0"
      pending   = "PT15M"
      body      = "Boot volume I/O of the vm instance is throttled for 15 minutes (volume performance limit reached)"
    }
    vm-data-io-throttled = {
      namespace = "oci_blockstore"
      severity  = "WARNING"
      query     = "VolumeThrottledIOs[5m]{resourceId = \"${oci_core_volume.data.id}\"}.sum() > 0"
      pending   = "PT15M"
      body      = "Data volume (/data) I/O of the vm instance is throttled for 15 minutes (volume performance limit reached)"
    }
    # Outbound traffic: 10 TB per month are free - 12.5 GB per hour (300 GB per day) keeps a month below 9.3 TB
    # Alarm intervals and pending durations are max. 1h, so the pace has to last 2 hours
    vm-egress-high = {
      namespace = "oci_vcn"
      severity  = "WARNING"
      query     = "VnicToNetworkBytes[1h]{resourceId = \"${data.oci_core_vnic_attachments.vm.vnic_attachments[0].vnic_id}\"}.sum() > ${12.5 * 1000 * 1000 * 1000}"
      pending   = "PT1H"
      body      = "The vm instance sends more than 12.5 GB per hour for 2 hours - at this pace (300 GB per day) the 10 TB per month of free outbound traffic would run out"
    }
    # A full connection tracking table drops new connections (e.g. during a scan / flood) - OCI landing zone default
    vm-conntrack-high = {
      namespace = "oci_vcn"
      severity  = "WARNING"
      query     = "VnicConntrackUtilPercent[5m]{resourceId = \"${data.oci_core_vnic_attachments.vm.vnic_attachments[0].vnic_id}\"}.max() > 80"
      pending   = "PT5M"
      body      = "The connection tracking table of the vm instance VNIC is more than 80 % full - new connections may be dropped"
    }
    # All SSH checks (APM network monitor, every 10 minutes) of 2 consecutive windows failed
    # The resource id is "monitors/<monitor OCID>/apmDomainId/<domain OCID>" - the metric needs the monitor OCID
    vm-ssh-down = {
      namespace = "oracle_apm_synthetics"
      severity  = "CRITICAL"
      query     = "Availability[10m]{MonitorId = \"${split("/", oci_apm_synthetics_monitor.ssh.id)[1]}\"}.max() < 1"
      pending   = "PT20M"
      body      = "SSH (TCP 22) of the vm instance is not reachable from the internet (APM vantage point ${local.apm_vantage_point})"
    }
  }
}

# APM Availability Monitoring - is SSH reachable from the internet?
# Always Free: 1 APM domain, 10 monitor runs per hour (this monitor: 6 per hour)

locals {
  # Seconds between the SSH checks - max. 10 Always Free monitor runs per hour (guarded)
  apm_ssh_check_interval = 600
  apm_vantage_point      = "OraclePublicExternal-eu-frankfurt-1"
}

resource "oci_apm_apm_domain" "this" {
  compartment_id = local.oci_tenancy_ocid
  display_name   = "vm"
  description    = "Availability monitoring of the vm instance (terraform/vm)"
  is_free_tier   = true
  freeform_tags  = local.tags
}

# TCP connection to port 22 (no login) from outside of OCI (external vantage point) - checks the security list,
# the public IP and sshd
resource "oci_apm_synthetics_monitor" "ssh" {
  apm_domain_id              = oci_apm_apm_domain.this.id
  display_name               = "vm-ssh"
  monitor_type               = "NETWORK"
  target                     = "${oci_core_instance.this.public_ip}:22"
  repeat_interval_in_seconds = local.apm_ssh_check_interval
  timeout_in_seconds         = 60
  status                     = "ENABLED"
  freeform_tags              = local.tags

  vantage_points {
    name = local.apm_vantage_point
  }

  configuration {
    config_type = "NETWORK_CONFIG"

    network_configuration {
      protocol          = "TCP"
      probe_mode        = "SYN"
      number_of_hops    = 15
      probe_per_hop     = 3
      transmission_rate = 10
    }
  }

  availability_configuration {
    max_allowed_failures_per_interval = 0
    min_allowed_runs_per_interval     = 1
  }
}

# Primary VNIC of the VM - the oci_vcn metrics (network traffic) use its OCID
data "oci_core_vnic_attachments" "vm" {
  compartment_id = local.oci_tenancy_ocid
  instance_id    = oci_core_instance.this.id
}

resource "oci_monitoring_alarm" "vm" {
  for_each              = local.vm_alarms
  compartment_id        = local.oci_tenancy_ocid
  metric_compartment_id = local.oci_tenancy_ocid
  display_name          = each.key
  namespace             = each.value.namespace
  query                 = each.value.query
  severity              = each.value.severity
  pending_duration      = each.value.pending
  body                  = each.value.body
  message_format        = "ONS_OPTIMIZED"
  destinations          = [oci_ons_notification_topic.alerts.id]
  is_enabled            = true
  freeform_tags         = local.tags
}

# VCN Flow Logs - accepted / rejected traffic of the public subnet
# Always Free tenancies: max. 10 GB of logs per month shared by all OCI Logging logs

resource "oci_logging_log_group" "this" {
  compartment_id = local.oci_tenancy_ocid
  display_name   = "vm"
  description    = "Logs of the vm instance and its network (terraform/vm)"
  freeform_tags  = local.tags
}

# 30 days is the minimum retention
resource "oci_logging_log" "vcn_flow_logs" {
  display_name       = "vm-public-flow-logs"
  log_group_id       = oci_logging_log_group.this.id
  log_type           = "SERVICE"
  is_enabled         = true
  retention_duration = 30
  freeform_tags      = local.tags

  configuration {
    compartment_id = local.oci_tenancy_ocid

    source {
      source_type = "OCISERVICE"
      service     = "flowlogs"
      resource    = module.vcn.subnet_id["vm-public"]
      category    = "all"
    }
  }
}

output "availability_domain" {
  description = "Availability domain (1-3) of the VM - the default of var.availability_domain"
  value       = index(data.oci_identity_availability_domains.this.availability_domains[*].name, oci_core_instance.this.availability_domain) + 1
}

output "public_ip" {
  description = "Public IP address of the VM"
  value       = oci_core_instance.this.public_ip
}

output "ssh_command" {
  description = "SSH command to connect to the VM"
  value       = "ssh ubuntu@${oci_core_instance.this.public_ip}"
}
