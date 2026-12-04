#!/usr/bin/env bash
set -Eeuo pipefail

# Convierte MKV/MP4 (y otros contenedores compatibles con FFmpeg) a MP4,
# conserva video/audio sin recodificar y convierte subtitulos de texto a
# pistas MP4 tx3g con handler sbtl y grupo alternativo 2.
#
# Uso:
#   ./convertir_ios.sh [--force] [archivo | directorio]

FORCE=0
TARGET="."
TARGET_SET=0

while (($#)); do
    case "$1" in
        --force|-f)
            FORCE=1
            shift
            ;;
        -h|--help)
            echo "Uso: $0 [--force] [archivo | directorio]"
            exit 0
            ;;
        --)
            shift
            if (($# != 1)) || ((TARGET_SET)); then
                echo "Error: indica un solo archivo o directorio." >&2
                exit 1
            fi
            TARGET="$1"
            TARGET_SET=1
            shift
            ;;
        -*)
            echo "Opción desconocida: $1" >&2
            exit 1
            ;;
        *)
            if ((TARGET_SET)); then
                echo "Error: indica un solo archivo o directorio." >&2
                exit 1
            fi
            TARGET="$1"
            TARGET_SET=1
            shift
            ;;
    esac
done

for cmd in ffmpeg ffprobe MP4Box python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: falta la herramienta requerida: $cmd" >&2
        exit 1
    fi
done

shopt -s nullglob nocaseglob

