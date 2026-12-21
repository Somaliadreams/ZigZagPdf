#!/bin/sh
# Verificación en la integración continua: compila BASE (una referencia de git) y el código
# actual, dibuja las páginas de la arena con los dos y compara las imágenes byte a byte (con y
# sin JIT). Sale con 1 si alguna imagen cambia. Uso: ci/verificar.sh BASE [SEMILLA] [PDFS]
set -eu
BASE=$1
SEMILLA=${2:-860008013}
PDFS=${3:-}
[ -n "$PDFS" ] || PDFS="fractal gigapixel abismo malla infinito babel oraculo firmamento guiones ovillo"  # cebolla y enigma, solo si se piden (tardan minutos)
ZZ=$(cd "$(dirname "$0")/.." && pwd)
T=$ZZ/../verif
rm -rf "$T" && mkdir -p "$T/img"
git -C "$ZZ" worktree add --detach "$T/base" "$BASE" >/dev/null
(cd "$T/base" && zig build -Doptimize=ReleaseFast --prefix "$T/b" >/dev/null)
(cd "$ZZ" && zig build -Doptimize=ReleaseFast --prefix "$T/n" >/dev/null)
[ -d "$T/arena" ] || git clone -q --depth 1 https://github.com/devruso-php-caca/pdf-arena "$T/arena"
cd "$T/arena"
for p in $PDFS; do python3 generar.py "$p" --semilla "$SEMILLA" >/dev/null; done
ALEA=$(python3 -c "import random; print(random.Random('pdf-arena').randrange(2, 1_000_000))")
# segundos de reloj de una orden (con límite de 200 s)
cronometro() {
  t0=$(date +%s.%N)
  timeout 200 "$@" >/dev/null 2>&1 || { echo "fallo/límite"; return 0; }
  t1=$(date +%s.%N)
  python3 -c "print(f'{$t1 - $t0:.3f}')"
}
fallos=0
printf '%-12s %-10s %10s %10s %s\n' pdf modo base nuevo imagen | tee "$T/resumen.txt"
for p in $PDFS; do
  case $p in
    infinito) PAGS="1 $ALEA 999999" ;;
    babel) PAGS="1 2" ;;
    *) PAGS=1 ;;
  esac
  f=$(ls out/*_"$p".pdf | head -1)
  for modo in jit nojit; do
    if [ $modo = nojit ]; then export ZPDF_NOJIT=1 ZPDF_NOREGJIT=1; else unset ZPDF_NOJIT ZPDF_NOREGJIT; fi
    tb=$(cronometro "$T/b/bin/zpdf-arena" "$f" 1000 "$T/img/b_${p}_$modo" $PAGS)
    tn=$(cronometro "$T/n/bin/zpdf-arena" "$f" 1000 "$T/img/n_${p}_$modo" $PAGS)
    res=igual
    for q in $PAGS; do
      a=$T/img/b_${p}_${modo}_p$q.ppm; b=$T/img/n_${p}_${modo}_p$q.ppm
      if [ ! -f "$a" ] && [ ! -f "$b" ]; then res="sin imagen (los dos)"; continue; fi
      if [ ! -f "$a" ]; then res="solo la nueva (la base no terminó)"; continue; fi
      if [ ! -f "$b" ]; then res="FALTA (p$q)"; fallos=$((fallos + 1)); continue; fi
      if ! cmp -s "$a" "$b"; then res="DISTINTA (p$q)"; fallos=$((fallos + 1)); fi
    done
    printf '%-12s %-10s %10s %10s %s\n' "$p" $modo "$tb" "$tn" "$res" | tee -a "$T/resumen.txt"
  done
done
git -C "$ZZ" worktree remove --force "$T/base"
mkdir -p "$ZZ/salida" && cp "$T/resumen.txt" "$ZZ/salida/"
[ $fallos -eq 0 ] || { echo "$fallos imágenes distintas"; exit 1; }
