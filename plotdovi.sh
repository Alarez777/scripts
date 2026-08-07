#!/bin/bash
# Extrae el rpu de un dolvy vision y lo grafica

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
rpu="${salida}/${nombre_base}.rpu"
png="${salida}/${nombre_base}.png"

# Extraer RPU
echo "Extrayendo RPU de $entrada..."
dovi_tool extract-rpu -i "$entrada" -o "$rpu" || {
  echo "Error al extraer RPU"
  exit 2
}

# Generar gráfica
echo "Generando gráfica en $png..."
dovi_tool plot -i "$rpu" -o "$png" || {
  echo "Error al generar la gráfica"
  exit 3
}

echo "✅ Listo: $rpu y $png"

