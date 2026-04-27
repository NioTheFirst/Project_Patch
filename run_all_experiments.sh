#!/usr/bin/env bash
set -euo pipefail

######################################################################
# run_all_experiments.sh — Boot-time experiment queue
######################################################################
# Detects the current kernel config from uname -r, runs all 7
# benchmark suites (3× general-latency loads + MPKI + uksplit +
# off-CPU) for this kernel, then grub-reboots to the next kernel:
#
#   fullvuln → retpoline_only_bin → ibrs_only_bin → retibrs_bin
#
# Run modes:
#   TEST_MODE=1 bash run_all_experiments.sh   # quick smoke test (~15 min)
#   bash run_all_experiments.sh               # full production run
#
# Per-benchmark skip flags (all default 1 / enabled):
#   ENABLE_HOTEL=0 ENABLE_SOCIAL=0 ... bash run_all_experiments.sh
#
# Install as a systemd one-shot service (runs on every boot):
#   sudo bash run_all_experiments.sh --install
######################################################################

# ── Directories ──────────────────────────────────────────────────────
HOME_DIR=/proj/microbench25-PG0/ApplePie/homecopy
HOTEL_DIR="$HOME_DIR/DeathStarBench/hotelReservation"
SN_DIR="$HOME_DIR/DeathStarBench/socialNetwork"
DCPERF_DIR="$HOME_DIR/DCPerf"
CS_DIR="$HOME_DIR/cloudsuite"
RESULTS_BASE="${RESULTS_BASE:-$HOME_DIR/results}"
SERVICE_NAME="microbench-experiments"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

# ── Kernel ordering & GRUB entries ───────────────────────────────────
KERNEL_ORDER=( fullvuln retpoline_only_bin ibrs_only_bin retibrs_bin )
declare -A GRUB_ENTRY=(
  [fullvuln]="Advanced options for Ubuntu>Ubuntu, with Linux 6.13.8-fullvuln"
  [retpoline_only_bin]="Advanced options for Ubuntu>Ubuntu, with Linux 6.13.8-retpoline_only_bin"
  [ibrs_only_bin]="Advanced options for Ubuntu>Ubuntu, with Linux 6.13.8-ibrs_only_bin"
  [retibrs_bin]="Advanced options for Ubuntu>Ubuntu, with Linux 6.13.8-retibrs_bin"
)

# ── Per-benchmark enable flags ────────────────────────────────────────
ENABLE_HOTEL="${ENABLE_HOTEL:-1}"
ENABLE_SOCIAL="${ENABLE_SOCIAL:-1}"
ENABLE_TAO="${ENABLE_TAO:-1}"
ENABLE_WIKI="${ENABLE_WIKI:-1}"
ENABLE_WEBSERVING="${ENABLE_WEBSERVING:-1}"
ENABLE_DATACACHING="${ENABLE_DATACACHING:-1}"
ENABLE_DATASERVING="${ENABLE_DATASERVING:-1}"

# CPU for single-core pinning: service during MPKI/uksplit, and the perf -C target
BENCH_CPUSET="${BENCH_CPUSET:-2}"
# CPUs for service containers/processes during general latency runs (many cores, NUMA 0)
SERVICE_CPUSET="${SERVICE_CPUSET:-2,4,6,8,10,12,14,16}"
# Dedicated CPU for load generators (wrk, YCSB, …) — must not overlap SERVICE_CPUSET
CLIENT_CPU="${CLIENT_CPU:-18}"

# ── TEST_MODE / production parameters ────────────────────────────────
TEST_MODE="${TEST_MODE:-0}"

if [[ "$TEST_MODE" == "1" ]]; then
  # ---- DeathStarBench timings ----
  HOTEL_WARMUP_S=5;  HOTEL_RUN_S=15; HOTEL_COOLDOWN_S=3
  SN_WARMUP_S=5;     SN_RUN_S=15;    SN_COOLDOWN_S=3
  THREADS_HOTEL=1;   CONNS_HOTEL=2
  THREADS_SN=2;      CONNS_SN=4

  # One rate value (same for all three "load levels" in test mode)
  HOTEL_RATE_LOW=10;  HOTEL_RATE_MED=10;  HOTEL_RATE_HIGH=10
  SN_RATE_LOW=10;     SN_RATE_MED=10;     SN_RATE_HIGH=10

  # ---- TaoBench ----
  TAO_JSON_LOW='{"clients_per_thread":10,"warmup_time":30,"test_time":30,"stats_interval":1000,"memsize":4,"timeout_buffer":10}'
  TAO_JSON_MED="$TAO_JSON_LOW"; TAO_JSON_HIGH="$TAO_JSON_LOW"
  TAO_TOTAL_S=75   # 30 + 30 + 15 pad

  # ---- MediaWiki (benchpress controls its own duration; we set perf sleep) ----
  WIKI_ARGS_LOW=""; WIKI_ARGS_MED=""; WIKI_ARGS_HIGH=""
  WIKI_TOTAL_S=690   # still takes full time; can't shorten via env

  # ---- CloudSuite WebServing ----
  WS_LOAD_LOW=1; WS_LOAD_MED=1; WS_LOAD_HIGH=1
  WS_W_RAMP_UP=10; WS_W_STEADY=20; WS_W_RAMP_DOWN=5
  WS_M_RAMP_UP=10; WS_M_STEADY=20; WS_M_RAMP_DOWN=5

  # ---- CloudSuite DataCaching ----
  DC_LOAD_LOW=1000; DC_LOAD_MED=1000; DC_LOAD_HIGH=1000
  DC_RUN_SECS=20

  # ---- CloudSuite DataServing ----
  DS_LOAD_LOW=100;  DS_LOAD_MED=100; DS_LOAD_HIGH=100
  DS_RUN_SECS=15;   DS_RECORD_COUNT=10000

