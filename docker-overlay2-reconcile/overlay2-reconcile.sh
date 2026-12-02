#!/usr/bin/env bash
# overlay2-reconcile.sh
#
# Purpose:
#   Reconcile Docker overlay2 storage with the daemon's own metadata and quarantine
#   objects that are invisible to `docker system prune`:
#     A) R/W layers of containers that no longer exist   (image/overlay2/layerdb/mounts/<ctr-id>)
#     B) image layers not referenced by any image/container (image/overlay2/layerdb/sha256/<chain-id>)
#
# Steps:
#   1. Resolve Docker root dir (`docker info`, fallback /opt/docker)
#   2. Containers: live IDs = `docker ps -aq --no-trunc` + <root>/containers/*;
#      DEAD ctr = layerdb/mounts/* minus live IDs
#   3. Layers, check 1 (paths): cache-ids referenced in GraphDriver.Data (LowerDir/UpperDir)
#      of every image and every container
#   4. Layers, check 2 (crypto): chain-ids computed from RootFS.Layers of every image
#      (chain_n = sha256("chain_{n-1} diff_n")), plus `parent` chains of live containers
#      and all their ancestors
#   5. DEAD layer = known to layerdb/sha256 AND not in check 1 AND not in check 2.
#      If check 1 and check 2 disagree about a layer -> abort (metadata inconsistency)
#   6. Safety checks: no dead object overlaps a live one, nothing dead is mounted,
#      no live layer has a dead parent
#   7. Dry-run: report. --apply (Docker stopped): move layerdb entries + overlay2 dirs to
#      <root>/quarantine_<ts>/ with RESTORE.sh
#
# Usage:
#   ./overlay2-reconcile.sh                        # dry-run, Docker must be RUNNING
#   ./overlay2-reconcile.sh --apply --from <DIR>   # Docker must be STOPPED; <DIR> = dry-run report dir
#   ./overlay2-reconcile.sh --whois <id|path>      # identify which image(s)/container(s) use an
#                                                  # overlay2 directory (id, path or path/diff/...)
# Options:
#   --root <path>   Docker root dir
#   --out  <path>   report dir (default: <script dir>/audit/reconcile-<timestamp>)
set -euo pipefail

MODE="dry-run"; FROM=""; ROOT=""; OUT=""; WHOIS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) MODE="apply"; shift ;;
    --whois) MODE="whois"; WHOIS="$2"; shift 2 ;;
    --from)  FROM="$2"; shift 2 ;;
    --root)  ROOT="$2"; shift 2 ;;
    --out)   OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,34p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
export LC_ALL=C
log(){ printf '[%s] %s\n' "$(date +%T)" "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
rd(){ [[ -s $1 ]] && tr -d ' \r\n' < "$1" || true; }     # read single-value metadata file
cnt(){ wc -l < "$1"; }

# ---- 1. Docker root ----
if [[ -z $ROOT ]]; then
  ROOT=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true); [[ -n $ROOT ]] || ROOT=/opt/docker
fi
OVERLAY="$ROOT/overlay2"
MOUNTS_DB="$ROOT/image/overlay2/layerdb/mounts"
LAYERS_DB="$ROOT/image/overlay2/layerdb/sha256"
CTR_DIR="$ROOT/containers"
[[ -d $OVERLAY && -d $MOUNTS_DB && -d $LAYERS_DB && -d $CTR_DIR ]] || die "unexpected layout under $ROOT"

TS=$(date +%Y%m%d-%H%M%S)
SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)

