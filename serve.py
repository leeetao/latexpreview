#!/usr/bin/env python3
"""latexpreview — tiny static server + build endpoints, so the browser can
rebuild / delete / restore documents without touching a shell. LAN-only.

  POST /rebuild             rebuild ALL docs (rescan: picks up newly-added .tex)
  POST /rebuild?doc=<id>    rebuild just that doc
  POST /delete?doc=<id>     move that doc to the recycle bin
  POST /restore?entry=<e>   restore a recycle-bin entry and rebuild it
  POST /purge?entry=<e>     permanently remove one recycle-bin entry now
  POST /gc                  purge expired recycle-bin entries

The ?doc / ?entry value is the only user input. It is locked down two ways before
reaching the shell: (1) it must match ID_RE, and (2) it must already exist in
manifest.json (docs[] for ?doc, trash[] for ?entry — the sets rebuild.sh itself
produced). It is then passed as a distinct argv element to bash (never string-
interpolated), and rebuild.sh refuses any source outside the configured document
roots (exit 3 -> HTTP 403). So there is no command-injection / path-traversal
surface — at worst a LAN peer triggers a recompile.

rebuild.sh inherits this process's environment (LP_ROOTS / LP_ENGINE / LP_TEXBIN
/ RETENTION_DAYS), so it scans the same roots start.sh configured. The recycle
bin auto-purges after retention_days: rebuild.sh purges on every run, and this
server runs `--gc` at startup + every 12h (a daemon thread).

Live reload: when LP_WATCH is on, a polling watcher thread recompiles a document
as soon as one of its files changes on disk, then pushes an event over Server-Sent
Events (GET /events). The browser re-fetches the manifest and refreshes the PDF —
so editing a .tex in any editor updates the preview automatically (zero deps)."""
import os, re, sys, json, time, queue, subprocess, threading
from urllib.parse import urlsplit, parse_qs
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("LP_PORT", "23457"))
ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")   # doc ids / trash entries: slug chars only
GC_EVERY_SECS = 12 * 3600

WATCH = os.environ.get("LP_WATCH", "1") not in ("0", "", "false", "no")
WATCH_INTERVAL = float(os.environ.get("LP_WATCH_INTERVAL", "1.0"))
ROOTS = [r for r in os.environ.get("LP_ROOTS", "").split(":") if r]
WATCH_EXTS = (".tex", ".bib", ".cls", ".sty", ".def", ".bst",
              ".png", ".jpg", ".jpeg", ".pdf", ".eps", ".svg", ".ttf", ".otf")

_lock = threading.Lock()        # serialize builds; reject overlaps
_subs = set()                   # live-reload subscribers (one queue.Queue per /events client)
_subs_lock = threading.Lock()


def _publish(evt):
    """Fan an event out to every connected /events (SSE) client."""
    data = json.dumps(evt, ensure_ascii=False)
    with _subs_lock:
        for q in list(_subs):
            try:
                q.put_nowait(data)
            except Exception:
                pass


def _manifest_set(key, field):
    try:
        with open(os.path.join(HERE, "manifest.json"), encoding="utf-8") as f:
            return {d.get(field) for d in json.load(f).get(key, [])}
    except Exception:
        return set()


