#!/bin/bash
# img-master.sh — conversión, recorte y optimización de imágenes con ImageMagick.
#
# Un solo archivo, sin dependencias salvo ImageMagick (v7 `magick` o v6
# `convert`). Nunca sobrescribe el original salvo --overwrite explícito.
#
#   img-master.sh --in fotos --out web --format webp --max-width 1600
#   img-master.sh --resolution 1920x1080 --quality 80 *.jpg
#   img-master.sh --aspect-ratio 4:3 --fit contain --background '#0b0b0b' foto.png
#   img-master.sh -R --in raw --out web --format jpg --max-size 300k
#   img-master.sh --self-test
#
# Orden del pipeline por imagen: orientar por EXIF → limpiar metadatos →
# recorte por ratio → reescalado (max-*/resolución) → nitidez → calidad/formato.
#
# Códigos de salida: 0 todo correcto, 1 error fatal (argumentos, ImageMagick,
#                    2 algún archivo falló u omitido por existir.

set -euo pipefail

readonly PROG=${0##*/}
readonly VERSION="1.0"

IN_DIR=""
OUT_DIR=""
FORMAT=""
ASPECT=""
RESOLUTION=""
QUALITY=""
MAX_SIZE=""
MAX_W=""
MAX_H=""
FIT="fill"
GRAVITY="center"
FOCUS=""
BG="white"
KEEP_METADATA=false
RECURSIVE=false
JOBS=1
DRY_RUN=false
OVERWRITE=false
SHARPEN=true
ALLOW_ENLARGE=false
VERBOSE=false
QUIET=false

INPUTS=()
IM=()
ID=()

# ---------- utilidades ----------

die()  { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: aviso: %s\n' "$PROG" "$*" >&2; }
info() { [[ $QUIET == true ]] || printf '%s\n' "$*" >&2; }

usage() {
  cat <<EOF
$PROG $VERSION — conversión, recorte y optimización de imágenes (ImageMagick)

USO
  $PROG [OPCIONES] archivo...
  $PROG [OPCIONES] --in CARPETA_ORIGEN --out CARPETA_DESTINO

ENTRADA / SALIDA
  --in DIR                Lee todas las imágenes de DIR (con -R, todo el árbol)
  -o, --out DIR           Carpeta destino (obligatoria con --in; por defecto ./out)
  -R, --recursive         Recorre subcarpetas y reproduce su estructura en destino
      --overwrite         Permite sobrescribir archivos ya existentes en destino
  -n, --dry-run           Muestra lo que haría sin escribir nada
  -j, --jobs N            Procesa N imágenes en paralelo (por defecto 1)

FORMATO Y CALIDAD
  -f, --format FMT        jpg png gif webp avif tiff bmp jxl heic (defecto: el de origen)
  -q, --quality N         Calidad 1-100 (defecto: la mejor relación según formato:
                          jpg 85, webp 80, avif/heic 60, png 92, gif 90, tiff 90)
  -m, --max-size TAM      Peso máximo por imagen (500k, 1.5M): busca la mayor
                          calidad que quepa. Solo en jpg/webp/avif/heic
      --max-width PX      Ancho máximo, conservando proporción (solo encoge)
      --max-height PX     Alto máximo, conservando proporción (solo encoge)
      --no-sharpen        No aplica nitidez suave después de un cambio de tamaño

ENCUADRE
  -a, --aspect-ratio R    Recorta a un ratio sin reescalar: 4:3, 16:9, 1:1, 1.5
  -r, --resolution WxH    Ajusta a WxH exactos; --fit inside conserva proporción
                          y no rellena, así que puede producir dimensiones menores
  -F, --fit MODO          fill (recorta, por defecto) | contain (rellena) |
                          stretch (deforma) | inside (solo encoge)
  -g, --gravity G         Punto de anclaje: center north south east west
                          northeast northwest southeast southwest
      --focus X,Y         Centro de interés en píxeles tras la orientación EXIF
  -b, --background COLOR  Color de relleno para contain/fill (defecto: white)
      --allow-enlarge     Permite ampliar en fill/contain/inside/focus; stretch siempre ajusta

METADATOS
  (por defecto se eliminan EXIF/GPS/XMP y se conserva el perfil ICC)
      --keep-metadata     Conserva todos los metadatos

OTROS
  -v, --verbose           Muestra el comando ImageMagick de cada imagen
      --quiet             Sin mensajes de progreso (solo errores)
                          Requiere Bash 4.4 o superior
      --self-test         Comprueba el script con imágenes generadas al vuelo
  -h, --help              Esta ayuda
      --version           Versión

EJEMPLOS
  $PROG --in ./fotos --out ./web --format webp --max-width 1600 --quality 78
  $PROG -R --in ./raw --out ./web --format jpg --max-size 300k -j 4
  $PROG --aspect-ratio 16:9 --focus 1200,400 banner.png
  $PROG --resolution 1280x720 --fit contain --background '#101010' *.jpg
EOF
}

human() {
  awk -v b="${1:-0}" 'BEGIN{u[0]="B";u[1]="KB";u[2]="MB";u[3]="GB";i=0;s=b+0;
    while(s>=1024 && i<3){s/=1024;i++}
    printf "%.0f%s", s, u[i]}'
}

file_size() {
  local path=$1
  [[ $path == -* ]] && path=./$path
  stat -c %s "$path" 2>/dev/null || stat -f %z "$path" 2>/dev/null
}

to_bytes() {
  local t=${1,,} n mult=1
  case $t in
    *k) mult=1024;     t=${t%k} ;;
    *m) mult=1048576;  t=${t%m} ;;
    *g) mult=1073741824; t=${t%g} ;;
  esac
  [[ $t =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
  awk -v n="$t" -v m="$mult" 'BEGIN{printf "%.0f", n*m}'
}

normalize_ext() {
  local e=${1,,}
  case $e in
    jpeg|jpe) echo jpg ;;
    tif)      echo tiff ;;
    heif)     echo heic ;;
    jpg|png|gif|webp|avif|tiff|bmp|jxl|heic) echo "$e" ;;
    *) return 1 ;;
  esac
}

