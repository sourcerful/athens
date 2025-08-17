#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Athens Offline Tool — single-file automation (append-only)
#
# Modes:
#   online-pack    : run on ONLINE host (fetch, stage, tar; compat report)
#   offline-import : run on OFFLINE host (append into Athens disk storage)
#
# ONLINE example:
#   ./athens_offline_tool.sh online-pack \
#     --modules modules.txt \
#     --out out \
#     --offline-go 1.23 \
#     --strict
#
# OFFLINE example (bind mount ./athens-disk to /var/lib/athens/storage):
#   ./athens_offline_tool.sh offline-import \
#     --athens-disk ./athens-disk \
#     --from-tar out/athens-storage.tgz
#
# Optional pacmod path (when using packages.tgz):
#   PACMOD_CMD_TEMPLATE='pacmod --input "{src}" --output "{dst}"' \
#   ./athens_offline_tool.sh offline-import \
#     --athens-disk ./athens-disk \
#     --from-tar out/packages.tgz
# =============================================================================

fail() { echo "ERROR: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() {
  cat <<'USAGE'
Usage:

ONLINE (prepare packs; optional Go-compat check):
  athens_offline_tool.sh online-pack \
    --modules <modules.txt> \
    --out <out_dir> \
    [--gomodcache <path>] \
    [--offline-go 1.23] \
    [--strict]

OFFLINE (append into Athens disk):
  athens_offline_tool.sh offline-import \
    --athens-disk <path_to_bind_mount> \
    --from-tar <athens-storage.tgz | packages.tgz>

Env you can override (defaults in parentheses):
  GOPROXY (https://proxy.golang.org,https://goproxy.io,direct)
  GOSUMDB (off)
  DOWNLOAD_RETRIES (3)
  DOWNLOAD_TIMEOUT (15)
USAGE
}

# ---------------- Embedded Python helpers ----------------

emit_python_extract() {
  cat >"$1"<<'PY'
#!/usr/bin/env python3
import re, sys
from pathlib import Path

src = Path(sys.argv[1])
dst = Path(sys.argv[2])
dst.parent.mkdir(parents=True, exist_ok=True)

# Accept BOTH formats:
#   A) vendor/modules.txt style:  "# module version"
#   B) plain list:                "module@version"
re_vendor = re.compile(r'^#\s+([^\s]+)\s+([^\s]+)\s*$')
re_plain  = re.compile(r'^([^\s@]+)@([^\s@]+)\s*$')

skip_ver = {"latest","upgrade","none"}
mods = []

for line in src.read_text(encoding="utf-8").splitlines():
    t = line.strip()
    if not t or t.startswith('//') or t.startswith(';'):
        continue

    m = re_plain.match(t)
    if m:
        mod, ver = m.group(1), m.group(2)
    else:
        m = re_vendor.match(t)
        if m:
            mod, ver = m.group(1), m.group(2)
        else:
            continue

    if '=>' in t:      # skip replacements
        continue
    if ver in skip_ver:
        continue
    mods.append(f"{mod}@{ver}")

# De-dup, keep order
seen, out = set(), []
for mv in mods:
    if mv not in seen:
        seen.add(mv); out.append(mv)

dst.write_text("\n".join(out)+("\n" if out else ""), encoding="utf-8")
print(f"[extract] wrote {len(out)} to {dst}")
PY
  chmod +x "$1"
}

emit_python_stage_and_check() {
  cat >"$1"<<'PY'
#!/usr/bin/env python3
import json, os, re, shutil, subprocess, sys, time
from pathlib import Path
from typing import Optional, Tuple, List

# Args:
#   1: modlist path
#   2: dest_ath (Athens disk layout)
#   3: dest_pkgs (human domain tree)
#   4: report path (compat report)
modlist   = Path(sys.argv[1])
dest_ath  = Path(sys.argv[2]); dest_ath.mkdir(parents=True, exist_ok=True)
dest_pkgs = Path(sys.argv[3]); dest_pkgs.mkdir(parents=True, exist_ok=True)
report    = Path(sys.argv[4])

OFFLINE_GO     = os.environ.get("OFFLINE_GO","").strip()
STRICT         = os.environ.get("STRICT_MODE","0") == "1"
DL_RETRIES     = int(os.environ.get("DOWNLOAD_RETRIES","3"))
DL_TIMEOUT     = int(os.environ.get("DOWNLOAD_TIMEOUT","15"))

default_fail_log = dest_ath.parent / "download_failures.txt"
FAIL_LOG = Path(os.environ.get("FAIL_LOG", str(default_fail_log)))
if FAIL_LOG.exists() and FAIL_LOG.is_dir():
    shutil.rmtree(FAIL_LOG)

def go_env(key: str) -> str:
    return subprocess.check_output(["go","env",key], text=True).strip()

def run(cmd: List[str], timeout: int) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, text=True, timeout=timeout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

def run_download_json(mv: str) -> Tuple[Optional[dict], Optional[str]]:
    """Try -json (with -x fallback). Return (entry|None, error|None)."""
    last_err = None
    for attempt in range(1, DL_RETRIES+1):
        p = run(["go","mod","download","-json", mv], DL_TIMEOUT)
        if p.returncode == 0:
            out = p.stdout.strip()
            try:
                return json.loads(out), None
            except json.JSONDecodeError:
                for line in out.splitlines():
                    line=line.strip()
                    if not line: continue
                    try: return json.loads(line), None
                    except json.JSONDecodeError: pass
                last_err = f"JSON parse failed\nOUT:\n{out}\nSTDERR:\n{p.stderr}"
        else:
            p2 = run(["go","mod","download","-x","-json", mv], DL_TIMEOUT)
            if p2.returncode == 0:
                out = p2.stdout.strip()
                try:
                    return json.loads(out), None
                except Exception as e:
                    last_err = f"-x JSON parse failed: {e}\nOUT:\n{out}\nSTDERR:\n{p2.stderr}"
            else:
                last_err = f"RC={p.returncode} (plain), RC2={p2.returncode} (-x)\nSTDERR(plain):\n{p.stderr}\n\nSTDERR(-x):\n{p2.stderr}"
        time.sleep(min(2*attempt, 5))
    return None, last_err

def update_list_file(vdir_path: Path, ver: str):
    lst = vdir_path / "list"
    existing = set()
    try:
        existing = {ln.strip() for ln in lst.read_text(encoding="utf-8").splitlines() if ln.strip()}
    except FileNotFoundError:
        pass
    if ver not in existing:
        tmp = lst.with_suffix(".tmp")
        with tmp.open("w", encoding="utf-8") as f:
            for v in sorted(existing | {ver}):
                f.write(v + "\n")
        os.replace(tmp, lst)

def search_cache_for(mpath: str, ver: str, gomodcache: Path) -> Optional[dict]:
    """If JSON path fails, look for files in $GOMODCACHE/cache/download/**/@v/."""
    dlroot = gomodcache / "cache" / "download"
    if not dlroot.exists(): return None
    for root, dirs, files in os.walk(dlroot):
        if "@v" not in root: continue
        if not root.endswith("/@v"): continue
        vdir = Path(root)
        info = vdir / f"{ver}.info"
        mod  = vdir / f"{ver}.mod"
        zipf = vdir / f"{ver}.zip"
        if info.exists() and mod.exists() and zipf.exists():
            return {"Path": mpath, "Version": ver, "Info": str(info), "GoMod": str(mod), "Zip": str(zipf)}
    return None

def escaped_module_from_zip(zip_path: Path, gomodcache: Path) -> Path:
    z = zip_path.resolve()
    dl_root = gomodcache / "cache" / "download"
    try:
        vdir = z.parent; moddir = vdir.parent
        return moddir.relative_to(dl_root)
    except Exception:
        parts = z.parts
        if "@v" in parts and "download" in parts:
            i_dl = parts.index("download"); i_v = parts.index("@v")
            return Path(*parts[i_dl+1:i_v])
        raise

def already_all(vdir: Path, ver: str) -> bool:
    return all((vdir / f"{ver}.{ext}").exists() for ext in ("info","mod","zip"))

def parse_go_directive_from_gomod(gomod_path: Path) -> Optional[str]:
    pat = re.compile(r'^\s*go\s+(\d+\.\d+)\s*$')
    try:
        for line in gomod_path.read_text(encoding="utf-8").splitlines():
            m = pat.match(line)
            if m: return m.group(1)
    except Exception:
        return None
    return None

def cmp_go(a: str, b: str) -> int:
    def parse(v: str):
        p=v.split("."); return (int(p[0]), int(p[1]) if len(p)>1 else 0)
    A,B=parse(a),parse(b); return (A>B)-(A<B)

GOMODCACHE = Path(os.environ.get("GOMODCACHE") or go_env("GOMODCACHE"))

staged = skipped = 0
compat_rows = []
incompat_count = 0
checked_count = 0
failures = []
total_mods = 0

with modlist.open("r", encoding="utf-8") as f:
    for raw in f:
        mv = raw.strip()
        if not mv or mv.startswith("#"): continue
        total_mods += 1

        # split module and version for cache fallback
        mpath, ver = (mv.split("@",1)+[""])[:2] if "@" in mv else (mv, "")

        entry, err = run_download_json(mv)
        if entry is None:
            # plain download; if rc==0, trust cache
            p = run(["go","mod","download", mv], DL_TIMEOUT)
            if p.returncode == 0:
                entry = search_cache_for(mpath, ver, GOMODCACHE)
                if entry is None:
                    failures.append(f"{mv}\tCACHE_SCAN_FAILED\nafter plain download=0 but files not found in cache")
                    continue
            else:
                failures.append(f"{mv}\tDOWNLOAD_FAILED\n{err or ''}\nPLAIN_RC={p.returncode}\nPLAIN_STDERR:\n{p.stderr}")
                continue

        path = entry.get("Path"); ver = entry.get("Version")
        info = entry.get("Info"); gomd = entry.get("GoMod"); zipf = entry.get("Zip")
        if not (path and ver and info and gomd and zipf):
            failures.append(f"{mv}\tINCOMPLETE_JSON\t{entry}")
            continue

        # ---- Athens disk layout ----
        escaped = escaped_module_from_zip(Path(zipf), GOMODCACHE)
        vdir_path = dest_ath / escaped / "@v"; vdir_path.mkdir(parents=True, exist_ok=True)
        if already_all(vdir_path, ver):
            skipped += 1
        else:
            shutil.copy2(info, vdir_path / f"{ver}.info")
            shutil.copy2(gomd, vdir_path / f"{ver}.mod")
            shutil.copy2(zipf, vdir_path / f"{ver}.zip")
            update_list_file(vdir_path, ver)
            print(f"[stage] {escaped}@{ver}")
            staged += 1

        # ---- Human domain tree ----
        parts = path.split('/')
        vdir_pkg = dest_pkgs / parts[0] / "/".join(parts[1:]) / "@v"
        vdir_pkg.mkdir(parents=True, exist_ok=True)
        for ext, src in (("info", info), ("mod", gomd), ("zip", zipf)):
            dst = vdir_pkg / f"{ver}.{ext}"
            if not dst.exists(): shutil.copy2(src, dst)

        # ---- Compatibility check ----
        if OFFLINE_GO:
            go_req = parse_go_directive_from_gomod(Path(gomd))
            if go_req:
                checked_count += 1
                rel="ok"; note=""
                if cmp_go(go_req, OFFLINE_GO) > 0:
                    incompat_count += 1; rel="INCOMPATIBLE"; note=f"requires go {go_req} > offline {OFFLINE_GO}"
                compat_rows.append(f"{rel}\t{path}\t{ver}\tgo {go_req}\t{note}")
            else:
                compat_rows.append(f"unknown\t{path}\t{ver}\tgo ?\t(no go directive found)")

# Reports
summary_path = dest_ath.parent / "summary.txt"
failed_count = len(failures)

if OFFLINE_GO:
    report.parent.mkdir(parents=True, exist_ok=True)
    with report.open("w", encoding="utf-8") as f:
        f.write("# Module Go version compatibility report\n")
        f.write(f"# Offline Go: {OFFLINE_GO}\n")
        f.write("# Columns: status\tmodule\tversion\tgo_directive\tnote\n")
        for row in compat_rows: f.write(row + "\n")
        f.write(f"\n# checked={checked_count}, incompatible={incompat_count}\n")
    print(f"[compat] wrote {report} (checked={checked_count}, incompatible={incompat_count})")

if failures:
    with FAIL_LOG.open("w", encoding="utf-8") as f:
        f.write("# Modules that failed to download or parse\n")
        for row in failures: f.write(row + "\n")
else:
    if FAIL_LOG.exists(): FAIL_LOG.unlink(missing_ok=True)

# Write + print summary
with summary_path.open("w", encoding="utf-8") as f:
    f.write(f"total={total_mods}\n")
    f.write(f"staged={staged}\n")
    f.write(f"skipped={skipped}\n")
    f.write(f"failed={failed_count}\n")

print(f"[summary] total={total_mods}, staged={staged}, skipped={skipped}, failed={failed_count}")

if STRICT and OFFLINE_GO and incompat_count > 0:
    print("[compat] STRICT mode: incompatibilities found.", file=sys.stderr)
    sys.exit(2)

print(f"[stage] done. staged={staged}, skipped_existing={skipped}")
PY
  chmod +x "$1"
}
# ---------------- END Python helpers ----------------

# ---------------- ONLINE MODE ----------------
online_pack() {
  local MODULES="" OUT="" GOMODCACHE_VAL="" OFFLINE_GO="" STRICT="0"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --modules) MODULES="$2"; shift 2;;
      --out) OUT="$2"; shift 2;;
      --gomodcache) GOMODCACHE_VAL="$2"; shift 2;;
      --offline-go) OFFLINE_GO="$2"; shift 2;;
      --strict) STRICT="1"; shift 1;;
      -h|--help) usage; exit 0;;
      *) fail "Unknown arg: $1";;
    esac
  done
  [[ -n "$MODULES" && -n "$OUT" ]] || fail "online-pack requires --modules and --out"
  have python3 || fail "python3 is required"
  have go || fail "go toolchain is required"

  mkdir -p "$OUT"
  local PY_EXTRACT="$OUT/.py_extract.$$"
  local PY_STAGE="$OUT/.py_stage.$$"
  emit_python_extract "$PY_EXTRACT"
  emit_python_stage_and_check "$PY_STAGE"

  local MODLIST="$OUT/modlist.txt"
  python3 "$PY_EXTRACT" "$MODULES" "$MODLIST"

  # Cache isolation
  if [[ -z "${GOMODCACHE_VAL}" ]]; then 
  	mkdir -p "$OUT/.gocache"
  	OUT_ABS="$(cd "$OUT" && pwd -P)"	
  	GOMODCACHE_VAL="$OUT_ABS/.gocache" 
  else
  	mkdir -p "$GOMODCACHE_VAL"
  	GOMODCACHE_VAL="$(cd "$GOMODCACHE_VAL" && pwd -P)"
  fi
  
  mkdir -p "$GOMODCACHE_VAL"

  # Always set sane defaults for online fetching
  export GOPROXY="${GOPROXY:-https://proxy.golang.org,https://goproxy.io,direct}"
  export GOSUMDB="off"
  export DOWNLOAD_RETRIES="${DOWNLOAD_RETRIES:-3}"
  export DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-15}"
  export GIT_TERMINAL_PROMPT=0

  # Script vars
  export GOMODCACHE="${GOMODCACHE_VAL}"
  export OFFLINE_GO
  export STRICT_MODE="$STRICT"

  # Preflight probe
  echo "[preflight] go version: $(go version 2>/dev/null || echo 'unknown')"
  echo "[preflight] GOPROXY=$GOPROXY"
  if command -v curl >/dev/null 2>&1; then
    IFS=',' read -r p1 _ <<<"$GOPROXY"
    if [[ "$p1" == http* ]]; then
      if curl -sSf "$p1/github.com/beorn7/perks/@v/list" >/dev/null; then
        echo "[preflight] proxy $p1 reachable"
      else
        echo "[preflight] WARN: proxy $p1 not reachable (will rely on fallbacks)"
      fi
    fi
  fi

  local ATH_DIR="$OUT/athens-storage"
  local PKG_DIR="$OUT/packages"
  local REPORT="$OUT/go_compat_report.txt"

  # Stage + (optional) compatibility check
  python3 "$PY_STAGE" "$MODLIST" "$ATH_DIR" "$PKG_DIR" "$REPORT" || {
    rc=$?
    if [[ "$rc" -eq 2 ]]; then
      echo "online-pack completed with incompatibilities (STRICT mode). See $REPORT" >&2
      exit 2
    else
      exit "$rc"
    fi
  }

  # Tar artifacts
  tar -C "$OUT" -czf "$OUT/athens-storage.tgz" "athens-storage"
  tar -C "$OUT" -czf "$OUT/packages.tgz"       "packages"

  echo "Artifacts ready:"
  echo "  $OUT/athens-storage.tgz"
  echo "  $OUT/packages.tgz"
  [[ -n "$OFFLINE_GO" ]] && echo "  $REPORT"
  echo "GOMODCACHE used: $GOMODCACHE_VAL"

  rm -f "$PY_EXTRACT" "$PY_STAGE"
}

