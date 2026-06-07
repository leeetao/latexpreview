# latexpreview

A local, browser-based preview for your LaTeX documents. Point it at a folder,
and every standalone `.tex` shows up in a clean multi-document viewer: edit in
your own editor, **save, and the PDF refreshes automatically** (or click
**Rebuild**). No Overleaf, no account, fully offline.

It's a tiny HTTP server (Python standard library) + `latexmk`/`xelatex` + one
static page. **It does not need Docker to run** — clone it anywhere (including
inside a dev container) and start it with one script.

```bash
git clone https://github.com/leeetao/latexpreview.git
cd latexpreview && ./setup.sh             # one-time: install a TeX toolchain
# then, from YOUR project (the repo that has your .tex files):
cd ~/my-project
/path/to/latexpreview/start.sh            # scans the current project by default
# open the printed http://127.0.0.1:23457/
```

By default `start.sh` scans your **current project** — the git repo containing the
directory you run it from, or that directory if it isn't a repo. Pass `--docs <dir>`
to scan a specific folder instead (recommended for very large repos), e.g.
`./start.sh --docs ~/my-project/paper`.

## Why

Writing LaTeX usually means leaving your editor for Overleaf. latexpreview keeps
the source **in your repo, edited with your tools**, and gives you the one thing
Overleaf is good at — instant visual feedback — locally:

| | Overleaf | latexpreview |
|---|---|---|
| Source location | cloud, upload/sync | your repo, any editor |
| Network / account | required | offline, none |
| Relationship to code | separate | lives next to it, CI-friendly |
| Multiple documents | per-project | one workspace, many docs |

## Using it from a remote dev container

If your team develops inside containers on a shared server, **don't** try to run
a Docker image there (Docker-in-Docker is painful). Instead run latexpreview as a
plain process *inside the container you already have*:

1. Make sure a TeX toolchain is in the container — ideally bake it into your team's
   dev image (`apt-get install texlive-... latexmk poppler-utils`), or run
   `./setup.sh` (or `./setup.sh --tinytex` for a lightweight, no-root install).
2. `./start.sh --docs <your docs>` — it binds `0.0.0.0:23457` in the container.
3. Reach it from your laptop browser via port forwarding:
   - **VS Code Remote-SSH / Dev Containers** auto-forwards the port — just open the
     URL (or use the built-in Simple Browser).
   - or an SSH tunnel: `ssh -L 23457:localhost:23457 <user>@<server>`
   - Use a distinct `--port` per person if you share a network namespace.

## How it works

- `rebuild.sh` discovers every `.tex` containing `\documentclass` under your
  document roots, compiles each into `out/<id>.pdf`, and writes `manifest.json`
  (the list the viewer reads). One document failing never aborts the others.
- `serve.py` serves the static viewer, the build endpoints
  (`POST /rebuild[?doc=<id>]`, `/delete?doc=<id>`, `/restore?entry=<e>`,
  `/purge?entry=<e>`, `/gc`), and the live-reload stream (`GET /events`, SSE).
- The viewer (`index.html`, zero external dependencies) renders the sidebar and
  switches the embedded PDF on click, remembering your last selection.

Generated files (`out/`, `.build/`, `.trash/`, `manifest.json`) stay inside the
clone and are gitignored — pointing the tool at your project never dirties it.

## Live reload

On by default: a watcher polls your document roots and, the moment a document's
`.tex` (or its `.bib`/images/`\input` fragments) changes on disk, it recompiles
just that document and pushes an event over Server-Sent Events (`GET /events`).
The browser re-fetches the manifest and reloads the PDF — so saving in your editor
updates the preview within ~1s, no clicking. Adding or removing a `.tex` is picked
up too. It's pure standard library (polling, zero dependencies). Disable with
`--no-watch`, or tune the cadence with `--watch-interval <seconds>`.

## Engines

Defaults to `latexmk` if present (it figures out passes + bibliography); otherwise
runs the engine twice. Choose the engine **per file** with a magic comment:

```latex
% !TEX program = xelatex      % or pdflatex / lualatex
```

…or globally with `--engine xelatex`. For Chinese (xeCJK), run `./setup.sh --cjk`
once to install XeLaTeX + Fandol fonts.

## Recycle bin

Deleting a document moves its source to `.trash/` (one click, with an undo toast)
rather than erasing it. Open **Recycle bin** in the sidebar to **Restore** or
**Delete forever**. Entries auto-purge after the retention period (default 15
days; `--retention <days>`) — enforced on every build and by a 12-hourly thread.

## Configuration

All options are flags to `start.sh` (or the matching `LP_*` env vars):

| Flag | Env | Default | Meaning |
|---|---|---|---|
| `--docs <dir>` (repeatable) | `LP_ROOTS` (`:`-sep) | your project (git root, else cwd) | folders to scan for `.tex` |
| `--port <n>` | `LP_PORT` | `23457` | HTTP port |
| `--engine <e>` | `LP_ENGINE` | `pdflatex` | default engine (per-file comment overrides) |
| `--tex-bin <dir>` | `LP_TEXBIN` | — | prepend to `PATH` if TeX isn't on it |
| `--retention <d>` | `RETENTION_DAYS` | `15` | recycle-bin retention |

## Security

LAN-only. The only user input is `?doc` / `?entry`; each must match
`^[A-Za-z0-9._-]+$` **and** already exist in `manifest.json`, and is passed to
bash as a distinct argv element (never string-interpolated). `rebuild.sh` refuses
to delete anything outside the configured document roots. So there's no
command-injection / path-traversal surface — at worst a LAN peer triggers a
recompile.

## Requirements

- `bash`, `python3` (standard library only — no pip packages)
- A TeX distribution (`pdflatex`/`xelatex`/`lualatex`), `latexmk` (recommended),
  and `poppler-utils` (`pdfinfo`). `./setup.sh` installs these on Debian/Ubuntu;
  `./setup.sh --tinytex` is a lightweight, no-root alternative.

## Roadmap

- **v0.2** — live reload (watch + auto-recompile + SSE). ✅ done
- **v0.3** — `pip`/`pipx` packaging + CLI + `doctor`; config file.
- **v0.4** — VS Code task/Simple Browser recipe; multi-root polish.

## License

[MIT](LICENSE).
