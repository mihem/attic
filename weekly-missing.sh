#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

CACHE="${CACHE:-r-packages}"
CACHE_URL="${CACHE_URL:-https://osmzhlab.uni-muenster.de:4949/r-packages}"
# rstats-on-nix publishes prebuilt R and popular R packages for each rix date here.
# NIX_CONF_DIR below replaces /etc/nix/nix.conf, so it must be listed explicitly.
RIX_CACHE_URL="${RIX_CACHE_URL:-https://rstats-on-nix.cachix.org}"
RIX_CACHE_KEY="${RIX_CACHE_KEY:-rstats-on-nix.cachix.org-1:vdiiVgocg6WeJrODIqdprZRUrhi1JzhBnXv7aWI6+F0=}"
ATTIC_DATABASE="${ATTIC_DATABASE:-${ATTIC_DB:-postgresql:///attic?host=/var/run/postgresql}}"
NIX="${NIX:-/nix/var/nix/profiles/default/bin/nix}"
NIX_STORE="${NIX_STORE:-/nix/var/nix/profiles/default/bin/nix-store}"
R_NIXPKGS_DATE="${R_NIXPKGS_DATE:-}"
BP_CELLS_REV="${BP_CELLS_REV:-}"
BP_CELLS_SHA256="${BP_CELLS_SHA256:-}"
SC_MISC_REV="${SC_MISC_REV:-}"
SC_MISC_SHA256="${SC_MISC_SHA256:-}"
PERM_FDP_REV="${PERM_FDP_REV:-}"
PERM_FDP_SHA256="${PERM_FDP_SHA256:-}"
MAX_JOBS="${MAX_JOBS:-6}"
BUILD_CORES="${BUILD_CORES:-1}"
BATCH_SIZE="${BATCH_SIZE:-5000}"
MAX_BATCHES="${MAX_BATCHES:-0}"
MIN_FREE_GB="${MIN_FREE_GB:-300}"
RUN_GC="${RUN_GC:-auto}"
DRY_RUN="${DRY_RUN:-0}"
NO_PROGRESS_LIMIT="${NO_PROGRESS_LIMIT:-3}"

LOGDIR="$DIR/logs"
LOG="$LOGDIR/weekly-missing-$(date +%Y-%m-%d_%H%M%S).log"
BLACKLIST="$DIR/blacklist.txt"
BLACKLIST_DATE_FILE="$DIR/.blacklist-date"
TMPDIR="$(mktemp -d "$DIR/.weekly-missing.XXXXXX")"
NIX_CONF_DIR="$TMPDIR/nix-conf"
OUTPATHS_JSON="$TMPDIR/outpaths.json"
MISSING_NAMES="$TMPDIR/missing-packages.txt"
BATCH_NAMES="$TMPDIR/batch-packages.txt"
MISSING_NIX="$TMPDIR/missing-packages.nix"
RESULTS_JSON="$TMPDIR/results.json"
BUILT_PATHS="$TMPDIR/built-paths.txt"
PREV_MISSING_NAMES="$TMPDIR/previous-missing-packages.txt"

mkdir -p "$LOGDIR" "$NIX_CONF_DIR"
cat >"$NIX_CONF_DIR/nix.conf" <<NIXCONF
experimental-features = nix-command flakes
extra-substituters = $CACHE_URL $RIX_CACHE_URL
extra-trusted-public-keys = r-packages:Op7Q3XME8az4XNcP1clupGw4ZbuaguBw+sUziweqpTY= $RIX_CACHE_KEY
narinfo-cache-negative-ttl = 0
NIXCONF
export NIX_CONF_DIR

exec > >(tee -a "$LOG") 2>&1

