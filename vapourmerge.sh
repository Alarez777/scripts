#!/bin/bash

set -euo pipefail

INDIR="."
VIDEODIR="video"
OUTDIR="final"

mkdir -p "$OUTDIR"

for original in "$INDIR"/*.mkv; do
    [ -e "$original" ] || continue

    base=$(basename "$original" .mkv)
    ffv1="$VIDEODIR/${base}.ffv1.mkv"
    salida="$OUTDIR/${base}.mkv"

    if [[ ! -f "$ffv1" ]]; then
        echo "⚠ No existe: $ffv1"
        continue
    fi

    # Obtener Display Aspect Ratio
    dar=$(mediainfo --Inform="Video;%DisplayAspectRatio/String%" "$original" | head -n1 | tr -d '[:space:]')

    case "$dar" in
        1.333|1.333:1|4:3)
            dar="4/3"
            ;;
        1.778|1.778:1|16:9)
            dar="16/9"
            ;;
        "")
            echo "⚠ No se pudo obtener el DAR de $original. Se omitirá."
            ;;
    esac

    echo
    echo "========================================"
    echo "Procesando : $base"
    echo "Aspecto    : ${dar:-sin especificar}"
    echo "Salida     : $salida"

    if [[ -n "$dar" ]]; then
        mkvmerge \
            -o "$salida" \
            --aspect-ratio 0:"$dar" \
            "$ffv1" \
            --no-video "$original"
    else
        mkvmerge \
            -o "$salida" \
            "$ffv1" \
            --no-video "$original"
    fi

    echo "✓ Terminado"
done

echo
echo "Proceso finalizado."
