#!/usr/bin/env python3
"""
Analyze microservice benchmark results directory and report key statistics.

Expected directory layout (a single workload directory):
  general_{low,med,high}/run.log   - wrk2 (hotel/social) OR benchpress (tao/wiki)
  general_{low,med,high}/procstat.csv  - per-second CPU utilization
  mpki/perf_mpki.csv               - perf stat aggregate (instructions + branch-misses)
  mpki/run.log                     - wrk2 or benchpress run during MPKI measurement
  uksplit/perf_uksplit.csv         - per-CPU per-interval user/kernel cycle split
  uksplit/run.log                  - run during uksplit measurement
  offcpu/perf_offcpu.txt           - perf report (off-CPU profiling)
  offcpu/run.log                   - run during off-CPU measurement

Usage:
  python3 analyze_results.py <workload_dir> [--json]

Example:
  python3 analyze_results.py results/ibrs_only_bin_20260416_193747/hotel
  python3 analyze_results.py results/ibrs_only_bin_20260416_193747/tao
"""

import argparse
import json
import re
import sys
from pathlib import Path
from statistics import median


# ── time helpers ───────────────────────────────────────────────────────────────

def parse_wrk_time(s: str):
    """Convert wrk2 time string (e.g. '24.41ms', '2.09m', '41.02s') to ms."""
    s = s.strip()
    if s.endswith('ms'):
        return float(s[:-2])
    if s.endswith('us'):
        return float(s[:-2]) / 1000.0
    if s.endswith('m'):
        return float(s[:-1]) * 60_000.0
    if s.endswith('s'):
        return float(s[:-1]) * 1_000.0
    return None


def fmt_ms(ms):
    if ms is None:
        return 'N/A'
    if ms >= 60_000:
        return f"{ms / 60_000:.3f}m"
    if ms >= 1_000:
        return f"{ms / 1_000:.3f}s"
    if ms >= 1:
        return f"{ms:.3f}ms"
    return f"{ms * 1000:.1f}us"


def fmt_bytes_rate(b):
    for unit in ('B/s', 'KB/s', 'MB/s', 'GB/s'):
        if b < 1024:
            return f"{b:.2f} {unit}"
        b /= 1024
    return f"{b:.2f} TB/s"


# ── wrk2 run.log parser ────────────────────────────────────────────────────────

def parse_wrk_log(path: Path) -> dict:
    """Parse a wrk2 run.log; return stats with latency values in ms."""
    text = path.read_text(errors='replace')
    stats = {}

    percentiles = {}
    for m in re.finditer(r'^\s+([\d.]+)%\s+(\S+)\s*$', text, re.MULTILINE):
        pct = float(m.group(1))
        val_ms = parse_wrk_time(m.group(2))
        if val_ms is not None:
            percentiles[pct] = val_ms
    stats['percentiles'] = percentiles

    m = re.search(r'#\[Mean\s+=\s+([\d.]+),\s*StdDeviation\s+=\s+([\d.]+)\]', text)
    if m:
        stats['mean_ms'] = float(m.group(1))
        stats['stdev_ms'] = float(m.group(2))

    m = re.search(r'#\[Max\s+=\s+([\d.]+),\s*Total count\s+=\s+(\d+)\]', text)
    if m:
        stats['max_ms'] = float(m.group(1))
        stats['total_count'] = int(m.group(2))

    m = re.search(r'Requests/sec:\s+([\d.]+)', text)
    if m:
        stats['requests_per_sec'] = float(m.group(1))

    m = re.search(r'Transfer/sec:\s+([\d.]+)(\w+)', text)
    if m:
        val, unit = float(m.group(1)), m.group(2).upper()
        stats['transfer_per_sec_bytes'] = val * {
            'B': 1, 'KB': 1024, 'MB': 1024**2, 'GB': 1024**3
        }.get(unit, 1)

    m = re.search(r'(\d[\d,]*) requests in ([\d.]+)(\w+)', text)
    if m:
        stats['total_requests'] = int(m.group(1).replace(',', ''))
        dur = float(m.group(2))
        stats['duration_s'] = dur * {'s': 1, 'm': 60, 'h': 3600}.get(m.group(3), 1)

    m = re.search(
        r'Socket errors: connect (\d+), read (\d+), write (\d+), timeout (\d+)', text
    )
    if m:
        errs = {
            'connect': int(m.group(1)), 'read': int(m.group(2)),
            'write':   int(m.group(3)), 'timeout': int(m.group(4)),
        }
        if any(errs.values()):
            stats['socket_errors'] = errs

    return stats


# ── tao client log parser ─────────────────────────────────────────────────────

def parse_tao_client_log(path: Path) -> dict:
    """
    Parse a tao_bench client_*.log and extract the execution-phase ALL STATS table.

    The file always has two ALL STATS blocks: warmup first, then execution.
    Returns Totals row: avg, p50, p99, p99.9 latency (ms) and ops/sec.
    """
    text = path.read_text(errors='replace')
    sections = list(re.finditer(r'ALL STATS\n[=]+\n(.+?)(?=\n\n|\Z)', text, re.DOTALL))
    if not sections:
        return {}
    # Last section is the execution phase
    body = sections[-1].group(0)
    m = re.search(
        r'^Totals\s+([\d.]+)\s+[\d.]+\s+[\d.]+\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)',
        body, re.MULTILINE
    )
    if not m:
        return {}
    return {
        'ops_per_sec':     float(m.group(1)),
        'avg_latency_ms':  float(m.group(2)),
        'p50_latency_ms':  float(m.group(3)),
        'p99_latency_ms':  float(m.group(4)),
        'p999_latency_ms': float(m.group(5)),
    }