def _manifest_ids():    return _manifest_set("docs", "id")       # whitelist for ?doc=
def _trash_entries():   return _manifest_set("trash", "entry")   # whitelist for ?entry=


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=HERE, **k)

    def do_GET(self):
        if urlsplit(self.path).path.rstrip("/") == "/events":
            self._sse()
            return
        super().do_GET()

    def _sse(self):
        """Stream live-reload events to one browser via Server-Sent Events."""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "keep-alive")
        self.end_headers()   # end_headers() also adds Cache-Control: no-store, which is fine for SSE
        q = queue.Queue(maxsize=64)
        with _subs_lock:
            _subs.add(q)
        try:
            self.wfile.write(b": connected\n\n"); self.wfile.flush()
            while True:
                try:
                    data = q.get(timeout=15)
                except queue.Empty:
                    self.wfile.write(b": ping\n\n"); self.wfile.flush(); continue   # keep-alive
                self.wfile.write(("data: %s\n\n" % data).encode("utf-8")); self.wfile.flush()
        except Exception:
            pass   # client disconnected
        finally:
            with _subs_lock:
                _subs.discard(q)

    def do_POST(self):
        parts = urlsplit(self.path)
        route = parts.path.rstrip("/")
        q = parse_qs(parts.query)
        doc = (q.get("doc") or [None])[0]
        entry = (q.get("entry") or [None])[0]
        rebuild = os.path.join(HERE, "rebuild.sh")

        if route == "/rebuild":
            if doc is not None and (not ID_RE.match(doc) or doc not in _manifest_ids()):
                self._json(400, {"ok": False, "error": "bad doc",
                                 "log": "Unknown doc id: %r (rebuild all to pick up new files)." % doc})
                return
            cmd = ["bash", rebuild] + ([doc] if doc else [])
            self._run(cmd, 180 if doc else 600, doc)
            return

        if route == "/delete":
            if not self._ok_id(doc, _manifest_ids(), "doc"):
                return
            self._run(["bash", rebuild, "--delete", doc], 120, doc, delete=True)
            return

        if route in ("/restore", "/purge"):
            if not self._ok_id(entry, _trash_entries(), "entry"):
                return
            mode = "--restore" if route == "/restore" else "--purge"
            self._run(["bash", rebuild, mode, entry], 180, entry)
            return

        if route == "/gc":
            self._run(["bash", rebuild, "--gc"], 60, None)
            return

        self.send_error(404, "Not Found")

    def _ok_id(self, val, whitelist, name):
        if val is None:
            self._json(400, {"ok": False, "error": "%s required" % name,
                             "log": "This endpoint needs ?%s=<id>." % name})
            return False
        if not ID_RE.match(val) or val not in whitelist:
            self._json(400, {"ok": False, "error": "bad %s" % name,
                             "log": "Unknown %s: %r." % (name, val)})
            return False
        return True

    def _run(self, cmd, timeout, doc, delete=False):
        """Serialize via _lock, run rebuild.sh, return {ok, code, doc, log, manifest}.
        In delete mode, rebuild.sh exit code 3 (refused: outside roots) maps to HTTP 403."""
        if not _lock.acquire(blocking=False):
            self._json(409, {"ok": False, "error": "busy", "log": "A build is already running."})
            return
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
            log = (p.stdout or "") + (p.stderr or "")
            ok = p.returncode == 0
            manifest = None
            try:
                with open(os.path.join(HERE, "manifest.json"), encoding="utf-8") as f:
                    manifest = json.load(f)
            except Exception:
                pass
            status = 200 if ok else (403 if delete and p.returncode == 3 else 500)
            self._json(status, {"ok": ok, "code": p.returncode, "doc": doc,
                                "log": log[-8000:], "manifest": manifest})
        except subprocess.TimeoutExpired:
            self._json(504, {"ok": False, "error": "timeout", "log": "Build took too long — aborted."})
        except Exception as e:
            self._json(500, {"ok": False, "error": str(e), "log": repr(e)})
        finally:
            _lock.release()

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store, must-revalidate")  # always serve a fresh PDF/manifest
        super().end_headers()

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


def _gc_loop():
    """Daemon: purge expired recycle-bin entries at startup, then every GC_EVERY_SECS."""
    rebuild = os.path.join(HERE, "rebuild.sh")
    while True:
        if _lock.acquire(blocking=False):
            try:
                subprocess.run(["bash", rebuild, "--gc"], capture_output=True, text=True, timeout=120)
            except Exception as e:
                sys.stderr.write("gc tick failed: %r\n" % e)
            finally:
                _lock.release()
        time.sleep(GC_EVERY_SECS)


# --- live reload: poll the document roots, recompile on change, push over SSE ---
_REBUILD = os.path.join(HERE, "rebuild.sh")
_STATE_DIRS = tuple(os.path.realpath(os.path.join(HERE, d)) for d in ("out", ".build", ".trash"))