if [[ -d "$TARGET" ]]; then
    DIR=$(cd -- "$TARGET" && pwd -P)
    inputs=("$DIR"/*.mkv "$DIR"/*.mp4 "$DIR"/*.m4v "$DIR"/*.mov "$DIR"/*.avi "$DIR"/*.webm "$DIR"/*.ts)
elif [[ -f "$TARGET" ]]; then
    DIR=$(cd -- "$(dirname -- "$TARGET")" && pwd -P)
    inputs=("$DIR/$(basename -- "$TARGET")")
else
    echo "Error: no existe el archivo o directorio: $TARGET" >&2
    exit 1
fi

if ((${#inputs[@]} == 0)); then
    echo "No se encontraron archivos compatibles en: $DIR"
    exit 0
fi

for input in "${inputs[@]}"; do
    [[ -f "$input" ]] || continue

    filename=$(basename -- "$input")
    stem="${filename%.*}"
    lower_filename="${filename,,}"

    # Evitar procesar de nuevo los archivos creados por este script.
    if [[ "$lower_filename" == *_ios.mp4 ]]; then
        continue
    fi

    output="$DIR/${stem}_ios.mp4"

    if [[ -e "$output" && $FORCE -eq 0 ]]; then
        echo "Omitido (ya existe): $output"
        continue
    fi

    echo
    echo "============================================================"
    echo "Entrada: $filename"
    echo "Salida:  $(basename -- "$output")"
    echo "============================================================"

    tmpdir=$(mktemp -d "$DIR/.iosmp4.XXXXXX")
    base_mp4="$tmpdir/base.mp4"
    final_mp4="$tmpdir/final.mp4"

    # Extraer/remultiplexar video y audio sin recodificar.
    if ! ffmpeg -hide_banner -nostdin -y -loglevel error \
        -i "$input" \
        -map '0:v?' -map '0:a?' \
        -map_metadata 0 -map_chapters 0 \
        -c:v copy -c:a copy \
        -movflags +faststart \
        "$base_mp4"; then
        echo "Error: FFmpeg no pudo remultiplexar video/audio."
        echo "No se recodificó ningún flujo; quizá algún códec no sea compatible con MP4."
        rm -rf -- "$tmpdir"
        continue
    fi

    if [[ ! -s "$base_mp4" ]]; then
        echo "Error: FFmpeg no generó el MP4 intermedio."
        rm -rf -- "$tmpdir"
        continue
    fi

    # Obtener indice de stream, codec y etiquetas de idioma/titulo.
    if ! subtitle_info=$(ffprobe -v error -select_streams s \
        -show_entries stream=index,codec_name,codec_type:stream_tags=language,title \
        -of json "$input" | python3 -c '
import json, sys

obj = json.load(sys.stdin)
for stream in obj.get("streams", []):
    tags = stream.get("tags") or {}
    values = [
        str(stream.get("index", "")),
        str(stream.get("codec_name", "unknown")),
        str(tags.get("language") or "und"),
        str(tags.get("title", "")),
    ]
    values = [v.replace("\t", " ").replace("\r", " ").replace("\n", " ") for v in values]
    print("\t".join(values))
'); then
        echo "Error: no se pudieron leer las pistas con FFprobe."
        rm -rf -- "$tmpdir"
        continue
    fi

    mp4box_args=(-add "$base_mp4")
    extracted_count=0
    stream_number=0

    if [[ -n "$subtitle_info" ]]; then
        while IFS=$'\t' read -r stream_index codec_name language title; do
            [[ -n "$stream_index" ]] || continue
            ((stream_number += 1))

            srt="$tmpdir/sub_${stream_index}.srt"

            echo
            echo "Subtítulo $stream_number: stream $stream_index ($codec_name)"

            # FFmpeg convierte subtítulos de texto a SRT.
            # Los subtítulos gráficos (PGS/VobSub) normalmente no se pueden convertir a SRT.
            if ! ffmpeg -hide_banner -nostdin -y -loglevel error \
                -i "$input" -map "0:${stream_index}" -c:s srt "$srt"; then
                echo "  Omitido: no se pudo convertir esta pista a SRT (posiblemente gráfica)."
                continue
            fi

            if [[ ! -s "$srt" ]]; then
                echo "  Omitido: la pista no produjo subtítulos de texto."
                continue
            fi

            raw_lang="${language,,}"
            raw_lang="${raw_lang//_/-}"
            raw_title="${title,,}"

            case "$raw_lang" in
                es|spa|esp|spanish|español|espanol|castilian|castellano|es-mx|es-es|es-ar|es-cl|es-co|es-419)
                    lang="spa"
                    base_label="Español"
                    ;;
                en|eng|english|ingles|inglés|en-us|en-gb|en-au|en-ca|en-001)
                    lang="eng"
                    base_label="English"
                    ;;
                und|unknown|zxx|"")
                    case "$raw_title" in
                        *spanish*|*español*|*espanol*|*castellano*)
                            lang="spa"
                            base_label="Español"
                            ;;
                        *english*|*ingles*|*inglés*)
                            lang="eng"
                            base_label="English"
                            ;;
                        *)
                            lang="und"
                            base_label="Subtítulo $stream_number"
                            ;;
                    esac
                    ;;
                *)
                    if [[ "$raw_lang" =~ ^[a-z]{3}$ ]]; then
                        lang="$raw_lang"
                        base_label="$raw_lang"
                    else
                        lang="und"
                        base_label="Subtítulo $stream_number"
                    fi
                    ;;
            esac

            if [[ -n "$title" ]]; then
                title_lc="${title,,}"
                case "$lang:$title_lc" in
                    spa:español|spa:spanish|spa:espanol|eng:english|eng:inglés|eng:ingles)
                        label="$base_label"
                        ;;
                    spa:spanish\ *|spa:español\ *|spa:espanol\ *|eng:english\ *|eng:inglés\ *|eng:ingles\ *)
                        label="$title"
                        ;;
                    *)
                        label="$base_label - $title"
                        ;;
                esac
            else
                label="$base_label"
            fi

            # ':' separa opciones en la sintaxis de importación de MP4Box.
            label="${label//:/-}"
            label="${label//$'\n'/ }"
            label="${label//$'\r'/ }"

            echo "  Idioma: $lang | Etiqueta: $label"

            # Crear pista Timed Text de Apple dentro del grupo alternativo 2.
            mp4box_args+=(-add "$srt:lang=$lang:name=$label:hdlr=sbtl:group=2")
            ((extracted_count += 1))
        done <<< "$subtitle_info"
    fi

    echo
    echo "Pistas de texto convertidas: $extracted_count"

    if ((extracted_count > 0)); then
        echo "Creando pistas sbtl:tx3g en grupo 2..."
        if ! MP4Box "${mp4box_args[@]}" -new "$final_mp4"; then
            echo "Error: MP4Box no pudo generar el MP4 final."
            rm -rf -- "$tmpdir"
            continue
        fi
    else
        echo "No hay subtítulos de texto convertibles; se conserva solo video/audio."
        cp -- "$base_mp4" "$final_mp4"
    fi

    if [[ ! -s "$final_mp4" ]]; then
        echo "Error: no se generó un MP4 final válido."
        rm -rf -- "$tmpdir"
        continue
    fi

    if ((FORCE)); then
        mv -f -- "$final_mp4" "$output"
    elif [[ -e "$output" ]]; then
        echo "Omitido: la salida apareció durante el proceso: $output"
        rm -rf -- "$tmpdir"
        continue
    else
        mv -- "$final_mp4" "$output"
    fi

    echo "Completado: $output"
    rm -rf -- "$tmpdir"
done

echo
echo "Proceso terminado."