def _tao_client_latency(metrics_dir: Path) -> dict:
    """
    Aggregate latency across all client_*.log files in a benchmark_metrics directory.
    Averages avg/p50; takes max of p99/p99.9 (conservative for tail latency).
    """
    logs = sorted(metrics_dir.glob('client_*.log'))
    if not logs:
        return {}
    rows = [parse_tao_client_log(p) for p in logs]
    rows = [r for r in rows if r]
    if not rows:
        return {}
    n = len(rows)
    return {
        'avg_latency_ms':  sum(r['avg_latency_ms']  for r in rows) / n,
        'p50_latency_ms':  sum(r['p50_latency_ms']  for r in rows) / n,
        'p99_latency_ms':  max(r['p99_latency_ms']  for r in rows),
        'p999_latency_ms': max(r['p999_latency_ms'] for r in rows),
        'total_ops_sec':   sum(r['ops_per_sec']      for r in rows),
        'num_clients':     n,
    }


def _find_dcperf_dir(start: Path) -> Path | None:
    """Walk up from start looking for a sibling/ancestor DCPerf directory."""
    for p in [start, *start.parents]:
        candidate = p / 'DCPerf'
        if candidate.is_dir():
            return candidate
    return None


# ── CloudSuite DataCaching client log parser ──────────────────────────────────

def parse_datacaching_rps_log(path: Path) -> dict:
    """
    Parse a datacaching client*_rps.log file.

    Columns: unix_ts, timeDiff, rps, requests, gets, sets, hits, misses,
             avg_lat, 90th, 95th, 99th, std, min, max, avgGetSize

    The first data row has a large timeDiff (it is a wallclock summary, not a
    1-second interval) — skip rows where timeDiff > 100.
    Returns averaged stats over the steady-state seconds.
    """
    rpss: list[float] = []
    avg_lats: list[float] = []
    p90s: list[float] = []
    p95s: list[float] = []
    p99s: list[float] = []

    with path.open() as f:
        for line in f:
            line = line.strip()
            parts = line.split(',')
            if len(parts) < 12:
                continue
            try:
                time_diff = float(parts[1].strip())
                if time_diff > 100:
                    continue
                rpss.append(float(parts[2].strip()))
                avg_lats.append(float(parts[8].strip()))
                p90s.append(float(parts[9].strip()))
                p95s.append(float(parts[10].strip()))
                p99s.append(float(parts[11].strip()))
            except (ValueError, IndexError):
                continue

    if not rpss:
        return {}
    n = len(rpss)
    return {
        'avg_rps':        sum(rpss) / n,
        'avg_latency_ms': sum(avg_lats) / n,
        'avg_p90_ms':     sum(p90s) / n,
        'avg_p95_ms':     sum(p95s) / n,
        'avg_p99_ms':     sum(p99s) / n,
        'samples':        n,
    }


def _datacaching_latency(subdir: Path) -> dict:
    """
    Find datacaching_* subdirectory inside subdir, parse client RPS logs,
    and return aggregated latency/throughput stats.
    """
    run_dirs = sorted(subdir.glob('datacaching_*'))
    if not run_dirs:
        return {}
    run_dir = run_dirs[-1]

    client_logs = sorted(run_dir.glob('client*_rps.log'))
    if not client_logs:
        return {}

    rows = [parse_datacaching_rps_log(p) for p in client_logs]
    rows = [r for r in rows if r]
    if not rows:
        return {}

    nc = len(rows)
    return {
        'kind':           'datacaching',
        'total_rps':      sum(r['avg_rps'] for r in rows),
        'avg_latency_ms': sum(r['avg_latency_ms'] for r in rows) / nc,
        'p90_ms':         max(r['avg_p90_ms'] for r in rows),
        'p95_ms':         max(r['avg_p95_ms'] for r in rows),
        'p99_ms':         max(r['avg_p99_ms'] for r in rows),
        'samples':        max(r['samples'] for r in rows),
        'clients':        nc,
    }


# ── benchpress run.log parser (tao + wiki) ────────────────────────────────────

def parse_benchpress_log(path: Path):
    """
    Parse a benchpress run.log or bench.txt containing a 'Results Report:' line.

    Returns a dict on success, or None if the file is not benchpress output.
    Handles both tao_bench_standalone and oss_performance_mediawiki_mlp formats.
    """
    text = path.read_text(errors='replace')
    m = re.search(r'Results Report:\s*(\{.+\})', text)
    if not m:
        return None
    try:
        doc = json.loads(m.group(1))
    except json.JSONDecodeError:
        return None

    metrics = doc.get('metrics', {})
    result: dict = {
        'benchmark': doc.get('benchmark_name', ''),
        'run_id':    doc.get('run_id', ''),
        'score':     metrics.get('score'),
    }

    # ── TaoBench ──────────────────────────────────────────────────────────────
    if 'total_qps' in metrics:
        result['kind'] = 'tao'
        result['total_qps']          = metrics.get('total_qps', 0)
        result['fast_qps']           = metrics.get('fast_qps', 0)
        result['slow_qps']           = metrics.get('slow_qps', 0)
        result['hit_ratio']          = metrics.get('hit_ratio', 0)
        result['successful_instances'] = metrics.get('successful_instances', 0)
        result['num_data_points']    = metrics.get('num_data_points', 0)

    # ── MediaWiki ─────────────────────────────────────────────────────────────
    elif 'Combined' in metrics:
        combined = metrics['Combined']
        result['kind']               = 'wiki'
        result['wrk_rps']            = combined.get('Wrk RPS', 0)
        result['wrk_requests']       = combined.get('Wrk requests', 0)
        result['wrk_failed']         = combined.get('Wrk failed requests', 0)
        result['nginx_avg_ms']       = combined.get('Nginx avg time', 0) * 1000
        result['nginx_p50_ms']       = combined.get('Nginx P50 time', 0) * 1000
        result['nginx_p90_ms']       = combined.get('Nginx P90 time', 0) * 1000
        result['nginx_p95_ms']       = combined.get('Nginx P95 time', 0) * 1000
        result['nginx_p99_ms']       = combined.get('Nginx P99 time', 0) * 1000
        result['nginx_200']          = combined.get('Nginx 200', 0)
        result['nginx_404']          = combined.get('Nginx 404', 0)

    else:
        result['kind'] = 'benchpress'

    return result


