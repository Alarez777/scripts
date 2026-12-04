#!/usr/bin/env bash

set -euo pipefail

# Uso:
#   ./agregar_subtitulos.sh
#   ./agregar_subtitulos.sh "/ruta/videos"
#   ./agregar_subtitulos.sh --force "/ruta/videos"

FORCE=0
DIR="."
DIR_SET=0

while (($#)); do
    case "$1" in
        --force|-f)
            FORCE=1
            shift
            ;;
        -h|--help)
            echo "Uso: $0 [--force] [directorio]"
            exit 0
            ;;
        --)
            shift
            if (($# != 1)); then
                echo "Error: indica un solo directorio."
                exit 1
            fi
            DIR="$1"
            DIR_SET=1
            shift
            ;;
        -*)
            echo "Opción desconocida: $1"
            exit 1
            ;;
        *)
            if ((DIR_SET)); then
                echo "Error: indica un solo directorio."
                exit 1
            fi
            DIR="$1"
            DIR_SET=1
            shift
            ;;
    esac
done

# Comprobar MP4Box
if ! command -v MP4Box >/dev/null 2>&1; then
    echo "Error: MP4Box no está instalado."
    exit 1
fi

# Comprobar directorio
if [[ ! -d "$DIR" ]]; then
    echo "Error: directorio inexistente: $DIR"
    exit 1
fi

DIR=$(cd -- "$DIR" && pwd -P)

# Buscar archivos ignorando mayúsculas/minúsculas
shopt -s nullglob nocaseglob nocasematch

videos=("$DIR"/*.mp4)

if ((${#videos[@]} == 0)); then
    echo "No se encontraron videos MP4."
    exit 0
fi

for video in "${videos[@]}"; do

    filename=$(basename "$video")
    stem="${filename%.*}"
    output="$DIR/${stem}_subs.mp4"

    # No sobrescribir archivos existentes
    if [[ -e "$output" && $FORCE -eq 0 ]]; then
        echo "Omitido (ya existe): $output"
        continue
    fi

    # Buscar subtítulos asociados
    subtitles=()

    for srt in "$DIR"/*.srt; do
        srtname=$(basename "$srt")

        if [[ "$srtname" == "$stem".srt ]]; then
            subtitles+=("$srt")
        elif [[ "$srtname" == "$stem".*.srt ]]; then
            subtitles+=("$srt")
        fi
    done

    if ((${#subtitles[@]} == 0)); then
        echo "Sin subtítulos: $filename"
        continue
    fi

    echo
    echo "Video: $filename"
    echo "Subtítulos encontrados: ${#subtitles[@]}"

    # Primero se agrega el video original
    args=(-add "$video")

    for srt in "${subtitles[@]}"; do

        srtname=$(basename "$srt")

        # Obtener sufijo del subtítulo
        if [[ "$srtname" == "$stem".srt ]]; then
            suffix=""
        else
            suffix="${srtname:$(( ${#stem} + 1 ))}"
            suffix="${suffix%.*}"
        fi

        lang="und"
        label="Subtítulos"

        IFS='.' read -ra tokens <<< "$suffix"

        # Detectar idioma
        for token in "${tokens[@]}"; do

            token="${token,,}"
            token="${token//_/-}"

            case "$token" in
                es|spa|esp|spanish|español|espanol|castellano|castilian|es-mx|es-es|es-ar|es-cl|es-co|es-419)
                    lang="spa"
                    label="Español"
                    break
                    ;;

                en|eng|english|ingles|inglés|en-us|en-gb|en-au|en-ca|en-001)
                    lang="eng"
                    label="English"
                    break
                    ;;
            esac
        done

        # Etiqueta para idiomas no reconocidos
        if [[ "$lang" == "und" ]]; then
            if [[ -n "$suffix" ]]; then
                label="${suffix//[._]/ }"
                label="${label^}"
            fi
        fi

        # Evitar separadores que interfieran con las opciones de MP4Box
        label="${label//:/-}"

        echo "  - $srtname [$label] ($lang)"

        # Agregar subtítulo:
        # sbtl = Subtitle Handler
        # group=2 = Grupo alternativo 2
        args+=(-add "$srt:lang=$lang:name=$label:hdlr=sbtl:group=2")

    done

    # Directorio temporal
    tmpdir=$(mktemp -d "$DIR/.mp4box.XXXXXX")
    tmpfile="$tmpdir/output.mp4"

    echo "Generando: $(basename "$output")"
    echo "Grupo alternativo: 2"

    # Crear MP4 nuevo sin recodificar
    if MP4Box "${args[@]}" -new "$tmpfile"; then

        if [[ ! -s "$tmpfile" ]]; then
            echo "Error: MP4Box no generó un archivo válido."
        elif ((FORCE)); then
            if mv -f -- "$tmpfile" "$output"; then
                echo "Completado: $output"
            else
                echo "Error al mover el archivo generado."
            fi
        elif [[ -e "$output" ]]; then
            echo "Omitido: el archivo de salida ya existe."
        elif mv -- "$tmpfile" "$output"; then
            echo "Completado: $output"
        else
            echo "Error al mover el archivo generado."
        fi

    else
        echo "Error procesando: $filename"
    fi

    rm -rf -- "$tmpdir"

done

echo
echo "Proceso terminado."

