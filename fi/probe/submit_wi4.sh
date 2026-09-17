#!/bin/bash
# Build the wi4 wave-P wall-A/B cell binaries login-side, then submit fi/probe/wi4_wall.sbatch.
# Build discipline is submit_band.sh's verbatim: pin extern/admiral at ADM_REF, build
# admiral_cell + fftw3_cell per class arch, md5 manifest, restore the recorded pointer.
#
#   fi/probe/submit_wi4.sh            build (login-side), smoke, submit
#   fi/probe/submit_wi4.sh --check    print the plan and every blocker, build nothing
#
#   ADM_REF=<ref>     admiral revision to pin (resolved in ADM_SRC)
#   ADM_SRC=<dir>     admiral checkout (default: <repo>/extern/admiral)
#   CLASS=rome|icelake
#   CELLS / REPS      cell list and per-cell rep counts (see wi4_wall.sbatch)
#   ATTEMPT=<tag>     deliberate re-run suffix
set -uo pipefail

SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FI=$(dirname "$SELF")
REPO=${REPO:-$(cd "$FI/.." && pwd)}

CLASS=${CLASS:-rome}
declare -A ARCH_OF=([rome]=znver2 [icelake]=icelake-server [genoa]=znver4)
CELLS=${CELLS:-'(3,16) (3,32) (3,64) (3,128) (2,1024)'}
REPS=${REPS:-'3x16=4000 3x32=1500 3x64=150 3x128=8 2x1024=30'}
BACKENDS=${BACKENDS:-admiral,fftw3}
ADM_SRC=${ADM_SRC:-$REPO/extern/admiral}
MEM_REPO=${MEM_REPO:-/mnt/home/mbarbone/repos/memory}
RESULTS_DIR=${RESULTS_DIR:-$SELF/results}
CPM_CACHE=/mnt/home/mbarbone/cpm-cache
JOBS=${JOBS:-14}

MODE=submit
for a in "$@"; do
  case "$a" in
    --check) MODE=--check ;;
    submit)  ;;
    *) echo "usage: $0 [--check] [submit]" >&2; exit 1 ;;
  esac
done

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
note() { PROBLEMS+=("$1"); }

PROBLEMS=()
for t in git md5sum sbatch cmake ninja; do
  command -v $t >/dev/null || note "no $t on PATH (not a slurm login node?)"
done
for f in wi4_wall.sbatch perf_probe_lib.sh; do
  [[ -f $SELF/$f ]] || note "missing $SELF/$f"
done
[[ -z ${ARCH_OF[$CLASS]:-} ]] && note "unknown CLASS=$CLASS"
RECORDED=$(git -C "$REPO" ls-tree HEAD extern/admiral 2>/dev/null | awk '$1 == "160000" {print $3}')
[[ -n $RECORDED ]] || note "cannot read the recorded extern/admiral pointer from $REPO HEAD"
ADM_REF=${ADM_REF:-$RECORDED}
ADM_SHA=$(git -C "$ADM_SRC" rev-parse --verify -q "${ADM_REF}^{commit}" 2>/dev/null) \
  || note "cannot resolve ADM_REF=$ADM_REF in $ADM_SRC (fetch the branch into extern/admiral first)"
BT=$REPO/build-wi4-$CLASS-${ADM_SHA:-UNSET}
[[ -z ${ADM_SHA:-} ]] || BT=$REPO/build-wi4-$CLASS-${ADM_SHA:0:7}
[[ -d $MEM_REPO/admiral/beat-standings/runs ]] || note "MEM_REPO=$MEM_REPO lacks run dir parent"
[[ -d $RESULTS_DIR || -w $(dirname "$RESULTS_DIR") ]] || note "cannot create RESULTS_DIR"
grep -q 'Rocky Linux release 9' /etc/redhat-release \
  || note "this host is not Rocky 9; binaries built here may not load on the nodes"

SHA7=${ADM_SHA:-UNRESOLVED}; SHA7=${SHA7:0:7}
echo "wi4 wave-P wall probe ($CLASS): (c) 3d_128 + (d) inner64-residency gate, wall A/B"
echo "  repo:    $REPO"
echo "  admiral: $ADM_SRC @ ${ADM_SHA:-UNRESOLVED} (ref ${ADM_REF:-unset}; recorded ${RECORDED:-?})"
echo "  build:   $BT  (Release, BENCH_ARCH=${ARCH_OF[$CLASS]:-?})"
echo "  cells:   $CELLS"
echo "  reps:    $REPS"
echo "  backends:$BACKENDS"
echo "  results: job self-commits $MEM_REPO/admiral/beat-standings/runs/wi4-$CLASS-$SHA7${ATTEMPT:+-$ATTEMPT}/ before WI4_DONE"
printf '  sbatch --constraint=%s&rocky9 -J wi4-wall-%s -o %s/wi4-wall-%s%s.slurm.%%j.log \\\n' \
  "$CLASS" "$CLASS" "$RESULTS_DIR" "$CLASS" "${ATTEMPT:+-$ATTEMPT}"
printf '           --export=ALL %s/wi4_wall.sbatch\n' "$SELF"

