#!/bin/bash

set -euo pipefail

if [ $# -lt 1 ]; then
    echo "Uso: $0 <script.vpy> [directorio_salida] [opciones]"
    echo
    echo "Opciones:"
    echo "  -c, --codec CODEC    Códec de salida: ffv1 (por defecto) o x264"
    echo "  -r, --crf NUM        CRF para x264 (por defecto: 10)"
    echo
    echo "Ejemplos:"
    echo "  $0 script.vpy"
    echo "  $0 script.vpy salida"
    echo "  $0 script.vpy salida --codec x264"
    echo "  $0 script.vpy salida -c x264 -r 12"
    exit 1
fi

SCRIPT="$1"
shift

OUTDIR="video"
CODEC="ffv1"
CRF=10

# Segundo argumento opcional: directorio de salida
if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
    OUTDIR="$1"
    shift
fi

# Opciones
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--codec)
            if [ $# -lt 2 ]; then
                echo "Error: $1 requiere un códec"
                exit 1
            fi
            CODEC="$2"
            shift 2
            ;;

        -r|--crf)
            if [ $# -lt 2 ]; then
                echo "Error: $1 requiere un número"
                exit 1
            fi
            CRF="$2"
            shift 2
            ;;

        -h|--help)
            echo "Uso: $0 <script.vpy> [directorio_salida] [opciones]"
            echo
            echo "Opciones:"
            echo "  -c, --codec CODEC    ffv1 (por defecto) o x264"
            echo "  -r, --crf NUM        CRF para x264 (por defecto: 10)"
            exit 0
            ;;

        *)
            echo "Error: opción desconocida '$1'"
            exit 1
            ;;
    esac
done

if [ ! -f "$SCRIPT" ]; then
    echo "Error: no existe el script '$SCRIPT'"
    exit 1
fi

case "$CODEC" in
    ffv1|x264)
        ;;
    *)
        echo "Error: códec no soportado '$CODEC'"
        echo "       Usa: ffv1 o x264"
        exit 1
        ;;
esac

if ! [[ "$CRF" =~ ^[0-9]+$ ]]; then
    echo "Error: CRF debe ser un número entero"
    exit 1
fi

mkdir -p "$OUTDIR"

shopt -s nullglob

for f in *.mkv; do
    case "$CODEC" in
        ffv1)
            salida="$OUTDIR/${f%.mkv}.ffv1.mkv"

            echo "Procesando: $f"
            echo "  Códec: FFV1"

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
            ;;

        x264)
            salida="$OUTDIR/${f%.mkv}.x264.crf${CRF}.mkv"

            echo "Procesando: $f"
            echo "  Códec: x264"
            echo "  CRF: $CRF"

            vspipe \
                --arg "video=$f" \
                -c y4m \
                "$SCRIPT" - |
            ffmpeg \
                -i pipe: \
                -c:v libx264 \
                -preset medium \
                -crf "$CRF" \
                -pix_fmt yuv420p10le \
				-colorspace bt709 \
                -threads 16 \
                "$salida"
            ;;
    esac
done
