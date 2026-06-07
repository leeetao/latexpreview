#!/usr/bin/env bash
# latexpreview — build / manage the documents shown by the viewer.
#
# Discovers every standalone .tex (one containing \documentclass) under the
# configured document roots, compiles each to a PDF, and assembles manifest.json
# (the list the web viewer reads). Generated state lives next to this script
# (out/, .build/, .trash/, manifest.json) and is gitignored, so pointing the tool
# at your own project never dirties your repo.
#
# Configuration comes from the environment (start.sh sets these; you can too):
#   LP_ROOTS    colon-separated document roots to scan   (default: the project — git root of cwd, else cwd)
#   LP_ENGINE   pdflatex | xelatex | lualatex            (default: pdflatex)
#               (overridden per file by a `% !TEX program = xelatex` magic comment)
#   LP_TEXBIN   dir to prepend to PATH if your TeX isn't on PATH
#   RETENTION_DAYS  recycle-bin retention                (default: 15)
#
# Usage:
#   ./rebuild.sh                 build ALL discovered docs, refresh manifest.json
#   ./rebuild.sh <id>            build only that doc
#   ./rebuild.sh --delete <id>   move that doc's source to the recycle bin
#   ./rebuild.sh --restore <e>   restore a recycle-bin entry and rebuild it
#   ./rebuild.sh --purge <e>     permanently remove one recycle-bin entry now
#   ./rebuild.sh --gc            purge expired recycle-bin entries
#
# Prefers `latexmk` (handles multi-pass + bibliography automatically); falls back
# to running the engine twice. One doc failing never aborts the others.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$HERE/out"; BUILD="$HERE/.build"; TRASH="$HERE/.trash"
RETENTION_DAYS="${RETENTION_DAYS:-15}"; RETENTION_SECS=$(( RETENTION_DAYS * 86400 ))
ENGINE="${LP_ENGINE:-pdflatex}"
[ -n "${LP_TEXBIN:-}" ] && PATH="$LP_TEXBIN:$PATH"

# document roots: LP_ROOTS (colon-separated) -> else the project folder (git root of cwd, else cwd)
ROOTS=()
if [ -n "${LP_ROOTS:-}" ]; then
  IFS=':' read -r -a ROOTS <<< "$LP_ROOTS"
else
  _proj="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"; [ -n "$_proj" ] || _proj="$PWD"
  ROOTS=("$_proj")
fi

ONLY=""; DELETE=""; RESTORE=""; PURGE=""; GC=""; LIST=""
case "${1:-}" in
  --delete)  DELETE="${2:-}" ;;
  --restore) RESTORE="${2:-}" ;;
  --purge)   PURGE="${2:-}" ;;
  --gc)      GC=1 ;;
  --list)    LIST=1 ;;
  "")        ;;
  *)         ONLY="$1" ;;
esac

command -v xelatex >/dev/null 2>&1 || command -v pdflatex >/dev/null 2>&1 || {
  echo "ERROR: no TeX engine on PATH (pdflatex/xelatex) — run ./setup.sh first" >&2; exit 1; }
mkdir -p "$OUT" "$BUILD" "$TRASH"

esc(){ sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }                 # JSON-escape \ and "
tjson(){ grep -oP "\"$2\":\"\\K[^\"]*" "$1/_trash.json" 2>/dev/null | head -1; }

