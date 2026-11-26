# Building the weekly R package cache on PALMA

Notes from 2026-11-26. Goal: move the build work off the mzhlab VM onto PALMA.
mzhlab only serves the cache (Attic plus its Postgres database).

## Why a full rebuild every week

- Every rix date (`rstats-on-nix/nixpkgs`, branch `<date>`) is upstream nixpkgs
  master plus a few commits. One of them, "daily update", changes the
  CRAN/Bioconductor versions and sometimes bumps R itself (4.6.2 since 11-16;
  upstream nixpkgs is still at 4.6.1).
- R's store hash covers its whole build closure. Upstream staging-next merges
  (every 2–3 weeks) and changes to R's own recipe change it almost every week.
  When R changes, all ~35k R packages get new hashes.
  - Example 11-16 → 11-23: R only switched to `__structuredAttrs` and dropped
    graphviz, which was enough to rebuild everything.
- Public caches hardly help:
  - cache.nixos.org: 0 of 34,439 packages (11-16) and 262 of 33,945 (10-13).
  - rstats-on-nix.cachix.org: about 460 popular packages per date. Since
    `2f80cb4` it is a substituter in `weekly-missing.sh`, which saves about
    3 hours per run.
- Bruno's CI rebuilds its ~460 R packages every week too: ggplot2 4.0.4 has
  different store paths for 11-16 and 11-23. About 93% of his closure is
  system dependencies, which come from cache.nixos.org.
- Ruled out:
  - content-addressed derivations: experimental, and Attic has no support
  - a stable nixpkgs base: R changed in 9 of 13 week transitions there too
  - building R without Java: saved none of the last 10 rebuilds

## Current state on mzhlab

- 8 vCPUs (AMD EPYC VM), `MAX_JOBS=6`, `BUILD_CORES=1`.
- One full run (11-16): 39.5 h in 7 batches of 5,000.
  - Steady state about 1,100 packages per hour.
  - The first batch took 13.2 h because of a single-core stall on gdal and
    arrow-cpp, which the rix cache now removes.
- One date ≈ 1.65 million files and ≈ 200–370 GiB of R packages.

## What was checked on PALMA (2026-11-26)

| Check | Result |
|---|---|
| Node-local `$TMPDIR` (`/tmp/slurm_<user>.<jobid>`) | 377 GB, but **RAM-backed** (`rootfs`, half of the node's 755 GB of RAM). Usable only with a whole node (`--exclusive --mem=0`). |
| `/scratch/tmp/m_hemi01` | GPFS, 5 TB / 1M files quota. Used: 2.6 TB, 586k files. **Too few files left** for a whole date. |
| Unprivileged user namespaces | Work (`unshare -Ur`), so Nix runs without root and without Apptainer. |
| Internet from compute nodes | CRAN, GitHub, cache.nixos.org: HTTP 200 |
| Attic (`osmzhlab.uni-muenster.de:4949`) | **Read access** reachable (HTTP 200). Push needs a token first (see below). |
| Apptainer | Not on the compute node's PATH (module?). Not needed. |
| `/nix` | Doesn't exist; the Nix store goes under `$TMPDIR`. |

### Partitions (snapshot at about 20:00)

| Partition | Nodes | Cores/node | RAM/node | Max runtime | Load at the time |
|---|---|---|---|---|---|
| normal | 213 | 36 | 95 GB+ | 1 day | full (754 jobs waiting) |
| zen4 | 46 | 192 | 740 GB+ | 2 days | 31 jobs waiting, no fully free node |
| zen5 | 3 | 256 | 1.5 TB | 2 days | 1 node idle, 0 waiting |

### Billing / fair share

- zen4 and zen5: no `TRESBillingWeights`, so billing = cores (same rate per core).
  normal also bills memory (`Mem=0.5G`).
- A whole node is billed with all its cores: zen4 192/h, zen5 256/h.
- Priority: `PriorityWeightFairShare=200000`, `Age=15000`, `JobSize=10000`,
  `PriorityDecayHalfLife=7 days`.
- Current: LevelFS 57.6 (≈57× under your share), FairShare (rank) 0.12.
- Estimate with one run per week (~700 core-hours ≈ 2.5M core-seconds), assuming
  Slurm counts usage in billed core-seconds:
  - steady-state usage about 5M core-seconds, against a share of about 12.6M
  - LevelFS drops to about 2.5, still under your share
  - other PALMA jobs would get somewhat lower priority than today

## Runtime estimates (not measured)

| Machine | Estimate | Usage per run |
|---|---|---|
| mzhlab (6 × 1 core) | ~37–40 h | – |
| normal (36 cores) | ~7–10 h | – |
| zen4 (192 cores) | ~3–5 h | ~600–950 core-hours |
| zen5 (256 cores) | ~2–3 h | ~500–770 core-hours |

Above about 100 cores, these limit the run more than the core count:

- the dependency chains (≈45–90 min)
- Attic on mzhlab, which has to take in ~200–370 GiB
- source downloads
- evaluation (≈10 min)

## Plan

1. **Attic token** (create on mzhlab, store on PALMA readable only by you):
   ```
   atticadm make-token --sub palma-builder --validity 1y --push r-packages --pull r-packages
   ```
2. **Nix on PALMA:** a single Nix binary with its store under `$TMPDIR`
   (user namespaces), with substituters cache.nixos.org,
   rstats-on-nix.cachix.org and the Attic cache.
3. **Script changes to `weekly-missing.sh`:**
   - the "missing" check over HTTP (narinfo) instead of Postgres on mzhlab
   - push to Attic with the token
   - write the report at the end through the same route
4. **Slurm job:**
   - `-p zen4,zen5 --exclusive --mem=0 --time=1-00:00:00`, so Slurm takes
     whichever node is free first
   - batches of 5,000 with garbage collection after each upload, keeping the
     RAM disk at about 60–100 GB
   - `MAX_JOBS` about 64–96, `BUILD_CORES` 2–4
5. **Pilot:** about 500 packages from the current date, then a full run.
   Compare the measured runtime with the estimates above.
6. **mzhlab:** turn the weekly build cron off once the PALMA job works. mzhlab
   keeps only Attic and Postgres.
