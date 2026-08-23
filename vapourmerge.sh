#!/bin/bash

set -euo pipefail

INDIR="."
VIDEODIR="video"
OUTDIR="final"

mkdir -p "$OUTDIR"

for original in "$INDIR"/*.mkv; do
    [ -e "$original" ] || continue

    base=$(basename "$original" .mkv)

    # Buscar el archivo procesado.
    # Se da prioridad a FFV1 y después a cualquier x264.crfXX.
    procesado=""

    ffv1="$VIDEODIR/${base}.ffv1.mkv"

    if [[ -f "$ffv1" ]]; then
        procesado="$ffv1"
    else
        shopt -s nullglob
        x264_files=( "$VIDEODIR/${base}.x264.crf"*.mkv )
        shopt -u nullglob

        if [[ ${#x264_files[@]} -gt 0 ]]; then
            # Si hay varios CRF, usar el primero encontrado.
            procesado="${x264_files[0]}"
        fi
    fi

    if [[ -z "$procesado" ]]; then
        echo "⚠ No existe procesamiento para: $base"
        echo "  Buscado:"
        echo "    $ffv1"
        echo "    $VIDEODIR/${base}.x264.crf*.mkv"
        continue
    fi

    salida="$OUTDIR/${base}.mkv"

    # Obtener Display Aspect Ratio
    dar=$(mediainfo \
        --Inform="Video;%DisplayAspectRatio/String%" \
        "$original" |
        head -n1 |
        tr -d '[:space:]')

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
    echo "Fuente     : $procesado"
    echo "Aspecto    : ${dar:-sin especificar}"
    echo "Salida     : $salida"

    if [[ -n "$dar" ]]; then
        mkvmerge \
            -o "$salida" \
            --aspect-ratio 0:"$dar" \
            "$procesado" \
            --no-video "$original"
    else
        mkvmerge \
            -o "$salida" \
            "$procesado" \
            --no-video "$original"
    fi

    echo "✓ Terminado"
done

echo
echo "Proceso finalizado."