# ---------------- OFFLINE MODE ----------------
offline_import() {
  local ATHENS_DISK="" FROM_TAR="" PACMOD_TEMPLATE="${PACMOD_CMD_TEMPLATE:-}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --athens-disk) ATHENS_DISK="$2"; shift 2;;
      --from-tar) FROM_TAR="$2"; shift 2;;
      -h|--help) usage; exit 0;;
      *) fail "Unknown arg: $1";;
    esac
  done
  [[ -n "$ATHENS_DISK" && -n "$FROM_TAR" ]] || fail "offline-import requires --athens-disk and --from-tar"
  [[ -d "$ATHENS_DISK" ]] || fail "--athens-disk must be an existing directory (bind-mounted by your Athens container)"

  # Always set sane defaults for offline Athens usage
  export GONOSUMDB="*"
  export GOSUMDB="off"

  have tar || fail "tar is required"
  have rsync || echo "NOTE: rsync not found; will fall back to cp -a"

  local WORK
  WORK="$(mktemp -d)"; trap '[[ -n "${WORK:-}" ]] && rm -rf "$WORK"' EXIT
  tar -C "$WORK" -xzf "$FROM_TAR"

  if [[ -n "$PACMOD_TEMPLATE" ]]; then
    local SRC_PKGS="$WORK/packages"
    [[ -d "$SRC_PKGS" ]] || fail "PACMOD mode expects packages.tgz (missing $SRC_PKGS)."
    have pacmod || fail "PACMOD_CMD_TEMPLATE set but 'pacmod' binary not found in PATH."

    local PAC_OUT="$WORK/pacmod-out"
    mkdir -p "$PAC_OUT"
    local CMD="${PACMOD_TEMPLATE//\{src\}/$SRC_PKGS}"
    CMD="${CMD//\{dst\}/$PAC_OUT}"
    echo "Running pacmod: $CMD"
    bash -lc "$CMD"

    if have rsync; then rsync -av "$PAC_OUT"/ "$ATHENS_DISK"/; else cp -a "$PAC_OUT"/. "$ATHENS_DISK"/; fi
    echo "Appended pacmod output into $ATHENS_DISK"
  else
    local SRC_ATH="$WORK/athens-storage"
    [[ -d "$SRC_ATH" ]] || fail "Non-PACMOD mode expects athens-storage.tgz (missing $SRC_ATH)."
    if have rsync; then rsync -av "$SRC_ATH"/ "$ATHENS_DISK"/; else cp -a "$SRC_ATH"/. "$ATHENS_DISK"/; fi
    echo "Appended Athens storage into $ATHENS_DISK"
  fi
}

# ---------------- Entrypoint ----------------
main() {
  [[ $# -gt 0 ]] || { usage; exit 1; }
  local MODE="$1"; shift
  case "$MODE" in
    online-pack)    online_pack "$@";;
    offline-import) offline_import "$@";;
    -h|--help)      usage;;
    *) fail "Unknown mode: $MODE";;
  esac
}
main "$@"