if (( ${#PROBLEMS[@]} > 0 )); then
  printf 'BLOCKER: %s\n' "${PROBLEMS[@]}" >&2
  exit 1
fi
if [[ $MODE == --check ]]; then
  echo "--check: nothing built, nothing submitted."
  exit 0
fi

# -------------------------------------------------------------------- build
source /etc/profile.d/modules.sh 2>/dev/null || { echo "FAIL: no Lmod on this host" >&2; exit 1; }
module --force purge >/dev/null 2>&1
module load modules/2.5-20261027 >/dev/null 2>&1 || { echo "FAIL: module load modules/2.5-20261027" >&2; exit 1; }
module load gcc/14.3.0 fftw/3.3.11 intel-oneapi-mkl/2026.0.0 cmake/3.31.11 ninja/1.13.2 \
  >/dev/null 2>&1 || { echo "FAIL: module load toolchain" >&2; exit 1; }
unset NINJA_STATUS
[[ "$(g++ --version 2>/dev/null | head -1)" == *"14.3.0"* ]] || { echo "FAIL: g++ is not 14.3.0" >&2; exit 1; }
pkg-config --exists fftw3 || { echo "FAIL: pkg-config fftw3" >&2; exit 1; }

for d in cpm xsimd poet; do
  [[ -d $CPM_CACHE/$d ]] || { echo "FAIL: CPM cache missing $CPM_CACHE/$d" >&2; exit 1; }
done

ADM_SHA=$(git -C "$ADM_SRC" rev-parse --verify -q "${ADM_REF}^{commit}") \
  || { echo "FAIL: cannot resolve ADM_REF=$ADM_REF in $ADM_SRC" >&2; exit 1; }
BT=$REPO/build-wi4-$CLASS-${ADM_SHA:0:7}
log "pinning $ADM_SRC at $ADM_SHA"
git -C "$ADM_SRC" checkout -q "$ADM_SHA" \
  || { echo "FAIL: checkout $ADM_SHA" >&2; exit 1; }

log "configure and build $BT (-march=${ARCH_OF[$CLASS]})"
cmake -S "$REPO" -B "$BT" -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DBENCH_ARCH="${ARCH_OF[$CLASS]}" > "$BT.cfg.log" 2>&1 \
  || { tail -30 "$BT.cfg.log"; echo "FAIL: configure $BT" >&2; exit 1; }
nice -n19 ionice -c3 cmake --build "$BT" -j"$JOBS" \
      --target admiral_cell fftw3_cell > "$BT.build.log" 2>&1 \
  || { tail -40 "$BT.build.log"; echo "FAIL: build $BT" >&2; exit 1; }

git -C "$ADM_SRC" checkout -q "$RECORDED"

# Smoke: every DSO resolves, binaries run, backends agree on the same transform.
SINKS=""
for b in admiral fftw3; do
  p="$BT/${b}_cell"
  [[ -x $p ]] || { echo "FAIL: missing binary $p" >&2; exit 1; }
  ldd -r "$p" 2>&1 | grep -qE 'not found|undefined symbol' && { echo "FAIL: unresolved DSO in $p" >&2; exit 1; }
  s=$(taskset -c 0 "$p" 2 64 1 50 1 2>&1 >/dev/null | sed -n 's/.*sink=//p')
  [[ -n $s ]] || { echo "FAIL: $b_cell printed no sink" >&2; exit 1; }
  SINKS="$SINKS $b=$s"
done
a_sink=${SINKS#* admiral=}; a_sink=${a_sink%% *}
f_sink=${SINKS##* fftw3=}
[[ "$a_sink" == "$f_sink" ]] \
  || { echo "FAIL: backend sink mismatch at 64x64:$SINKS" >&2; exit 1; }
log "smoke OK ($SINKS )"

{
  echo "md5 admiral_cell $(md5sum <"$BT/admiral_cell" | cut -d' ' -f1)"
  echo "md5 fftw3_cell $(md5sum <"$BT/fftw3_cell" | cut -d' ' -f1)"
  echo "sha $ADM_SHA"
  echo "class $CLASS"
  date -u "+built %Y-%m-%dT%H:%M:%SZ"
} > "$BT/wi2a-manifest.txt"
log "manifest $BT/wi2a-manifest.txt"

# ------------------------------------------------------------------- submit
cd "$SELF"
# CELLS carries spaces and parentheses: the variables ride the environment under --export=ALL.
# Inline name=value after ALL misparses the commas mid-value (wi2a comment, lines ~121-122 of
# band's submit).
export CLASS CELLS REPS BACKENDS MEM_REPO
export ADM_SHA="$ADM_SHA" BT="$BT" ATTEMPT="${ATTEMPT:-}"
jid=$(sbatch --constraint="$CLASS&rocky9" -J "wi4-wall-$CLASS" \
  -o "$RESULTS_DIR/wi4-wall-$CLASS${ATTEMPT:+-$ATTEMPT}.slurm.%j.log" \
  --export=ALL \
  wi4_wall.sbatch) || { echo "FAIL: sbatch" >&2; exit 1; }
echo "submitted $jid (CLASS=$CLASS sha=$SHA7) -> $RESULTS_DIR/wi4-wall-$CLASS${ATTEMPT:+-$ATTEMPT}.slurm.<jobid>.log"
