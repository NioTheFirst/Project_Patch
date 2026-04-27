
#!/usr/bin/env bash
set -euo pipefail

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
NAME="ibrs_only_bin"
BDIR="${OUTROOT}/out-${NAME}"
CFG="${BDIR}/.config"
mkdir -p "$BDIR"

cfg_enable()  { "$KSRCDIR/scripts/config" --file "$1" --enable  "$2"; }
cfg_disable() { "$KSRCDIR/scripts/config" --file "$1" --disable "$2"; }
cfg_setstr()  { "$KSRCDIR/scripts/config" --file "$1" --set-str "$2" "$3"; }

kconfig_has() {
  local sym="$1"
  grep -R -n -m1 -E "^[[:space:]]*config[[:space:]]+${sym}([[:space:]]|$)" \
    "$KSRCDIR"/Kconfig* "$KSRCDIR"/arch/*/Kconfig* 2>/dev/null | grep -q .
}

disable_if_present() {
  local cfg="$1"; shift
  local s
  for s in "$@"; do
    if kconfig_has "$s"; then
      info "Disabling CONFIG_${s}"
      cfg_disable "$cfg" "$s" || true
    fi
  done
}

enable_if_present() {
  local cfg="$1"; shift
  local s
  for s in "$@"; do
    if kconfig_has "$s"; then
      info "Enabling CONFIG_${s}"
      cfg_enable "$cfg" "$s" || true
    fi
  done
}

assert_not_y() {
  local cfg="$1"; shift
  local s
  for s in "$@"; do
    if grep -qE "^CONFIG_${s}=y$" "$cfg"; then
      die "CONFIG_${s}=y still set"
    fi
  done
}

assert_yes() {
  local cfg="$1"; shift
  local s
  for s in "$@"; do
    grep -qE "^CONFIG_${s}=y$" "$cfg" || die "CONFIG_${s} is not y"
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
      if [[ "$sym" == "$k" ]]; then
        keep_it=1
        break
      fi
    done
    if [[ "$keep_it" -eq 0 ]]; then
      info "Disabling CONFIG_${sym}"
      cfg_disable "$cfg" "$sym" || true
    fi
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

# Keep your other mitigations off. Add spectre_bhi/spec_rstack_overflow too if present in your kernel.
BASE_OFF="pti=off mds=off tsx_async_abort=off mmio_stale_data=off gather_data_sampling=off \
spec_store_bypass_disable=off l1tf=off itlb_multihit=off retbleed=off spectre_bhi=off \
spec_rstack_overflow=off"

# IMPORTANT:
# - spectre_v2=ibrs selects IBRS for kernel Spectre v2 mitigation
# - spectre_v2_user=off disables user-task Spectre v2 mitigation policy
CMDLINE="${BASE_OFF} spectre_v2=ibrs spectre_v2_user=off console=ttyS0,115200"

info "Preparing ${NAME}"
cp "$KSRCDIR/base.config" "$CFG"

# Localversion and baked cmdline
"$KSRCDIR/scripts/config" --file "$CFG" --disable LOCALVERSION_AUTO || true
"$KSRCDIR/scripts/config" --file "$CFG" --set-str LOCALVERSION "-${NAME}" || true
"$KSRCDIR/scripts/config" --file "$CFG" --enable CMDLINE_BOOL || true
"$KSRCDIR/scripts/config" --file "$CFG" --set-str CMDLINE "$CMDLINE" || true

# Show what exists in this tree
show_matches

# Exact symbols for THIS tree
MUST_DISABLE=(
  MITIGATION_RETPOLINE
  MITIGATION_UNRET_ENTRY
  MITIGATION_CALL_DEPTH_TRACKING
  MITIGATION_IBPB_ENTRY
  MITIGATION_SRSO
  MITIGATION_RETBLEED
  MITIGATION_SPECTRE_BHI
)

MUST_ENABLE=(
  MITIGATION_SPECTRE_V2
  MITIGATION_IBRS_ENTRY
)

#disable_if_present "$CFG" "${MUST_DISABLE[@]}"
#enable_if_present  "$CFG" "${MUST_ENABLE[@]}"

#export KCONFIG_CONFIG="$CFG"
#run_olddefconfig

#disable_if_present "$CFG" "${MUST_DISABLE[@]}"
#enable_if_present  "$CFG" "${MUST_ENABLE[@]}"
#run_olddefconfigi

disable_all_mitigations_except "$CFG" "${MUST_ENABLE[@]}"
enable_if_present "$CFG" "${MUST_ENABLE[@]}"

export KCONFIG_CONFIG="$CFG"
run_olddefconfig

disable_all_mitigations_except "$CFG" "${MUST_ENABLE[@]}"
enable_if_present "$CFG" "${MUST_ENABLE[@]}"
run_olddefconfig

info "Checking for unexpected enabled mitigation symbols"
grep '^CONFIG_MITIGATION_' "$CFG" | \
  grep -v '^CONFIG_MITIGATION_SPECTRE_V2=y$' | \
  grep -v '^CONFIG_MITIGATION_IBRS_ENTRY=y$' && \
  die "Unexpected mitigation symbols still enabled"

assert_not_y "$CFG" "${MUST_DISABLE[@]}"
assert_yes "$CFG" "${MUST_ENABLE[@]}"

info "Final relevant config lines:"
#grep -nE '^(CONFIG_.*(RETPOLINE|IBRS|IBPB|STIBP|SPECTRE|RETBLEED|SRSO|UNRET|CALL_DEPTH).*)|^(# CONFIG_.*(RETPOLINE|IBRS|IBPB|STIBP|SPECTRE|RETBLEED|SRSO|UNRET|CALL_DEPTH) is not set)' \
#  "$CFG" || true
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
fi

info "DONE"
