# docker-overlay2-reconcile

Reconciles Docker's `overlay2` storage with the daemon's own metadata and quarantines
objects that **`docker system prune` cannot see**:

| Case | Where the stale metadata lives | Typical cause |
|---|---|---|
| **A. Dead containers** – R/W layers of containers that no longer exist | `image/overlay2/layerdb/mounts/<container-id>` | daemon killed/crashed while removing containers (e.g. `docker run --rm` loops) |
| **B. Dead image layers** – layers referenced by no image and no container | `image/overlay2/layerdb/sha256/<chain-id>` | older image versions whose layers were never released; interrupted pulls |

Symptoms: `overlay2/` holds thousands of directories (often years old) while
`docker system df` reports almost nothing reclaimable; `ls overlay2/*` fails with
*Argument list too long*.

## How it decides what is dead

A container is **dead** only if **all** of the following hold:
- it has an entry in `layerdb/mounts/<id>`,
- it is **not** listed by `docker ps -aq --no-trunc`,
- it has **no** directory under `<root>/containers/<id>`.

An image layer is **dead** only if **two independent checks agree**:
1. **Path check** – its `cache-id` does not appear in `GraphDriver.Data`
   (`LowerDir`/`UpperDir`) of any image or any container.
2. **Chain check** – its chain-id cannot be derived from `RootFS.Layers` of any image
   (`chain_n = sha256("sha256:<chain_{n-1}> sha256:<diff_n>")`), nor from the `parent`
   chain of any live container.

If the two checks disagree about a single layer the script aborts and prints the diff.

Additional safety checks before anything is moved:
- no dead overlay2 directory overlaps a live one,
- nothing dead is currently mounted (also resolves the short `overlay2/l/XXXX` symlinks
  used in `lowerdir=`),
- no live layer has a dead parent,
- in `--apply` the whole analysis is re-run on the cold (stopped) daemon and must be a
  **subset** of the dry-run result – anything new aborts the run.

## Usage

```bash
# 1. dry-run – Docker must be running, nothing is modified
./overlay2-reconcile.sh

# 2. review <script dir>/audit/reconcile-<ts>/SUMMARY.txt and the lists
#    ctr_dead.txt  layer_dead.txt  ov_dead.txt

# 3. apply – Docker must be stopped (short downtime for all containers)
systemctl stop docker.socket docker
./overlay2-reconcile.sh --apply --from ./audit/reconcile-<ts>
systemctl start docker
docker ps -a && docker images -a && docker system df
journalctl -u docker -b --since '-5min' | grep -iE 'layer|error'
```

Options: `--root <path>` (default from `docker info`, fallback `/opt/docker`),
`--out <path>` (default `<script dir>/audit/reconcile-<timestamp>`).

### Why Docker has to be stopped for `--apply`

`layerdb` is loaded into daemon memory at start-up; editing it under a running daemon
leaves RAM and disk out of sync. Stopping also freezes the container list (no race with
whatever produces the stale entries) and guarantees no overlay mount references the
directories being moved.

## Quarantine instead of delete

Nothing is deleted. `--apply` **moves** (same filesystem, instant) to
`<docker-root>/quarantine_<ts>/`:

```
quarantine_<ts>/
├── overlay2/         # moved overlay2 directories
├── layerdb_mounts/   # moved layerdb/mounts/<id> entries
├── layerdb_sha256/   # moved layerdb/sha256/<chain> entries
├── RESTORE.sh        # moves everything back (run with Docker stopped)
└── ctr_dead.txt layer_dead.txt ov_dead.txt
```

Disk space is reclaimed only after you delete the quarantine:

```bash
rm -rf /opt/docker/quarantine_<ts>
find /opt/docker/overlay2/l -xtype l -delete   # optional: dangling short symlinks
```

## Example (real run, Docker 29.8.2)

| | before | after |
|---|---|---|
| `overlay2/` directories | 26 664 | 90 |
| `layerdb/mounts` entries | 13 262 (15 live) | 15 |
| `layerdb/sha256` entries | 140 (60 live) | 60 |

## Requirements

bash ≥ 4 (associative arrays), coreutils, `docker` CLI (dry-run), `systemctl`, root.
Storage driver must be `overlay2`.

## Pitfalls learned

- `set -euo pipefail` + `grep` over `/proc/mounts` returns exit 1 when Docker is stopped
  (no overlay mounts) – wrapped in `{ … || true; }`, otherwise `--apply` exits silently.
- `du -sm` rounds every directory up to 1 MB – with tens of thousands of tiny
  directories that is a huge overestimate; sizes are summed in KB.
- `xargs … | tail -1` only shows the total of the *last* xargs batch.