else
  # ---- DeathStarBench timings ----
  HOTEL_WARMUP_S=120; HOTEL_RUN_S=300; HOTEL_COOLDOWN_S=10
  SN_WARMUP_S=120;    SN_RUN_S=300;    SN_COOLDOWN_S=10
  THREADS_HOTEL=1;    CONNS_HOTEL=16
  THREADS_SN=2;       CONNS_SN=32   # increased to sustain higher SN rates

  # Tuned to ~20% / ~33% / ~39%+ CPU on SERVICE_CPUSET (8 cores).
  # Measured on ibrs_only_bin_20260419: hotel 50→10.4%, 105→~20%, 175→33.3%, 375→39.1%;
  # social 1500→18.0%, 4000→80.1%, 7000→97.2%;
  # tao cpt50→41.0%, cpt200→46.7%, cpt600→58.7%;
  # wiki 3t→29.4%, 7t→42.1%, 16t→80.6%.
  HOTEL_RATE_LOW=105; HOTEL_RATE_MED=175; HOTEL_RATE_HIGH=375
  SN_RATE_LOW=1500;   SN_RATE_MED=4000;   SN_RATE_HIGH=7000

  # ---- TaoBench ----
  TAO_JSON_LOW='{"clients_per_thread":50,"warmup_time":1200,"memsize":64,"test_time":600,"stats_interval":10,"timeout_buffer":35}'
  TAO_JSON_MED='{"clients_per_thread":200,"warmup_time":1200,"memsize":64,"test_time":600,"stats_interval":10,"timeout_buffer":35}'
  TAO_JSON_HIGH='{"clients_per_thread":600,"warmup_time":1200,"memsize":64,"test_time":600,"stats_interval":10,"timeout_buffer":35}'
  TAO_TOTAL_S=1862  # 1200 + 600 + 35 + 27 pad

  # ---- MediaWiki ----
  WIKI_ARGS_LOW='-i {"client_threads":3}'
  WIKI_ARGS_MED='-i {"client_threads":7}'
  WIKI_ARGS_HIGH='-i {"client_threads":16}'
  WIKI_TOTAL_S=690

  # ---- CloudSuite WebServing ----
  WS_LOAD_LOW=1;  WS_LOAD_MED=4;   WS_LOAD_HIGH=8
  WS_W_RAMP_UP=120; WS_W_STEADY=180; WS_W_RAMP_DOWN=10
  WS_M_RAMP_UP=120; WS_M_STEADY=600; WS_M_RAMP_DOWN=10

  # ---- CloudSuite DataCaching ----
  DC_LOAD_LOW=20000; DC_LOAD_MED=50000; DC_LOAD_HIGH=80000
  DC_RUN_SECS=120

  # ---- CloudSuite DataServing ----
  DS_LOAD_LOW=5000;  DS_LOAD_MED=20000; DS_LOAD_HIGH=50000
  DS_RUN_SECS=60;    DS_RECORD_COUNT=10000000
fi

# Intel TMA Level 1+2 events (cpu/<name>/ PMU-prefix form required on this kernel).
TOPDOWN_EVENTS="cpu/topdown-total-slots/,cpu/topdown-fetch-bubbles/,cpu/topdown-recovery-bubbles/,cpu/topdown-slots-issued/,cpu/topdown-slots-retired/,cpu/idq_uops_not_delivered.cycles_0_uops_deliv.core/,cpu/cycle_activity.stalls_mem_any/,cpu/exe_activity.bound_on_stores/,cpu/exe_activity.exe_bound_0_ports/"

# ── Helpers ───────────────────────────────────────────────────────────

# Expand a cpuset string like "2,4,6-10" into space-separated CPU IDs.
expand_cpuset() {
  local cpuset="$1"
  local -a ids=()
  local seg lo hi c
  IFS=',' read -ra segs <<< "$cpuset"
  for seg in "${segs[@]}"; do
    if [[ "$seg" == *-* ]]; then
      lo="${seg%-*}" hi="${seg#*-}"
      for (( c = lo; c <= hi; c++ )); do ids+=("$c"); done
    else
      ids+=("$seg")
    fi
  done
  echo "${ids[@]}"
}

log() {
  local msg="[$(date +'%F %T')] $*"
  echo "$msg"
  echo "$msg" >> "${MASTER_LOG:-/dev/null}" 2>/dev/null || true
}

die() { echo "ERROR: $*" >&2; exit 1; }

mkoutdir() { mkdir -p "$1"; }

# Run a script from a given directory, redirecting all output to a log
# Usage: run_in_dir <dir> <log_file> env1=v1 env2=v2 ... -- script.sh [args]
run_exp() {
  local dir="$1" logfile="$2"; shift 2
  local env_pairs=() script_args=()
  local in_script=0
  for arg in "$@"; do
    if [[ "$arg" == "--" ]]; then in_script=1; continue; fi
    if [[ $in_script -eq 0 ]]; then env_pairs+=("$arg"); else script_args+=("$arg"); fi
  done
  log "  → $(basename "${script_args[0]:-?}") $(printf '%s ' "${env_pairs[@]}")"
  (
    cd "$dir"
    env "${env_pairs[@]}" bash "${script_args[@]}"
  ) >> "$logfile" 2>&1
}

# Inline off-CPU profiling helper: wraps any bash command with system-wide perf record --off-cpu
# Usage: offcpu_wrap <duration_s> <data_file> <txt_file> <logfile> -- cmd [args...]
offcpu_wrap() {
  local dur="$1" data="$2" txt="$3" logfile="$4"; shift 4
  [[ "$1" == "--" ]] && shift
  log "  [off-cpu] perf record for ${dur}s → $(basename "$data")"
  (
    sudo perf record -g --off-cpu -a -o "$data" -- sleep "$((dur+5))" 2>/dev/null &
    local perf_pid=$!
    "$@"
    wait "$perf_pid" || true
    sudo perf report -i "$data" --stdio -n > "$txt" 2>/dev/null || true
  ) >> "$logfile" 2>&1
}

