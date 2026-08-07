#!/bin/bash

set -euo pipefail

if [ $# -lt 1 ]; then
    echo "Uso: $0 <script.vpy> [directorio_salida]"
    exit 1
fi

SCRIPT="$1"
OUTDIR="${2:-video}"

if [ ! -f "$SCRIPT" ]; then
    echo "Error: no existe el script '$SCRIPT'"
    exit 1
fi

mkdir -p "$OUTDIR"

shopt -s nullglob

for f in *.mkv; do
    salida="$OUTDIR/${f%.mkv}.ffv1.mkv"

    echo "Procesando: $f"

    vspipe \
        --arg "video=$f" \
        -c y4m \
        "$SCRIPT" - |
    ffmpeg \
        -i pipe: \
        -c:v ffv1 \
        -level 3 \
        -threads 16 \
        "$salida"
done
