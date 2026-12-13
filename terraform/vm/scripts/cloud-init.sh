#!/usr/bin/env bash
# cloud-init user data (first boot only): format the OCI data volume if it is empty and mount it to /data
set -euo pipefail

DEVICE="/dev/oracleoci/oraclevdb"
MOUNT_POINT="/data"

# Terraform attaches the volume after the instance is running - wait for it (max. 30 minutes)
for _ in $(seq 1 180); do
  [[ -b "${DEVICE}" ]] && break
  sleep 10
done
if [[ ! -b "${DEVICE}" ]]; then
  echo "Data volume ${DEVICE} is not attached" >&2
  exit 1
fi

# Format only a new (all zeros) volume - a read error or any existing data means no mkfs
if cmp -s -n 1048576 /dev/zero "${DEVICE}"; then
  mkfs.ext4 -L data "${DEVICE}"
fi

UUID=$(blkid -s UUID -o value "${DEVICE}")
mkdir -p "${MOUNT_POINT}"
# nofail - the VM still boots when the volume is detached
if ! grep -q "UUID=${UUID}" /etc/fstab; then
  echo "UUID=${UUID} ${MOUNT_POINT} ext4 defaults,noatime,nofail 0 2" >> /etc/fstab
fi
systemctl daemon-reload
mountpoint -q "${MOUNT_POINT}" || mount "${MOUNT_POINT}"
