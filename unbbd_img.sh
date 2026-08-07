#!/bin/bash

# Quita las etiquetas img y el ressultado se va al portapapeles
# Verifica si xclip está instalado
if ! command -v xclip &> /dev/null; then
    echo "xclip no está instalado. Ejecuta: sudo apt install xclip"
    exit 1
fi

# Leer el contenido del portapapeles
clipboard=$(xclip -selection clipboard -o)

# Procesar línea por línea
processed=$(echo "$clipboard" | while IFS= read -r line; do
    echo "[img]$line[/img]"
done)

# Mostrar en la terminal
echo "$processed"

# Copiar de nuevo al portapapeles
echo "$processed" | xclip -selection clipboard


