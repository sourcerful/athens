#!/usr/bin/env bash
set -euo pipefail

# --- directory layout awareness (run from work-offline/athens) ---
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ONLINE_OUT="$ROOT_DIR/work-online/out"
ARCHIVE="${1:-$ONLINE_OUT/athens-storage.tgz}"   # optional arg to override archive path
ATHENS_DISK="$SCRIPT_DIR/athens-storage"         # bind mount target (matches compose)
COMPOSE_FILE="$SCRIPT_DIR/compose.offline.yml"
OFFLINE_TOOL="$SCRIPT_DIR/athens_tool.sh"        # used for offline-import
IMAGE_TAR="$SCRIPT_DIR/gomods_athens.tar"
SERVICE_NAME="athens"                            # compose service
CONTAINER_NAME="${SERVICE_NAME}-athens-1"        # default compose container name

echo "[setup] script_dir=$SCRIPT_DIR"
echo "[setup] archive=$ARCHIVE"

# 0) optional: load docker image saved as tar (offline)
if [[ -f "$IMAGE_TAR" ]]; then
  echo "[1/7] Loading Athens image from tar: $IMAGE_TAR"
  docker load -i "$IMAGE_TAR"
else
  echo "[1/7] No local image tar found ($IMAGE_TAR). Assuming image already present."
fi

# 1) append-import storage from archive
[[ -f "$ARCHIVE" ]] || { echo "ERROR: archive not found: $ARCHIVE" >&2; exit 1; }
mkdir -p "$ATHENS_DISK"
echo "[2/7] Appending modules into $ATHENS_DISK from $ARCHIVE"
"$OFFLINE_TOOL" offline-import --athens-disk "$ATHENS_DISK" --from-tar "$ARCHIVE"

# 2) start Athens
echo "[3/7] Starting Athens via docker compose"
docker compose -f "$COMPOSE_FILE" up -d "$SERVICE_NAME"
sleep 2
docker compose -f "$COMPOSE_FILE" ps

# 3) SANITIZE STORAGE INSIDE CONTAINER (CRLF -> LF) & GENERATE `list`
#    This fixes 'invalid version "...\\r"' and ensures /@v/list works.
echo "[4/7] Sanitizing storage in container and building '@v/list' files"
docker exec -i "$CONTAINER_NAME" sh -s <<'INCON'
set -eu
root=/var/lib/athens

# Strip CRs from any existing list files (if present)
find "$root" -type f -path "*/@v/list" -print0 2>/dev/null | \
while IFS= read -r -d '' f; do
  # write to a tmp then replace to avoid partial writes
  tmp="${f}.tmp"
  tr -d '\r' < "$f" > "$tmp" || true
  mv -f "$tmp" "$f" || true
done

# Build list files from *.info filenames; ensure LF endings
find "$root" -type d -name "@v" -print0 | \
while IFS= read -r -d '' d; do
  # shellcheck disable=SC2012
  infos="$(ls "$d"/v*.info 2>/dev/null || true)"
  [ -z "$infos" ] && continue
  tmp="$d/list.tmp"
  # Extract versions, sort, write cleanly
  for p in $infos; do
    b="$(basename "$p")"
    v="${b%.info}"
    printf "%s\n" "$v" >> "$tmp"
  done
  # unique + LF only
  sort -u "$tmp" | tr -d '\r' > "$d/list"
  rm -f "$tmp"
done

# Quick report: how many lists we wrote
count="$(find "$root" -type f -path "*/@v/list" | wc -l | tr -d ' ')"
echo "[sanitize] wrote/updated $count list files under $root"
INCON

# 4) export env for this shell (use Athens as proxy)
echo "[5/7] Exporting Go env for offline builds (current shell only)"
export GOPROXY="http://localhost:3000,direct"
export GOSUMDB="off"
export GONOSUMDB="*"
echo "GOPROXY=$GOPROXY"
echo "GOSUMDB=$GOSUMDB"
echo "GONOSUMDB=$GONOSUMDB"

# 5) Probe Athens content using the first module from modules.txt (CR-safe)
echo "[6/7] Probing Athens content"
MODLIST="$ROOT_DIR/work-online/modules.txt"
if [[ -f "$MODLIST" ]]; then
  FIRST="$(tr -d '\r' < "$MODLIST" | grep -E -m1 '^[^#[:space:]]' || true)"
else
  FIRST=""
fi
if [[ -n "$FIRST" ]]; then
  if [[ "$FIRST" == \#* ]]; then
    MOD="$(echo "$FIRST" | awk '{print $2}')"
    VER="$(echo "$FIRST" | awk '{print $3}')"
  else
    MOD="${FIRST%@*}"
    VER="${FIRST#*@}"
  fi
else
  MOD="github.com/beorn7/perks"; VER="v1.0.1"
fi
# strip any stray CRs
MOD="$(echo -n "$MOD" | tr -d '\r')"
VER="$(echo -n "$VER" | tr -d '\r')"

echo "  example module: $MOD@$VER"
echo "  versions in Athens:"
curl -fsS "http://localhost:3000/${MOD}/@v/list" | sed -n '1,20p' || echo "  WARN: list probe failed."

# 6) Optional: quick fetch test if Go is installed (non-fatal if missing)
echo "[7/7] Testing go can fetch via Athens (optional)"
if command -v go >/dev/null 2>&1; then
  set +e
  tmp="$(mktemp -d)"
  ( cd "$tmp" && go mod init x >/dev/null 2>&1 && go mod download -x "${MOD}@${VER}" )
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    echo "  WARN: go download test failed (may be due to missing module or no Go installed)."
  fi
else
  echo "  NOTE: 'go' not found on this machine; skipping test download."
fi

echo
echo "[done] Athens is up on http://localhost:3000 and storage is sanitized at: $ATHENS_DISK"
echo "       Build offline by keeping these env vars set in your shell."
