#!/bin/bash
# wi4: wave-P (c)+(d) small-N-D wall A/B. band_counters.sbatch's structure with the differences
# this wave needs: per-cell rep counts (reps_for is 1-D-shaped and would run 3d_128 for hours),
# and EVENTS=base only, so the SAME file runs on rome and icelake (the AMD PPR, fp_ret_* and
# fpu_pipe_assignment names that band_counters gates on do not exist on icelake).
#
# Cells: (3,16) (3,32) (3,64) (3,128) mover-class targets, (2,1024) non-mover control,
# backends admiral,fftw3 (the in-job fftw3 arm is the same-night node-condition control).
# Counters: differenced R/3R cycles+instructions per cell/backend. Walls: 12 rounds, backend
# order rotated per round, min-of-5 inside each process, minimum over rounds reduced off-line.
#
# Submitted ONLY by fi/probe/submit_wi4.sh (env: CLASS CELLS REPS ADM_SHA BT MEM_REPO,
# RESULTS_DIR via the log path). Marker: WI4_DONE after the run dir self-commits.
#SBATCH --partition=gen
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=2
#SBATCH --exclusive
#SBATCH --time=00:30:00
set -uo pipefail

for v in CLASS CELLS REPS ADM_SHA BT MEM_REPO; do
  [[ -n ${!v:-} ]] \
    || { echo "WI4_FAIL: \$$v unset (submit via fi/probe/submit_wi4.sh)"; exit 1; }
done
fail() { echo "WI4_FAIL: $*" >&2; exit 1; }
LIB=$SLURM_SUBMIT_DIR/perf_probe_lib.sh
[[ -f $LIB ]] || fail "$LIB missing (submit via fi/probe/submit_wi4.sh)"
source "$LIB"
for t in perf taskset python3 git md5sum lscpu awk tee; do
  command -v $t >/dev/null || fail "no $t on PATH"
done
[[ -d $BT ]] || fail "no build tree BT=$BT (build login-side via fi/probe/submit_wi4.sh)"

source /etc/profile.d/modules.sh 2>/dev/null || fail "no Lmod on this node"
module purge >/dev/null 2>&1
module load modules/2.5-20261027 gcc/14.3.0 fftw/3.3.11 >/dev/null 2>&1 \
  || fail "module load of the gcc/fftw toolchain"

declare -A BIN=() SHORT=()
BACKENDS=${BACKENDS:-admiral,fftw3}
read -ra BL <<<"${BACKENDS//,/ }"
NB=${#BL[@]}
for b in "${BL[@]}"; do
  BIN[$b]=$BT/${b}_cell
  SHORT[$b]=$(case "$b" in admiral) echo adm;; fftw3) echo fftw;; *) echo "$b";; esac)
  [[ -x ${BIN[$b]} ]] || fail "missing binary ${BIN[$b]} (build with fi/probe/submit_wi4.sh)"
  ldd -r "${BIN[$b]}" 2>&1 | grep -qE 'not found|undefined symbol' \
    && fail "unresolved DSO in ${BIN[$b]} on this node"
done

MANIFEST=$BT/wi2a-manifest.txt
[[ -f $MANIFEST ]] || fail "no build manifest $MANIFEST (build via fi/probe/submit_wi4.sh)"
for b in "${BL[@]}"; do
  m=$(awk -v b="${b}_cell" '$1 == "md5" && $2 == b {print $3}' "$MANIFEST")
  [[ -n $m && $m == "$(md5sum < "${BIN[$b]}" | cut -d' ' -f1)" ]] \
    || fail "md5 mismatch for ${BIN[$b]} against build manifest"
done

[[ -d $MEM_REPO/.git ]] || fail "MEM_REPO=$MEM_REPO is not the logbook checkout root (no .git)"
RUN_DIR=$MEM_REPO/admiral/beat-standings/runs/wi4-$CLASS-${ADM_SHA:0:7}${ATTEMPT:+-$ATTEMPT}
[[ ! -e $RUN_DIR ]] \
  || fail "$RUN_DIR exists; delete the stale run dir or re-run with ATTEMPT=r2 (env)"
mkdir -p "$RUN_DIR" || fail "mkdir $RUN_DIR"
exec > >(tee "$RUN_DIR/raw.csv") 2>&1

