#!/usr/bin/env bash
set -euo pipefail
die(){ echo "ERROR: $*" >&2; exit 1; }
info(){ echo "[INFO] $*" >&2; }

KSRCDIR="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$KSRCDIR/Makefile" ]] || die "Not a kernel source tree: $KSRCDIR"
[[ -f "$KSRCDIR/base.config" ]] || die "Missing $KSRCDIR/base.config (zcat /proc/config.gz > base.config)"

if [[ ! -x "$KSRCDIR/scripts/config" ]]; then
  info "scripts/config missing; running: make scripts"
  make -C "$KSRCDIR" scripts >/dev/null
fi

MODE="${MODE:-install}"     # install|deb
CONSOLE="${CONSOLE:-console=ttyS0,115200}"
SYM="MITIGATION_RETPOLINE"

# Confirm symbol exists
grep -R -n -m1 -E "^[[:space:]]*config[[:space:]]+$SYM([[:space:]]|$)" \
  "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* >/dev/null 2>&1 \
  || die "CONFIG_${SYM} not found in this tree."

BASE_OFF="pti=off mds=off tsx_async_abort=off mmio_stale_data=off gather_data_sampling=off \
spec_store_bypass_disable=off l1tf=off itlb_multihit=off spectre_v2_user=off retbleed=off ${CONSOLE}"

CMD_RETP="${BASE_OFF} spectre_v2=retpoline"
CMD_IBRS="${BASE_OFF} spectre_v2=ibrs"
CMD_VULN="${BASE_OFF} spectre_v2=off nospectre_v1"

OUTROOT="$(cd "$KSRCDIR/.." && pwd)"

cfg_enable()  { "$KSRCDIR/scripts/config" --file "$1" --enable  "$2"; }
cfg_disable() { "$KSRCDIR/scripts/config" --file "$1" --disable "$2"; }
cfg_setstr()  { "$KSRCDIR/scripts/config" --file "$1" --set-str "$2" "$3"; }

# Force-off list (aggressive, because your base.config is debug-y)
DEBUG_FORCE_OFF=(
  DEBUG_KERNEL
  DEBUG_INFO
  DEBUG_INFO_DWARF4
  DEBUG_INFO_DWARF5
  DEBUG_INFO_REDUCED
  DEBUG_INFO_COMPRESSED
  DEBUG_INFO_COMPRESSED_NONE
  DEBUG_INFO_COMPRESSED_ZLIB
  DEBUG_INFO_COMPRESSED_ZSTD
  DEBUG_INFO_SPLIT
  DEBUG_INFO_BTF
  DEBUG_INFO_BTF_MODULES
  GDB_SCRIPTS
  PAHOLE_HAS_SPLIT_BTF
)

kconfig_has() {
  local sym="$1"
  grep -R -n -m1 -E "^[[:space:]]*config[[:space:]]+$sym([[:space:]]|$)" \
    "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* 2>/dev/null | grep -q .
}

force_debug_off() {
  local cfg="$1"
  for s in "${DEBUG_FORCE_OFF[@]}"; do
    kconfig_has "$s" || continue
    "$KSRCDIR/scripts/config" --file "$cfg" --disable "$s" || true
  done
}

assert_disabled() {
  local cfg="$1" sym="$2"
  if grep -qE "^CONFIG_${sym}=y$" "$cfg"; then
    return 1
  fi
  return 0
}

show_debug_state() {
  local cfg="$1"
  grep -nE '^(CONFIG_DEBUG_KERNEL|CONFIG_DEBUG_INFO|CONFIG_DEBUG_INFO_DWARF|CONFIG_DEBUG_INFO_BTF|CONFIG_PAHOLE_HAS_SPLIT_BTF|CONFIG_GDB_SCRIPTS)' \
    "$cfg" || true
}

show_selectors() {
  local sym="$1"
  info "Selectors for CONFIG_${sym} (first 120):"
  find "$KSRCDIR" -type f -name 'Kconfig*' -print0 \
    | xargs -0 grep -nE "select[[:space:]]+$sym([[:space:]]|$)" \
    | head -n 120 || true
}