default_quality() {
  case $1 in
    jpg)        echo 85 ;;
    webp)       echo 80 ;;
    avif|heic)  echo 60 ;;
    png)        echo 92 ;;
    tiff|gif)   echo 90 ;;
    *)          echo 85 ;;
  esac
}

format_extras() {
  FMT_EXTRA=()
  case $1 in
    jpg)       FMT_EXTRA=(-sampling-factor 4:2:0 -interlace Plane) ;;
    webp)      FMT_EXTRA=(-define webp:method=6) ;;
    avif|heic) FMT_EXTRA=(-define heif:preset=slow) ;;
    png)       FMT_EXTRA=(-define png:compression-level=9) ;;
    tiff)      FMT_EXTRA=(-compress lzw) ;;
  esac
}

is_supported() {
  local e=${1##*.}
  e=${e,,}
  [[ $e =~ ^(jpg|jpeg|jpe|png|gif|webp|avif|heic|heif|tif|tiff|bmp|jxl)$ ]]
}

# ---------- detección de ImageMagick ----------

detect_im() {
  if command -v magick >/dev/null 2>&1; then
    IM=(magick); ID=(magick identify)
  elif command -v convert >/dev/null 2>&1; then
    IM=(convert); ID=(identify)
  else
    die "ImageMagick no encontrado (instala ImageMagick 6 'convert' o 7 'magick')"
  fi
  command -v "${ID[0]}" >/dev/null 2>&1 || die "falta '${ID[0]}' (paquete ImageMagick incompleto)"
}

# ---------- argumentos ----------

parse_args() {
  while (( $# )); do
    case $1 in
      --*=) die "${1%%=*} necesita un valor" ;;
    esac
    case $1 in
      -h|--help)            usage; exit 0 ;;
      --version)            printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
      --in)                 IN_DIR=${2:?--in necesita una carpeta}; shift 2 ;;
      --in=*)               IN_DIR=${1#*=}; shift ;;
      -o|--out)             OUT_DIR=${2:?--out necesita una carpeta}; shift 2 ;;
      --out=*)              OUT_DIR=${1#*=}; shift ;;
      -f|--format)          FORMAT=${2:?...}; shift 2 ;;
      --format=*)           FORMAT=${1#*=}; shift ;;
      -a|--aspect-ratio)    ASPECT=${2:?...}; shift 2 ;;
      --aspect-ratio=*)     ASPECT=${1#*=}; shift ;;
      -r|--resolution)      RESOLUTION=${2:?...}; shift 2 ;;
      --resolution=*)       RESOLUTION=${1#*=}; shift ;;
      -q|--quality)         QUALITY=${2:?...}; shift 2 ;;
      --quality=*)          QUALITY=${1#*=}; shift ;;
      -m|--max-size)        MAX_SIZE=${2:?...}; shift 2 ;;
      --max-size=*)         MAX_SIZE=${1#*=}; shift ;;
      --max-width)          MAX_W=${2:?...}; shift 2 ;;
      --max-width=*)        MAX_W=${1#*=}; shift ;;
      --max-height)         MAX_H=${2:?...}; shift 2 ;;
      --max-height=*)       MAX_H=${1#*=}; shift ;;
      -F|--fit)             FIT=${2:?...}; shift 2 ;;
      --fit=*)              FIT=${1#*=}; shift ;;
      -g|--gravity)         GRAVITY=${2:?...}; shift 2 ;;
      --gravity=*)          GRAVITY=${1#*=}; shift ;;
      --focus)              FOCUS=${2:?...}; shift 2 ;;
      --focus=*)            FOCUS=${1#*=}; shift ;;
      -b|--background)      BG=${2:?...}; shift 2 ;;
      --background=*)       BG=${1#*=}; shift ;;
      --keep-metadata)      KEEP_METADATA=true; shift ;;
      -R|--recursive)       RECURSIVE=true; shift ;;
      -j|--jobs)            JOBS=${2:?...}; shift 2 ;;
      --jobs=*)             JOBS=${1#*=}; shift ;;
      -n|--dry-run)         DRY_RUN=true; shift ;;
      --overwrite)          OVERWRITE=true; shift ;;
      --no-sharpen)         SHARPEN=false; shift ;;
      --allow-enlarge)      ALLOW_ENLARGE=true; shift ;;
      -v|--verbose)         VERBOSE=true; shift ;;
      --quiet)              QUIET=true; shift ;;
      --self-test)          SELF_TEST=true; shift ;;
      --)                   shift; while (( $# )); do INPUTS+=("$1"); shift; done ;;
      -*)                   die "opción desconocida: $1 (usa --help)" ;;
      *)                    INPUTS+=("$1"); shift ;;
    esac
  done
}

