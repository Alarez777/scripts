#!/bin/bash
set -euo pipefail

set_title() {
    local file="$1"

    local title
    title=$(basename "$file" .mkv)

    echo "Procesando: $file"
    mkvpropedit "$file" --edit info --set "title=$title"
}


case "${1:-}" in
    -r|--recursive)

        if [[ $# -gt 1 ]]; then
            echo "Error: --recursive no acepta archivos como argumento"
            exit 1
        fi

        fd -e mkv -x bash -c '
            file="$1"
            title=$(basename "$file" .mkv)
            echo "Procesando: $file"
            mkvpropedit "$file" --edit info --set "title=$title"
        ' bash {}

        ;;

    "")

        fd -d 1 -e mkv -x bash -c '
            file="$1"
            title=$(basename "$file" .mkv)
            echo "Procesando: $file"
            mkvpropedit "$file" --edit info --set "title=$title"
        ' bash {}

        ;;

    *.mkv)

        if [[ ! -f "$1" ]]; then
            echo "Error: archivo no encontrado: $1"
            exit 1
        fi

        set_title "$1"

        ;;

    *)

        echo "Uso:"
        echo "  $0 archivo.mkv"
        echo "  $0"
        echo "  $0 --recursive"
        exit 1

        ;;
esac