cell_id() { local dn=${1#(}; dn=${dn%)}; echo "${dn%%,*}x${dn##*,}"; }

# Per-cell rep counts come in as "3x128=6 2x1024=25 ..." so a 1-D-shaped default can never
# turn a 3-D cell into an hour-long leg.
declare -A REPTAB=()
for kv in $REPS; do REPTAB[${kv%%=*}]=${kv##*=}; done
reps_of() {
  local r=${REPTAB[$1]:-}
  [[ -n $r ]] || fail "no rep count for cell $1 in REPS=[$REPS]"
  echo "$r"
}

read -r MEAS OTHER <<<"$(python3 - <<'PY'
cpus=set()
for ln in open('/proc/self/status'):
    if ln.startswith('Cpus_allowed_list'):
        for part in ln.split(':',1)[1].strip().split(','):
            lo,_,hi = part.partition('-')
            cpus.update(range(int(lo), int(hi or lo)+1))
import subprocess
core_of={}
for ln in subprocess.check_output(['lscpu','-e=CPU,CORE']).decode().splitlines():
    parts = ln.replace(',', ' ').split()
    try: core_of[int(parts[0])] = int(parts[1])
    except (ValueError, IndexError): continue
allowed = sorted(cpus)
meas = allowed[0]
other = next((c for c in allowed[1:] if core_of.get(c) != core_of.get(meas)), meas)
print(meas, other)
PY
)"

env_report "${BIN[@]}"
echo "TREE,$BT"
echo "CLASS,$CLASS"
echo "CELLS,$CELLS"
echo "BACKENDS,$BACKENDS"
echo "REPS,$REPS"
echo "ADMIRAL,$ADM_SHA"
echo "NMI_WATCHDOG,$(cat /proc/sys/kernel/nmi_watchdog 2>/dev/null)"
echo "THP,$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
echo "PIN,measure cpu $MEAS,shell cpu $OTHER"
module list 2>&1

# The gate: every requested event must count under a REAL transform workload.
G_BASE="cycles instructions task-clock page-faults"
PROBE_BIN=${BIN[${BL[0]}]}
gate_events_counted BASE "$PROBE_BIN" 1 1024 1 200 1 -- $G_BASE

# Wisdom pays FFTW_MEASURE once per cell instead of once per process.
WISDIR=${TMPDIR:-/tmp}/wi4_wis.$SLURM_JOB_ID
mkdir -p "$WISDIR" || fail "mkdir $WISDIR"
export PERF_CELL_WISDOM=$WISDIR/wisdom.wis
for b in "${BL[@]}"; do
  [[ $b == fftw3 ]] || continue
  for c in $CELLS; do
    dn=${c#(}; dn=${dn%)}; d=${dn%%,*}; n=${dn##*,}
    s=$SECONDS
    taskset -c "$MEAS" "${BIN[$b]}" "$d" "$n" 1 1 1 >/dev/null 2>>"$LOGERR" \
      || fail "wisdom pre-pass failed at $c for $b"
    echo "WISDOM,$(cell_id "$c"),$b,$((SECONDS - s))s"
  done
done

# ------------------------------------------------------------------- counters
ELEG=0
for c in $CELLS; do ELEG=$((ELEG + 2 * NB)); done
NLEG=0
for c in $CELLS; do
  cid=$(cell_id "$c")
  dn=${c#(}; dn=${dn%)}; d=${dn%%,*}; n=${dn##*,}
  R=$(reps_of "$cid")
  echo "SIZE,$cid,reps,$R,$((3 * R))"
  for b in "${BL[@]}"; do
    route_of "${SHORT[$b]}:$cid" "$MEAS" "${BIN[$b]}" "$d" "$n" 1
  done
  for r in "$R" $((3 * R)); do
    for b in "${BL[@]}"; do
      perf_run "${SHORT[$b]}:$cid" "$MEAS" "${BIN[$b]}" "$d" "$n" 1 "$r" "$G_BASE"
      NLEG=$((NLEG + 1))
    done
  done
done
echo "CTRLEGS,$NLEG,expected,$ELEG"
[[ $NLEG -gt 0 && $NLEG -eq $ELEG ]] \
  || fail "counter legs ran $NLEG of $ELEG expected (silent section skip — job 7041868 class)"

# --------------------------------------------------------------------- timing
for round in $(seq 1 12); do
  for c in $CELLS; do
    cid=$(cell_id "$c")
    dn=${c#(}; dn=${dn%)}; d=${dn%%,*}; n=${dn##*,}
    R=$(reps_of "$cid")
    for k in $(seq 0 $((NB - 1))); do
      b=${BL[$(( (k + round) % NB ))]}
      time_run "${SHORT[$b]}:$cid:r$round" "$MEAS" "${BIN[$b]}" "$d" "$n" 1 "$R" 5
    done
  done
  echo "[round $round/12 done $(date +%T)]"
done
unset PERF_CELL_WISDOM

# ------------------------------------------------- self-commit before DONE
REL=${RUN_DIR#"$MEM_REPO"/}
[[ $REL != "$RUN_DIR" ]] || fail "RUN_DIR $RUN_DIR not under MEM_REPO $MEM_REPO"
git -C "$MEM_REPO" add -- "$REL" || fail "git add $REL"
git -C "$MEM_REPO" commit --only -m \
    "admiral beat-standings: wi4 $CLASS wave-P wall A/B (job $SLURM_JOB_ID, adm ${ADM_SHA:0:7})" -- "$REL" \
  || fail "git commit $REL (index lock?); files are on disk in $RUN_DIR — commit login-side"
echo "WI4_DONE $RUN_DIR ($(git -C "$MEM_REPO" rev-parse --short HEAD))"