cleanup() {
	rm -rf "$TMPDIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

free_gb() {
	df -BG / | awk 'NR == 2 { sub(/G/, "", $4); print $4 }'
}

line_count() {
	python3 - "$1" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
print(sum(1 for line in path.read_text().splitlines() if line.strip()))
PY
}

resolve_weekly_inputs() {
	echo "[$(date)] Resolving weekly input pins..."
	resolved_inputs="$(python3 "$DIR/resolve-weekly-inputs.py" \
		--nix "$NIX" \
		--r-nixpkgs-date "$R_NIXPKGS_DATE" \
		--bp-cells-rev "$BP_CELLS_REV" \
		--bp-cells-sha256 "$BP_CELLS_SHA256" \
		--sc-misc-rev "$SC_MISC_REV" \
		--sc-misc-sha256 "$SC_MISC_SHA256" \
		--perm-fdp-rev "$PERM_FDP_REV" \
		--perm-fdp-sha256 "$PERM_FDP_SHA256")"
	eval "$resolved_inputs"
	export R_NIXPKGS_DATE BP_CELLS_REV BP_CELLS_SHA256 SC_MISC_REV SC_MISC_SHA256 PERM_FDP_REV PERM_FDP_SHA256
}

prepare_blacklist() {
	if [ ! -f "$BLACKLIST_DATE_FILE" ]; then
		printf '%s\n' "$R_NIXPKGS_DATE" >"$BLACKLIST_DATE_FILE"
		echo "[$(date)] Associated existing blacklist with $R_NIXPKGS_DATE."
		return
	fi

	IFS= read -r blacklist_date <"$BLACKLIST_DATE_FILE" || blacklist_date=""
	if [ "$blacklist_date" = "$R_NIXPKGS_DATE" ]; then
		echo "[$(date)] Reusing blacklist for $R_NIXPKGS_DATE."
		return
	fi

	: >"$BLACKLIST"
	printf '%s\n' "$R_NIXPKGS_DATE" >"$BLACKLIST_DATE_FILE"
	echo "[$(date)] Cleared blacklist from $blacklist_date for new date $R_NIXPKGS_DATE."
}

select_batch() {
	python3 - "$MISSING_NAMES" "$BATCH_NAMES" "$BATCH_SIZE" <<'PY'
import sys
from pathlib import Path
src, dst, size = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3])
names = [line for line in src.read_text().splitlines() if line]
if size > 0:
    names = names[:size]
Path(dst).write_text("\n".join(names) + ("\n" if names else ""))
print(len(names))
PY
}

write_batch_nix() {
	cat >"$MISSING_NIX" <<NIX
let
  base = import $DIR/packages.nix;
  names = builtins.filter (name: name != "") (
    builtins.filter builtins.isString (builtins.split "\\n" (builtins.readFile $BATCH_NAMES))
  );
  missingPackages = builtins.listToAttrs (map (name: {
    inherit name;
    value = base.rPackagesSet.\${name};
  }) names);
in
  base // { inherit missingPackages; }
NIX
}

check_missing() {
	echo "[$(date)] Evaluating rPackagesSet output paths..."
	R_NIXPKGS_DATE="$R_NIXPKGS_DATE" "$NIX" eval --impure --json --expr \
		'let x = import ./packages.nix; in builtins.mapAttrs (name: value: value.outPath) x.rPackagesSet' \
		>"$OUTPATHS_JSON"

	echo "[$(date)] Checking Attic database..."
	python3 "$DIR/weekly-database.py" "$OUTPATHS_JSON" "$MISSING_NAMES" "$ATTIC_DATABASE" "$CACHE"
}

maybe_gc() {
	free="$(free_gb)"
	if [ "$RUN_GC" = "1" ]; then
		echo "[$(date)] Running nix-store --gc; RUN_GC=1 and / has ${free} GiB free."
		"$NIX_STORE" --gc || true
	elif [ "$RUN_GC" = "auto" ] && [ "$free" -lt "$MIN_FREE_GB" ]; then
		echo "[$(date)] Running nix-store --gc; / has ${free} GiB free, below MIN_FREE_GB=$MIN_FREE_GB."
		"$NIX_STORE" --gc || true
	else
		echo "[$(date)] Skipping nix-store --gc; / has ${free} GiB free."
	fi
}