def _list_docs():
    """{id: abs_main_tex} from rebuild.sh --list (discovery only, no build)."""
    out = {}
    try:
        p = subprocess.run(["bash", _REBUILD, "--list"], capture_output=True, text=True, timeout=60)
        for line in p.stdout.splitlines():
            if "\t" in line:
                i, path = line.split("\t", 1)
                out[i] = path
    except Exception as e:
        sys.stderr.write("watch --list failed: %r\n" % e)
    return out


def _scan():
    """{abs_path: mtime} for watched files under ROOTS (skipping our state dirs / vcs)."""
    snap = {}
    for root in ROOTS:
        for dp, dns, fns in os.walk(root):
            dns[:] = [d for d in dns if d not in (".git", "node_modules")
                      and os.path.realpath(os.path.join(dp, d)) not in _STATE_DIRS]
            for fn in fns:
                if fn.lower().endswith(WATCH_EXTS):
                    fp = os.path.join(dp, fn)
                    try:
                        snap[os.path.realpath(fp)] = os.stat(fp).st_mtime
                    except OSError:
                        pass
    return snap


def _docset(snap):
    """Subset of scanned .tex paths that are standalone docs (contain \\documentclass)."""
    s = set()
    for p in snap:
        if p.endswith(".tex"):
            try:
                with open(p, encoding="utf-8", errors="ignore") as f:
                    if "\\documentclass" in f.read(8192):
                        s.add(p)
            except OSError:
                pass
    return s


def _run_rebuild(args):
    try:
        subprocess.run(["bash", _REBUILD] + args, capture_output=True, text=True, timeout=600)
    except Exception as e:
        sys.stderr.write("watch rebuild %r failed: %r\n" % (args, e))


def _watch_loop():
    """Daemon: recompile a doc when one of its files changes, then notify browsers."""
    if not ROOTS:
        return
    docs = _list_docs()                 # {id: abs_main}; refreshed when the doc SET changes
    snap = _scan(); dset = _docset(snap)
    rootreal = [os.path.realpath(r) for r in ROOTS]
    while True:
        time.sleep(WATCH_INTERVAL)
        try:
            cur = _scan(); cdset = _docset(cur)
        except Exception:
            continue
        if cur == snap and cdset == dset:
            continue
        changed = {p for p in cur if cur.get(p) != snap.get(p)} | (set(snap) - set(cur))

        actions, full, refresh = [], False, False
        if cdset != dset:                       # a standalone doc was added/removed
            if cdset - dset:                    # added -> full rebuild picks it up
                actions.append(["__full__"]); full = True
            if dset - cdset:                    # removed -> just refresh the manifest (no recompile)
                actions.append(["--gc"])
            refresh = True
        else:                                   # files of existing docs changed -> rebuild those docs
            affected = set()
            for did, main in docs.items():
                mreal = os.path.realpath(main); mdir = os.path.dirname(mreal)
                for cp in changed:
                    if cp == mreal or (cp.startswith(mdir + os.sep) and mdir not in rootreal):
                        affected.add(did); break
            actions = [[did] for did in sorted(affected)]

        if not actions:
            snap, dset = cur, cdset; continue
        if not _lock.acquire(timeout=120):
            continue                            # busy; don't commit snapshot -> retry next cycle
        try:
            for a in actions:
                _run_rebuild([] if a == ["__full__"] else a)
        finally:
            _lock.release()
        if refresh:
            docs = _list_docs()
        ids = list(docs.keys()) if full else [a[0] for a in actions if a and not a[0].startswith("-") and a != ["__full__"]]
        _publish({"type": "rebuilt", "docs": ids, "full": full})
        snap, dset = cur, cdset


if __name__ == "__main__":
    os.chdir(HERE)
    threading.Thread(target=_gc_loop, daemon=True).start()
    watching = WATCH and bool(ROOTS)
    if watching:
        threading.Thread(target=_watch_loop, daemon=True).start()
    print("latexpreview serving on :%d  dir=%s  (gc %dh, watch=%s)"
          % (PORT, HERE, GC_EVERY_SECS // 3600, "on" if watching else "off"), flush=True)
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    httpd.serve_forever()