# =====================================================================
#  WHOIS – map an overlay2 directory to images / containers
# =====================================================================
if [[ $MODE == whois ]]; then
  docker info >/dev/null 2>&1 || die "Docker is not running – --whois needs the daemon"
  # accept: bare id, /…/overlay2/<id>, /…/overlay2/<id>/diff/…, short symlink l/XXXX
  ID=$WHOIS
  [[ $ID == */l/* ]] && ID=$(readlink -f "$ID")
  ID=${ID#"$OVERLAY"/}; ID=${ID%%/*}
  [[ -d $OVERLAY/$ID ]] || die "$OVERLAY/$ID does not exist"
  echo "overlay2 dir : $ID"
  echo "size         : $(du -sh "$OVERLAY/$ID/diff" 2>/dev/null | cut -f1)"
  echo "mtime        : $(stat -c %y "$OVERLAY/$ID" | cut -c1-19)"
  found=0

  # --- image layer? (cache-id -> chain-id) ---
  CHAIN=$({ grep -lx "$ID" "$LAYERS_DB"/*/cache-id 2>/dev/null || true; } | head -1 | awk -F/ '{print $(NF-1)}')
  if [[ -n $CHAIN ]]; then
    found=1
    echo "type         : image layer"
    echo "chain-id     : sha256:$CHAIN"
    echo "diff-id      : $(rd "$LAYERS_DB/$CHAIN/diff")"
    P=$(rd "$LAYERS_DB/$CHAIN/parent"); echo "parent       : ${P:-(base layer)}"
    echo "layer size   : $(( $(rd "$LAYERS_DB/$CHAIN/size") / 1024 / 1024 )) MB (diff tar)"
    echo
    echo "Images containing this layer (position = layer index from bottom):"
    docker image ls -aq | sort -u | while read -r img; do
      mapfile -t diffs < <(docker image inspect --format '{{range .RootFS.Layers}}{{println .}}{{end}}' "$img")
      chain=""; pos=0
      for d in "${diffs[@]}"; do
        pos=$((pos+1))
        if [[ -z $chain ]]; then chain="$d"; else chain="sha256:$(printf '%s %s' "$chain" "$d" | sha256sum | cut -d' ' -f1)"; fi
        if [[ ${chain#sha256:} == "$CHAIN" ]]; then
          tags=$(docker image inspect --format '{{join .RepoTags ", "}}' "$img"); [[ -n $tags ]] || tags="<none>"
          printf '  %-14s %s  (layer %d/%d)\n' "${img#sha256:}" "$tags" "$pos" "${#diffs[@]}"
          echo "$img" >> "/tmp/.whois_imgs.$$"
        fi
      done
    done
    if [[ -s /tmp/.whois_imgs.$$ ]]; then
      echo
      echo "Containers running those images:"
      docker ps -a --no-trunc --format '{{.ID}} {{.Image}} {{.Names}} {{.Status}}' | while read -r cid cimg cname cstatus; do
        ciid=$(docker inspect --format '{{.Image}}' "$cid")
        if grep -qx "$ciid" "/tmp/.whois_imgs.$$"; then printf '  %-14s %-30s %-25s %s\n' "${cid:0:12}" "$cname" "$cimg" "$cstatus"; fi
      done
    else
      echo "  (none – layer is not part of any current image; candidate for reconcile)"
    fi
    rm -f "/tmp/.whois_imgs.$$"
  fi

  # --- container R/W layer? (mount-id -> container id) ---
  BASE=${ID%-init}
  CID=$({ grep -lx "$BASE" "$MOUNTS_DB"/*/mount-id 2>/dev/null || true; } | head -1 | awk -F/ '{print $(NF-1)}')
  if [[ -n $CID ]]; then
    found=1
    [[ $ID == *-init ]] && echo "type         : container init layer" || echo "type         : container R/W layer"
    echo "container id : $CID"
    if docker inspect "$CID" >/dev/null 2>&1; then
      docker inspect --format '  name   : {{.Name}}
  image  : {{.Config.Image}} ({{.Image}})
  state  : {{.State.Status}}  (started {{.State.StartedAt}})
  created: {{.Created}}' "$CID"
    else
      echo "  (container no longer exists – dead entry, candidate for reconcile)"
    fi
  fi

  # --- referenced as LowerDir by anything right now? ---
  echo
  echo "Direct references in GraphDriver.Data (containers):"
  REFS=$(docker ps -aq | xargs -r -n 100 docker inspect --format '{{.Name}} {{json .GraphDriver.Data}}' 2>/dev/null \
    | { grep -F "$OVERLAY/$ID" || true; } | awk '{print "  " substr($1,2)}')
  echo "${REFS:-  (none)}"

  [[ $found -eq 1 ]] || echo "type         : UNKNOWN – not in layerdb (orphan directory)"
  exit 0
fi

OUT=${OUT:-$SCRIPT_DIR/audit/reconcile-$TS}
mkdir -p "$OUT"
log "mode=$MODE root=$ROOT report=$OUT"

# =====================================================================
#  Collectors (work on disk; docker calls only in dry-run)
# =====================================================================
collect_containers() {
  find "$MOUNTS_DB" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -u > "$OUT/ctr_layerdb.txt"
  find "$CTR_DIR"   -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -u > "$OUT/ctr_dir.txt"
  if [[ $MODE == dry-run ]]; then docker ps -aq --no-trunc | sort -u > "$OUT/ctr_ps.txt"; else : > "$OUT/ctr_ps.txt"; fi
  cat "$OUT/ctr_dir.txt" "$OUT/ctr_ps.txt" | sort -u > "$OUT/ctr_live.txt"
  comm -23 "$OUT/ctr_layerdb.txt" "$OUT/ctr_live.txt" > "$OUT/ctr_dead.txt"
}

# chain-id -> cache-id table for every layer known to layerdb
collect_layerdb() {
  : > "$OUT/layer_table.txt"          # "<chain> <cache-id> <parent-chain-or-> <size>"
  for d in "$LAYERS_DB"/*/; do
    c=$(basename "$d"); cid=$(rd "$d/cache-id"); p=$(rd "$d/parent"); s=$(rd "$d/size")
    p=${p#sha256:}
    printf '%s %s %s %s\n' "$c" "${cid:-?}" "${p:--}" "${s:-0}" >> "$OUT/layer_table.txt"
  done
  sort -o "$OUT/layer_table.txt" "$OUT/layer_table.txt"
  awk '{print $1}' "$OUT/layer_table.txt" > "$OUT/layer_chains_all.txt"
}

# check 1: cache-ids referenced by GraphDriver.Data of images + containers (dry-run only)
collect_used_cacheids() {
  { docker image ls -aq | sort -u | xargs -r -n 100 docker image inspect --format '{{json .GraphDriver.Data}}'
    docker ps -aq | xargs -r -n 100 docker inspect --format '{{json .GraphDriver.Data}}'
  } 2>"$OUT/err_inspect.txt" | grep -oE "${OVERLAY}/[A-Za-z0-9_-]+" | sed "s#^${OVERLAY}/##" | sed 's/-init$//' \
    | sort -u > "$OUT/used_cacheids.txt"
}

# check 2: chain-ids computed from RootFS.Layers of every image + parents of live containers
# (chain_0 = diff_0 ; chain_n = sha256("sha256:<chain_{n-1}> sha256:<diff_n>"))
collect_used_chains() {
  : > "$OUT/used_chains.txt"
  if [[ $MODE == dry-run ]]; then
    docker image ls -aq | sort -u | xargs -r -n 100 docker image inspect --format '{{join .RootFS.Layers " "}}' \
      2>>"$OUT/err_inspect.txt" | while read -r -a diffs; do
        chain=""
        for d in "${diffs[@]}"; do
          if [[ -z $chain ]]; then chain="$d"; else chain="sha256:$(printf '%s %s' "$chain" "$d" | sha256sum | cut -d' ' -f1)"; fi
          echo "${chain#sha256:}" >> "$OUT/used_chains.txt"
        done
      done
  fi
  # parents of live containers + all ancestors (walk layer_table)
  declare -A PARENT; while read -r c _ p _; do [[ $p == - ]] && p=""; PARENT[$c]=$p; done < "$OUT/layer_table.txt"
  while read -r id; do
    p=$(rd "$MOUNTS_DB/$id/parent"); p=${p#sha256:}
    while [[ -n $p ]]; do echo "$p" >> "$OUT/used_chains.txt"; p=${PARENT[$p]:-}; done
  done < "$OUT/ctr_live.txt"
  sort -u -o "$OUT/used_chains.txt" "$OUT/used_chains.txt"
}

# DEAD layers = in layerdb, not in used_cacheids (by cache-id), not in used_chains (by chain)
compute_dead_layers() {
  awk 'NR==FNR{u[$1];next} ($2 in u){print $1}' "$OUT/used_cacheids.txt" "$OUT/layer_table.txt" | sort -u > "$OUT/live_by_cacheid.txt"
  comm -12 "$OUT/layer_chains_all.txt" "$OUT/used_chains.txt" > "$OUT/live_by_chain.txt"
  # the two checks must agree (chain-check may include extra ancestors; cacheid-check includes LowerDir, so should too)
  comm -3 "$OUT/live_by_cacheid.txt" "$OUT/live_by_chain.txt" > "$OUT/check_disagreement.txt"
  cat "$OUT/live_by_cacheid.txt" "$OUT/live_by_chain.txt" | sort -u > "$OUT/layer_live.txt"
  comm -23 "$OUT/layer_chains_all.txt" "$OUT/layer_live.txt" > "$OUT/layer_dead.txt"
}

# map ids -> overlay2 dir names
ctr_overlay_dirs(){ # $1 id list -> stdout
  while read -r id; do m=$(rd "$MOUNTS_DB/$id/mount-id"); [[ -n $m ]] || continue
    [[ -d $OVERLAY/$m ]] && echo "$m"; [[ -d $OVERLAY/$m-init ]] && echo "$m-init"; done < "$1" | sort -u; }
layer_overlay_dirs(){ # $1 chain list -> stdout
  awk 'NR==FNR{d[$1];next} ($1 in d){print $2}' "$1" "$OUT/layer_table.txt" | sort -u; }

run_checks() {
  [[ -s $OUT/err_inspect.txt ]] && die "docker inspect reported errors – see $OUT/err_inspect.txt"
  [[ -s $OUT/check_disagreement.txt ]] && die "path-check and chain-check disagree on $(cnt "$OUT/check_disagreement.txt") layers – see $OUT/check_disagreement.txt"
  ctr_overlay_dirs   "$OUT/ctr_dead.txt"   > "$OUT/ov_dead_ctr.txt"
  ctr_overlay_dirs   "$OUT/ctr_live.txt"   > "$OUT/ov_live_ctr.txt"
  layer_overlay_dirs "$OUT/layer_dead.txt" > "$OUT/ov_dead_layer.txt"
  layer_overlay_dirs "$OUT/layer_live.txt" > "$OUT/ov_live_layer.txt"
  cat "$OUT/ov_dead_ctr.txt" "$OUT/ov_dead_layer.txt" | sort -u > "$OUT/ov_dead.txt"
  cat "$OUT/ov_live_ctr.txt" "$OUT/ov_live_layer.txt" "$OUT/used_cacheids.txt" | sort -u > "$OUT/ov_live.txt"
  comm -12 "$OUT/ov_dead.txt" "$OUT/ov_live.txt" > "$OUT/conflict_overlap.txt"
  [[ -s $OUT/conflict_overlap.txt ]] && die "dead/live overlay2 overlap – see $OUT/conflict_overlap.txt"
  # nothing dead may be mounted or appear in any mount option
  # (grep returns 1 when Docker is stopped and nothing is mounted -> must not trip set -e/pipefail)
  { grep -oE "${OVERLAY}/[A-Za-z0-9_-]+" /proc/mounts || true; } | sed "s#^${OVERLAY}/##" | sort -u > "$OUT/mounted.txt"
  # /proc/mounts shows short symlink names (l/XXXX) for lowerdir; resolve them
  { grep -oE "${OVERLAY}/l/[A-Za-z0-9]+" /proc/mounts || true; } | sort -u | while read -r l; do readlink -f "$l" 2>/dev/null || true; done \
    | sed "s#^${OVERLAY}/##; s#/diff\$##" | sort -u >> "$OUT/mounted.txt"; sort -u -o "$OUT/mounted.txt" "$OUT/mounted.txt"
  comm -12 "$OUT/ov_dead.txt" "$OUT/mounted.txt" > "$OUT/conflict_mounted.txt"
  [[ -s $OUT/conflict_mounted.txt ]] && die "dead overlay2 dirs are mounted – see $OUT/conflict_mounted.txt"
  # no live layer may have a dead parent
  awk 'NR==FNR{d[$1];next} ($3 in d){print $1" parent "$3}' "$OUT/layer_dead.txt" \
    <(grep -Fwf "$OUT/layer_live.txt" "$OUT/layer_table.txt" || true) > "$OUT/conflict_parent.txt"
  [[ -s $OUT/conflict_parent.txt ]] && die "live layer has dead parent – see $OUT/conflict_parent.txt"
  # dead ctr must have no containers/ dir
  comm -12 "$OUT/ctr_dead.txt" "$OUT/ctr_dir.txt" > "$OUT/conflict_ctrdir.txt"
  [[ -s $OUT/conflict_ctrdir.txt ]] && die "dead container has containers/ dir – see $OUT/conflict_ctrdir.txt"
  log "safety checks passed"
}

size_mb(){ sed "s#^#$OVERLAY/#" "$1" | xargs -r -d '\n' du -sk 2>/dev/null | awk '{s+=$1} END{printf "%d", s/1024}'; }

# =====================================================================
#  DRY-RUN
# =====================================================================
if [[ $MODE == dry-run ]]; then
  docker info >/dev/null 2>&1 || die "Docker is not running – dry-run needs the daemon"
  log "2/7 containers";         collect_containers
  log "3/7 layerdb + check 1";  collect_layerdb; collect_used_cacheids
  log "4/7 check 2 (chains)";   collect_used_chains
  log "5/7 dead layers";        compute_dead_layers
  log "6/7 safety checks";      run_checks
  log "7/7 sizes"
  {
    echo "=============== overlay2 reconcile report $TS ==============="
    echo "Docker $(docker version --format '{{.Server.Version}}')  root=$ROOT"
    echo "--- containers ---"
    printf '%-44s %7d\n' "layerdb/mounts entries:"     "$(cnt "$OUT/ctr_layerdb.txt")"
    printf '%-44s %7d\n' "live (docker ps / containers/):" "$(cnt "$OUT/ctr_live.txt")"
    printf '%-44s %7d  (%s MB)\n' "DEAD containers:" "$(cnt "$OUT/ctr_dead.txt")" "$(size_mb "$OUT/ov_dead_ctr.txt")"
    echo "--- image layers ---"
    printf '%-44s %7d\n' "layerdb/sha256 entries:"     "$(cnt "$OUT/layer_chains_all.txt")"
    printf '%-44s %7d\n' "live by path check (cache-id):" "$(cnt "$OUT/live_by_cacheid.txt")"
    printf '%-44s %7d\n' "live by chain check (RootFS):" "$(cnt "$OUT/live_by_chain.txt")"
    printf '%-44s %7d  (%s MB)\n' "DEAD layers:" "$(cnt "$OUT/layer_dead.txt")" "$(size_mb "$OUT/ov_dead_layer.txt")"
    echo "--- overlay2 ---"
    printf '%-44s %7d\n' "dirs on disk:"  "$(find "$OVERLAY" -mindepth 1 -maxdepth 1 -type d ! -name l | wc -l)"
    printf '%-44s %7d\n' "dirs to quarantine:" "$(cnt "$OUT/ov_dead.txt")"
    printf '%-44s %7s MB\n' "total reclaimable:" "$(size_mb "$OUT/ov_dead.txt")"
    echo
    echo "Lists: $OUT/{ctr_dead,layer_dead,ov_dead}.txt"
    echo "Next (after review): systemctl stop docker.socket docker && $0 --apply --from $OUT"
  } | tee "$OUT/SUMMARY.txt"
  exit 0
fi

# =====================================================================
#  APPLY
# =====================================================================
for f in ctr_dead layer_dead ctr_live used_cacheids used_chains; do
  [[ -f $FROM/$f.txt ]] || die "--apply needs --from <dry-run dir> (missing $f.txt)"; done
systemctl is-active --quiet docker        && die "Docker is running – systemctl stop docker.socket docker"
systemctl is-active --quiet docker.socket && die "docker.socket is active – stop it"
pgrep -x dockerd >/dev/null               && die "dockerd still running"
grep -q " $OVERLAY/" /proc/mounts         && die "overlay mounts still present under $OVERLAY"

log "re-collecting on cold state"
collect_containers; cat "$FROM/ctr_live.txt" "$OUT/ctr_live.txt" | sort -u > "$OUT/ctr_live.tmp"; mv "$OUT/ctr_live.tmp" "$OUT/ctr_live.txt"
comm -23 "$OUT/ctr_layerdb.txt" "$OUT/ctr_live.txt" > "$OUT/ctr_dead.txt"
collect_layerdb
cp "$FROM/used_cacheids.txt" "$OUT/used_cacheids.txt"          # from running daemon (dry-run)
collect_used_chains; cat "$FROM/used_chains.txt" "$OUT/used_chains.txt" | sort -u > "$OUT/used_chains.tmp"; mv "$OUT/used_chains.tmp" "$OUT/used_chains.txt"
compute_dead_layers
: > "$OUT/err_inspect.txt"
# nothing may be dead now that was not dead in dry-run
comm -23 "$OUT/ctr_dead.txt"   "$FROM/ctr_dead.txt"   > "$OUT/unexpected_ctr.txt"
comm -23 "$OUT/layer_dead.txt" "$FROM/layer_dead.txt" > "$OUT/unexpected_layer.txt"
[[ -s $OUT/unexpected_ctr.txt || -s $OUT/unexpected_layer.txt ]] && die "new dead objects not seen in dry-run – re-run dry-run ($OUT/unexpected_*.txt)"
run_checks

N_C=$(cnt "$OUT/ctr_dead.txt"); N_L=$(cnt "$OUT/layer_dead.txt"); N_O=$(cnt "$OUT/ov_dead.txt")
[[ $((N_C+N_L)) -gt 0 ]] || { log "nothing to do"; exit 0; }

Q="$ROOT/quarantine_$TS"; mkdir -p "$Q/overlay2" "$Q/layerdb_mounts" "$Q/layerdb_sha256"
log "moving: $N_O overlay2 dirs, $N_C layerdb/mounts, $N_L layerdb/sha256 -> $Q"
sed "s#^#$OVERLAY/#"   "$OUT/ov_dead.txt"    | xargs -r -d '\n' -n 500 mv -t "$Q/overlay2/"
sed "s#^#$MOUNTS_DB/#" "$OUT/ctr_dead.txt"   | xargs -r -d '\n' -n 500 mv -t "$Q/layerdb_mounts/"
sed "s#^#$LAYERS_DB/#" "$OUT/layer_dead.txt" | xargs -r -d '\n' -n 500 mv -t "$Q/layerdb_sha256/"

cat > "$Q/RESTORE.sh" <<EOF
#!/usr/bin/env bash
set -e
systemctl is-active --quiet docker && { echo "stop Docker first"; exit 1; }
find '$Q/overlay2'       -mindepth 1 -maxdepth 1 -print0 | xargs -0 -r -n 500 mv -t '$OVERLAY/'
find '$Q/layerdb_mounts' -mindepth 1 -maxdepth 1 -print0 | xargs -0 -r -n 500 mv -t '$MOUNTS_DB/'
find '$Q/layerdb_sha256' -mindepth 1 -maxdepth 1 -print0 | xargs -0 -r -n 500 mv -t '$LAYERS_DB/'
echo "restored – now: systemctl start docker"
EOF
chmod +x "$Q/RESTORE.sh"; cp "$OUT"/{ctr_dead,layer_dead,ov_dead}.txt "$Q/"

log "done: $(du -sm "$Q" | awk '{print $1}') MB in quarantine"
echo "Now:       systemctl start docker && docker ps -a && docker images -a"
echo "Rollback:  systemctl stop docker && $Q/RESTORE.sh && systemctl start docker"
echo "Later:     rm -rf '$Q'   ;   find '$OVERLAY/l' -xtype l -delete"