run_olddefconfig() {
  local bdir="$1"
  make -C "$KSRCDIR" O="$bdir" olddefconfig >/dev/null
}

assert_mitigation_retpoline() {
  local cfg="$1" want="$2" # y|n
  if [[ "$want" == "y" ]]; then
    grep -qE "^CONFIG_${SYM}=y$" "$cfg" || die "Expected CONFIG_${SYM}=y"
  else
    if ! grep -qE "^(# CONFIG_${SYM} is not set|CONFIG_${SYM}=n)$" "$cfg"; then
      die "Expected CONFIG_${SYM} disabled"
    fi
  fi
}

assert_debug_off_hard() {
  local cfg="$1" who="$2"
  # Hard assertions
  for s in DEBUG_KERNEL DEBUG_INFO DEBUG_INFO_BTF PAHOLE_HAS_SPLIT_BTF GDB_SCRIPTS; do
    if kconfig_has "$s"; then
      if grep -qE "^CONFIG_${s}=y$" "$cfg"; then
        info "Debug still enabled after overrides for ${who}:"
        show_debug_state "$cfg"
        # Print selectors to help you nuke the root cause if something selects it.
        show_selectors "$s"
        die "CONFIG_${s}=y persists; cannot produce a no-debug kernel from this base.config without removing the selector."
      fi
    fi
  done
}

build_one() {
  local name="$1"; shift
  local cmdline="$1"; shift
  local want_retpoline="$1"; shift  # y|n

  local bdir="${OUTROOT}/out-${name}"
  mkdir -p "$bdir"
  local cfg="${bdir}/.config"

  info "==== Preparing config for ${name} ===="
  cp "$KSRCDIR/base.config" "$cfg"

  # Localversion
  "$KSRCDIR/scripts/config" --file "$cfg" --disable LOCALVERSION_AUTO || true
  "$KSRCDIR/scripts/config" --file "$cfg" --set-str LOCALVERSION "-${name}" || true

  # Baked cmdline
  "$KSRCDIR/scripts/config" --file "$cfg" --enable CMDLINE_BOOL || true
  "$KSRCDIR/scripts/config" --file "$cfg" --set-str CMDLINE "$cmdline" || true

  # Retpoline symbol
  if [[ "$want_retpoline" == "y" ]]; then
    cfg_enable "$cfg" "$SYM"
  else
    cfg_disable "$cfg" "$SYM"
  fi

  # Aggressive debug disable BEFORE and AFTER olddefconfig
  force_debug_off "$cfg"
  export KCONFIG_CONFIG="$cfg"
  info "Running olddefconfig (O=$bdir)"
  run_olddefconfig "$bdir"

  force_debug_off "$cfg"
  run_olddefconfig "$bdir"

  # Verify final states
  assert_mitigation_retpoline "$cfg" "$want_retpoline"
  assert_debug_off_hard "$cfg" "$name"

  info "==== Building ${name} (O=$bdir) ===="
  if command -v ccache >/dev/null 2>&1; then
    export CC="ccache gcc"
    export CXX="ccache g++"
  fi

  make -C "$KSRCDIR" -j"$(nproc)" O="$bdir" bzImage modules

  local krelease
  krelease="$(make -s -C "$KSRCDIR" O="$bdir" kernelrelease)"
  info "Built kernelrelease: $krelease"

  if [[ "$MODE" == "deb" ]]; then
    info "Packaging .deb for ${name}"
    make -C "$KSRCDIR" -j"$(nproc)" O="$bdir" bindeb-pkg
  else
    info "Installing ${name} into /boot"
    sudo make -C "$KSRCDIR" O="$bdir" modules_install INSTALL_MOD_STRIP=1
    sudo make -C "$KSRCDIR" O="$bdir" install
    sudo update-grub >/dev/null || true
  fi
}

info "=== Building 3 kernels using CONFIG_${SYM} (debug info OFF) ==="
info "MODE=$MODE"

#build_one "retpoline_bin" "$CMD_RETP" "y"
#build_one "ibrs_only_bin" "$CMD_IBRS" "n"
build_one "vuln_bin"      "$CMD_VULN" "n"

info "DONE."
