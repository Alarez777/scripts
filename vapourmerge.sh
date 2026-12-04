#!/bin/bash

set -euo pipefail

INDIR="."
VIDEODIR="video"
OUTDIR="final"
ambiguous=0
remove_processed=0

for arg in "$@"; do
    case "$arg" in
        -rm) remove_processed=1 ;;
        -h|--help)
            printf 'Uso: %s [-rm]\n' "${0##*/}"
            printf '  -rm  Borra el archivo procesado de video/ tras un remux correcto y verificado.\n'
            exit 0
            ;;
        *)
            printf 'Opcion desconocida: %s\nUso: %s [-rm]\n' "$arg" "${0##*/}" >&2
            exit 2
            ;;
    esac
done

shopt -s nullglob
scale='([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?'
denoise_suffix="^(\\.ss${scale})?(\\.lhs${scale})?\\.(luma|chroma|luma,chroma|chroma,luma|yuv)\\.ffv1\\.mkv$"

mkdir -p "$OUTDIR"

for original in "$INDIR"/*.mkv; do
    [ -e "$original" ] || continue

    base=$(basename "$original" .mkv)

    # Buscar el archivo procesado.
    # Priorizar FFV1, sin elegir silenciosamente entre distintas versiones.
    procesado=""

    ffv1="$VIDEODIR/${base}.ffv1.mkv"
    ffv1_files=()
    [[ ! -f "$ffv1" ]] || ffv1_files+=("$ffv1")
    for candidate in "$VIDEODIR/${base}.denoise"*.ffv1.mkv; do
        [[ -f "$candidate" ]] || continue
        candidate_name="${candidate##*/}"
        # Si coincide exactamente con otro original, pertenece a ese original.
        if [[ -f "$INDIR/${candidate_name%.ffv1.mkv}.mkv" ]]; then
            printf 'AVISO: %q coincide con otro original; no se usara para %q.\n' "$candidate" "$base" >&2
            continue
        fi
        suffix="${candidate#"$VIDEODIR/${base}.denoise"}"
        # Validar el sufijo completo evita confundir originales con prefijos comunes.
        [[ ! "$suffix" =~ $denoise_suffix ]] || ffv1_files+=("$candidate")
    done

    if (( ${#ffv1_files[@]} > 1 )); then
        printf 'AVISO: varias versiones FFV1 para %q. Se omite; deja solo la deseada en %q:\n' "$base" "$VIDEODIR" >&2
        printf '  %q\n' "${ffv1_files[@]}" >&2
        ambiguous=$((ambiguous + 1))
        continue
    elif (( ${#ffv1_files[@]} == 1 )); then
        procesado="${ffv1_files[0]}"
    else
        x264_files=( "$VIDEODIR/${base}.x264.crf"*.mkv )

        if [[ ${#x264_files[@]} -gt 0 ]]; then
            # Si hay varios CRF, usar el primero encontrado.
            procesado="${x264_files[0]}"
        fi
    fi

    if [[ -z "$procesado" ]]; then
        echo "⚠ No existe procesamiento para: $base"
        echo "  Buscado:"
        echo "    $ffv1"
        printf '    %s\n' "$VIDEODIR/${base}.denoise[.ssNUM][.lhsNUM].MODO.ffv1.mkv"
        echo "    $VIDEODIR/${base}.x264.crf*.mkv"
        continue
    fi

    # Conservar los detalles del procesamiento, quitando solo la etiqueta del codec.
    processed_name="${procesado##*/}"
    output_stem="${processed_name%.mkv}"
    if [[ "$procesado" == "$VIDEODIR/${base}.x264.crf"*.mkv ]]; then
        output_stem="${base}.${output_stem#"${base}.x264."}"
    else
        output_stem="${output_stem%.ffv1}"
    fi
    salida="$OUTDIR/${output_stem}.mkv"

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

    if (( remove_processed )); then
        # Con set -e, un error o aviso de mkvmerge impide llegar al borrado.
        # Comprobar ademas que el resultado existe y mkvmerge puede reconocerlo.
        if [[ -s "$salida" ]] && mkvmerge --identify "$salida" >/dev/null; then
            rm -- "$procesado"
            printf '✓ Eliminado de video/: %s\n' "$procesado"
        else
            printf 'ERROR: no se pudo verificar %s; se conserva %s.\n' "$salida" "$procesado" >&2
            exit 1
        fi
    fi

    echo "✓ Terminado"
done

echo
echo "Proceso finalizado."
(( ambiguous == 0 ))
