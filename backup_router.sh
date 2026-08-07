#!/bin/bash

set -e

VM_NAME="openwrt"
VG_NAME="gv1tb"
LV_NAME="openwrt"

SNAP_NAME="openwrt-backup-$(date +%Y%m%d-%H%M%S)"
SNAP_SIZE="1G"

echo "[1/5] Apagando VM..."
virsh shutdown "$VM_NAME"

echo "Esperando a que la VM se apague..."

while true; do
    STATE=$(virsh domstate "$VM_NAME" | tr '[:upper:]' '[:lower:]')

    if [[ "$STATE" == *"apag"* ]] || [[ "$STATE" == *"shut off"* ]]; then
        break
    fi

    sleep 2
done

echo "[2/5] Creando snapshot LVM..."

lvcreate \
    --snapshot \
    --size "$SNAP_SIZE" \
    --name "$SNAP_NAME" \
    "/dev/$VG_NAME/$LV_NAME"

echo "[3/5] Encendiendo VM..."

virsh start "$VM_NAME"

echo "[4/5] Estado final:"
virsh list --all

echo
echo "Snapshot creado:"
echo "/dev/$VG_NAME/$SNAP_NAME"

