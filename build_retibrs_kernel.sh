#!/usr/bin/env bash
set -euo pipefail

# build_retibrs_kernel.sh
#
# Builds a kernel with BOTH IBRS (runtime) AND retpoline (compile-time).
# This is the "belt and suspenders" Spectre v2 configuration and serves as
# the highest-overhead baseline in the four-kernel comparison study:
#
#   vuln           : no mitigations
#   retpoline_only : compile-time retpoline only
#   ibrs_only      : runtime IBRS only
#   retibrs        : IBRS + retpoline (this kernel)
#
# CONFIG enables:
#   MITIGATION_SPECTRE_V2   - master Spectre v2 gate
#   MITIGATION_IBRS_ENTRY   - sets IBRS MSR on kernel entry
#   MITIGATION_RETPOLINE    - replaces indirect branches with retpoline thunks
#
# Runtime cmdline: spectre_v2=ibrs
#   Kernel enters IBRS mode at every kernel entry; binary already uses retpoline
#   sequences for indirect branches at compile time.

die(){ echo "ERROR: $*" >&2; exit 1; }
info(){ echo "[INFO] $*" >&2; }

KSRCDIR="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$KSRCDIR/Makefile" ]] || die "Not a kernel source tree: $KSRCDIR"
[[ -f "$KSRCDIR/base.config" ]] || die "Missing $KSRCDIR/base.config"

if [[ ! -x "$KSRCDIR/scripts/config" ]]; then
  info "scripts/config missing; running make scripts"
  make -C "$KSRCDIR" scripts >/dev/null
fi

MODE="${MODE:-install}"   # install|deb
OUTROOT="$(cd "$KSRCDIR/.." && pwd)"
NAME="retibrs_bin"
BDIR="${OUTROOT}/out-${NAME}"
CFG="${BDIR}/.config"
mkdir -p "$BDIR"

cfg_enable()  { "$KSRCDIR/scripts/config" --file "$1" --enable  "$2"; }
cfg_disable() { "$KSRCDIR/scripts/config" --file "$1" --disable "$2"; }

kconfig_has() {
  local sym="$1"
  grep -R -n -m1 -E "^[[:space:]]*config[[:space:]]+${sym}([[:space:]]|$)" \
    "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* 2>/dev/null | grep -q .
}

disable_if_present() {
  local cfg="$1"; shift
  for s in "$@"; do
    if kconfig_has "$s"; then
      info "Disabling CONFIG_${s}"
      cfg_disable "$cfg" "$s" || true
    fi
  done
}

enable_if_present() {
  local cfg="$1"; shift
  for s in "$@"; do
    if kconfig_has "$s"; then
      info "Enabling CONFIG_${s}"
      cfg_enable "$cfg" "$s" || true
    fi
  done
}

assert_not_y() {
  local cfg="$1"; shift
  for s in "$@"; do
    if grep -qE "^CONFIG_${s}=y$" "$cfg"; then
      die "CONFIG_${s}=y still set — expected disabled"
    fi
  done
}

assert_yes() {
  local cfg="$1"; shift
  for s in "$@"; do
    grep -qE "^CONFIG_${s}=y$" "$cfg" || die "CONFIG_${s} is not y — expected enabled"
  done
}

all_mitigation_symbols() {
  grep -R -h -E '^[[:space:]]*config[[:space:]]+MITIGATION_' \
    "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* 2>/dev/null \
    | awk '{print $2}' \
    | sort -u
}

disable_all_mitigations_except() {
  local cfg="$1"; shift
  local keep=("$@")
  local sym keep_it
  for sym in $(all_mitigation_symbols); do
    keep_it=0
    for k in "${keep[@]}"; do
      [[ "$sym" == "$k" ]] && { keep_it=1; break; }
    done
    [[ "$keep_it" -eq 0 ]] && { info "Disabling CONFIG_${sym}"; cfg_disable "$cfg" "$sym" || true; }
  done
}

show_matches() {
  info "Spectre-related config symbols in tree:"
  grep -R -n -E '^[[:space:]]*config[[:space:]]+.*(RETPOLINE|IBRS|IBPB|STIBP|SPECTRE|RETBLEED|SRSO|UNRET|CALL_DEPTH)' \
    "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* 2>/dev/null || true
}

run_olddefconfig() {
  make -C "$KSRCDIR" O="$BDIR" olddefconfig >/dev/null
}

# Other mitigations left off so only Spectre v2 via IBRS+retpoline is active
BASE_OFF="pti=off mds=off tsx_async_abort=off mmio_stale_data=off gather_data_sampling=off \
spec_store_bypass_disable=off l1tf=off itlb_multihit=off retbleed=off spectre_bhi=off \
spec_rstack_overflow=off"