def parse_run_log(path: Path) -> dict:
    """Auto-detect YCSB, benchpress, or wrk2 and parse accordingly."""
    ycsb = parse_ycsb_log(path)
    if ycsb is not None:
        return ycsb
    bp = parse_benchpress_log(path)
    if bp is not None:
        return bp
    return parse_wrk_log(path)


# ── procstat CSV parser ────────────────────────────────────────────────────────

def parse_procstat_csv(path: Path) -> dict:
    """
    Parse procstat.csv (ts_ms,util_pct) produced by the procstat_start helper.
    Returns avg, median, p95, and max CPU utilization percentages.
    """
    values = []
    with path.open() as f:
        for i, line in enumerate(f):
            if i == 0:
                continue
            line = line.strip()
            if not line:
                continue
            parts = line.split(',')
            if len(parts) >= 2:
                try:
                    values.append(float(parts[1]))
                except ValueError:
                    pass
    if not values:
        return {}
    s = sorted(values)
    n = len(s)
    return {
        'avg_pct':    sum(values) / n,
        'median_pct': s[n // 2],
        'p95_pct':    s[min(int(n * 0.95), n - 1)],
        'max_pct':    s[-1],
        'samples':    n,
    }


def _norm_perf_event(name: str) -> str:
    """
    Normalize perf event names to a canonical form.

    perf stat -x, sometimes emits hardware events in PMU-prefix format:
      cpu/cycle_activity.stalls_total/k  →  cycle_activity.stalls_total:k
    This function converts that to the :<modifier> form used by our lookups.
    """
    if name.startswith('cpu/') and name.count('/') == 2:
        inner = name[4:]
        event_part, modifier = inner.rsplit('/', 1)
        if modifier:
            return f"{event_part}:{modifier}"
        return event_part
    return name


# ── YCSB output parser (CloudSuite DataServing) ────────────────────────────────

def parse_ycsb_log(path: Path) -> dict:
    """
    Parse YCSB workload output (run.log containing [OVERALL], [READ], [UPDATE] lines).
    Returns a dict with kind='ycsb' and latency stats in ms, or None if not YCSB output.
    """
    text = path.read_text(errors='replace')
    if '[OVERALL]' not in text:
        return None

    stats: dict = {'kind': 'ycsb'}

    # Take the LAST OVERALL block (skip warmup's OVERALL if present)
    overall_matches = list(re.finditer(r'^\[OVERALL\], Throughput\(ops/sec\), ([\d.]+)', text, re.MULTILINE))
    if overall_matches:
        stats['throughput_ops_sec'] = float(overall_matches[-1].group(1))

    # Find position of last OVERALL block to extract only that section
    last_pos = overall_matches[-1].start() if overall_matches else 0
    section = text[last_pos:]

    def _get(op: str, metric: str) -> float | None:
        m = re.search(rf'^\[{op}\], {metric}, ([\d.]+)', section, re.MULTILINE)
        return float(m.group(1)) if m else None

    read_ops  = _get('READ',   'Operations')
    read_avg  = _get('READ',   r'AverageLatency\(us\)')
    read_p95  = _get('READ',   r'95thPercentileLatency\(us\)')
    read_p99  = _get('READ',   r'99thPercentileLatency\(us\)')
    upd_ops   = _get('UPDATE', 'Operations')
    upd_avg   = _get('UPDATE', r'AverageLatency\(us\)')
    upd_p95   = _get('UPDATE', r'95thPercentileLatency\(us\)')
    upd_p99   = _get('UPDATE', r'99thPercentileLatency\(us\)')

    if read_ops and upd_ops:
        total = read_ops + upd_ops
        # Weighted average latency; convert us → ms
        if read_avg is not None and upd_avg is not None:
            stats['avg_latency_ms'] = (read_avg * read_ops + upd_avg * upd_ops) / total / 1000
        # Conservative tail: max of read/update percentiles
        if read_p95 is not None and upd_p95 is not None:
            stats['p95_latency_ms'] = max(read_p95, upd_p95) / 1000
        if read_p99 is not None and upd_p99 is not None:
            stats['p99_latency_ms'] = max(read_p99, upd_p99) / 1000
        stats['total_ops'] = int(total)

    return stats if len(stats) > 1 else None


# ── mpki parser ────────────────────────────────────────────────────────────────

def parse_mpki_csv(path: Path) -> dict:
    """
    Parse perf_mpki.csv (perf stat -x, output) and compute branch MPKI and
    stalled-frontend per kilo-instruction.

    Handles two CSV formats emitted by perf stat:
      Aggregate (no -A, no -I):
        value,,event_name,time_enabled_ns,coverage%,,
      Per-CPU per-interval (-A -I <ms>):
        timestamp,CPU,value,,event_name,time_enabled_ns,coverage%,,

    Both formats are detected automatically.  Values are summed across all
    CPUs and intervals so aggregate MPKI is comparable across both modes.
    """
    events: dict = {}
    with path.open() as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            parts = line.split(',')
            if len(parts) < 3:
                continue
            try:
                val0 = parts[0].strip()
                if '.' in val0:
                    # Per-CPU per-interval: timestamp,CPU,value,,event,...
                    if len(parts) < 5:
                        continue
                    value = int(parts[2].strip())
                    event = parts[4].strip()
                else:
                    # Aggregate: value,,event,...
                    value = int(val0)
                    event = parts[2].strip()
                if event:
                    event = _norm_perf_event(event)
                    events[event] = events.get(event, 0) + value
            except (ValueError, IndexError):
                pass

    inst_k      = events.get('instructions:k',           0)
    bmiss_k     = events.get('branch-misses:k',          0)
    stall_fe_k  = (events.get('stalled-cycles-frontend:k', 0) or
                   events.get('cycle_activity.stalls_total:k', 0))
    inst_u      = events.get('instructions:u',           0)
    bmiss_u     = events.get('branch-misses:u',          0)
    stall_fe_u  = (events.get('stalled-cycles-frontend:u', 0) or
                   events.get('cycle_activity.stalls_total:u', 0))

    stats = {
        'instructions_k':  inst_k,
        'branch_misses_k': bmiss_k,
        'stalled_fe_k':    stall_fe_k,
        'instructions_u':  inst_u,
        'branch_misses_u': bmiss_u,
        'stalled_fe_u':    stall_fe_u,
    }
    if inst_k > 0:
        stats['mpki_k']        = bmiss_k    / inst_k * 1000
        stats['stall_fe_pki_k'] = stall_fe_k / inst_k * 1000
    if inst_u > 0:
        stats['mpki_u']        = bmiss_u    / inst_u * 1000
        stats['stall_fe_pki_u'] = stall_fe_u / inst_u * 1000

    return stats


# ── uksplit parser ─────────────────────────────────────────────────────────────

def parse_uksplit_csv(path: Path) -> dict:
    """
    Parse perf_uksplit.csv (perf stat -I -a -A -x, per-CPU interval data).

    CSV columns: timestamp,CPU,value,,event_name,time_enabled_ns,coverage%,,
    Sums each event across all CPUs and all intervals, then computes:
      - kernel vs user fraction for cycles and instructions
      - stalled-cycles-frontend and stalled-cycles-backend as % of total cycles
    """
    totals: dict[str, int] = {}
    with path.open() as f:
        for line in f:
            if not line.strip() or line.startswith('#'):
                continue
            parts = line.split(',')
            if len(parts) < 5:
                continue
            try:
                val_str = parts[2].strip()
                event   = _norm_perf_event(parts[4].strip())
                if val_str and event:
                    totals[event] = totals.get(event, 0) + int(val_str)
            except (ValueError, IndexError):
                pass

    c_u  = totals.get('cycles:u', 0)
    c_k  = totals.get('cycles:k', 0)
    i_u  = totals.get('instructions:u', 0)
    i_k  = totals.get('instructions:k', 0)
    sf_u = (totals.get('stalled-cycles-frontend:u', 0) or
            totals.get('cycle_activity.stalls_total:u', 0))
    sf_k = (totals.get('stalled-cycles-frontend:k', 0) or
            totals.get('cycle_activity.stalls_total:k', 0))
    sb_u = totals.get('stalled-cycles-backend:u',  0)
    sb_k = totals.get('stalled-cycles-backend:k',  0)

    stats: dict = {
        'cycles_u':        c_u,
        'cycles_k':        c_k,
        'instructions_u':  i_u,
        'instructions_k':  i_k,
        'stalled_fe_u':    sf_u,
        'stalled_fe_k':    sf_k,
        'stalled_be_u':    sb_u,
        'stalled_be_k':    sb_k,
        'context_switches': totals.get('context-switches', 0),
        'page_faults':      totals.get('page-faults',      0),
    }

    if c_u + c_k > 0:
        total_c = c_u + c_k
        stats['kernel_cycle_pct'] = c_k / total_c * 100
        stats['user_cycle_pct']   = c_u / total_c * 100

    if i_u + i_k > 0:
        total_i = i_u + i_k
        stats['kernel_instruction_pct'] = i_k / total_i * 100
        stats['user_instruction_pct']   = i_u / total_i * 100

    # Stall rates: stalled cycles as % of same-mode total cycles
    if c_k > 0:
        stats['stall_fe_k_pct'] = sf_k / c_k * 100
        stats['stall_be_k_pct'] = sb_k / c_k * 100
    if c_u > 0:
        stats['stall_fe_u_pct'] = sf_u / c_u * 100
        stats['stall_be_u_pct'] = sb_u / c_u * 100

    return stats


# ── TMA top-down parser ────────────────────────────────────────────────────────

def parse_topdown_csv(path: Path) -> dict:
    """
    Parse perf_topdown.csv collected with 9 Intel TMA counter events.

    Computes Level 1 (Retiring, Bad Speculation, Frontend Bound, Backend Bound)
    and Level 2 (Fetch Latency, Fetch Bandwidth, Memory Bound, Core Bound)
    using the standard Intel TMA formulas for Skylake (PIPELINE_WIDTH=4).

    Reference: Yasin (2014), Kanev et al. ISCA 2015.
    """
    totals: dict[str, int] = {}
    with path.open() as f:
        for line in f:
            if not line.strip() or line.startswith('#'):
                continue
            parts = line.split(',')
            if len(parts) < 5:
                continue
            try:
                val_str = parts[2].strip()
                event   = _norm_perf_event(parts[4].strip())
                if val_str and event:
                    totals[event] = totals.get(event, 0) + int(val_str)
            except (ValueError, IndexError):
                pass

    total_slots      = totals.get('topdown-total-slots', 0)
    fetch_bubbles    = totals.get('topdown-fetch-bubbles', 0)
    recovery_bubbles = totals.get('topdown-recovery-bubbles', 0)
    slots_issued     = totals.get('topdown-slots-issued', 0)
    slots_retired    = totals.get('topdown-slots-retired', 0)
    idq_0uops        = totals.get('idq_uops_not_delivered.cycles_0_uops_deliv.core', 0)
    stalls_mem       = totals.get('cycle_activity.stalls_mem_any', 0)
    bound_stores     = totals.get('exe_activity.bound_on_stores', 0)
    bound_0ports     = totals.get('exe_activity.exe_bound_0_ports', 0)

    if total_slots == 0:
        return {}

    PIPELINE_WIDTH = 4

    # Level 1 (fractions of total slots, sum ≈ 1.0)
    frontend_bound  = fetch_bubbles / total_slots
    bad_speculation = max(0.0, (slots_issued - slots_retired + recovery_bubbles) / total_slots)
    retiring        = slots_retired / total_slots
    backend_bound   = max(0.0, 1.0 - frontend_bound - bad_speculation - retiring)

    stats: dict = {
        'total_slots':       total_slots,
        'frontend_bound':    frontend_bound  * 100,
        'bad_speculation':   bad_speculation * 100,
        'retiring':          retiring        * 100,
        'backend_bound':     backend_bound   * 100,
    }

    # Level 2 Frontend (cycle domain: clks ≈ total_slots / PIPELINE_WIDTH)
    clks = total_slots / PIPELINE_WIDTH
    fetch_latency   = PIPELINE_WIDTH * idq_0uops / total_slots
    fetch_bandwidth = max(0.0, frontend_bound - fetch_latency)
    stats['fetch_latency']   = fetch_latency   * 100
    stats['fetch_bandwidth'] = fetch_bandwidth * 100

    # Level 2 Backend (cycle domain)
    if clks > 0:
        memory_bound = (stalls_mem + bound_stores) / clks
        core_bound   = max(0.0, backend_bound - memory_bound)
        stats['memory_bound'] = memory_bound * 100
        stats['core_bound']   = core_bound   * 100

    return stats


# ── offcpu / cycles profile parser ────────────────────────────────────────────

def parse_offcpu_txt(path: Path, top_n: int = 10) -> dict:
    """Parse perf report text output (perf_offcpu.txt)."""
    stats: dict = {}
    top_funcs = []

    with path.open(errors='replace') as f:
        for line in f:
            m = re.match(r'#\s*Total Lost Samples:\s*(\d+)', line)
            if m:
                stats['lost_samples'] = int(m.group(1))
                continue

            m = re.match(r"#\s*Samples:\s*(\S+)\s+of event\s+'(.+?)'", line)
            if m:
                stats['total_samples_str'] = m.group(1)
                stats['event'] = m.group(2)
                continue

            m = re.match(r'#\s*Event count \(approx\.\):\s*(\d+)', line)
            if m:
                stats['event_count'] = int(m.group(1))
                continue

            m = re.match(
                r'^\s+([\d.]+)%\s+([\d.]+)%\s+(\d+)\s+(\S+)\s+(\S+)\s+(.*)', line
            )
            if m:
                top_funcs.append({
                    'children_pct': float(m.group(1)),
                    'self_pct':     float(m.group(2)),
                    'samples':      int(m.group(3)),
                    'command':      m.group(4),
                    'shared_object': m.group(5),
                    'symbol':       m.group(6).strip(),
                })

    top_funcs.sort(key=lambda x: x['children_pct'], reverse=True)
    stats['top_functions'] = top_funcs[:top_n]
    return stats


# ── directory scanner ──────────────────────────────────────────────────────────

def analyze_directory(dirpath: Path) -> dict:
    """Scan a workload directory and return all parsed stats."""
    results: dict = {}

    dcperf_dir = _find_dcperf_dir(dirpath)

    for level in ('low', 'med', 'high'):
        subdir = dirpath / f'general_{level}'
        log = subdir / 'run.log'
        if not log.exists():
            continue
        entry = parse_run_log(log)
        # Enrich tao entries with per-client latency from benchmark_metrics
        if entry.get('kind') == 'tao' and dcperf_dir and entry.get('run_id'):
            metrics_dir = dcperf_dir / f"benchmark_metrics_{entry['run_id']}"
            if metrics_dir.is_dir():
                lat = _tao_client_latency(metrics_dir)
                if lat:
                    entry['latency'] = lat
        # Datacaching: override entry with aggregated client RPS stats
        dc_lat = _datacaching_latency(subdir)
        if dc_lat:
            entry = dc_lat
        procstat = subdir / 'procstat.csv'
        if procstat.exists():
            entry['cpu'] = parse_procstat_csv(procstat)
        results[f'general_{level}'] = entry

    # If no dedicated mpki/perf_mpki.csv, fall back to general_med/perf_mpki.csv
    if not (dirpath / 'mpki' / 'perf_mpki.csv').exists():
        fallback = dirpath / 'general_med' / 'perf_mpki.csv'
        if fallback.exists():
            entry = {'perf': parse_mpki_csv(fallback)}
            run_log = dirpath / 'general_med' / 'run.log'
            if run_log.exists():
                parsed = parse_run_log(run_log)
                if parsed:
                    entry['run'] = parsed
            results['mpki'] = entry

    for key, subdir_name, csv_name, csv_parser in [
        ('mpki',    'mpki',    'perf_mpki.csv',    parse_mpki_csv),
        ('uksplit', 'uksplit', 'perf_uksplit.csv',  parse_uksplit_csv),
    ]:
        d = dirpath / subdir_name
        if not d.exists():
            continue
        entry: dict = {}
        csv_path = d / csv_name
        # Datacaching stores uksplit CSV in a nested datacaching_uksplit_* subdir
        if not csv_path.exists() and key == 'uksplit':
            nested = sorted(d.glob('datacaching_uksplit_*/perf_uksplit_datacaching_server_cpus_*.csv'))
            if nested:
                csv_path = nested[0]
        if csv_path.exists():
            entry['perf'] = csv_parser(csv_path)
        # Prefer bench.txt (benchpress) over run.log; fall back to run.log
        for log_name in ('bench.txt', 'run.log'):
            log_path = d / log_name
            if log_path.exists():
                parsed = parse_run_log(log_path)
                if parsed:
                    entry['run'] = parsed
                    break
        if entry:
            results[key] = entry

    topdown_dir = dirpath / 'topdown'
    if topdown_dir.exists():
        td_csv = topdown_dir / 'perf_topdown.csv'
        if td_csv.exists():
            results['topdown'] = parse_topdown_csv(td_csv)

    offcpu_dir = dirpath / 'offcpu'
    if offcpu_dir.exists():
        entry = {}
        txt = offcpu_dir / 'perf_offcpu.txt'
        if txt.exists():
            entry['perf'] = parse_offcpu_txt(txt)
        for log_name in ('bench.txt', 'run.log'):
            log_path = offcpu_dir / log_name
            if log_path.exists():
                parsed = parse_run_log(log_path)
                if parsed:
                    entry['run'] = parsed
                    break
        if entry:
            results['offcpu'] = entry

    return results


# ── text output ────────────────────────────────────────────────────────────────

SEP = '─' * 62
KEY_PCTS = (50.0, 75.0, 90.0, 99.0, 99.9, 99.99)


def print_cpu_util(cpu: dict, indent: str = '  '):
    if not cpu:
        return
    print(f"{indent}  CPU util  avg {cpu['avg_pct']:.1f}%  "
          f"median {cpu['median_pct']:.1f}%  "
          f"p95 {cpu['p95_pct']:.1f}%  "
          f"max {cpu['max_pct']:.1f}%"
          f"  ({cpu['samples']} samples)")


def print_wrk_latency(stats: dict, indent: str = '  '):
    pcts = stats.get('percentiles', {})
    for p in KEY_PCTS:
        if p in pcts:
            label = f"p{p:g}"
            print(f"{indent}  {label:<8} {fmt_ms(pcts[p])}")
    if 'mean_ms' in stats:
        print(f"{indent}  {'mean':<8} {fmt_ms(stats['mean_ms'])}"
              f"  (stdev {fmt_ms(stats.get('stdev_ms'))})")
    if 'max_ms' in stats:
        print(f"{indent}  {'max':<8} {fmt_ms(stats['max_ms'])}")
    if 'requests_per_sec' in stats:
        print(f"{indent}  {'RPS':<8} {stats['requests_per_sec']:.1f}")
    if 'transfer_per_sec_bytes' in stats:
        print(f"{indent}  {'tput':<8} {fmt_bytes_rate(stats['transfer_per_sec_bytes'])}")
    if 'socket_errors' in stats:
        e = stats['socket_errors']
        print(f"{indent}  ERRORS  connect={e['connect']} read={e['read']}"
              f" write={e['write']} timeout={e['timeout']}")


def print_tao_stats(stats: dict, indent: str = '  '):
    score = stats.get('score')
    print(f"{indent}  score          {score:.4f}" if score is not None else f"{indent}  score  N/A")
    print(f"{indent}  total_qps      {stats.get('total_qps', 0):,.1f}")
    print(f"{indent}  fast_qps       {stats.get('fast_qps', 0):,.1f}")
    print(f"{indent}  slow_qps       {stats.get('slow_qps', 0):,.1f}")
    hit = stats.get('hit_ratio')
    if hit is not None:
        print(f"{indent}  hit_ratio      {hit:.4f}  ({hit*100:.2f}%)")
    ok = stats.get('successful_instances', 0)
    print(f"{indent}  instances      {ok} successful")
    lat = stats.get('latency', {})
    if lat:
        nc = lat.get('num_clients', '')
        nc_str = f"  ({nc} clients)" if nc else ''
        print(f"{indent}  -- client latency{nc_str} --")
        print(f"{indent}  {'avg':<8} {fmt_ms(lat['avg_latency_ms'])}")
        print(f"{indent}  {'p50':<8} {fmt_ms(lat['p50_latency_ms'])}")
        print(f"{indent}  {'p99':<8} {fmt_ms(lat['p99_latency_ms'])}")
        print(f"{indent}  {'p99.9':<8} {fmt_ms(lat['p999_latency_ms'])}")


def print_wiki_stats(stats: dict, indent: str = '  '):
    score = stats.get('score')
    print(f"{indent}  score          {score:.4f}" if score is not None else f"{indent}  score  N/A")
    print(f"{indent}  Wrk RPS        {stats.get('wrk_rps', 0):.1f}")
    req  = stats.get('wrk_requests', 0)
    fail = stats.get('wrk_failed', 0)
    print(f"{indent}  Wrk requests   {req:,}  (failed {fail:,}"
          f"  {fail/req*100:.1f}%)" if req else f"{indent}  Wrk requests   0")
    for label, key in [('Nginx avg', 'nginx_avg_ms'), ('Nginx p50', 'nginx_p50_ms'),
                        ('Nginx p90', 'nginx_p90_ms'), ('Nginx p95', 'nginx_p95_ms'),
                        ('Nginx p99', 'nginx_p99_ms')]:
        val = stats.get(key)
        if val is not None:
            print(f"{indent}  {label:<12} {fmt_ms(val)}")
    n200 = stats.get('nginx_200', 0)
    n404 = stats.get('nginx_404', 0)
    if n200 or n404:
        print(f"{indent}  Nginx 200={n200:,}  404={n404:,}")


def print_ycsb_stats(stats: dict, indent: str = '  '):
    if 'throughput_ops_sec' in stats:
        print(f"{indent}  {'tput':<8} {stats['throughput_ops_sec']:,.1f} ops/sec")
    if 'avg_latency_ms' in stats:
        print(f"{indent}  {'avg':<8} {fmt_ms(stats['avg_latency_ms'])}")
    if 'p95_latency_ms' in stats:
        print(f"{indent}  {'p95':<8} {fmt_ms(stats['p95_latency_ms'])}")
    if 'p99_latency_ms' in stats:
        print(f"{indent}  {'p99':<8} {fmt_ms(stats['p99_latency_ms'])}")
    if 'total_ops' in stats:
        print(f"{indent}  {'ops':<8} {stats['total_ops']:,}")


def print_datacaching_stats(stats: dict, indent: str = '  '):
    print(f"{indent}  total_rps      {stats.get('total_rps', 0):,.1f}"
          f"  ({stats.get('clients', 0)} clients × {stats.get('samples', 0)} samples)")
    print(f"{indent}  {'avg':<8} {fmt_ms(stats.get('avg_latency_ms'))}")
    print(f"{indent}  {'p90':<8} {fmt_ms(stats.get('p90_ms'))}")
    print(f"{indent}  {'p95':<8} {fmt_ms(stats.get('p95_ms'))}")
    print(f"{indent}  {'p99':<8} {fmt_ms(stats.get('p99_ms'))}")


def print_topdown_results(stats: dict):
    """Print Intel TMA Level 1+2 breakdown (% of pipeline slots / cycles)."""
    print(f"\n{SEP}")
    print("  TOP-DOWN MICROARCH ANALYSIS  (Intel TMA, Skylake, 4-wide)")
    print(SEP)
    if not stats:
        print("  (no data)")
        return

    slots = stats.get('total_slots', 0)
    print(f"  total slots measured : {slots:,}")
    print()

    # Level 1
    fe  = stats.get('frontend_bound',  0.0)
    bs  = stats.get('bad_speculation', 0.0)
    re  = stats.get('retiring',        0.0)
    be  = stats.get('backend_bound',   0.0)
    print(f"  Level 1  (% of all pipeline slots)")
    print(f"    Retiring          {re:6.1f}%")
    print(f"    Bad Speculation   {bs:6.1f}%")
    print(f"    Frontend Bound    {fe:6.1f}%")
    print(f"    Backend Bound     {be:6.1f}%")
    print(f"    ─────────────────────────────")
    print(f"    Sum               {re+bs+fe+be:6.1f}%")
    print()

    # Level 2 Frontend
    fl = stats.get('fetch_latency',   0.0)
    fb = stats.get('fetch_bandwidth', 0.0)
    print(f"  Level 2  Frontend (% of all slots)")
    print(f"    Fetch Latency     {fl:6.1f}%")
    print(f"    Fetch Bandwidth   {fb:6.1f}%")
    print()

    # Level 2 Backend
    mb = stats.get('memory_bound', None)
    cb = stats.get('core_bound',   None)
    if mb is not None:
        print(f"  Level 2  Backend (% of core cycles)")
        print(f"    Memory Bound      {mb:6.1f}%")
        print(f"    Core Bound        {cb:6.1f}%")


def print_general_entry(stats: dict, label: str):
    kind = stats.get('kind', '')
    print(SEP)
    print(f"  {label}")
    print(SEP)
    if kind == 'tao':
        print_tao_stats(stats)
    elif kind == 'wiki':
        print_wiki_stats(stats)
    elif kind == 'datacaching':
        print_datacaching_stats(stats)
    elif kind == 'ycsb':
        print_ycsb_stats(stats)
    else:
        print_wrk_latency(stats)
    if 'cpu' in stats:
        print_cpu_util(stats['cpu'])


def print_results(results: dict, dirpath: Path):
    print(f"\nResults: {dirpath}\n")

    # ── Latency / score at three load levels ──────────────────────────────────
    for level in ('low', 'med', 'high'):
        key = f'general_{level}'
        if key not in results:
            continue
        print_general_entry(results[key], f"LOAD [{level.upper()}]")

    # ── Branch MPKI ───────────────────────────────────────────────────────────
    if 'mpki' in results:
        print(f"\n{SEP}")
        print("  BRANCH MPKI  (branch-misses per 1000 instructions)")
        print(SEP)
        p = results['mpki'].get('perf', {})
        if 'mpki_k' in p:
            print(f"  kernel  MPKI  {p['mpki_k']:.3f}")
            print(f"    branch-misses  {p['branch_misses_k']:>22,}")
            print(f"    instructions   {p['instructions_k']:>22,}")
        if 'stall_fe_pki_k' in p:
            print(f"  kernel  stall/KI  {p['stall_fe_pki_k']:.3f}")
            print(f"    stalled:k      {p['stalled_fe_k']:>22,}")
        if 'mpki_u' in p:
            print(f"  user    MPKI  {p['mpki_u']:.3f}")
            print(f"    branch-misses  {p['branch_misses_u']:>22,}")
            print(f"    instructions   {p['instructions_u']:>22,}")
        if 'stall_fe_pki_u' in p:
            print(f"  user    stall/KI  {p['stall_fe_pki_u']:.3f}")
            print(f"    stalled:u      {p['stalled_fe_u']:>22,}")
        run = results['mpki'].get('run', {})
        if run:
            kind = run.get('kind', '')
            print("  Benchmark (during MPKI run):")
            if kind == 'tao':
                print_tao_stats(run, indent='  ')
            elif kind == 'wiki':
                print_wiki_stats(run, indent='  ')
            elif run.get('percentiles'):
                print_wrk_latency(run, indent='  ')

    # ── User/Kernel split + stalled cycles ────────────────────────────────────
    if 'uksplit' in results:
        print(f"\n{SEP}")
        print("  USER / KERNEL SPLIT  (summed across all CPUs × intervals)")
        print(SEP)
        p = results['uksplit'].get('perf', {})

        if 'kernel_cycle_pct' in p:
            print(f"  cycles       kernel {p['kernel_cycle_pct']:.2f}%  "
                  f"user {p['user_cycle_pct']:.2f}%")
            print(f"    cycles:k   {p['cycles_k']:>26,}")
            print(f"    cycles:u   {p['cycles_u']:>26,}")

        if 'kernel_instruction_pct' in p:
            print(f"  instrs       kernel {p['kernel_instruction_pct']:.2f}%  "
                  f"user {p['user_instruction_pct']:.2f}%")
            print(f"    instrs:k   {p['instructions_k']:>26,}")
            print(f"    instrs:u   {p['instructions_u']:>26,}")

        if p.get('stalled_fe_k') or p.get('stalled_fe_u'):
            print(f"  stall-total  kernel {p.get('stall_fe_k_pct', 0):.2f}% of cycles:k  "
                  f"user {p.get('stall_fe_u_pct', 0):.2f}% of cycles:u")
            print(f"    stalled:k  {p['stalled_fe_k']:>26,}")
            print(f"    stalled:u  {p['stalled_fe_u']:>26,}")

        if p.get('stalled_be_k') or p.get('stalled_be_u'):
            print(f"  stall-backend   kernel {p.get('stall_be_k_pct', 0):.2f}% of cycles:k  "
                  f"user {p.get('stall_be_u_pct', 0):.2f}% of cycles:u")
            print(f"    stall-be:k {p['stalled_be_k']:>26,}")
            print(f"    stall-be:u {p['stalled_be_u']:>26,}")

        if p.get('context_switches'):
            print(f"  context-switches  {p['context_switches']:,}")
        if p.get('page_faults'):
            print(f"  page-faults       {p['page_faults']:,}")

        run = results['uksplit'].get('run', {})
        if run:
            kind = run.get('kind', '')
            print("  Benchmark (during uksplit run):")
            if kind == 'tao':
                print_tao_stats(run, indent='  ')
            elif kind == 'wiki':
                print_wiki_stats(run, indent='  ')
            elif run.get('percentiles'):
                print_wrk_latency(run, indent='  ')

    # ── Top-Down Microarchitecture Analysis ──────────────────────────────────
    if 'topdown' in results:
        print_topdown_results(results['topdown'])

    # ── Off-CPU profile ───────────────────────────────────────────────────────
    if 'offcpu' in results:
        print(f"\n{SEP}")
        print("  OFF-CPU PROFILE  (perf record --off-cpu)")
        print(SEP)
        p = results['offcpu'].get('perf', {})
        if 'total_samples_str' in p:
            print(f"  total samples   {p['total_samples_str']}")
        if 'event_count' in p:
            print(f"  event count     {p['event_count']:,}")
        if 'lost_samples' in p:
            print(f"  lost samples    {p['lost_samples']:,}")
        top = p.get('top_functions', [])
        if top:
            print(f"  top functions (by children %):")
            print(f"  {'children%':>10}  {'self%':>6}  command     symbol")
            print(f"  {'─'*10}  {'─'*6}  {'─'*10}  {'─'*30}")
            for fn in top:
                sym = fn['symbol']
                if len(sym) > 50:
                    sym = sym[:47] + '...'
                print(f"  {fn['children_pct']:>9.2f}%  {fn['self_pct']:>5.2f}%"
                      f"  {fn['command']:<10}  {sym}")
        run = results['offcpu'].get('run', {})
        if run:
            kind = run.get('kind', '')
            print("  Benchmark (during off-CPU run):")
            if kind == 'tao':
                print_tao_stats(run, indent='  ')
            elif kind == 'wiki':
                print_wiki_stats(run, indent='  ')
            elif run.get('percentiles'):
                print_wrk_latency(run, indent='  ')

    print()


# ── main ───────────────────────────────────────────────────────────────────────

def main():
    ap = argparse.ArgumentParser(
        description='Report benchmark stats from a workload results directory.',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    ap.add_argument('directory', help='Path to workload results directory')
    ap.add_argument('--json', action='store_true',
                    help='Emit JSON instead of human-readable text')
    args = ap.parse_args()

    dirpath = Path(args.directory).resolve()
    if not dirpath.is_dir():
        print(f"error: {dirpath} is not a directory", file=sys.stderr)
        sys.exit(1)

    results = analyze_directory(dirpath)

    if not results:
        print(f"error: no recognized benchmark files found in {dirpath}",
              file=sys.stderr)
        sys.exit(1)

    if args.json:
        json.dump(results, sys.stdout, indent=2)
        print()
    else:
        print_results(results, dirpath)


if __name__ == '__main__':
    main()