# longest configured root that contains $1 (a realpath); empty if none
root_of(){
  local r best="" rr
  for r in "${ROOTS[@]}"; do
    rr="$(realpath "$r" 2>/dev/null)" || continue
    case "$1/" in "$rr/"*) [ ${#rr} -gt ${#best} ] && best="$rr" ;; esac
  done
  printf '%s' "$best"
}
under_roots(){ [ -n "$(root_of "$(realpath "$1" 2>/dev/null || echo "$1")")" ]; }
# display label: relative to its root, else absolute
rel_src(){
  local rp r; rp="$(realpath "$1" 2>/dev/null || echo "$1")"; r="$(root_of "$rp")"
  if [ -n "$r" ]; then realpath --relative-to="$r" "$rp"; else printf '%s' "$rp"; fi
}
# which latex engine for this file: magic comment > LP_ENGINE
engine_for(){ local e; e="$(grep -oiP '%\s*!\s*TEX\s+program\s*=\s*\K[A-Za-z]+' "$1" 2>/dev/null | head -1)"; printf '%s' "${e:-$ENGINE}"; }

# --- recycle bin: auto-purge entries older than RETENTION_DAYS ----------------
purge_trash(){
  [ -d "$TRASH" ] || return 0
  local d ts now age; now="$(date +%s)"
  for d in "$TRASH"/*/; do
    [ -d "$d" ] || continue
    ts="$(grep -oP '"deleted_ts":"\K[0-9]+' "${d}_trash.json" 2>/dev/null | head -1)"
    [ -n "$ts" ] || continue
    age=$(( now - ts ))
    if [ "$age" -gt "$RETENTION_SECS" ]; then echo "purge expired: $(basename "$d") (age $(( age/86400 ))d)"; rm -rf "$d"; fi
  done
}

# --- recycle bin: move a doc's source into .trash ----------------------------
trash_doc(){
  local id="$1" src="$2" srcabs parent rootabs move_path kind base ts entry edir title others
  srcabs="$(realpath "$src")"; parent="$(dirname "$srcabs")"; rootabs="$(root_of "$srcabs")"
  if [ "$parent" = "$rootabs" ]; then
    kind=file; move_path="$srcabs"                             # lone file in a root -> trash the file
  else
    others="$(find "$parent" -type f -name '*.tex' ! -wholename "$srcabs" -exec grep -l '\\documentclass' {} + 2>/dev/null | wc -l)"
    if [ "$others" -gt 0 ]; then kind=file; move_path="$srcabs"   # shared subfolder -> just the file
    else kind=dir; move_path="$parent"; fi                        # dedicated subfolder -> whole folder (keeps assets)
  fi
  title="$(grep -oP '\\title\{\K[^}]*' "$src" | head -1 | esc)"
  ts="$(date +%s)"; entry="${ts}-${id}"; edir="$TRASH/$entry"; mkdir -p "$edir"
  base="$(basename "$move_path")"
  mv "$move_path" "$edir/$base"
  printf '{"entry":"%s","id":"%s","title":"%s","orig":"%s","kind":"%s","base":"%s","src":"%s","deleted_at":"%s","deleted_ts":"%s"}\n' \
    "$entry" "$id" "${title:-$id}" "$(printf '%s' "$move_path" | esc)" "$kind" "$(printf '%s' "$base" | esc)" \
    "$(rel_src "$src" | esc)" "$(date '+%Y-%m-%d %H:%M')" "$ts" > "$edir/_trash.json"
  rm -f "$OUT/$id.pdf" "$OUT/$id.tex" "$OUT/$id.meta.json"; rm -rf "$BUILD/$id"
  echo "moved to recycle bin: '$id' -> .trash/$entry (kept ${RETENTION_DAYS}d)"
}

# --- discovery: print "<id>\t<abs_path>" per standalone doc -------------------
discover(){
  local root f rp oa ba ta; declare -A seen=() seenp=()
  oa="$(realpath "$OUT")"; ba="$(realpath "$BUILD")"; ta="$(realpath "$TRASH")"
  for root in "${ROOTS[@]}"; do
    [ -d "$root" ] || continue
    while IFS= read -r -d '' f; do
      rp="$(realpath "$f")"
      case "$rp/" in "$oa/"*|"$ba/"*|"$ta/"*) continue ;; esac      # skip our own generated state
      [ -n "${seenp[$rp]:-}" ] && continue; seenp[$rp]=1            # dedup overlapping roots
      grep -q '\\documentclass' "$f" 2>/dev/null || continue        # standalone docs only
      local base dir raw id n
      base="$(basename "$f" .tex)"; dir="$(dirname "$rp")"
      case "$base" in
        main|index) raw="$(basename "$dir")" ;;   # conventional entry-file names -> use the folder name
        *)          raw="$base" ;;
      esac
      id="$(printf '%s' "$raw" | sed 's/[^A-Za-z0-9._-]/-/g')"; [ -n "$id" ] || id="doc"
      if [ -n "${seen[$id]:-}" ]; then
        n=2; while [ -n "${seen[${id}-$n]:-}" ]; do n=$((n+1)); done; id="${id}-$n"
      fi
      seen[$id]=1
      printf '%s\t%s\n' "$id" "$rp"
    done < <(find "$root" -type f -name '*.tex' -not -path '*/.git/*' -not -path '*/node_modules/*' -print0 2>/dev/null | sort -z)
  done
}

declare -A SRC_OF=(); ORDER=()
load_discovery(){
  SRC_OF=(); ORDER=(); local line id LINES
  mapfile -t LINES < <(discover)
  for line in "${LINES[@]:-}"; do
    [ -n "$line" ] || continue
    id="${line%%$'\t'*}"; SRC_OF["$id"]="${line#*$'\t'}"; ORDER+=("$id")
  done
}

# --- build one doc: $1=id $2=abs_src -> out/<id>.{pdf,tex,meta.json} ----------
build_one(){
  local id="$1" src="$2" srcdir base bdir pdf rc=0 ok=false err="" eng lmflag
  srcdir="$(dirname "$src")"; base="$(basename "$src")"; bdir="$BUILD/$id"; mkdir -p "$bdir"
  eng="$(engine_for "$src")"
  case "$eng" in xelatex) lmflag=-pdfxe ;; lualatex) lmflag=-pdflua ;; *) lmflag=-pdf; eng=pdflatex ;; esac
  echo "==> building '$id' [$eng] ($src)"
  if command -v latexmk >/dev/null 2>&1; then
    ( cd "$srcdir" && latexmk "$lmflag" -interaction=nonstopmode -output-directory="$bdir" "$base" >/dev/null 2>&1 ); rc=$?
  else
    ( cd "$srcdir" && "$eng" -interaction=nonstopmode -output-directory="$bdir" "$base" >/dev/null 2>&1 \
                   && "$eng" -interaction=nonstopmode -output-directory="$bdir" "$base" >/dev/null 2>&1 ); rc=$?
  fi
  pdf="$bdir/${base%.tex}.pdf"
  if [ "$rc" -eq 0 ] && [ -f "$pdf" ]; then
    cp "$pdf" "$OUT/$id.pdf"; cp "$src" "$OUT/$id.tex"; ok=true
    echo "    ok -> out/$id.pdf"
  else
    err="$eng failed (exit $rc) — check the .tex"
    echo "    FAILED: $id (exit $rc)"; [ -f "$bdir/${base%.tex}.log" ] && tail -40 "$bdir/${base%.tex}.log"
  fi
  local pages="null" bytes=0 size_h="—" title author date relsrc
  if [ "$ok" = true ]; then
    pages="$(pdfinfo "$OUT/$id.pdf" 2>/dev/null | awk '/^Pages:/{print $2}')"; pages="${pages:-null}"
    bytes="$(stat -c%s "$OUT/$id.pdf" 2>/dev/null || echo 0)"
    size_h="$(awk -v b="$bytes" 'BEGIN{ if(b<1024) printf "%d B",b; else if(b<1048576) printf "%.0f KB",b/1024; else printf "%.1f MB",b/1048576 }')"
  fi
  title="$(grep -oP '\\title\{\K[^}]*'  "$src" | head -1 | esc)"
  author="$(grep -oP '\\author\{\K[^}]*' "$src" | head -1 | esc)"
  date="$(grep -oP '\\date\{\K[^}]*'    "$src" | head -1 | esc)"
  relsrc="$(rel_src "$src" | esc)"
  printf '{"id":"%s","title":"%s","author":"%s","date":"%s","src":"%s","pdf":"out/%s.pdf","tex":"out/%s.tex","pages":%s,"bytes":%s,"size_h":"%s","engine":"%s","built_at":"%s","built_ts":"%s","ok":%s,"deletable":true,"error":"%s"}\n' \
    "$id" "${title:-$id}" "$author" "$date" "$relsrc" "$id" "$id" "$pages" "$bytes" "$size_h" "$eng" \
    "$(date '+%Y-%m-%d %H:%M')" "$(date +%s)" "$ok" "$err" > "$OUT/$id.meta.json"
}

# --- assemble manifest.json: docs[] + trash[] --------------------------------
write_manifest(){
  {
    printf '{\n  "built_at": "%s",\n  "retention_days": %s,\n  "docs": [\n' "$(date '+%Y-%m-%d %H:%M')" "$RETENTION_DAYS"
    local first=1 id title relsrc d
    for id in "${ORDER[@]:-}"; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ',\n'; first=0
      if [ -f "$OUT/$id.meta.json" ]; then printf '    '; tr -d '\n' < "$OUT/$id.meta.json"
      else
        title="$(grep -oP '\\title\{\K[^}]*' "${SRC_OF[$id]}" | head -1 | esc)"; relsrc="$(rel_src "${SRC_OF[$id]}" | esc)"
        printf '    {"id":"%s","title":"%s","src":"%s","pdf":"out/%s.pdf","tex":"out/%s.tex","pages":null,"bytes":0,"size_h":"—","engine":"%s","built_at":"","built_ts":"","ok":false,"deletable":true,"error":"not built yet — click Rebuild"}' \
          "$id" "${title:-$id}" "$relsrc" "$id" "$id" "$ENGINE"
      fi
    done
    printf '\n  ],\n  "trash": [\n'
    first=1
    for d in $(ls -1 "$TRASH" 2>/dev/null | sort -r); do
      [ -f "$TRASH/$d/_trash.json" ] || continue
      [ $first -eq 1 ] || printf ',\n'; first=0
      printf '    '; tr -d '\n' < "$TRASH/$d/_trash.json"
    done
    printf '\n  ]\n}\n'
  } > "$HERE/manifest.json"
}

# --- run ---------------------------------------------------------------------
if [ -n "$LIST" ]; then   # used by the file watcher: print "id<TAB>abs_main" per doc, no side effects
  load_discovery
  for id in "${ORDER[@]:-}"; do [ -n "$id" ] && printf '%s\t%s\n' "$id" "${SRC_OF[$id]}"; done
  exit 0
fi

purge_trash
load_discovery

if [ -n "$GC" ]; then
  write_manifest; echo "gc done · ${#ORDER[@]} doc(s)"; exit 0
elif [ -n "$DELETE" ]; then
  [ -n "${SRC_OF[$DELETE]:-}" ] || { echo "ERROR: unknown doc id '$DELETE'" >&2; exit 2; }
  src="${SRC_OF[$DELETE]}"
  under_roots "$src" || { echo "ERROR: '$DELETE' is not under a document root — refusing to delete." >&2; exit 3; }
  trash_doc "$DELETE" "$src"; load_discovery
elif [ -n "$RESTORE" ]; then
  edir="$TRASH/$RESTORE"
  { [ -d "$edir" ] && case "$(realpath "$edir")/" in "$(realpath "$TRASH")/"*) true;; *) false;; esac; } \
    || { echo "ERROR: unknown recycle-bin entry '$RESTORE'." >&2; exit 2; }
  orig="$(tjson "$edir" orig)"; base="$(tjson "$edir" base)"
  [ -n "$orig" ] && [ -n "$base" ] || { echo "ERROR: corrupt trash metadata for '$RESTORE'." >&2; exit 2; }
  [ -e "$orig" ] && { echo "ERROR: cannot restore — target already exists: $orig" >&2; exit 4; }
  mkdir -p "$(dirname "$orig")"; mv "$edir/$base" "$orig"; rm -rf "$edir"
  echo "restored '$RESTORE' -> $orig"; load_discovery
  for id in "${ORDER[@]:-}"; do [ -n "$id" ] && [ ! -f "$OUT/$id.pdf" ] && build_one "$id" "${SRC_OF[$id]}"; done
elif [ -n "$PURGE" ]; then
  edir="$TRASH/$PURGE"
  { [ -d "$edir" ] && case "$(realpath "$edir")/" in "$(realpath "$TRASH")/"*) true;; *) false;; esac; } \
    || { echo "ERROR: unknown recycle-bin entry '$PURGE'." >&2; exit 2; }
  rm -rf "$edir"; echo "permanently removed '$PURGE'"
elif [ -n "$ONLY" ]; then
  [ -n "${SRC_OF[$ONLY]:-}" ] || { echo "ERROR: unknown doc id '$ONLY'" >&2; exit 2; }
  build_one "$ONLY" "${SRC_OF[$ONLY]}"
else
  for id in "${ORDER[@]:-}"; do [ -n "$id" ] && build_one "$id" "${SRC_OF[$id]}"; done
fi

write_manifest
echo "manifest.json refreshed · ${#ORDER[@]} doc(s): ${ORDER[*]:-(none)}"
