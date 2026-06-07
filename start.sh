#!/usr/bin/env bash
# latexpreview — build your LaTeX docs and serve a live browser preview.
#
#   ./start.sh --docs ~/myproject/paper          # point at your own .tex folder(s)
#   ./start.sh --docs ./paper --docs ./notes      # multiple roots
#   ./start.sh                                     # no --docs: scan the current project folder
#
# Options:
#   --docs <dir>      a folder to scan for .tex (repeatable). Default: your project (git root, else cwd)
#   --port <n>        HTTP port (default 23457)
#   --engine <e>      default LaTeX engine: pdflatex | xelatex | lualatex
#                     (a `% !TEX program = xelatex` line in a file overrides this)
#   --tex-bin <dir>   prepend this dir to PATH (if your TeX isn't on PATH)
#   --retention <d>   recycle-bin retention in days (default 15)
#   --no-watch        disable auto-rebuild on save (live reload is on by default)
#   --watch-interval <s>  file-poll interval in seconds (default 1.0)
#   --no-serve        build once and exit (don't start the server)
#   -h, --help        show this help
#
# Generated files (out/, .build/, .trash/, manifest.json) stay inside this folder
# and are gitignored — pointing at your project never dirties your repo.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DOCS=(); PORT="23457"; ENGINE="pdflatex"; TEXBIN=""; RETENTION="15"; SERVE=1; WATCH=1; WATCH_INTERVAL="1.0"
while [ $# -gt 0 ]; do
  case "$1" in
    --docs)           DOCS+=("$2"); shift 2 ;;
    --port)           PORT="$2"; shift 2 ;;
    --engine)         ENGINE="$2"; shift 2 ;;
    --tex-bin)        TEXBIN="$2"; shift 2 ;;
    --retention)      RETENTION="$2"; shift 2 ;;
    --no-watch)       WATCH=0; shift ;;
    --watch-interval) WATCH_INTERVAL="$2"; shift 2 ;;
    --no-serve)       SERVE=0; shift ;;
    -h|--help)        sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)                echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

# resolve document roots to absolute paths
ROOTS=()
if [ "${#DOCS[@]}" -gt 0 ]; then
  for d in "${DOCS[@]}"; do
    if [ -d "$d" ]; then ROOTS+=("$(cd "$d" && pwd)")
    else echo "WARN: --docs '$d' is not a directory — skipping" >&2; fi
  done
  [ "${#ROOTS[@]}" -gt 0 ] || { echo "ERROR: no valid --docs directories." >&2; exit 2; }
else
  proj="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"; [ -n "$proj" ] || proj="$PWD"
  echo "No --docs given → scanning your project folder: $proj"
  echo "  (pass --docs <dir> to narrow it — recommended for very large repos)"
  ROOTS=("$proj")
fi

export LP_ROOTS; LP_ROOTS="$(IFS=':'; echo "${ROOTS[*]}")"
export LP_ENGINE="$ENGINE" LP_TEXBIN="$TEXBIN" LP_PORT="$PORT" RETENTION_DAYS="$RETENTION"
export LP_WATCH="$WATCH" LP_WATCH_INTERVAL="$WATCH_INTERVAL"

[ -n "$TEXBIN" ] && PATH="$TEXBIN:$PATH"
if ! command -v xelatex >/dev/null 2>&1 && ! command -v pdflatex >/dev/null 2>&1; then
  echo "ERROR: no TeX engine found on PATH. Run ./setup.sh first (or pass --tex-bin <dir>)." >&2
  exit 1
fi

echo "Roots:   ${ROOTS[*]}"
echo "Engine:  $ENGINE (per-file '% !TEX program=' overrides) · retention ${RETENTION}d"
echo "Building…"
bash "$HERE/rebuild.sh"

[ "$SERVE" -eq 1 ] || { echo "Built. (--no-serve) "; exit 0; }

# stop a previous server on this port (match our own cmdline by pgrep, kill by PID;
# never `pkill -f "...$PORT"` which would also match this script).
PIDS="$(pgrep -f "serve\.py $PORT" 2>/dev/null | sort -u || true)"
[ -n "$PIDS" ] && { echo "stopping existing server on :$PORT ($PIDS)"; kill $PIDS 2>/dev/null || true; sleep 1; }

nohup python3 "$HERE/serve.py" "$PORT" > "$HERE/.httpd.log" 2>&1 &
sleep 1
LAN_IP="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^(10|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.' | head -1 || true)"
echo
echo "  latexpreview is live:"
echo "    local:   http://127.0.0.1:$PORT/"
[ -n "$LAN_IP" ] && echo "    LAN:     http://$LAN_IP:$PORT/"
echo
echo "  In a remote dev container? Forward the port to your laptop:"
echo "    • VS Code Remote/Dev Containers auto-forwards it (open the URL in Simple Browser)."
echo "    • Or SSH tunnel:  ssh -L $PORT:localhost:$PORT <user>@<server>"
echo
if [ "$WATCH" -eq 1 ]; then
  echo "  Watching for changes — save a .tex and the preview rebuilds automatically."
else
  echo "  Edit a .tex, then click Rebuild in the page (or run ./rebuild.sh <id>)."
fi
