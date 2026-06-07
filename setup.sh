#!/usr/bin/env bash
# latexpreview — one-time dependency setup.
#
#   ./setup.sh            install a working LaTeX toolchain (pdflatex + latexmk + poppler)
#   ./setup.sh --cjk      also install XeLaTeX + Chinese (Fandol) and register the fonts
#   ./setup.sh --tinytex  install the lightweight TinyTeX instead of full TeX Live (no apt)
#   ./setup.sh --check    only report what's present, install nothing
#
# Primarily targets Debian/Ubuntu dev containers (apt). On macOS it prints guidance.
# The only heavy dependency is a TeX distribution; everything else is tiny.
set -uo pipefail

CJK=0; TINYTEX=0; CHECK=0
for a in "$@"; do case "$a" in
  --cjk) CJK=1 ;; --tinytex) TINYTEX=1 ;; --check) CHECK=1 ;;
  -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $a" >&2; exit 2 ;;
esac; done

have(){ command -v "$1" >/dev/null 2>&1; }
SUDO=""; [ "$(id -u)" -ne 0 ] && have sudo && SUDO="sudo"

report(){
  echo "--- toolchain ---"
  for c in pdflatex xelatex lualatex latexmk pdfinfo; do
    if have "$c"; then printf "  %-9s %s\n" "$c" "$(command -v "$c")"; else printf "  %-9s MISSING\n" "$c"; fi
  done
}

if [ "$CHECK" -eq 1 ]; then report; exit 0; fi

if [ "$TINYTEX" -eq 1 ]; then
  echo "Installing TinyTeX (lightweight, into ~/.TinyTeX, no root)…"
  have curl || { echo "ERROR: curl required for TinyTeX." >&2; exit 1; }
  curl -fsSL https://yihui.org/tinytex/install-bin-unix.sh | sh
  export PATH="$HOME/.TinyTeX/bin/$(uname -m)-linux:$PATH"
  have tlmgr && tlmgr install latexmk xetex geometry amsmath graphics || true
  echo "Add to your shell rc:  export PATH=\"\$HOME/.TinyTeX/bin/$(uname -m)-linux:\$PATH\""
  report; exit 0
fi

OS="$(uname -s)"
if [ "$OS" = "Darwin" ]; then
  echo "macOS detected — install a TeX distribution via Homebrew, then re-run --check:"
  echo "    brew install --cask mactex-no-gui      # full, or:"
  echo "    brew install --cask basictex && sudo tlmgr install latexmk"
  echo "    brew install poppler                    # for pdfinfo"
  exit 0
fi

if ! have apt-get; then
  echo "No apt-get here. Install a TeX distribution + latexmk + poppler with your package"
  echo "manager (or run ./setup.sh --tinytex), then ./setup.sh --check." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
echo "Installing base LaTeX toolchain via apt…"
$SUDO apt-get update
$SUDO apt-get install -y --no-install-recommends \
  texlive-latex-base texlive-latex-recommended texlive-latex-extra \
  latexmk poppler-utils

if [ "$CJK" -eq 1 ]; then
  echo "Installing XeLaTeX + Chinese (Fandol)…"
  $SUDO apt-get install -y --no-install-recommends texlive-xetex texlive-lang-chinese fontconfig
  # Debian's TeX Live doesn't register Fandol with fontconfig, so
  # \setCJKmainfont{FandolSong-Regular} fails until we point fontconfig at the texmf fonts.
  $SUDO tee /etc/fonts/conf.d/09-texlive-fonts.conf >/dev/null <<'XML'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>/usr/share/texlive/texmf-dist/fonts/opentype</dir>
  <dir>/usr/share/texlive/texmf-dist/fonts/truetype</dir>
</fontconfig>
XML
  $SUDO fc-cache -f >/dev/null 2>&1 || true
  echo -n "  Fandol registered: "; fc-list 2>/dev/null | grep -i 'FandolSong' | head -1 || echo "WARNING: not found"
fi

echo
report
echo "Done. Next:  ./start.sh --docs <your .tex folder>"