build_batch() {
	batch_count="$1"
	write_batch_nix
	rm -f "$RESULTS_JSON" "$BUILT_PATHS"

	echo "[$(date)] Building $batch_count packages..."
	set +e
	R_NIXPKGS_DATE="$R_NIXPKGS_DATE" "$NIX" run .#nix-fast-build -- \
		--file "$MISSING_NIX" \
		-A missingPackages \
		--max-jobs "$MAX_JOBS" \
		--option cores "$BUILD_CORES" \
		--result-file "$RESULTS_JSON" \
		--no-link \
		--attic-cache "$CACHE" \
		--attic-ignore-upstream-cache-filter \
		--no-nom 2>&1 \
		| tr '\000' '\n' \
		| grep --line-buffered -E '^(  building |INFO:nix_fast_build|WARNING:nix_fast_build|ERROR:nix_fast_build|error:|       )'
	status="${PIPESTATUS[0]}"
	set -e

	if [ "$status" -ne 0 ]; then
		echo "[$(date)] nix-fast-build exited with status $status; summarizing anyway."
	fi

	python3 "$DIR/update-blacklist.py" "$RESULTS_JSON" "$BLACKLIST" "$BUILT_PATHS"
	python3 "$DIR/summarize-results.py" "$RESULTS_JSON"
}

resolve_weekly_inputs
prepare_blacklist

echo "[$(date)] Weekly missing-package run"
echo "R_NIXPKGS_DATE=$R_NIXPKGS_DATE BP_CELLS_REV=$BP_CELLS_REV BP_CELLS_SHA256=$BP_CELLS_SHA256"
echo "SC_MISC_REV=$SC_MISC_REV SC_MISC_SHA256=$SC_MISC_SHA256 PERM_FDP_REV=$PERM_FDP_REV PERM_FDP_SHA256=$PERM_FDP_SHA256"
echo "CACHE=$CACHE CACHE_URL=$CACHE_URL ATTIC_DATABASE=$ATTIC_DATABASE"
echo "MAX_JOBS=$MAX_JOBS BUILD_CORES=$BUILD_CORES DRY_RUN=$DRY_RUN"
echo "BATCH_SIZE=$BATCH_SIZE MAX_BATCHES=$MAX_BATCHES RUN_GC=$RUN_GC MIN_FREE_GB=$MIN_FREE_GB NO_PROGRESS_LIMIT=$NO_PROGRESS_LIMIT"
echo "free disk at start: $(free_gb) GiB"

batch=1
no_progress=0
while true; do
	check_missing
	missing_count="$(line_count "$MISSING_NAMES")"

	if [ -f "$PREV_MISSING_NAMES" ] && cmp -s "$MISSING_NAMES" "$PREV_MISSING_NAMES"; then
		no_progress=$((no_progress + 1))
		echo "[$(date)] Missing set unchanged for $no_progress consecutive check(s)."
	else
		no_progress=0
		cp "$MISSING_NAMES" "$PREV_MISSING_NAMES"
	fi

	if [ "$missing_count" -eq 0 ]; then
		echo "[$(date)] Nothing to build."
		break
	fi

	if [ "$DRY_RUN" != "1" ] && [ "$NO_PROGRESS_LIMIT" -gt 0 ] && [ "$no_progress" -ge "$NO_PROGRESS_LIMIT" ]; then
		echo "[$(date)] Missing set did not shrink after $NO_PROGRESS_LIMIT retries; stopping to avoid an infinite loop."
		break
	fi

	if [ "$DRY_RUN" = "1" ]; then
		echo "[$(date)] Dry run; not building $missing_count missing packages."
		break
	fi

	if [ "$MAX_BATCHES" -gt 0 ] && [ "$batch" -gt "$MAX_BATCHES" ]; then
		echo "[$(date)] Reached MAX_BATCHES=$MAX_BATCHES with $missing_count packages still missing."
		break
	fi

	batch_count="$(select_batch)"
	echo "[$(date)] Batch $batch: missing before batch=$missing_count, building=$batch_count, free disk=$(free_gb) GiB."
	build_batch "$batch_count"
	maybe_gc
	batch=$((batch + 1))
done

if [ "$DRY_RUN" = "1" ]; then
	echo "[$(date)] Dry run; not writing report."
else
	echo "[$(date)] Writing report for $R_NIXPKGS_DATE..."
	python3 "$DIR/report-date.py" "$R_NIXPKGS_DATE" --blacklist "$BLACKLIST" --cache "$CACHE" --database "$ATTIC_DATABASE" --nix "$NIX"
fi

echo "[$(date)] Done."