# Pure-bash system-wide CPU utilization sampler (reads aggregate 'cpu' line from /proc/stat).
# No subprocesses — zero fork overhead. Sets global _PROCSTAT_PID.
# Usage: procstat_start <outfile>
#        local pid=$_PROCSTAT_PID
#        ...
#        procstat_stop "$pid"
_PROCSTAT_PID=""
# procstat_start <outfile> [cpuset]
#   Samples CPU utilisation once per second.  When cpuset is given (e.g. "2"
#   or "2,4,6-10") only those /proc/stat cpuN lines are summed; otherwise the
#   aggregate "cpu" line is used (all CPUs).  No subprocesses inside the loop.
procstat_start() {
  local outfile="$1"
  local cpuset="${2:-}"

  local -a _cpu_ids=()
  if [[ -n "$cpuset" ]]; then
    read -r -a _cpu_ids <<< "$(expand_cpuset "$cpuset")"
  fi

  (
    printf 'ts_ms,util_pct\n' > "$outfile"
    p_idle=0 p_total=0 ts_ms=0
    lbl='' u=0 n=0 s=0 idle=0 iow=0 irq=0 si=0 st=0 rest=''
    c_idle=0 c_total=0 di=0 dt=0 cid='' cpu_id=''
    while true; do
      sleep 1
      ts_ms=$(( ts_ms + 1000 ))
      c_idle=0 c_total=0
      if (( ${#_cpu_ids[@]} > 0 )); then
        while read -r lbl u n s idle iow irq si st rest; do
          [[ "$lbl" == cpu[0-9]* ]] || continue
          cid="${lbl#cpu}"
          for cpu_id in "${_cpu_ids[@]}"; do
            if [[ "$cid" == "$cpu_id" ]]; then
              c_idle=$(( c_idle + idle + iow ))
              c_total=$(( c_total + u + n + s + idle + iow + irq + si + st ))
              break
            fi
          done
        done < /proc/stat
      else
        { read -r lbl u n s idle iow irq si st rest; } < /proc/stat
        c_idle=$(( idle + iow ))
        c_total=$(( u + n + s + idle + iow + irq + si + st ))
      fi
      if (( p_total > 0 && c_total > p_total )); then
        di=$(( c_idle - p_idle ))
        dt=$(( c_total - p_total ))
        if (( dt > 0 )); then
          printf '%d,%d.%d\n' "$ts_ms" \
            "$(( (dt - di) * 100 / dt ))" \
            "$(( (dt - di) * 1000 / dt % 10 ))" >> "$outfile"
        fi
      fi
      p_idle=$c_idle
      p_total=$c_total
    done
  ) >/dev/null 2>&1 &
  _PROCSTAT_PID=$!
}

procstat_stop() {
  local pid="${1:-}"
  [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; }
}

# ── TMA (Top-Down Microarchitecture Analysis) perf helpers ────────────
_TOPDOWN_PERF_PID=""

topdown_perf_bg() {
  local cpuset="$1" dur="$2" outfile="$3"
  sudo perf stat -a -A -C "${cpuset}" \
    -I 1000 --no-big-num -x, \
    -e "${TOPDOWN_EVENTS}" \
    -o "${outfile}" -- sleep "${dur}" 2>/dev/null &
  _TOPDOWN_PERF_PID=$!
}

topdown_perf_stop() {
  local pid="${1:-}"
  [[ -n "$pid" ]] || return
  # SIGTERM causes perf stat to flush output and exit; sudo forwards it to perf.
  sudo kill "$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# ── Kernel detection ──────────────────────────────────────────────────
detect_kernel_tag() {
  local rel; rel="$(uname -r)"
  for tag in "${KERNEL_ORDER[@]}"; do
    if [[ "$rel" == *"${tag}"* ]]; then echo "$tag"; return 0; fi
  done
  echo "UNKNOWN_${rel}"
}

next_kernel_tag() {
  local current="$1"
  local i
  for i in "${!KERNEL_ORDER[@]}"; do
    if [[ "${KERNEL_ORDER[$i]}" == "$current" ]]; then
      local next_i=$(( i + 1 ))
      if (( next_i < ${#KERNEL_ORDER[@]} )); then
        echo "${KERNEL_ORDER[$next_i]}"
        return 0
      fi
    fi
  done
  echo ""   # empty = no more kernels
}

# ── Docker Compose lifecycle ──────────────────────────────────────────
compose_up() {
  local dir="$1"
  local cpuset="${2:-${BENCH_CPUSET}}"
  log "docker compose up -d in $(basename "$dir")"
  ( cd "$dir" && docker compose up -d ) >> "${MASTER_LOG}" 2>&1
  sleep 10  # brief settle
  log "  pinning compose containers to CPU(s) ${cpuset}"
  ( cd "$dir" && docker compose ps -q ) | xargs -r docker update --cpuset-cpus "${cpuset}" \
    >> "${MASTER_LOG}" 2>&1 || true
}

compose_repin() {
  local dir="$1"
  local cpuset="$2"
  log "  re-pinning compose containers to CPU(s) ${cpuset}"
  ( cd "$dir" && docker compose ps -q ) | xargs -r docker update --cpuset-cpus "${cpuset}" \
    >> "${MASTER_LOG}" 2>&1 || true
}

compose_down() {
  local dir="$1"
  log "docker compose down in $(basename "$dir")"
  ( cd "$dir" && docker compose down ) >> "${MASTER_LOG}" 2>&1 || true
}

# ── DCPerf setup ──────────────────────────────────────────────────────
source_dcperf() {
  log "Sourcing DCPerf setup.sh"
  # setup.sh may reference LD_LIBRARY_PATH without a default; pre-set it to avoid
  # "unbound variable" errors when our parent runs with set -u.
  export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
  # Temporarily disable nounset around the source so setup.sh variables don't abort us.
  set +u
  # shellcheck disable=SC1091
  source "$DCPERF_DIR/setup.sh" >> "${MASTER_LOG}" 2>&1 || true
  set -u

  ulimit -n 64000
}

# ── Hotel Reservation ─────────────────────────────────────────────────
bench_hotel() {
  local rdir="$1"
  local script_dir="$HOTEL_DIR"
  local url="http://127.0.0.1:5000"
  local script="./wrk2/scripts/hotel-reservation/mixed-workload_type_1.lua"

  log "=== Hotel Reservation ===  SERVICE_CPUSET=${SERVICE_CPUSET}  BENCH_CPUSET=${BENCH_CPUSET}  CLIENT_CPU=${CLIENT_CPU}"
  compose_up "$HOTEL_DIR" "${SERVICE_CPUSET}"

  # General latency (3 load levels) — service on SERVICE_CPUSET, wrk on CLIENT_CPU
  for level in low med high; do
    local rate_var="HOTEL_RATE_${level^^}"; local rate="${!rate_var}"
    local odir="$rdir/hotel/general_${level}"; mkoutdir "$odir"
    log "hotel general_${level} (rate=${rate})"
    procstat_start "$odir/procstat.csv" "${SERVICE_CPUSET}"
    local ps_pid=$_PROCSTAT_PID
    run_exp "$script_dir" "$odir/run.log" \
      PERF_ENABLE=0 RATE="$rate" WARMUP_S="$HOTEL_WARMUP_S" RUN_S="$HOTEL_RUN_S" \
      COOLDOWN_S="$HOTEL_COOLDOWN_S" THREADS="$THREADS_HOTEL" CONNS="$CONNS_HOTEL" \
      WRK_CPUS="${CLIENT_CPU}" \
      URL="$url" SCRIPT="$script" PERF_OUT="$odir/perf.csv" PERF_TS_FILE="$odir/ts.txt" \
      -- run_hotel_wrk_w_perf.sh
    procstat_stop "$ps_pid"
  done

  # Re-pin service to single measurement CPU for MPKI / uksplit / off-CPU
  compose_repin "$HOTEL_DIR" "${BENCH_CPUSET}"

  # MPKI (medium load) — service on BENCH_CPUSET, wrk on CLIENT_CPU
  local odir="$rdir/hotel/mpki"; mkoutdir "$odir"
  log "hotel mpki"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_ENABLE=1 RATE="$HOTEL_RATE_MED" WARMUP_S="$HOTEL_WARMUP_S" RUN_S="$HOTEL_RUN_S" \
    COOLDOWN_S="$HOTEL_COOLDOWN_S" THREADS="$THREADS_HOTEL" CONNS="$CONNS_HOTEL" \
    PERF_CPUS="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" \
    URL="$url" SCRIPT="$script" PERF_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_hotel_wrk_w_perf.sh

  # Uksplit (medium load) — service on BENCH_CPUSET, wrk on CLIENT_CPU
  odir="$rdir/hotel/uksplit"; mkoutdir "$odir"
  log "hotel uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    RATE="$HOTEL_RATE_MED" WARMUP_S="$HOTEL_WARMUP_S" RUN_S="$HOTEL_RUN_S" \
    COOLDOWN_S="$HOTEL_COOLDOWN_S" THREADS="$THREADS_HOTEL" CONNS="$CONNS_HOTEL" \
    CORES="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" \
    URL="$url" SCRIPT="$script" PERF_OUT="$odir/perf_uksplit.csv" \
    -- run_hotel_wrk_uksplit.sh

  # Topdown TMA (medium load) — service on BENCH_CPUSET, wrk on CLIENT_CPU
  odir="$rdir/hotel/topdown"; mkoutdir "$odir"
  log "hotel topdown"
  topdown_perf_bg "${BENCH_CPUSET}" "$(( HOTEL_WARMUP_S + HOTEL_RUN_S + 15 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    PERF_ENABLE=0 RATE="$HOTEL_RATE_MED" WARMUP_S="$HOTEL_WARMUP_S" RUN_S="$HOTEL_RUN_S" \
    COOLDOWN_S="$HOTEL_COOLDOWN_S" THREADS="$THREADS_HOTEL" CONNS="$CONNS_HOTEL" \
    WRK_CPUS="${CLIENT_CPU}" \
    URL="$url" SCRIPT="$script" PERF_OUT="$odir/perf.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_hotel_wrk_w_perf.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU (inline, medium load) — service on BENCH_CPUSET, wrk on CLIENT_CPU, perf system-wide
  odir="$rdir/hotel/offcpu"; mkoutdir "$odir"
  log "hotel offcpu"
  local run_s="$HOTEL_RUN_S"
  offcpu_wrap "$run_s" "$odir/perf_offcpu.data" "$odir/perf_offcpu.txt" "$odir/run.log" -- \
    bash -c "
      cd '$script_dir'
      LUA_PATH='/usr/share/lua/5.1/?.lua;/usr/share/lua/5.1/?/init.lua' \
      LUA_CPATH='/usr/lib/x86_64-linux-gnu/lua/5.1/?.so' \
      WRK_SEED=1 taskset -c ${CLIENT_CPU} ../wrk2/wrk -D exp \
        -t${THREADS_HOTEL} -c${CONNS_HOTEL} -d${HOTEL_WARMUP_S} -L -R${HOTEL_RATE_MED} \
        -s '$script' '$url' >/dev/null
      sleep 5
      LUA_PATH='/usr/share/lua/5.1/?.lua;/usr/share/lua/5.1/?/init.lua' \
      LUA_CPATH='/usr/lib/x86_64-linux-gnu/lua/5.1/?.so' \
      WRK_SEED=2 taskset -c ${CLIENT_CPU} ../wrk2/wrk -D exp \
        -t${THREADS_HOTEL} -c${CONNS_HOTEL} -d${run_s} -L -R${HOTEL_RATE_MED} \
        -s '$script' '$url'
    "

  compose_down "$HOTEL_DIR"
}

# ── Social Network ────────────────────────────────────────────────────
bench_social() {
  local rdir="$1"
  local script_dir="$SN_DIR"
  local url="http://127.0.0.1:8080"

  log "=== Social Network ===  SERVICE_CPUSET=${SERVICE_CPUSET}  BENCH_CPUSET=${BENCH_CPUSET}  CLIENT_CPU=${CLIENT_CPU}"
  compose_up "$SN_DIR" "${SERVICE_CPUSET}"

  # General latency (3 load levels) — service on SERVICE_CPUSET, wrk on CLIENT_CPU
  for level in low med high; do
    local rate_var="SN_RATE_${level^^}"; local rate="${!rate_var}"
    local odir="$rdir/social/general_${level}"; mkoutdir "$odir"
    log "social general_${level} (rate=${rate})"
    procstat_start "$odir/procstat.csv" "${SERVICE_CPUSET}"
    local ps_pid=$_PROCSTAT_PID
    run_exp "$script_dir" "$odir/run.log" \
      PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=0 RATE="$rate" \
      WARMUP_S="$SN_WARMUP_S" RUN_S="$SN_RUN_S" COOLDOWN_S="$SN_COOLDOWN_S" \
      THREADS="$THREADS_SN" CONNS="$CONNS_SN" URL="$url" SN_BASE_URL="$url" \
      PERF_CPUS="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" PIN_DOCKER_CPUSET="${SERVICE_CPUSET}" \
      PERF_STAT_OUT="$odir/perf.csv" \
      -- run_sn_wrk_offcpu_and_stat.sh
    procstat_stop "$ps_pid"
  done

  # MPKI — service on BENCH_CPUSET, wrk on CLIENT_CPU
  local odir="$rdir/social/mpki"; mkoutdir "$odir"
  log "social mpki"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=1 PERF_OFFCPU_ENABLE=0 RATE="$SN_RATE_MED" \
    WARMUP_S="$SN_WARMUP_S" RUN_S="$SN_RUN_S" COOLDOWN_S="$SN_COOLDOWN_S" \
    THREADS="$THREADS_SN" CONNS="$CONNS_SN" URL="$url" SN_BASE_URL="$url" \
    PERF_CPUS="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" PIN_DOCKER_CPUSET="${BENCH_CPUSET}" \
    PERF_STAT_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_sn_wrk_offcpu_and_stat.sh

  # Uksplit — service on BENCH_CPUSET, wrk on CLIENT_CPU
  odir="$rdir/social/uksplit"; mkoutdir "$odir"
  log "social uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    RATE="$SN_RATE_MED" WARMUP_S="$SN_WARMUP_S" RUN_S="$SN_RUN_S" \
    COOLDOWN_S="$SN_COOLDOWN_S" THREADS="$THREADS_SN" CONNS="$CONNS_SN" \
    CORES="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" PIN_DOCKER_CPUSET="${BENCH_CPUSET}" \
    SN_BASE_URL="$url" PERF_OUT="$odir/perf_uksplit.csv" \
    -- run_social_uksplit.sh

  # Topdown TMA (medium load) — service on BENCH_CPUSET, wrk on CLIENT_CPU
  odir="$rdir/social/topdown"; mkoutdir "$odir"
  log "social topdown"
  topdown_perf_bg "${BENCH_CPUSET}" "$(( SN_WARMUP_S + SN_RUN_S + 15 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=0 RATE="$SN_RATE_MED" \
    WARMUP_S="$SN_WARMUP_S" RUN_S="$SN_RUN_S" COOLDOWN_S="$SN_COOLDOWN_S" \
    THREADS="$THREADS_SN" CONNS="$CONNS_SN" URL="$url" SN_BASE_URL="$url" \
    PERF_CPUS="${BENCH_CPUSET}" WRK_CPUS="${CLIENT_CPU}" PIN_DOCKER_CPUSET="${BENCH_CPUSET}" \
    PERF_STAT_OUT="$odir/perf.csv" \
    -- run_sn_wrk_offcpu_and_stat.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU — service on BENCH_CPUSET, wrk on CLIENT_CPU, per-PID scope (already correct)
  odir="$rdir/social/offcpu"; mkoutdir "$odir"
  log "social offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=1 PERF_OFFCPU_SCOPE=compose RATE="$SN_RATE_MED" \
    WARMUP_S="$SN_WARMUP_S" RUN_S="$SN_RUN_S" COOLDOWN_S="$SN_COOLDOWN_S" \
    THREADS="$THREADS_SN" CONNS="$CONNS_SN" URL="$url" SN_BASE_URL="$url" \
    WRK_CPUS="${CLIENT_CPU}" PIN_DOCKER_CPUSET="${BENCH_CPUSET}" \
    PERF_OFFCPU_DATA="$odir/perf_offcpu.data" PERF_OFFCPU_REPORT="$odir/perf_offcpu.txt" \
    -- run_sn_wrk_offcpu_and_stat.sh

  compose_down "$SN_DIR"
}

# ── TaoBench ──────────────────────────────────────────────────────────
bench_tao() {
  local rdir="$1"
  local script_dir="$DCPERF_DIR"

  log "=== TaoBench ===  SERVICE_CPUSET=${SERVICE_CPUSET}  BENCH_CPUSET=${BENCH_CPUSET}"
  # Kill any stale tao_bench_server left over from a prior interrupted run
  sudo pkill -f tao_bench_server 2>/dev/null || true
  sleep 2

  # General latency (3 load levels) — benchmark pinned to SERVICE_CPUSET
  for level in low med high; do
    local json_var="TAO_JSON_${level^^}"; local json="${!json_var}"
    local odir="$rdir/tao/general_${level}"; mkoutdir "$odir"
    log "tao general_${level}"
    procstat_start "$odir/procstat.csv" "${SERVICE_CPUSET}"
    local ps_pid=$_PROCSTAT_PID
    ( cd "$script_dir"
      taskset -c "${SERVICE_CPUSET}" ./benchpress_cli.py run tao_bench_standalone -i "$json"
    ) >> "$odir/run.log" 2>&1
    procstat_stop "$ps_pid"
  done

  # MPKI — benchmark pinned to BENCH_CPUSET so perf -C measures the right CPU
  local odir="$rdir/tao/mpki"; mkoutdir "$odir"
  log "tao mpki"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=1 PERF_OFFCPU_ENABLE=0 \
    PERF_CPUS="${BENCH_CPUSET}" RUN_CPUSET="${BENCH_CPUSET}" \
    BENCH_INPUT_JSON="$TAO_JSON_MED" TOTAL_S="$TAO_TOTAL_S" \
    PERF_STAT_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" BENCH_OUT="$odir/bench.txt" \
    -- run_tao_with_perf_offcpu.sh

  # Uksplit — benchmark pinned to BENCH_CPUSET
  odir="$rdir/tao/uksplit"; mkoutdir "$odir"
  log "tao uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    CORES="${BENCH_CPUSET}" RUN_CPUSET="${BENCH_CPUSET}" \
    BENCH_INPUT_JSON="$TAO_JSON_MED" TOTAL_S="$TAO_TOTAL_S" \
    PERF_OUT="$odir/perf_uksplit.csv" PERF_TS_FILE="$odir/ts.txt" BENCH_OUT="$odir/bench.txt" \
    -- run_tao_with_uksplit.sh

  # Topdown TMA (medium load) — benchmark pinned to BENCH_CPUSET
  odir="$rdir/tao/topdown"; mkoutdir "$odir"
  log "tao topdown"
  topdown_perf_bg "${BENCH_CPUSET}" "$(( TAO_TOTAL_S + 15 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=0 \
    RUN_CPUSET="${BENCH_CPUSET}" \
    BENCH_INPUT_JSON="$TAO_JSON_MED" TOTAL_S="$TAO_TOTAL_S" \
    BENCH_OUT="$odir/bench.txt" \
    -- run_tao_with_perf_offcpu.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU — benchmark on SERVICE_CPUSET, system-wide perf record
  odir="$rdir/tao/offcpu"; mkoutdir "$odir"
  log "tao offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=1 PERF_OFFCPU_SCOPE=system \
    RUN_CPUSET="${SERVICE_CPUSET}" \
    BENCH_INPUT_JSON="$TAO_JSON_MED" TOTAL_S="$TAO_TOTAL_S" \
    PERF_OFFCPU_DATA="$odir/perf_offcpu.data" PERF_OFFCPU_REPORT="$odir/perf_offcpu.txt" \
    BENCH_OUT="$odir/bench.txt" \
    -- run_tao_with_perf_offcpu.sh
}

# ── MediaWiki ─────────────────────────────────────────────────────────
bench_wiki() {
  local rdir="$1"
  local script_dir="$DCPERF_DIR"

  log "=== MediaWiki ===  SERVICE_CPUSET=${SERVICE_CPUSET}  BENCH_CPUSET=${BENCH_CPUSET}"

  # General latency (3 load levels) — benchmark pinned to SERVICE_CPUSET
  for level in low med high; do
    local args_var="WIKI_ARGS_${level^^}"; local args="${!args_var}"
    local odir="$rdir/wiki/general_${level}"; mkoutdir "$odir"
    log "wiki general_${level} (${args:-default})"
    procstat_start "$odir/procstat.csv" "${SERVICE_CPUSET}"
    local ps_pid=$_PROCSTAT_PID
    # shellcheck disable=SC2086
    ( cd "$script_dir"; taskset -c "${SERVICE_CPUSET}" ./benchpress_cli.py run oss_performance_mediawiki_mlp ${args} ) \
      >> "$odir/run.log" 2>&1
    procstat_stop "$ps_pid"
  done

  # MPKI — benchmark pinned to BENCH_CPUSET so perf -C measures the right CPU
  local odir="$rdir/wiki/mpki"; mkoutdir "$odir"
  log "wiki mpki"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=1 PERF_OFFCPU_ENABLE=0 TOTAL_S="$WIKI_TOTAL_S" \
    PERF_CPUS="${BENCH_CPUSET}" RUN_CPUSET="${BENCH_CPUSET}" \
    EXTRA_ARGS="$WIKI_ARGS_MED" \
    PERF_STAT_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" BENCH_OUT="$odir/bench.txt" \
    -- run_wiki_with_perf_offcpu.sh

  # Uksplit — benchmark pinned to BENCH_CPUSET
  odir="$rdir/wiki/uksplit"; mkoutdir "$odir"
  log "wiki uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    CORES="${BENCH_CPUSET}" RUN_CPUSET="${BENCH_CPUSET}" \
    TOTAL_S="$WIKI_TOTAL_S" EXTRA_ARGS="$WIKI_ARGS_MED" \
    PERF_OUT="$odir/perf_uksplit.csv" \
    -- run_wiki_with_uksplit.sh

  # Topdown TMA (medium load) — benchmark pinned to BENCH_CPUSET
  odir="$rdir/wiki/topdown"; mkoutdir "$odir"
  log "wiki topdown"
  topdown_perf_bg "${BENCH_CPUSET}" "$(( WIKI_TOTAL_S + 15 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=0 \
    RUN_CPUSET="${BENCH_CPUSET}" \
    TOTAL_S="$WIKI_TOTAL_S" EXTRA_ARGS="$WIKI_ARGS_MED" \
    BENCH_OUT="$odir/bench.txt" \
    -- run_wiki_with_perf_offcpu.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU — benchmark on SERVICE_CPUSET, system-wide perf record
  odir="$rdir/wiki/offcpu"; mkoutdir "$odir"
  log "wiki offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_STAT_ENABLE=0 PERF_OFFCPU_ENABLE=1 PERF_OFFCPU_SCOPE=system \
    RUN_CPUSET="${SERVICE_CPUSET}" \
    TOTAL_S="$WIKI_TOTAL_S" \
    EXTRA_ARGS="$WIKI_ARGS_MED" \
    PERF_OFFCPU_DATA="$odir/perf_offcpu.data" PERF_OFFCPU_REPORT="$odir/perf_offcpu.txt" \
    BENCH_OUT="$odir/bench.txt" \
    -- run_wiki_with_perf_offcpu.sh
}

# ── CloudSuite Web Serving ────────────────────────────────────────────
bench_webserving() {
  local rdir="$1"
  local script_dir="$CS_DIR"

  log "=== CloudSuite Web Serving ===  BENCH_CPUSET=${BENCH_CPUSET}  (no CPU pinning)"
  # hotel/social have already run; remove all unused images to ensure the
  # ~20 GB the web-serving containers need is available on the local disk.
  log "Removing any leftover webserving containers before prune"
  docker rm -f web_server faban_client database_server memcache_server >> "${MASTER_LOG}" 2>&1 || true
  log "Docker aggressive prune before webserving (images + containers + volumes)"
  docker system prune -af --volumes >> "${MASTER_LOG}" 2>&1 || true

  # General latency (3 load levels, no perf)
  for level in low med high; do
    local load_var="WS_LOAD_${level^^}"; local load="${!load_var}"
    local odir="$rdir/webserving/general_${level}"; mkoutdir "$odir"
    log "webserving general_${level} (LOAD_SCALE=${load})"
    procstat_start "$odir/procstat.csv"   # no cpuset = system-wide (no pinning for webserving)
    local ps_pid=$_PROCSTAT_PID
    run_exp "$script_dir" "$odir/run.log" \
      PERF_ENABLE=0 LOAD_SCALE="$load" \
      WARMUP_RAMP_UP_S="$WS_W_RAMP_UP" WARMUP_STEADY_S="$WS_W_STEADY" WARMUP_RAMP_DOWN_S="$WS_W_RAMP_DOWN" \
      MEASURE_RAMP_UP_S="$WS_M_RAMP_UP" MEASURE_STEADY_S="$WS_M_STEADY" MEASURE_RAMP_DOWN_S="$WS_M_RAMP_DOWN" \
      KILL_PORT_11211=1 \
      PERF_OUT="$odir/perf.csv" PERF_TS_FILE="$odir/ts.txt" \
      -- run_webserving_w_perf2.sh
    procstat_stop "$ps_pid"
  done

  # MPKI
  local odir="$rdir/webserving/mpki"; mkoutdir "$odir"
  log "webserving mpki"
  run_exp "$script_dir" "$odir/run.log" \
    PERF_ENABLE=1 LOAD_SCALE="$WS_LOAD_MED" \
    WARMUP_RAMP_UP_S="$WS_W_RAMP_UP" WARMUP_STEADY_S="$WS_W_STEADY" WARMUP_RAMP_DOWN_S="$WS_W_RAMP_DOWN" \
    MEASURE_RAMP_UP_S="$WS_M_RAMP_UP" MEASURE_STEADY_S="$WS_M_STEADY" MEASURE_RAMP_DOWN_S="$WS_M_RAMP_DOWN" \
    KILL_PORT_11211=1 \
    PERF_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_webserving_w_perf2.sh

  # Uksplit
  odir="$rdir/webserving/uksplit"; mkoutdir "$odir"
  log "webserving uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    LOAD_SCALE="$WS_LOAD_MED" \
    WARMUP_RAMP_UP_S="$WS_W_RAMP_UP" WARMUP_STEADY_S="$WS_W_STEADY" WARMUP_RAMP_DOWN_S="$WS_W_RAMP_DOWN" \
    MEASURE_RAMP_UP_S="$WS_M_RAMP_UP" MEASURE_STEADY_S="$WS_M_STEADY" MEASURE_RAMP_DOWN_S="$WS_M_RAMP_DOWN" \
    KILL_PORT_11211=1 \
    PERF_OUT="$odir/perf_uksplit.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_webserving_uksplit.sh

  # Topdown TMA (medium load) — system-wide (no CPU pinning for webserving)
  odir="$rdir/webserving/topdown"; mkoutdir "$odir"
  log "webserving topdown"
  local ws_td_dur=$(( WS_W_RAMP_UP + WS_W_STEADY + WS_W_RAMP_DOWN + WS_M_RAMP_UP + WS_M_STEADY + WS_M_RAMP_DOWN + 30 ))
  topdown_perf_bg "0-63" "$ws_td_dur" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    PERF_ENABLE=0 LOAD_SCALE="$WS_LOAD_MED" \
    WARMUP_RAMP_UP_S="$WS_W_RAMP_UP" WARMUP_STEADY_S="$WS_W_STEADY" WARMUP_RAMP_DOWN_S="$WS_W_RAMP_DOWN" \
    MEASURE_RAMP_UP_S="$WS_M_RAMP_UP" MEASURE_STEADY_S="$WS_M_STEADY" MEASURE_RAMP_DOWN_S="$WS_M_RAMP_DOWN" \
    KILL_PORT_11211=1 \
    PERF_OUT="$odir/perf.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_webserving_w_perf2.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU
  odir="$rdir/webserving/offcpu"; mkoutdir "$odir"
  log "webserving offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    LOAD_SCALE="$WS_LOAD_MED" \
    WARMUP_RAMP_UP_S="$WS_W_RAMP_UP" WARMUP_STEADY_S="$WS_W_STEADY" WARMUP_RAMP_DOWN_S="$WS_W_RAMP_DOWN" \
    MEASURE_RAMP_UP_S="$WS_M_RAMP_UP" MEASURE_STEADY_S="$WS_M_STEADY" MEASURE_RAMP_DOWN_S="$WS_M_RAMP_DOWN" \
    KILL_PORT_11211=1 \
    OFFCPU_DATA="$odir/perf_offcpu.data" OFFCPU_TXT="$odir/perf_offcpu.txt" \
    -- run_webserving_offcpu.sh
}

# ── CloudSuite Data Caching ───────────────────────────────────────────
bench_datacaching() {
  local rdir="$1"
  local script_dir="$CS_DIR"

  log "=== CloudSuite Data Caching ===  BENCH_CPUSET=${BENCH_CPUSET}  (no CPU pinning)"

  # General latency / MPKI combined (3 load levels)
  for level in low med high; do
    local load_var="DC_LOAD_${level^^}"; local load="${!load_var}"
    local odir="$rdir/datacaching/general_${level}"; mkoutdir "$odir"
    log "datacaching general_${level} (RPS=${load})"
    run_exp "$script_dir" "$odir/run.log" \
      RPS_PER_CLIENT="$load" RUN_SECS="$DC_RUN_SECS" RUN_BASE_DIR="$odir" \
      KILL_PORT_11211=1 \
      -- run_cloudsuite_sim_logs.sh
  done

  # Uksplit (medium load)
  local odir="$rdir/datacaching/uksplit"; mkoutdir "$odir"
  log "datacaching uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    RPS_PER_CLIENT="$DC_LOAD_MED" RUN_SECS="$DC_RUN_SECS" RUN_BASE_DIR="$odir" \
    KILL_PORT_11211=1 \
    -- run_datacaching_uksplit.sh

  # Topdown TMA (medium load) — system-wide
  local odir="$rdir/datacaching/topdown"; mkoutdir "$odir"
  log "datacaching topdown"
  topdown_perf_bg "0-63" "$(( DC_RUN_SECS + 180 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    RPS_PER_CLIENT="$DC_LOAD_MED" RUN_SECS="$DC_RUN_SECS" RUN_BASE_DIR="$odir" \
    KILL_PORT_11211=1 \
    -- run_cloudsuite_sim_logs.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU (script prepends its own RUN_DIR to OFFCPU_DATA; just set RUN_BASE_DIR)
  odir="$rdir/datacaching/offcpu"; mkoutdir "$odir"
  log "datacaching offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    RPS_PER_CLIENT="$DC_LOAD_MED" RUN_SECS="$DC_RUN_SECS" RUN_BASE_DIR="$odir" \
    KILL_PORT_11211=1 \
    -- run_datacaching_offcpu.sh
}

# ── CloudSuite Data Serving ───────────────────────────────────────────
bench_dataserving() {
  local rdir="$1"
  local script_dir="$CS_DIR"

  log "=== CloudSuite Data Serving (Cassandra + YCSB) ===  BENCH_CPUSET=${BENCH_CPUSET}  (no CPU pinning)"

  # General latency + MPKI (3 load levels)
  for level in low med high; do
    local load_var="DS_LOAD_${level^^}"; local load="${!load_var}"
    local odir="$rdir/dataserving/general_${level}"; mkoutdir "$odir"
    log "dataserving general_${level} (TARGET_RPS=${load})"
    procstat_start "$odir/procstat.csv"
    local ps_pid=$_PROCSTAT_PID
    run_exp "$script_dir" "$odir/run.log" \
      TARGET_RPS="$load" RUN_SECS="$DS_RUN_SECS" RECORD_COUNT="$DS_RECORD_COUNT" \
      PERF_OUT="$odir/perf_mpki.csv" PERF_TS_FILE="$odir/ts.txt" \
      -- run_dataserving_w_perf.sh
    procstat_stop "$ps_pid"
  done

  # Uksplit (medium load)
  local odir="$rdir/dataserving/uksplit"; mkoutdir "$odir"
  log "dataserving uksplit"
  run_exp "$script_dir" "$odir/run.log" \
    TARGET_RPS="$DS_LOAD_MED" RUN_SECS="$DS_RUN_SECS" RECORD_COUNT="$DS_RECORD_COUNT" \
    PERF_OUT="$odir/perf_uksplit.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_dataserving_uksplit.sh

  # Topdown TMA (medium load) — system-wide; generous sleep covers DB population + run
  local odir="$rdir/dataserving/topdown"; mkoutdir "$odir"
  log "dataserving topdown"
  topdown_perf_bg "0-63" "$(( DS_RUN_SECS + 1800 ))" "$odir/perf_topdown.csv"
  local td_pid=$_TOPDOWN_PERF_PID
  run_exp "$script_dir" "$odir/run.log" \
    TARGET_RPS="$DS_LOAD_MED" RUN_SECS="$DS_RUN_SECS" RECORD_COUNT="$DS_RECORD_COUNT" \
    PERF_OUT="$odir/perf.csv" PERF_TS_FILE="$odir/ts.txt" \
    -- run_dataserving_w_perf.sh
  topdown_perf_stop "$td_pid"

  # Off-CPU
  odir="$rdir/dataserving/offcpu"; mkoutdir "$odir"
  log "dataserving offcpu"
  run_exp "$script_dir" "$odir/run.log" \
    TARGET_RPS="$DS_LOAD_MED" RUN_SECS="$DS_RUN_SECS" RECORD_COUNT="$DS_RECORD_COUNT" \
    OFFCPU_DATA="$odir/perf_offcpu.data" OFFCPU_TXT="$odir/perf_offcpu.txt" \
    -- run_dataserving_offcpu.sh
}

# ── Systemd install ───────────────────────────────────────────────────
install_service() {
  local script_abs; script_abs="$(realpath "$0")"
  log "Installing systemd service: ${SERVICE_NAME}"
  sudo tee "$SERVICE_FILE" > /dev/null <<EOF
[Unit]
Description=Microservice kernel mitigation benchmark queue
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
User=root
WorkingDirectory=${HOME_DIR}
ExecStart=/bin/bash ${script_abs}
StandardOutput=journal
StandardError=journal
TimeoutStartSec=0
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable "${SERVICE_NAME}"
  echo "Service installed. It will run on next boot."
  echo "To trigger immediately: sudo systemctl start ${SERVICE_NAME}"
  exit 0
}

# ── Main ──────────────────────────────────────────────────────────────
main() {
  if [[ "${1:-}" == "--install" ]]; then install_service; fi

  local kernel_tag; kernel_tag="$(detect_kernel_tag)"
  local ts; ts="$(date +%Y%m%d_%H%M%S)"
  local results_dir="${RESULTS_BASE}/${kernel_tag}_${ts}"
  mkdir -p "$results_dir"

  export MASTER_LOG="${results_dir}/master.log"
  touch "$MASTER_LOG"

  log "======================================================"
  log "Kernel: $(uname -r)  tag: ${kernel_tag}"
  log "Results: ${results_dir}"
  log "TEST_MODE: ${TEST_MODE}"
  log "BENCH_CPUSET: ${BENCH_CPUSET}  SERVICE_CPUSET: ${SERVICE_CPUSET}  CLIENT_CPU: ${CLIENT_CPU}"
  log "======================================================"
  uname -a          >> "$MASTER_LOG"
  cat /proc/cmdline >> "$MASTER_LOG"

  # Source DCPerf venv once (affects current shell)
  source_dcperf

  # Free stopped containers and unused volumes left over from any previous run.
  # Images are preserved here so hotel/social Docker pulls stay fast.
  log "Docker preflight prune (containers + volumes)"
  docker system prune -f --volumes >> "${MASTER_LOG}" 2>&1 || true

  [[ "$ENABLE_HOTEL"       == "1" ]] && bench_hotel       "$results_dir" || log "SKIP hotel"
  [[ "$ENABLE_SOCIAL"      == "1" ]] && bench_social      "$results_dir" || log "SKIP social"
  [[ "$ENABLE_TAO"         == "1" ]] && bench_tao         "$results_dir" || log "SKIP tao"
  [[ "$ENABLE_WIKI"        == "1" ]] && bench_wiki        "$results_dir" || log "SKIP wiki"
  [[ "$ENABLE_WEBSERVING"  == "1" ]] && bench_webserving  "$results_dir" || log "SKIP webserving"
  [[ "$ENABLE_DATACACHING" == "1" ]] && bench_datacaching "$results_dir" || log "SKIP datacaching"
  [[ "$ENABLE_DATASERVING" == "1" ]] && bench_dataserving "$results_dir" || log "SKIP dataserving"

  log "======================================================"
  log "All benchmarks for ${kernel_tag} complete."
  log "======================================================"

  local next; next="$(next_kernel_tag "$kernel_tag")"
  if [[ -n "$next" ]]; then
    local grub_entry="${GRUB_ENTRY[$next]}"
    log "Rebooting to next kernel: ${next}"
    log "  grub-reboot: ${grub_entry}"
    sudo grub-reboot "${grub_entry}"
    sudo reboot
  else
    log "All kernels complete. Experiment queue finished."
  fi
}

main "$@"