SELF_TEST=false

is_dimension() {
  [[ $1 =~ ^[0-9]{1,6}$ ]] && (( 10#$1 > 0 && 10#$1 <= 100000 ))
}

validate_args() {
  if [[ -n $FORMAT ]]; then
    FORMAT=$(normalize_ext "$FORMAT") || die "formato no soportado: $FORMAT"
  fi
  if [[ -n $ASPECT ]]; then
    [[ $ASPECT =~ ^[0-9]+([.][0-9]+)?(:[0-9]+([.][0-9]+)?)?$ ]] ||
      die "aspect-ratio inválido: $ASPECT (usa 4:3, 16:9 o 1.5)"
    local aw=${ASPECT%%:*} ah=${ASPECT#*:}
    [[ $ah == "$ASPECT" ]] && ah=1
    awk -v w="$aw" -v h="$ah" 'BEGIN{exit !(w > 0 && h > 0 && w <= 100000 && h <= 100000)}' ||
      die "aspect-ratio debe ser mayor que cero y razonable: $ASPECT"
  fi
  if [[ -n $RESOLUTION ]]; then
    [[ $RESOLUTION =~ ^[0-9]+x[0-9]+$ ]] || die "resolution inválida: $RESOLUTION (usa 1920x1080)"
    local rw=${RESOLUTION%x*} rh=${RESOLUTION#*x}
    is_dimension "$rw" && is_dimension "$rh" || die "resolución debe estar entre 1 y 100000 píxeles por lado"
    RESOLUTION="$((10#$rw))x$((10#$rh))"
  fi
  if [[ -n $QUALITY ]]; then
    [[ $QUALITY =~ ^[0-9]{1,3}$ ]] && (( 10#$QUALITY >= 1 && 10#$QUALITY <= 100 )) ||
      die "quality debe ser 1-100"
    QUALITY=$((10#$QUALITY))
  fi
  if [[ -n $MAX_SIZE ]]; then
    local max_bytes
    max_bytes=$(to_bytes "$MAX_SIZE") || die "max-size inválido: $MAX_SIZE (usa 500k, 1.5M)"
    (( max_bytes > 0 )) || die "max-size debe ser mayor que cero"
    case $FORMAT in ""|jpg|webp|avif|heic) ;; *) die "--max-size solo es compatible con jpg, webp, avif o heic" ;; esac
  fi
  if [[ -n $FOCUS && -z $ASPECT && -z $RESOLUTION ]]; then
    die "--focus necesita --aspect-ratio o --resolution"
  fi
  if [[ -n $FOCUS ]]; then
    [[ $FOCUS =~ ^[0-9]{1,6},[0-9]{1,6}$ ]] || die "focus inválido: $FOCUS (usa 1200,400)"
    local fx=${FOCUS%,*} fy=${FOCUS#*,}
    (( 10#$fx <= 100000 && 10#$fy <= 100000 )) || die "coordenadas de --focus deben ser <= 100000"
    FOCUS="$((10#$fx)),$((10#$fy))"
  fi
  if [[ -n $MAX_W ]]; then
    is_dimension "$MAX_W" || die "max-width debe estar entre 1 y 100000"
    MAX_W=$((10#$MAX_W))
  fi
  if [[ -n $MAX_H ]]; then
    is_dimension "$MAX_H" || die "max-height debe estar entre 1 y 100000"
    MAX_H=$((10#$MAX_H))
  fi
  [[ $JOBS =~ ^[0-9]{1,3}$ ]] && (( 10#$JOBS >= 1 && 10#$JOBS <= 256 )) ||
    die "jobs debe ser un número entre 1 y 256"
  JOBS=$((10#$JOBS))
  [[ -z $RESOLUTION || ( -z $MAX_W && -z $MAX_H ) ]] || die "--resolution no se combina con --max-width/--max-height"
  [[ $ALLOW_ENLARGE == false || -n $RESOLUTION ]] || die "--allow-enlarge requiere --resolution"
  case $FIT in fill|contain|stretch|inside) ;; *) die "fit inválido: $FIT" ;; esac

  case ${GRAVITY,,} in
    center|centre)  GRAVITY=Center ;;
    north|top)      GRAVITY=North ;;
    south|bottom)   GRAVITY=South ;;
    east|right)     GRAVITY=East ;;
    west|left)      GRAVITY=West ;;
    northeast)      GRAVITY=NorthEast ;;
    northwest)      GRAVITY=NorthWest ;;
    southeast)      GRAVITY=SouthEast ;;
    southwest)      GRAVITY=SouthWest ;;
    *)              die "gravity inválida: $GRAVITY" ;;
  esac

  if [[ -n $IN_DIR ]]; then
    [[ -d $IN_DIR ]] || die "no existe la carpeta de origen: $IN_DIR"
    [[ -n $OUT_DIR ]] || die "con --in hay que indicar --out CARPETA"
  fi
  if (( ! ${#INPUTS[@]} )) && [[ -z $IN_DIR ]]; then
    usage >&2
    die "no hay imágenes de entrada"
  fi
  OUT_DIR=${OUT_DIR:-out}
  [[ ! -e $OUT_DIR || -d $OUT_DIR ]] || die "la ruta de destino existe y no es una carpeta: $OUT_DIR"
}

# ---------- recolección de entradas ----------

collect_inputs() {
  SRC=(); REL=()
  local f rel root prune="" found="$WORK_TMP/find-results"
  if [[ -n $IN_DIR ]]; then
    root=$(cd -- "$IN_DIR" && pwd -P) || die "no se puede acceder a la carpeta: $IN_DIR"
    IN_DIR=$root
    if [[ $RECURSIVE == true && -d $OUT_DIR ]]; then
      prune=$(cd -- "$OUT_DIR" && pwd -P) || die "no se puede resolver el destino: $OUT_DIR"
      if [[ $root == / ]]; then
        [[ $prune == /* && $prune != / ]] || prune=""
      else
        [[ $prune == "$root" || $prune == "$root"/* ]] || prune=""
      fi
    fi
    if [[ -n $prune && $prune != "$root" ]]; then
      find "$root" -path "$prune" -prune -o -type f -print0 >"$found" ||
        die "falló la lectura de la carpeta de origen: $IN_DIR"
    elif [[ $RECURSIVE == true ]]; then
      find "$root" -type f -print0 >"$found" || die "falló la lectura de la carpeta de origen: $IN_DIR"
    else
      find "$root" -type d ! -path "$root" -prune -o -type f -print0 >"$found" ||
        die "falló la lectura de la carpeta de origen: $IN_DIR"
    fi
    while IFS= read -r -d '' f; do
      if ! is_supported "$f"; then
        [[ $VERBOSE == true ]] && warn "omitido (extensión no soportada): $f"
        continue
      fi
      if [[ $root == / ]]; then rel=${f#/}; else rel=${f#"$root"/}; fi
      [[ $RECURSIVE == false ]] && rel=${f##*/}
      SRC+=("$f")
      REL+=("$rel")
    done <"$found"
  fi
  for f in "${INPUTS[@]}"; do
    [[ -f $f ]] || die "no existe o no es un archivo: $f"
    is_supported "$f" || die "extensión no soportada: $f"
    SRC+=("$f")
    REL+=("${f##*/}")
  done
  (( ${#SRC[@]} )) || die "no se encontró ninguna imagen en ${IN_DIR:-la entrada indicada}"
}

validate_destinations() {
  local i ext dst
  declare -A seen=()
  for i in "${!SRC[@]}"; do
    ext=$(normalize_ext "${FORMAT:-${SRC[i]##*.}}") || die "formato de salida no válido para ${SRC[i]}"
    dst=$(dest_path "${REL[i]}" "$ext")
    if [[ ${seen["$dst"]+present} ]]; then
      die "varias entradas producirían el mismo archivo de salida: $dst"
    fi
    seen["$dst"]=${SRC[i]}
  done
}

dest_path() {
  local rel=$1 ext=$2 d base stem
  d=${rel%/*}
  [[ $d == "$rel" ]] && d=""
  base=${rel##*/}
  stem=${base%.*}
  [[ -n $stem ]] || stem=$base
  printf '%s%s/%s.%s\n' "$OUT_DIR" "${d:+/$d}" "$stem" "$ext"
}

# ---------- procesado ----------

# Geometría del recorte por ratio; salida: cw ch (+ox+oy o vacío).
aspect_geometry() {
  local W=$1 H=$2 aw=$3 ah=$4 fx=$5 fy=$6
  awk -v W="$W" -v H="$H" -v aw="$aw" -v ah="$ah" -v fx="$fx" -v fy="$fy" 'BEGIN{
    r = aw/ah; cw = 0; ch = 0
    if (W/H > r) { ch = H; cw = int(H*r + 0.5) } else { cw = W; ch = int(W/r + 0.5) }
    if (cw > W) cw = W; if (ch > H) ch = H
    if (cw < 1) cw = 1; if (ch < 1) ch = 1
    if (fx == "") { printf "%d %d\n", cw, ch; exit }
    ox = int(fx - cw/2 + 0.5); oy = int(fy - ch/2 + 0.5)
    if (ox < 0) ox = 0; if (oy < 0) oy = 0
    if (ox > W-cw) ox = W-cw; if (oy > H-ch) oy = H-ch
    printf "%d %d %d %d\n", cw, ch, ox, oy
  }'
}

# Geometría del reescalado con punto de interés; salida: SW SH ox oy.
focus_geometry() {
  local W=$1 H=$2 tw=$3 th=$4 fx=$5 fy=$6
  awk -v W="$W" -v H="$H" -v tw="$tw" -v th="$th" -v fx="$fx" -v fy="$fy" 'BEGIN{
    s = (tw/W > th/H) ? tw/W : th/H
    sw = int(W*s + 0.5); sh = int(H*s + 0.5)
    if (sw < tw) sw = tw; if (sh < th) sh = th
    ox = int(fx*s - tw/2 + 0.5); oy = int(fy*s - th/2 + 0.5)
    if (ox < 0) ox = 0; if (oy < 0) oy = 0
    if (ox > sw-tw) ox = sw-tw; if (oy > sh-th) oy = sh-th
    printf "%d %d %d %d\n", sw, sh, ox, oy
  }'
}

src_dims() {
  "${IM[@]}" "${1}[0]" -auto-orient -format '%w %h' info: 2>/dev/null
}

needs_resize() {
  awk -v w="$1" -v h="$2" -v tw="$3" -v th="$4" -v fit="$5" -v enlarge="$6" 'BEGIN{
    if (fit == "stretch") { exit !(w != tw || h != th) }
    sx = tw/w; sy = th/h
    s = (fit == "fill") ? (sx > sy ? sx : sy) : (sx < sy ? sx : sy)
    if (enlarge != "true" && s > 1) s = 1
    exit !(s != 1)
  }'
}

needs_enlarge() {
  awk -v w="$1" -v h="$2" -v tw="$3" -v th="$4" 'BEGIN{
    sx = tw/w; sy = th/h; exit !((sx > sy ? sx : sy) > 1)
  }'
}

# write_status IDX CODIGO
write_status() { printf '%s\n' "$2" > "$STATUS_DIR/$1"; }

process_one() {
  local idx=$1 src=$2 rel=$3
  local ext dst q
  local -a A=() CMD=() FMT_EXTRA=()
  local did_resize=false

  if ! ext=$(normalize_ext "${FORMAT:-${src##*.}}"); then
    warn "formato de salida no válido para: $src"
    write_status "$idx" 1
    return 1
  fi
  dst=$(dest_path "$rel" "$ext")

  if [[ -e $dst && $OVERWRITE == false ]]; then
    warn "$( [[ $DRY_RUN == true ]] && printf '[dry-run] se omitiría' || printf 'ya existe, se omite (usa --overwrite):' ) $dst"
    write_status "$idx" 1
    return 1
  fi
  if [[ -n $MAX_SIZE && $ext != jpg && $ext != webp && $ext != avif && $ext != heic ]]; then
    warn "--max-size requiere salida jpg, webp, avif o heic; no se procesa: $src"
    write_status "$idx" 1
    return 1
  fi

  A+=(-auto-orient)
  [[ $KEEP_METADATA == false ]] && A+=(+profile '!icc,*')

  local W=0 H=0 dims="" focus_x="" focus_y=""
  if [[ -n $ASPECT || -n $FOCUS || -n $RESOLUTION || -n $MAX_W || -n $MAX_H ]]; then
    dims=$(src_dims "$src") || dims=""
    read -r W H <<<"$dims"
    if [[ ! $W =~ ^[0-9]+$ || ! $H =~ ^[0-9]+$ ]] || (( W == 0 || H == 0 )); then
      warn "no se pudo leer el tamaño orientado de: $src"
      write_status "$idx" 1
      return 1
    fi
    if [[ -n $FOCUS ]]; then
      focus_x=${FOCUS%,*}; focus_y=${FOCUS#*,}
    fi
  fi

  if [[ -n $ASPECT ]]; then
    local aw ah
    aw=${ASPECT%%:*}; ah=${ASPECT#*:}
    [[ $ah == "$ASPECT" ]] && ah=1
    local -a geo
    read -r -a geo <<<"$(aspect_geometry "$W" "$H" "$aw" "$ah" "$focus_x" "$focus_y")"
    if (( ${#geo[@]} < 2 )); then
      warn "no se pudo calcular el recorte de: $src"
      write_status "$idx" 1
      return 1
    fi
    if (( ${#geo[@]} == 4 )); then
      A+=(-gravity NorthWest -crop "${geo[0]}x${geo[1]}+${geo[2]}+${geo[3]}" +repage)
      focus_x=$(( focus_x - geo[2] )); focus_y=$(( focus_y - geo[3] ))
      (( focus_x < 0 )) && focus_x=0
      (( focus_y < 0 )) && focus_y=0
      (( focus_x >= geo[0] )) && focus_x=$(( geo[0] - 1 ))
      (( focus_y >= geo[1] )) && focus_y=$(( geo[1] - 1 ))
    else
      A+=(-gravity "$GRAVITY" -crop "${geo[0]}x${geo[1]}+0+0" +repage)
    fi
    W=${geo[0]}; H=${geo[1]}
  fi

  local enlarge=""
  [[ $ALLOW_ENLARGE == false ]] && enlarge=">"

  if [[ -n $RESOLUTION ]]; then
    local rw=${RESOLUTION%x*} rh=${RESOLUTION#*x}
    if [[ -n $FOCUS ]] && [[ $ALLOW_ENLARGE == false ]] && needs_enlarge "$W" "$H" "$rw" "$rh"; then
      warn "--focus requiere ampliar esta imagen; se mantiene el encuadre fill sin ampliación: $src"
      A+=(-resize "${rw}x${rh}^>" -background "$BG" -gravity "$GRAVITY" -extent "${rw}x${rh}")
    elif [[ -n $FOCUS ]]; then
      local -a fg
      read -r -a fg <<<"$(focus_geometry "$W" "$H" "$rw" "$rh" "$focus_x" "$focus_y")"
      if (( ${#fg[@]} != 4 )); then
        warn "no se pudo calcular el encuadre focal de: $src"
        write_status "$idx" 1
        return 1
      fi
      A+=(-resize "${fg[0]}x${fg[1]}!" -gravity NorthWest -crop "${rw}x${rh}+${fg[2]}+${fg[3]}" +repage)
      needs_resize "$W" "$H" "$rw" "$rh" fill "$ALLOW_ENLARGE" && did_resize=true || true
    else
      case $FIT in
        fill)    A+=(-resize "${rw}x${rh}^${enlarge}" -background "$BG" -gravity "$GRAVITY" -extent "${rw}x${rh}") ;;
        contain) A+=(-resize "${rw}x${rh}${enlarge}" -background "$BG" -gravity "$GRAVITY" -extent "${rw}x${rh}") ;;
        stretch) A+=(-resize "${rw}x${rh}!") ;;
        inside)  A+=(-resize "${rw}x${rh}${enlarge}") ;;
      esac
      needs_resize "$W" "$H" "$rw" "$rh" "$FIT" "$ALLOW_ENLARGE" && did_resize=true || true
    fi
  elif [[ -n $MAX_W || -n $MAX_H ]]; then
    local g
    if [[ -n $MAX_W && -n $MAX_H ]]; then g="${MAX_W}x${MAX_H}>"
    elif [[ -n $MAX_W ]]; then g="${MAX_W}x>"
    else g="x${MAX_H}>"
    fi
    A+=(-resize "$g")
    if [[ ( -n $MAX_W && $W -gt $MAX_W ) || ( -n $MAX_H && $H -gt $MAX_H ) ]]; then
      did_resize=true
    fi
  fi

  [[ $SHARPEN == true && $did_resize == true ]] && A+=(-unsharp 0x0.75+0.75+0.008)

  q=${QUALITY:-$(default_quality "$ext")}
  format_extras "$ext"
  local source_arg=$src
  [[ $source_arg == -* ]] && source_arg=./$source_arg
  CMD=("${IM[@]}" "$source_arg" "${A[@]}" "${FMT_EXTRA[@]}")

  local target="" probe="" best="" mid probe_size part_size source_size dest_size
  if [[ -n $MAX_SIZE && $DRY_RUN == false ]]; then
    local lo=1 hi=$q
    target=$(to_bytes "$MAX_SIZE")
    (( target > 0 )) || { warn "--max-size debe ser mayor que cero"; write_status "$idx" 1; return 1; }
    probe="$WORK_TMP/probe.$$.$idx.$ext"
    # shortcut: asume tamaño casi monótono con calidad; usar búsqueda exhaustiva si un códec no lo cumple.
    while (( lo <= hi )); do
      mid=$(( (lo + hi) / 2 ))
      if "${CMD[@]}" -quality "$mid" "${ext}:$probe" 2>/dev/null && [[ -s $probe ]]; then
        if ! probe_size=$(file_size "$probe"); then
          rm -f -- "$probe"
          warn "no se pudo medir el resultado de prueba para: $src"
          write_status "$idx" 1
          return 1
        fi
        if (( probe_size <= target )); then
          best=$mid; lo=$(( mid + 1 ))
        else
          hi=$(( mid - 1 ))
        fi
      else
        rm -f -- "$probe"
        warn "no se pudo evaluar la calidad $mid para: $src"
        write_status "$idx" 1
        return 1
      fi
    done
    rm -f -- "$probe"
    if [[ -n $best ]]; then
      q=$best
    else
      q=1
      warn "ninguna calidad probada cabe en $MAX_SIZE para: $src; se verificará calidad 1"
    fi
  fi

  local cmdline
  cmdline=$(printf '%q ' "${CMD[@]}" -quality "$q" "${ext}:$dst")

  if [[ $DRY_RUN == true ]]; then
    info "[dry-run] $src -> $dst"
    [[ $VERBOSE == true ]] && info "  $cmdline"
    write_status "$idx" 0
    return 0
  fi

  if ! mkdir -p -- "$(dirname -- "$dst")"; then
    warn "no se pudo crear el directorio de destino para: $dst"
    write_status "$idx" 1
    return 1
  fi
  local part="$dst.part.$$.${idx}"
  if ! "${CMD[@]}" -quality "$q" "${ext}:$part" || [[ ! -s $part ]]; then
    rm -f -- "$part"
    warn "falló la conversión o se generó un archivo vacío: $src"
    write_status "$idx" 1
    return 1
  fi
  if [[ -n $target ]]; then
    if ! part_size=$(file_size "$part") || (( part_size > target )); then
      rm -f -- "$part"
      warn "no se pudo respetar --max-size $MAX_SIZE para: $src"
      write_status "$idx" 1
      return 1
    fi
  fi
  if ! mv -f -- "$part" "$dst"; then
    rm -f -- "$part"
    warn "no se pudo mover el resultado a: $dst"
    write_status "$idx" 1
    return 1
  fi

  [[ $VERBOSE == true ]] && info "  $cmdline"
  source_size=$(file_size "$src") || source_size=0
  dest_size=$(file_size "$dst") || dest_size=0
  info "$(printf '[%s] %s -> %s (%s -> %s, q=%s)' "$((idx+1))/${#SRC[@]}" "$src" "$dst" \
        "$(human "$source_size")" "$(human "$dest_size")" "$q")"
  write_status "$idx" 0
}

run_all() {
  local i n=0
  # wait -n existe desde bash 4.3; sin él, se procesa en serie.
  if (( JOBS > 1 )) && (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
    warn "bash ${BASH_VERSION} no soporta 'wait -n': se procesa en serie"
    JOBS=1
  fi
  for i in "${!SRC[@]}"; do
    if (( JOBS > 1 )); then
      process_one "$i" "${SRC[i]}" "${REL[i]}" &
      n=$(( n + 1 ))
      if (( n >= JOBS )); then
        wait -n || true
        n=$(( n - 1 ))
      fi
    else
      process_one "$i" "${SRC[i]}" "${REL[i]}" || true
    fi
  done
  wait 2>/dev/null || true
}

summarize() {
  local total=${#SRC[@]} fails=0 i status
  for (( i=0; i<total; i++ )); do
    if [[ ! -f $STATUS_DIR/$i ]]; then
      fails=$(( fails + 1 ))
      continue
    fi
    status=$(<"$STATUS_DIR/$i")
    [[ $status == 0 ]] || fails=$(( fails + 1 ))
  done
  if (( fails > 0 )); then
    warn "$fails de $total imágenes con error, omitidas o sin estado confirmado"
    return 2
  fi
  info "$total imágenes procesadas en $OUT_DIR"
  return 0
}

# ---------- autocomprobación ----------

run_self_test() {
  # Dentro de WORK_TMP, que ya se limpia con el trap global.
  local t; t=$(mktemp -d "$WORK_TMP/selftest.XXXXXX")
  local self_dir self
  self_dir=$(cd -- "$(dirname -- "$0")" && pwd -P) || die "no se pudo localizar el script"
  self="$self_dir/$(basename -- "$0")"
  local fail=0

  info "self-test en $t"

  "${IM[@]}" -size 800x600 gradient:steelblue-white "$t/a.png"
  "${IM[@]}" -size 400x800 gradient:red-yellow "$t/b.jpg"

  # Ejecuta el script real como lo haría un usuario y compara dimensiones.
  assert_dims() {
    local desc=$1 want=$2 got
    got=$("${ID[@]}" -format '%wx%h' "$3" 2>/dev/null | head -1)
    if [[ $got == "$want" ]]; then
      printf '  ok    %s (%s)\n' "$desc" "$got"
    else
      printf '  FALLO %s: esperado %s, obtenido %s\n' "$desc" "$want" "${got:-nada}"
      fail=1
    fi
  }

  bash "$self" --quiet --out "$t/o1" --aspect-ratio 1:1 "$t/a.png" || fail=1
  assert_dims "aspect-ratio 1:1 sobre 800x600" 600x600 "$t/o1/a.png"

  bash "$self" --quiet --out "$t/o2" --resolution 400x300 "$t/a.png" || fail=1
  assert_dims "resolution 400x300 (fill)" 400x300 "$t/o2/a.png"

  bash "$self" --quiet --out "$t/o3" --resolution 300x300 --fit contain "$t/a.png" || fail=1
  assert_dims "resolution 300x300 (contain)" 300x300 "$t/o3/a.png"

  bash "$self" --quiet --out "$t/o4" --resolution 1000x500 "$t/b.jpg" || fail=1
  assert_dims "resolution mayor que origen (rellena)" 1000x500 "$t/o4/b.jpg"

  bash "$self" --quiet --out "$t/o5" --max-width 200 "$t/a.png" || fail=1
  assert_dims "max-width 200" 200x150 "$t/o5/a.png"

  bash "$self" --quiet --out "$t/o6" --format webp --quality 70 "$t/a.png" || fail=1
  if [[ -f $t/o6/a.webp && $(file_size "$t/o6/a.webp") -gt 0 ]]; then
    printf '  ok    conversion a webp\n'
  else
    printf '  FALLO conversion a webp: no se generó o está vacío\n'
    fail=1
  fi

  bash "$self" --quiet --out "$t/o7" --format jpg --max-size 4k "$t/a.png" || fail=1
  if [[ -f $t/o7/a.jpg ]] && (( $(file_size "$t/o7/a.jpg") <= 4096 )); then
    printf '  ok    max-size 4k (%s)\n' "$(human "$(file_size "$t/o7/a.jpg")")"
  else
    printf '  FALLO max-size 4k: %s\n' "$(human "$(file_size "$t/o7/a.jpg" 2>/dev/null || echo 0)")"
    fail=1
  fi

  bash "$self" --quiet --dry-run --out "$t/o8" --format webp "$t/a.png" || fail=1
  if [[ -e $t/o8/a.webp ]]; then
    printf '  FALLO dry-run escribió un archivo\n'
    fail=1
  else
    printf '  ok    dry-run no escribe\n'
  fi

  mkdir -p "$t/in/sub"
  cp "$t/a.png" "$t/in/foto.png"
  cp "$t/b.jpg" "$t/in/sub/otra.jpg"
  bash "$self" --quiet -R --in "$t/in" --out "$t/o9" --max-width 200 --format webp || fail=1
  if [[ -f $t/o9/foto.webp && -f $t/o9/sub/otra.webp ]]; then
    assert_dims "carpeta recursiva conserva estructura" 200x150 "$t/o9/foto.webp"
  else
    printf '  FALLO carpeta recursiva: falta %s o %s\n' "$t/o9/foto.webp" "$t/o9/sub/otra.webp"
    fail=1
  fi

  # Una opción desconocida debe fallar con código 1.
  if bash "$self" --no-existe "$t/a.png" >/dev/null 2>&1; then
    printf '  FALLO opción desconocida aceptada\n'
    fail=1
  else
    printf '  ok    rechaza opciones desconocidas\n'
  fi

  if (( fail )); then
    printf 'self-test: FALLOS\n' >&2
    return 1
  fi
  printf 'self-test: todo correcto\n'
}

# ---------- principal ----------

WORK_TMP=""
STATUS_DIR=""

status_dir_setup() {
  WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/imgmaster.XXXXXX") || die "no se pudo crear el directorio temporal"
  STATUS_DIR="$WORK_TMP/status"
  mkdir -p "$STATUS_DIR" || die "no se pudo inicializar el directorio temporal"
  trap 'rm -rf -- "$WORK_TMP"' EXIT
}

main() {
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) ||
    die "se requiere Bash 4.4 o superior"
  parse_args "$@"
  detect_im

  if [[ $SELF_TEST == true ]]; then
    status_dir_setup
    run_self_test
    exit $?
  fi

  validate_args
  status_dir_setup
  collect_inputs
  validate_destinations

  (( ${#SRC[@]} )) || die "nada que procesar"
  local im_version
  im_version=$("${IM[@]}" -version 2>/dev/null) || die "ImageMagick no pudo iniciar"
  im_version=${im_version%%$'\n'*}
  info "ImageMagick: $im_version"

  run_all
  summarize
}

main "$@"
