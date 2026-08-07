#!/bin/bash


# Crea snapshots con btrfs sobre el directorio de OPL que tiene las memorycard

set -e
mkdir -p /mnt/administration/ps2

# Montaje del subvolumen raíz (si es necesario)
mount /dev/mapper/hdd500ps2-ps2 -o compress-force=zstd:13,noatime,defaults /mnt/administration/ps2

# Fecha para el nombre del snapshot
FECHA=$(date +%y%m%d)

# Crear carpeta del subvolumen en snapshots (si no existe)
mkdir -p /mnt/administration/ps2/@snapshots/VMC

# Crear snapshot de solo lectura
btrfs subvolume snapshot -r /mnt/administration/ps2/@VMC /mnt/administration/ps2/@snapshots/VMC/$FECHA

# Opcional: desmontar si quieres liberar el punto de montaje
umount -l /mnt/administration/ps2

