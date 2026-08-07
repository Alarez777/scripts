#!/bin/bash
# Extrae el json de hdr10+ y lo grafica

# Verifica que se haya pasado un archivo como argumento
if [ -z "$1" ]; then
  echo "Uso: $0 archivo.mkv"
  exit 1
fi

# Ruta del archivo de entrada
entrada="$1"

# Quitar extensión y ruta
nombre_base="$(basename "${entrada%.*}")"

# Carpeta de salida para los RPU y las gráficas
salida="$HOME/Videos/rpus"

# Crear carpeta si no existe
mkdir -p "$salida"

# Archivos de salida
rpu="${salida}/${nombre_base}.json"
png="${salida}/${nombre_base}.hdr10.png"

# Extraer RPU
echo "Extrayendo RPU de $entrada..."
hdr10plus_tool extract -i "$entrada" -o "$rpu" || {
  echo "Error al extraer RPU"
  exit 2
}

# Generar gráfica
echo "Generando gráfica en $png..."
hdr10plus_tool plot -i "$rpu" -o "$png" || {
  echo "Error al generar la gráfica"
  exit 3
}

echo "✅ Listo: $rpu y $png"