# spectre_v2=ibrs: runtime IBRS at kernel entry
# MITIGATION_RETPOLINE in config: compile-time retpoline for indirect branches
# spectre_v2_user=off: no user-task mitigation (isolating kernel-mode overhead)
CMDLINE="${BASE_OFF} spectre_v2=ibrs spectre_v2_user=off console=ttyS0,115200"

# Must be enabled: Spectre v2 gate + IBRS entry + retpoline
MUST_ENABLE=(
  MITIGATION_SPECTRE_V2
  MITIGATION_IBRS_ENTRY
  MITIGATION_RETPOLINE
)

# Must be disabled: everything else
MUST_DISABLE=(
  MITIGATION_UNRET_ENTRY
  MITIGATION_CALL_DEPTH_TRACKING
  MITIGATION_IBPB_ENTRY
  MITIGATION_SRSO
  MITIGATION_RETBLEED
  MITIGATION_SPECTRE_BHI
)

info "Preparing ${NAME}"
cp "$KSRCDIR/base.config" "$CFG"

"$KSRCDIR/scripts/config" --file "$CFG" --disable LOCALVERSION_AUTO || true
"$KSRCDIR/scripts/config" --file "$CFG" --set-str LOCALVERSION "-${NAME}" || true
"$KSRCDIR/scripts/config" --file "$CFG" --enable CMDLINE_BOOL || true
"$KSRCDIR/scripts/config" --file "$CFG" --set-str CMDLINE "$CMDLINE" || true

show_matches

# Disable everything, then enable what we want (run twice for Kconfig dependency convergence)
disable_all_mitigations_except "$CFG" "${MUST_ENABLE[@]}"
enable_if_present "$CFG" "${MUST_ENABLE[@]}"
export KCONFIG_CONFIG="$CFG"
run_olddefconfig

disable_all_mitigations_except "$CFG" "${MUST_ENABLE[@]}"
enable_if_present "$CFG" "${MUST_ENABLE[@]}"
run_olddefconfig

info "Checking for unexpected mitigation symbols"
grep '^CONFIG_MITIGATION_' "$CFG" | \
  grep -v '^CONFIG_MITIGATION_SPECTRE_V2=y$' | \
  grep -v '^CONFIG_MITIGATION_IBRS_ENTRY=y$' | \
  grep -v '^CONFIG_MITIGATION_RETPOLINE=y$' && \
  die "Unexpected mitigation symbols still enabled"

assert_not_y "$CFG" "${MUST_DISABLE[@]}"
assert_yes   "$CFG" "${MUST_ENABLE[@]}"

info "Final relevant config lines:"
grep -nE '^(CONFIG_MITIGATION_(RETPOLINE|UNRET_ENTRY|CALL_DEPTH_TRACKING|IBPB_ENTRY|IBRS_ENTRY|SRSO|RETBLEED|SPECTRE_BHI|SPECTRE_V2)=|# CONFIG_MITIGATION_(RETPOLINE|UNRET_ENTRY|CALL_DEPTH_TRACKING|IBPB_ENTRY|IBRS_ENTRY|SRSO|RETBLEED|SPECTRE_BHI|SPECTRE_V2) is not set)' "$CFG" || true

info "Building ${NAME}"
if command -v ccache >/dev/null 2>&1; then
  export CC="ccache gcc"
  export CXX="ccache g++"
fi

make -C "$KSRCDIR" -j"$(nproc)" O="$BDIR" bzImage modules

KREL="$(make -s -C "$KSRCDIR" O="$BDIR" kernelrelease)"
info "Built kernelrelease: $KREL"

if [[ "$MODE" == "deb" ]]; then
  make -C "$KSRCDIR" -j"$(nproc)" O="$BDIR" bindeb-pkg
else
  sudo make -C "$KSRCDIR" O="$BDIR" modules_install INSTALL_MOD_STRIP=1
  sudo make -C "$KSRCDIR" O="$BDIR" install
  sudo update-grub >/dev/null || true
  info "Installed. Boot via:"
  info "  sudo grub-reboot 'Advanced options for Ubuntu>Ubuntu, with Linux ${KREL}' && sudo reboot"
fi

# Spot-check both retpoline thunks and IBRS symbols
if [[ -f "$BDIR/vmlinux" ]]; then
  info "Symbol spot-checks (vmlinux):"
  nm -n "$BDIR/vmlinux" 2>/dev/null | grep -E '__x86_indirect_thunk|native_write_msr|x86_spec_ctrl_set' | head -n 20 || true
fi

info "DONE: ${NAME}"
