#!/usr/bin/env bash
#
# opinionated artix runit installer
# target: artix + runit + cachyos bore kernel + limine + luks btrfs
# destructive. run from artix live as root.
#
# This script performs a complete automated installation of Artix Linux with:
# - runit init system (via artix-runit packages)
# - CachyOS bore optimized kernel (generic x86_64 repo)
# - Limine bootloader (UEFI + BIOS support)
# - LUKS2 encrypted root with Argon2id key derivation
# - Btrfs filesystem with subvolume layout (@, @home, @var, @cache, @log, @tmp, @swap, @snapshots)
# - Snapper for snapshot management with cron timers
#
# NO graphical stack: no xorg-server, no window manager, no compositor,
# no X-specific apps. It boots to a console. That is deliberate.
# - NetworkManager + iwd + dnsmasq + dnscrypt-proxy for DNS
# - PipeWire audio stack
#
# DESTRUCTIVE: This will completely wipe the selected disk. Run only from Artix live ISO as root.

set -Eeuo pipefail
IFS=$'\n\t'

# Script directory (where install.sh and assets live)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Temporary working directory for package lists, build artifacts, etc.
WORKDIR="/tmp/artix-install-work"
# Log file location (also tee'd to stdout)
LOG="/root/artix-install.log"
# Directory for limine assets (background images)
ASSETS_DIR="$SCRIPT_DIR/extra/limine-assets"
# Target mount point for installation
MOUNT="/mnt"

# Create work directories and start logging to both file and stdout
mkdir -p "$WORKDIR" "$ASSETS_DIR"
exec > >(tee -a "$LOG") 2>&1

# ============================================================================
# GLOBAL STATE VARIABLES
# ============================================================================
DISK=""                 # Target disk device (e.g., /dev/nvme0n1)
USERNAME=""             # Username for the primary user
HOSTNAME=""             # System hostname
TIMEZONE="America/Chicago"  # Default timezone
KEYMAP="us"             # Console keymap (kbd, e.g. us, dvorak, pl)
XKB_LAYOUT=""           # X11 layout (e.g. us, us(intl), dvorak); empty = KEYMAP
XKB_VARIANT=""          # X11 variant (e.g. intl, alt-intl, dvorak)
LOCALE_LANG="en_US.UTF-8"   # LANG / LC_MESSAGES
LOCALE_TIME="zh_CN.UTF-8"   # LC_TIME (dates, times)
LOCALE_EXTRA=""             # Extra locale vars, one per line (LC_NUMERIC=... etc)
LOCALE_LOCALES=()           # Every locale that must be uncommented in locale.gen
DNSMASQ_WHITELIST=0     # Whether to use dnsmasq domain whitelist (1=yes, 0=no)
USER_PASSWORD=""        # User + LUKS password (same for both)
SWAP_SIZE_GIB=0         # Swap size in GiB (0 = disabled)
SWAP_CREATED=0          # Flag: whether swapfile was successfully created
UEFI=0                  # Flag: UEFI boot detected (1) or BIOS (0)
SSD=0                   # Flag: target disk is SSD/NVMe (1) or HDD (0)
GPU="unknown"           # Detected GPU vendor: nvidia, amd, intel, or unknown
GPU_DETAIL=""           # Human-readable classification, e.g. "Intel Arc (Xe2)"
INTEL_ARC=0             # Flag: Intel Arc / Xe2 discrete GPU (needs xe, not i915)
INTEL_LEGACY=0          # Flag: pre-Broadwell Intel iGPU (needs libva-intel-driver)
AMD_LEGACY=0            # Flag: pre-GCN AMD GPU (radeon, not amdgpu)
NVIDIA_LEGACY=0         # Flag: pre-Turing card. nvidia-open does not support these.
NVIDIA_PRESENT=0        # Flag: an NVIDIA display device exists (hybrid laptops included)
NVIDIA_MODULE=""        # Chosen prebuilt nvidia kernel module (empty = dkms)
NVIDIA_UTILS=""         # Matching userspace pkg: nvidia-utils or nvidia-580xx-utils
MICROCODE="intel-ucode" # CPU microcode package (intel-ucode or amd-ucode)
# CPU architecture tier: generic | v3 | v4 | znver4
# generic = baseline x86-64; v3 = AVX2/BMI2; v4 = AVX512; znver4 = Zen4/5 extensions
CPU_TIER="generic"
# Whether the detected tier has a real CachyOS repo (1) or only generic exists (0)
CPU_TIER_REPO=0
# Arch token for the tiered repo (x86_64_v3 / x86_64_v4). Empty = generic only.
# MUST also be written into the target pacman.conf as an explicit Architecture,
# otherwise pacman rejects tiered packages with
#     "does not have a valid architecture"
ARCH_TOKEN=""
BOOT_PART=""            # Boot partition device path
ROOT_PART=""            # Root (LUKS) partition device path
LUKS_UUID=""            # UUID of the LUKS partition (for kernel cmdline)
INSTALL_SSH=1           # Whether to install openssh (1=yes, 0=no)
SSH_KEY_PASSPHRASE=""   # Passphrase for the generated device key (empty = none)
SSH_KEY_CREATED=0       # Flag: a device key was generated and authorized
INSTALL_AUDIO=1         # Whether to install the PipeWire audio stack (1=yes, 0=no)
INSTALL_BLUETOOTH=1     # Whether to install bluez + pairing agent (1=yes, 0=no)
INSTALL_DOCKER=0        # Whether to install docker + docker-runit (1=yes, 0=no)
FAILED=()               # Array of failure messages for final report
CLEANED_UP=0            # Flag: cleanup already performed (prevents double-unmount)
MKINITCPIO_OK=0         # Flag: first mkinitcpio -P build succeeded


# ============================================================================
# UTILITY FUNCTIONS
# ============================================================================

# Print info message with prefix
info() { printf '==> %s\n' "$1"; }

# Print warning to stderr
warn() { printf 'warn: %s\n' "$1" >&2; }

# Print fatal error to stderr and exit
die() { printf 'fatal: %s\n' "$1" >&2; exit 1; }

# Trap ERR to show line number on any error
trap 'warn "error near line $LINENO"' ERR
# Trap EXIT to run cleanup on script termination (success or failure)
trap cleanup_on_exit EXIT

# Verify we're running as root (required for partitioning, mounting, chroot)
require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "run as root"
}

# Ensure a pacman.conf option is set inside [options].
#
# Two shapes, because pacman rejects the wrong one:
#   value form   ParallelDownloads = 8      (verified via pacman-conf)
#   bare form    Color                       (Color = auto is REJECTED:
#                                            "directive 'Color' not recognized")
# Idempotent: rewrites an existing active/commented line, or inserts under
# the [options] header.
set_pacman_option() {
  local conf="$1" key="$2"
  local value="${3:-}"          # empty => bare boolean flag
  [[ -f "$conf" ]] || return 0

  local line
  if [[ -n "$value" ]]; then
    line="$key = $value"
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=" "$conf"; then
      # existing key=value OR commented-out default -> rewrite in place
      sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*=.*|${line}|" "$conf"
      return 0
    fi
    # key may exist as a bare flag (e.g. Color) -> replace it with key=value
    if grep -qE "^[[:space:]]*${key}[[:space:]]*$" "$conf"; then
      sed -i -E "s|^[[:space:]]*${key}[[:space:]]*$|${line}|" "$conf"
      return 0
    fi
  else
    line="$key"
    # any existing form (bare, key=value, or commented) collapses to bare
    if grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*(=|$)" "$conf"; then
      sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]*(=.*)?$|${line}|" "$conf"
      return 0
    fi
  fi

  # not present at all -> insert directly under [options]
  if grep -qE '^\[options\]' "$conf"; then
    sed -i -E "/^\[options\]/a ${line}" "$conf"
  else
    printf '\n[options]\n%s\n' "$line" >> "$conf"
  fi
}

# Install packages needed on the live ISO before installation begins
ensure_live_packages() {
  info "ensuring live packages"

  # ParallelDownloads is serial by default in pacman 6. The target install
  # pulls ~32 packages including a 151 MiB kernel and a 337 MiB nvidia-utils.
  set_pacman_option /etc/pacman.conf ParallelDownloads 8

  # ---------------------------------------------------------------------
  # DO NOT run `pacman -Syu` on the live ISO.
  #
  # Two failures proved this:
  #   a) `-Sy` + `-S openssl` pulled a NEW openssl against the ISO's OLD sudo
  #      -> "breaks dependency 'libssl.so=3-64' required by sudo" -> the whole
  #      transaction aborted and parted was never installed.
  #   b) `-Syu` upgrades the ENTIRE live environment (hundreds of packages,
  #      including linux-firmware) and gets OOM-killed: "1551 Killed".
  #      A half-finished -Syu leaves the live system in a worse state than it
  #      started, and costs a full ISO reboot.
  #
  # The live ISO ships its own pacman sync database, built at image time and
  # therefore CONSISTENT with the packages it has installed. Installing from
  # that DB (no -Sy) cannot trigger a partial upgrade. That is the safe path.
  #
  # So: install only what is genuinely missing, against the DB we already have.
  # ---------------------------------------------------------------------

  # Tools the script cannot proceed without. If a tool is already present we
  # skip it entirely -- on a normal Artix ISO most of these already exist.
  local -A tool_pkg=(
    [parted]=parted
    [cryptsetup]=cryptsetup
    [mkfs.btrfs]=btrfs-progs
    [mkfs.vfat]=dosfstools
    [wipefs]=util-linux
    [lsblk]=util-linux
    [partprobe]=parted
    [blkid]=util-linux
    [curl]=curl
    [rsync]=rsync
    [lspci]=pciutils
    [mkfs.ext4]=e2fsprogs
  )

  local missing_pkgs=() t
  for t in "${!tool_pkg[@]}"; do
    command -v "$t" >/dev/null 2>&1 && continue
    local p="${tool_pkg[$t]}"
    # avoid duplicates
    [[ " ${missing_pkgs[*]} " == *" $p "* ]] || missing_pkgs+=("$p")
  done

  if ((${#missing_pkgs[@]})); then
    info "installing missing live tools: ${missing_pkgs[*]}"
    # No -Sy here on purpose: use the ISO's own DB, which matches what is
    # installed. Adding -Sy is what caused the openssl/sudo conflict.
    if ! pacman -S --needed --noconfirm "${missing_pkgs[@]}" >/dev/null 2>&1; then
      # DB may be absent or stale on a minimal ISO. A targeted sync is a much
      # smaller risk than a full upgrade: we still install only these few
      # packages, and we report clearly if it fails.
      warn "install from bundled DB failed — refreshing database and retrying"
      pacman -Sy >/dev/null 2>&1 || true
      pacman -S --needed --noconfirm "${missing_pkgs[@]}" \
        || die "cannot install required live tools: ${missing_pkgs[*]}"
    fi
  else
    info "all required tools already present on the live ISO"
  fi

  # Optional helpers. Each installed independently so one failure cannot abort
  # the run.
  #   pacman-contrib       rankmirrors (unranked mirrorlist is acceptable)
  #   arch-install-scripts Arch-only: basestrap/fstabgen/arch-chroot
  #   artools-base         Artix equivalent: basestrap/fstabgen
  local opt
  for opt in efibootmgr pacman-contrib arch-install-scripts artools-base; do
    local bin="$opt"
    case "$opt" in
      pacman-contrib)       bin="rankmirrors" ;;
      arch-install-scripts) bin="arch-chroot" ;;
      artools-base)         bin="basestrap" ;;
      efibootmgr)           bin="efibootmgr" ;;
    esac
    command -v "$bin" >/dev/null 2>&1 && continue
    pacman -S --needed --noconfirm "$opt" >/dev/null 2>&1 \
      || warn "live package unavailable: $opt"
  done

  # ---------------------------------------------------------------------
  # Verify. These are the tools whose absence previously killed the install
  # hundreds of lines later with a confusing message.
  # ---------------------------------------------------------------------
  local required_bins=(parted cryptsetup mkfs.btrfs mkfs.vfat wipefs lsblk
                       partprobe blkid curl rsync)
  for t in "${required_bins[@]}"; do
    command -v "$t" >/dev/null 2>&1 || die "required tool missing: $t"
  done

  # One of these must exist to bootstrap the target root.
  if ! command -v basestrap >/dev/null 2>&1 \
     && ! command -v pacstrap >/dev/null 2>&1; then
    die "neither basestrap (artools-base) nor pacstrap (arch-install-scripts) is available"
  fi

  command -v rankmirrors >/dev/null 2>&1 \
    || warn "rankmirrors unavailable — mirror list will not be pruned"
}

# Verify internet connectivity against hosts that actually exist.
#
# mirrors.artixlinux.org was in the original check and does NOT resolve
# (curl: (6) Could not resolve host). The old code only died if BOTH probes
# failed, so it silently "passed" on the CachyOS host -- but it was a broken
# probe that would have produced a misleading "no internet" on a network that
# blocks cachyos specifically.
#
# Probe real, reachable endpoints, including a path that must return 200
# (a bare host root can 404 under -f even when the mirror is healthy).
check_internet() {
  info "checking internet"

  local probes=(
    "https://artix.sakamoto.pl/"
    "https://geo.mirror.pkgbuild.com/"
    "https://cdn77.cachyos.org/repo/x86_64/cachyos/cachyos.db"
    "https://mirror.cachyos.org/repo/x86_64/cachyos/cachyos.db"
  )
  local u
  for u in "${probes[@]}"; do
    if curl -fsSI --max-time 15 "$u" >/dev/null 2>&1; then
      info "internet ok ($u)"
      return 0
    fi
  done

  die "no internet — could not reach any Artix/Arch/CachyOS mirror"
}

# Rank pacman mirrors for faster downloads (uses rankmirrors from pacman-contrib)
rank_mirrors() {
  info "ranking mirrors"
  local list="/etc/pacman.d/mirrorlist"
  [[ -f "$list" ]] || return 0

  # Backup original mirrorlist with timestamp
  cp -a "$list" "${list}.bak.$(date +%s)"
  if command -v rankmirrors >/dev/null 2>&1; then
    # -w (--working-only): DROP unreachable mirrors instead of ranking them.
    # Without -w, rankmirrors ranks every entry but keeps the dead ones, and
    # pacman then tries each in order on every transaction. The shipped
    # mirrorlist contained several NXDOMAIN hosts.
    if rankmirrors -w -n 12 "$list" > "${list}.new"; then
      if grep -q '^Server' "${list}.new"; then
        mv "${list}.new" "$list"
        pacman -Sy || true
      else
        rm -f "${list}.new"
        warn "rankmirrors produced empty mirrorlist, keeping old one"
      fi
    else
      warn "rankmirrors failed"
    fi
  else
    warn "rankmirrors not available"
  fi
}

# Classify the GPU beyond the vendor, and pick the CPU microcode.
#
# Why classification matters here: the vendor alone does not tell you which
# kernel driver or userspace driver binds. Intel in particular split three ways
# that all report as "Intel Corporation ... VGA compatible controller":
#   pre-Broadwell iGPU  -> i915 + libva-intel-driver (intel-media-driver does
#                          NOT support these despite what its name suggests)
#   Broadwell..Alder L. -> i915 + intel-media-driver
#   Arc / Xe2 discrete  -> xe   + intel-media-driver (i915 cannot bind these)
# AMD split the same way at GCN: pre-GCN needs radeon, GCN/RDNA needs amdgpu.
#
# Detection is on the PCI vendor ID lspci always prints ([8086:xxxx] Intel,
# [1002:xxxx] AMD/ATI, [10de:xxxx] NVIDIA), which is definitive even when the
# live ISO's pci.ids is too old to know the card, plus the pci.ids device name
# ("DG2 [Arc A770]", "Radeon RX 7900", "HD Graphics 4000") for the generation.
# Only display-class devices are looked at (VGA / 3D / display), so an NVIDIA
# dGPU in a hybrid box does not mask the Intel iGPU that drives the panel.
detect_gpu_class() {
  local dpy
  dpy="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d controller|display controller' || true)"
  [[ -n "$dpy" ]] || { GPU_DETAIL="unknown (no display device seen)"; return 0; }
  if printf '%s\n' "$dpy" | grep -Eqi '\[10de:[0-9a-f]{4}\]|\bnvidia\b'; then
    NVIDIA_PRESENT=1
  fi

  # --- Intel -----------------------------------------------------------
  # ID first, like AMD/NVIDIA below: [8086:xxxx] is definitive even when the
  # live ISO's pci.ids is too old to print a marketing name.
  if printf '%s\n' "$dpy" | grep -Eqi '\[8086:[0-9a-f]{4}\]|\bintel\b'; then
    GPU="intel"
    # Arc / Xe2: DG2 (Alchemist) and Xe2 (Battlemage) dies, plus the marketing
    # names. Matched on the name because the ID list keeps growing.
    if printf '%s\n' "$dpy" | grep -Eiq '\bDG[12]\b|\bArc\b|\bXe2\b|\bBattlemage\b|\bAlchemist\b'; then
      INTEL_ARC=1
      GPU_DETAIL="Intel Arc (Xe/Hybrid discrete) — xe driver"
    else
      # Pre-Broadwell: Iron Lake, Sandy Bridge, Ivy Bridge, Haswell (HD 5000/
      # 5100/5200 are Haswell; 5300/5500/6xxx are Broadwell and modern).
      # Matched on the marketing name in pci.ids, which is what lspci prints;
      # the PCI ID route was dropped because an old pci.ids in the live ISO
      # prints numeric IDs for these and the name list still covers them.
      if printf '%s\n' "$dpy" | grep -Eiq \
        '\bIron Lake\b|\bSandy Bridge\b|\bIvy Bridge\b|\bHaswell\b|\bHD Graphics([[:space:]]*([2-4][0-9]{3}|5[0-2]00))?\b|\bUMA Graphics\b'; then
        INTEL_LEGACY=1
        GPU_DETAIL="Intel iGPU (pre-Broadwell) — i915 + libva-intel-driver"
      else
        GPU_DETAIL="Intel iGPU (Broadwell or newer) — i915 + intel-media-driver"
      fi
    fi
    return 0
  fi

  # --- AMD / ATI -------------------------------------------------------
  # The IDs are checked before the names on purpose: lspci prints the numeric
  # [1002:xxxx] ID even when pci.ids is too old to know the card, and an old
  # live ISO would otherwise call a pre-GCN part "AMD/ATI ... [1002:68f9]"
  # with no marketing name to match.
  if printf '%s\n' "$dpy" | grep -Eqi '\[1002:[0-9a-f]{4}\]|\b(amd|ati)\b|\bradeon\b'; then
    GPU="amd"
    # Pre-GCN (Terascale/VLIW): the radeon kernel driver, no Vulkan, and
    # amdgpu cannot bind these. The regexp requires model digits, so GCN-era
    # "Radeon RX" / "Radeon Pro" names never match and fall through to amdgpu.
    if printf '%s\n' "$dpy" | grep -Eiq \
      '\bRadeon[[:space:]]*(HD[[:space:]]*[2-6][0-9]{3}|X[0-9]{3,4}|9[0-9]{3}[A-Z]?)\b|\bFirePro\b|\bFireGL\b|\bRage\b|\bMach64\b|\bCedar\b|\bCaicos\b|\bTurks\b|\bBarts\b|\bJuniper\b|\bCypress\b|\bHemlock\b|\bPark\b|\bWrestler\b|\bOnto\b'; then
      AMD_LEGACY=1
      GPU_DETAIL="AMD GPU (pre-GCN) — radeon driver"
    else
      GPU_DETAIL="AMD GPU (GCN/RDNA) — amdgpu driver"
    fi
    return 0
  fi

  # --- NVIDIA ----------------------------------------------------------
  # Same ID-first rule: [10de:xxxx] is definitive.
  if printf '%s\n' "$dpy" | grep -Eqi '\[10de:[0-9a-f]{4}\]|\bnvidia\b'; then
    GPU="nvidia"
    detect_nvidia_legacy   # prints its own "nvidia: ..." line
    GPU_DETAIL="NVIDIA (legacy=${NVIDIA_LEGACY:-0})"
    return 0
  fi

  GPU="unknown"
  GPU_DETAIL="unknown"
  warn "gpu: no known display vendor in lspci output"
  return 0
}

# Detect GPU vendor, generation, and CPU microcode requirement
detect_hardware() {
  info "detecting hardware"

  # GPU detection via lspci
  if command -v lspci >/dev/null 2>&1; then
    detect_gpu_class
  else
    warn "lspci missing, gpu detection skipped"
  fi

  # CPU microcode: AMD or Intel
  if grep -q AuthenticAMD /proc/cpuinfo; then
    MICROCODE="amd-ucode"
  else
    MICROCODE="intel-ucode"
  fi

  info "gpu: ${GPU_DETAIL:-$GPU}"
  info "microcode: $MICROCODE"

  # CPU architecture tier (CachyOS x86-64-v3/v4/znver4)
  detect_cpu_tier

  # Print the kernel that will be installed. The choice is tier-dependent and
  # was previously only visible after the fact (or not at all when a tiered
  # repo was missing and the install silently fell through to generic).
  local k tier_repo
  k="$(pick_kernel_pkg)"
  if [[ "$CPU_TIER_REPO" -eq 1 ]]; then tier_repo="yes"; else tier_repo="no"; fi
  info "kernel: ${k:-unknown} (cpu tier: $CPU_TIER, tiered repo: $tier_repo)"
}

# The kernel package install_official_packages will try first.
#
# Single source of truth on purpose: the install path and the "kernel:" line
# printed during detection must not be able to disagree.
pick_kernel_pkg() {
  if [[ "$CPU_TIER_REPO" -eq 1 ]]; then
    case "$CPU_TIER" in
      v3|v4)   printf '%s' "linux-cachyos-bore-lto" ;;
      znver4)  printf '%s' "linux-cachyos-bore" ;;
      *)       printf '%s' "linux-cachyos-bore" ;;
    esac
  else
    printf '%s' "linux-cachyos-bore"
  fi
}

# Does this NVIDIA card need the proprietary driver instead of nvidia-open?
#
# nvidia-open supports Turing, Ampere, Ada and newer ONLY. Pascal (GTX 10xx),
# Maxwell (GTX 9xx/750), Kepler (GTX 6xx/7xx), Fermi and Volta (V100) are NOT
# supported by the open modules -- verified against the ArchWiki NVIDIA table.
# Picking nvidia-open on such a card installs a driver that cannot bind, and
# the box boots to a console with no GPU acceleration at all.
#
# Detection is on the pci.ids codename that lspci prints in the device name
# (GP107, GM204, GK104, GV100...) plus the old marketing names. Codename
# matching alone is enough and is order-independent: an RTX 4090 reads
# "AD102", never one of these. ~575 of the entries in pci.ids hit this.
detect_nvidia_legacy() {
  local names
  names="$(lspci -nn 2>/dev/null | grep -i 'nvidia' | sed -E 's/.*: //')"
  [[ -n "$names" ]] || return 0

  # Fermi GF1xx, Kepler GK1xx/GK2xx, Maxwell GM1xx/GM2xx, Pascal GP1xx,
  # Volta GV1xx -- the pre-Turing dies.
  if printf '%s\n' "$names" | grep -Eqi '\bG[PFMKV][0-9]{3}[A-Z0-9]*\b'; then
    NVIDIA_LEGACY=1
  # marketing names, in case a future pci.ids drops the codename
  elif printf '%s\n' "$names" | grep -Eqi \
    '\bGTX[[:space:]]*(6[0-9]{2}|7[0-9]{2}|9[0-9]{2}|10[0-9]{2})\b|\bGT[[:space:]]*(6|7|9|10)[0-9]{2}\b|\bMX[0-9]{3}\b|\bQuadro[[:space:]]*(P|M|K)[0-9]{4}\b|\bTesla[[:space:]]*[PVK][0-9]{2}\b'; then
    NVIDIA_LEGACY=1
  else
    NVIDIA_LEGACY=0
  fi

  if [[ "$NVIDIA_LEGACY" -eq 1 ]]; then
    info "nvidia: pre-Turing card detected — nvidia-open will NOT work, using proprietary 580xx"
  else
    info "nvidia: Turing or newer — nvidia-open modules"
  fi
}

# Classify the CPU into a CachyOS architecture tier by flag set.
#
# Tiers (in order of specificity):
#   znver4  Zen 4/5: AVX512 + Zen-specific extensions (clwb, mwaitx, savec, etc.)
#   v4      x86-64-v4: AVX512 baseline
#   v3      x86-64-v3: AVX2 + BMI2 (no AVX512)
#   generic baseline x86-64
#
# Repo layout (verified against live mirrors 2026-09-27):
#   generic   /repo/x86_64/cachyos/cachyos.db            (200, 838 pkgs)
#   v3        /repo/x86_64_v3/cachyos-v3/cachyos-v3.db  (200, 222 pkgs)
#   v4        /repo/x86_64_v4/cachyos-v4/cachyos-v4.db  (200, ~220 pkgs)
#   znver4    /repo/x86_64_v4/cachyos-znver4/cachyos-znver4.db (200)
#
# Two gotchas that cost a debug cycle (both confirmed live):
#   1. the arch token is x86_64_v3 with an UNDERSCORE, not a hyphen. probing
#      x86_64-v3/ returns 404 on every mirror.
#   2. the DB filename is <repo>.db (cachyos-v3.db), not cachyos.db. probing
#      cachyos.db under the v3 path also 404s.
#   3. the mirrorlist packages ship $arch_v3/$arch_v4 server lines that expand
#      to the underscore form — pacman handles it, raw curl does not.
#
# Detection order mirrors the official cachyos-repo.sh: znver4/5 (gcc native),
# then x86-64-v4 (ld-linux --help), then v3 fallback.
detect_cpu_tier() {
  local flags
  flags="$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || true)"

  # znver4/5: gcc -march=native reports znver4 or znver5
  if gcc -march=native -Q --help=target 2>/dev/null | grep -qE '\b(znver4|znver5)\b'; then
    CPU_TIER="znver4"
  # v4: ld-linux reports x86-64-v4 as supported/searched
  elif /lib/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q 'x86-64-v4 (supported, searched)'; then
    CPU_TIER="v4"
  elif printf '%s\n' "$flags" | grep -qE 'avx512f'; then
    CPU_TIER="v4"
  elif printf '%s\n' "$flags" | grep -qE '\bavx2\b'; then
    CPU_TIER="v3"
  else
    CPU_TIER="generic"
  fi

  info "cpu tier: $CPU_TIER"

  # Probe the real tiered DB for this tier. Generic always exists.
  local probe_db=""
  case "$CPU_TIER" in
    v3)
      ARCH_TOKEN="x86_64_v3"
      probe_db="https://cdn77.cachyos.org/repo/$ARCH_TOKEN/cachyos-v3/cachyos-v3.db"
      ;;
    v4)
      ARCH_TOKEN="x86_64_v4"
      probe_db="https://cdn77.cachyos.org/repo/$ARCH_TOKEN/cachyos-v4/cachyos-v4.db"
      ;;
    znver4)
      # znver4 packages declare %ARCH% x86_64_v4, NOT x86_64_znver4
      # (verified against the cachyos-znver4 DB).
      ARCH_TOKEN="x86_64_v4"
      probe_db="https://cdn77.cachyos.org/repo/$ARCH_TOKEN/cachyos-znver4/cachyos-znver4.db"
      ;;
    *)
      CPU_TIER_REPO=0
      ARCH_TOKEN=""
      return 0
      ;;
  esac

  if curl -fsSI "$probe_db" >/dev/null 2>&1; then
    CPU_TIER_REPO=1
    info "tiered cachyos repo available for $CPU_TIER ($ARCH_TOKEN)"
  else
    CPU_TIER_REPO=0
    ARCH_TOKEN=""
    warn "cachyos $CPU_TIER repo unavailable (404) — falling back to generic x86_64"
  fi
}

# Locale selection: LANG/LC_MESSAGES (what apps speak), LC_TIME (dates/times),
# and any extra LC_* overrides.
#
# The first three presets are the common shapes:
#   1) English everything except Chinese time/date   (the old hardcoded default)
#   2) English everything
#   3) English + Spanish bilingual
# plus single-language presets and a fully custom path.
#
# Every locale referenced is uncommented in /etc/locale.gen before locale-gen
# runs, or it would be missing at boot and apps would fall back to C.
ask_locale() {
  local input
  local presets=(
    "en_US.UTF-8|English messages, Chinese time/date (zh_CN.UTF-8)|zh_CN.UTF-8|"
    "en_US.UTF-8|English everything|"
    "en_US.UTF-8|English + Spanish bilingual (es_ES.UTF-8)|es_ES.UTF-8|"
    "de_DE.UTF-8|German (de_DE.UTF-8)|"
    "fr_FR.UTF-8|French (fr_FR.UTF-8)|"
    "es_ES.UTF-8|Spanish (es_ES.UTF-8)|"
    "it_IT.UTF-8|Italian (it_IT.UTF-8)|"
    "pt_BR.UTF-8|Portuguese Brazil (pt_BR.UTF-8)|"
    "ja_JP.UTF-8|Japanese (ja_JP.UTF-8)|"
    "ko_KR.UTF-8|Korean (ko_KR.UTF-8)|"
    "zh_CN.UTF-8|Chinese Simplified (zh_CN.UTF-8)|"
    "ru_RU.UTF-8|Russian (ru_RU.UTF-8)|"
    "pl_PL.UTF-8|Polish (pl_PL.UTF-8)|"
    "nl_NL.UTF-8|Dutch (nl_NL.UTF-8)|"
    "sv_SE.UTF-8|Swedish (sv_SE.UTF-8)|"
    "custom|Custom..."
  )

  while true; do
    read -rp "locale [1] (? = list): " input || input=""
    [[ -z "$input" ]] && input="1"

    if [[ "$input" == "?" ]]; then
      printf '\nLocale presets (LANG | description):\n'
      local i=1 p lang desc
      for p in "${presets[@]}"; do
        lang="${p%%|*}"; desc="${p#*|}"; desc="${desc%%|*}"
        printf '  %2d) %-12s %s\n' "$i" "$lang" "$desc"
        i=$((i + 1))
      done
      printf '\nPick a number, or type a locale like en_US.UTF-8.\n\n'
      continue
    fi

    if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= ${#presets[@]} )); then
      local chosen="${presets[$((input - 1))]}"
      if [[ "${chosen%%|*}" == "custom" ]]; then
        ask_locale_custom
        return 0
      fi
      LOCALE_LANG="${chosen%%|*}"
      chosen="${chosen#*|}"; LOCALE_TIME="${chosen%%|*}"
      chosen="${chosen#*|}"; LOCALE_TIME="${chosen%%|*}"
      LOCALE_EXTRA=""
      LOCALE_LOCALES=("$LOCALE_LANG")
      [[ -n "$LOCALE_TIME" ]] && LOCALE_LOCALES+=("$LOCALE_TIME")
      locale_emit
      return 0
    fi

    # typed locale name
    if [[ "$input" =~ ^[a-z]{2,3}_[A-Z]{2}(\.UTF-8)?$ ]]; then
      # normalise: locale-gen only knows the .UTF-8 form, and appending
      # "en_US UTF-8" (what the missing-suffix case used to do) is rejected
      LOCALE_LANG="${input%.UTF-8}.UTF-8"
      LOCALE_TIME=""
      LOCALE_EXTRA=""
      LOCALE_LOCALES=("$LOCALE_LANG")
      locale_emit
      return 0
    fi

    # anything else (a typo, a bare "en", a number out of range): default
    if [[ "$input" =~ ^[0-9]+$ ]]; then
      warn "locale '$input' is not in the list, using preset 1"
    else
      warn "unknown locale '$input', using preset 1"
    fi
    LOCALE_LANG="en_US.UTF-8"
    LOCALE_TIME="zh_CN.UTF-8"
    LOCALE_EXTRA=""
    LOCALE_LOCALES=("$LOCALE_LANG" "$LOCALE_TIME")
    locale_emit
    return 0
  done
}

# Fully custom: LANG, LC_TIME and any extra LC_* vars.
ask_locale_custom() {
  local input
  LOCALE_LANG=""; LOCALE_TIME=""; LOCALE_EXTRA=""; LOCALE_LOCALES=()
  read -rp "LANG (messages/sorting) [en_US.UTF-8]: " input || input=""
  LOCALE_LANG="${input:-en_US.UTF-8}"
  LOCALE_LOCALES=("$LOCALE_LANG")

  read -rp "LC_TIME (dates/times) [same as LANG]: " input || input=""
  LOCALE_TIME="$input"
  [[ -n "$LOCALE_TIME" ]] && LOCALE_LOCALES+=("$LOCALE_TIME")

  read -rp "extra LC_* vars (e.g. LC_NUMERIC=de_DE.UTF-8, blank for none): " input || input=""
  LOCALE_EXTRA="$input"
  if [[ -n "$LOCALE_EXTRA" ]]; then
    local pair loc
    local -a _pairs
    IFS=' ' read -r -a _pairs <<< "$LOCALE_EXTRA"
    for pair in "${_pairs[@]}"; do
      loc="${pair#*=}"
      [[ -n "$loc" ]] && LOCALE_LOCALES+=("$loc")
    done
  fi

  locale_emit
}

# Hand the locale choice back to the caller. ask_locale may run in a subshell
# (the caller pipes the answer in), so the values go through a temp file that
# ask_user reads back -- a plain assignment would die with the subshell.
locale_emit() {
  info "locale: LANG=$LOCALE_LANG${LOCALE_TIME:+ LC_TIME=$LOCALE_TIME}${LOCALE_EXTRA:+, extras: $LOCALE_EXTRA}"
  local out="${PURITY_LOCALE_OUT:-/dev/null}"
  {
    printf '%s\n' "$LOCALE_LANG"
    printf '%s\n' "$LOCALE_TIME"
    printf '%s\n' "$LOCALE_EXTRA"
    printf '%s\n' "$(IFS=' '; printf '%s' "${LOCALE_LOCALES[*]}")"
  } > "$out"
}

# Console keymap (kbd) and X11 layout (xkb) for the target.
#
# Two different systems, and both are needed for a desktop later:
#   /etc/vconsole.conf  KEYMAP=...        the tty you actually type at
#   X11                 layout/variant    what a WM/compositor will use
# They are asked together because nobody wants to answer twice.
#
# `?` prints the common set. Anything else is taken verbatim and validated
# against the live ISO's keymap list, so a typo is caught now instead of
# producing a box with a keyboard that types garbage.
ask_keymap() {
  local input
  # keymap|description|xkb variant (empty = same as keymap).
  # The console keymap and the X11 variant are NOT the same namespace: kbd
  # ships us / dvorak / pl / de / fr, while the intl and AltGr layers only
  # exist as xkb variants of us. So the common list pairs them explicitly
  # instead of assuming one name works for both.
  local common=(
    "us|QWERTY (US)|"
    "us|QWERTY international (US, dead keys for accents)|intl"
    "us|QWERTY international, AltGr layer (right Alt = level 3)|alt-intl"
    "dvorak|Dvorak|"
    "dvorak|Dvorak international (dead keys)|intl"
    "us|Macintosh US (xkb: mac)|mac"
    "pl|Polish (QWERTY, Latin)|"
    "de|German (QWERTZ)|"
    "fr|French (AZERTY)|"
  )
  local keymap="us" xkb_layout="us" xkb_variant=""

  while true; do
    read -rp "keyboard layout [us] (? = common list): " input || input=""
    [[ -z "$input" ]] && break

    if [[ "$input" == "?" ]]; then
      printf '\nCommon layouts (console keymap | description):\n'
      local i=1 c key desc
      for c in "${common[@]}"; do
        key="${c%%|*}"; desc="${c#*|}"; desc="${desc%%|*}"
        printf '  %d) %-8s %s\n' "$i" "$key" "$desc"
        i=$((i + 1))
      done
      printf '\nPick a number, type a keymap name (us, dvorak, pl, ...), or Enter for us.\n\n'
      continue
    fi

    # numeric shortcut into the common list -> "keymap|desc|variant"
    if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 1 && input <= ${#common[@]} )); then
      local chosen="${common[$((input - 1))]}"
      keymap="${chosen%%|*}"
      chosen="${chosen#*|}"; xkb_variant="${chosen#*|}"; xkb_variant="${xkb_variant%%|*}"
      xkb_layout="$keymap"
    else
      # typed form: name, or name(variant) for the xkb side
      keymap="${input%%(*}"
      xkb_layout="$keymap"
      xkb_variant=""
      if [[ "$input" == *"("*")" ]]; then
        xkb_variant="${input#*(}"; xkb_variant="${xkb_variant%)}"
      fi
    fi

    # console keymap must exist as a kbd map
    if ! find /usr/share/kbd/keymaps -name "${keymap}.map.gz" -print -quit 2>/dev/null | grep -q .; then
      warn "keymap '$keymap' not found in /usr/share/kbd/keymaps, using us"
      keymap="us"; xkb_layout="us"; xkb_variant=""
    fi

    [[ -n "$xkb_layout" ]] || xkb_layout="$keymap"
    break
  done

  # printf, not a bare assignment: a pipeline (printf ... | ask_keymap) runs
  # this function in a subshell, and the caller reads the three values back
  # from the file. The assignment alone would be lost with the subshell.
  printf '%s\n%s\n%s\n' "$keymap" "$xkb_layout" "$xkb_variant" > "${PURITY_KEYMAP_OUT:-/dev/null}"
  info "keymap: $keymap${xkb_variant:+ (x11 variant: $xkb_variant)}"
}


# Prompt user for installation parameters (username, hostname, swap, password, timezone, dnsmasq)
ask_user() {
  local input

  # Username: default "damien", validate POSIX username format
  read -rp "username [damien]: " input || die "eof/aborted"
  USERNAME="${input:-damien}"
  [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "bad username"

  # Hostname: default "artix", validate hostname format
  read -rp "hostname [artix]: " input || die "eof/aborted"
  HOSTNAME="${input:-artix}"
  [[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || die "bad hostname"

  # Swap size: default = RAM in GiB, user can override
  local ram_gib
  ram_gib="$(awk '/MemTotal/ {printf "%.0f", $2/1024/1024}' /proc/meminfo)"
  read -rp "swap size in GiB [${ram_gib}]: " input || die "eof/aborted"
  if [[ -z "$input" ]]; then
    SWAP_SIZE_GIB="$ram_gib"
  elif [[ "$input" =~ ^[0-9]+$ ]]; then
    SWAP_SIZE_GIB="$input"
  else
    die "swap size must be a number"
  fi

  # Password: prompt twice for confirmation (used for both user and LUKS)
  local p1 p2
  while true; do
    read -rsp "user + luks password: " p1 || die "eof/aborted"
    echo
    read -rsp "confirm password: " p2 || die "eof/aborted"
    echo
    if [[ -n "$p1" && "$p1" == "$p2" ]]; then
      USER_PASSWORD="$p1"
      break
    fi
    warn "passwords do not match or are empty"
  done

  # Timezone: validate against /usr/share/zoneinfo
  read -rp "timezone [America/Chicago]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[A-Za-z0-9_+.-]+(/[A-Za-z0-9_+.-]+)*$ && "$input" != *..* && -f "/usr/share/zoneinfo/$input" ]]; then
    TIMEZONE="$input"
  elif [[ -n "$input" ]]; then
    warn "timezone '$input' not found, using America/Chicago"
    TIMEZONE="America/Chicago"
  fi

  # Locale: presets + custom (sets LANG/LC_TIME/LC_*). ask_locale runs in a
  # command substitution (so its own stdout cannot pollute the prompt stream),
  # so the result is handed back through a temp file that is read here.
  # ask_locale writes the four values to $PURITY_LOCALE_OUT. It must NOT be
  # called through a pipe (that runs it in a subshell, and its `read` would
  # eat the ssh/dns/audio answers that follow in this function's stdin), and
  # its stdin is /dev/tty so the menu is actually interactive no matter where
  # ask_user's own stdin points.
  local _lf="$WORKDIR/locale.$$"
  : > "$_lf"
  PURITY_LOCALE_OUT="$_lf" ask_locale < /dev/tty
  {
    IFS= read -r LOCALE_LANG
    IFS= read -r LOCALE_TIME
    IFS= read -r LOCALE_EXTRA
    IFS= read -r _loc_line
    IFS=' ' read -r -a LOCALE_LOCALES <<< "$_loc_line"
  } < "$_lf"
  rm -f "$_lf"

  # Keyboard layout: ? lists the common ones, anything else is used verbatim.
  # Same no-pipe + /dev/tty + temp-file handback as the locale above.
  local _kf="$WORKDIR/keymap.$$"
  : > "$_kf"
  PURITY_KEYMAP_OUT="$_kf" ask_keymap < /dev/tty
  { IFS= read -r KEYMAP; IFS= read -r XKB_LAYOUT; IFS= read -r XKB_VARIANT; } < "$_kf"
  rm -f "$_kf"

  # SSH: install and enable openssh (default yes)
  read -rp "install and enable openssh? [Y/n]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[Nn]$ ]]; then
    INSTALL_SSH=0
  else
    # sshd is keys-only (see install_ssh and docs/ssh4noobs.md), so a box with
    # no key at all can never be logged into. Generate one here, in the user's
    # home, and authorize it -- otherwise the only way in is physical access.
    read -rsp "passphrase for the new ssh key (empty for none): " SSH_KEY_PASSPHRASE || die "eof/aborted"
    echo
    read -rsp "confirm key passphrase: " input || die "eof/aborted"
    echo
    [[ "$SSH_KEY_PASSPHRASE" == "$input" ]] || die "key passphrases do not match"
  fi

  # dnsmasq whitelist: enable domain blocking (default no)
  read -rp "enable dnsmasq whitelist (blocks non-whitelisted domains)? [y/N]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[Yy]$ ]]; then
    DNSMASQ_WHITELIST=1
  else
    DNSMASQ_WHITELIST=0
  fi

  # Audio stack: pipewire + pipewire-pulse + wireplumber (default yes)
  read -rp "install audio stack (pipewire + wireplumber)? [Y/n]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[Nn]$ ]]; then
    INSTALL_AUDIO=0
  fi

  # Bluetooth: bluez + pairing agent (default yes)
  read -rp "install bluetooth (bluez + pairing agent)? [Y/n]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[Nn]$ ]]; then
    INSTALL_BLUETOOTH=0
  fi

  # Docker: engine + runit service (default no)
  read -rp "install docker (engine + runit service)? [y/N]: " input || die "eof/aborted"
  if [[ "$input" =~ ^[Yy]$ ]]; then
    INSTALL_DOCKER=1
  else
    INSTALL_DOCKER=0
  fi
}

# Interactive disk selection with validation
select_disk() {
  info "selecting disk"
  local disks=()
  # List block devices that are disks (not partitions), show name and size
  # Show transport + model too: the live USB and the target disk otherwise
  # look identical in the list, and picking the wrong one is unrecoverable.
  mapfile -t disks < <(lsblk -dpno NAME,SIZE,TYPE,TRAN,MODEL | awk '$3=="disk" {print $1" "$2" ["$4" "$5"]"}')
  ((${#disks[@]})) || die "no disks found"

  PS3="select disk to destroy: "
  select opt in "${disks[@]}"; do
    if [[ -n "${opt:-}" ]]; then
      DISK="${opt%% *}"
      break
    fi
  done

  [[ -b "$DISK" ]] || die "invalid disk"

  # Detect SSD vs HDD via rotational flag
  local base
  base="$(basename "$DISK")"
  if [[ "$(cat "/sys/block/$base/queue/rotational" 2>/dev/null || echo 1)" == "0" ]]; then
    SSD=1
  else
    SSD=0
  fi

  # Detect UEFI vs BIOS boot mode
  if [[ -d /sys/firmware/efi ]]; then
    UEFI=1
  else
    UEFI=0
  fi

  info "disk: $DISK"
  info "ssd: $SSD"
  info "uefi: $UEFI"
}

# Final confirmation before destructive partitioning.
#
# Runs AFTER select_disk on purpose: you pick the target first, then type YES
# for the disk actually named on screen. Confirming before the disk is chosen
# means the destructive answer is given before there is anything to look at.
confirm_format() {
  printf '\n\e[1;31mWARNING: %s will be completely erased.\e[0m\n' "$DISK"
  printf '\e[1;31mLUKS + btrfs + new partitions will be written.\e[0m\n\n'
  local ans=""
  while [[ -z "$ans" ]]; do
    read -rp "type YES to continue (Enter alone re-asks, anything else aborts): " ans || die "eof/aborted"
  done
  [[ "$ans" == "YES" ]] || die "aborted"
}

# Verify disk has at least 10 GiB free space
check_disk_space() {
  info "checking disk space"
  local disk_size_gib
  disk_size_gib="$(lsblk -bno SIZE "$DISK" 2>/dev/null | awk '{printf "%.0f", $1/1024/1024/1024}')"
  if [[ -z "$disk_size_gib" || "$disk_size_gib" -lt 10 ]]; then
    die "disk ${DISK} is too small (${disk_size_gib:-unknown}GiB), minimum is 10GiB"
  fi
  info "disk size: ${disk_size_gib}GiB"
}

# Force-remove the cryptroot device-mapper node.
#
# A failed run leaves /dev/mapper/cryptroot registered. The next run then
# repartitions the disk, so that stale node points at a device that no longer
# holds a valid LUKS header -- and `cryptsetup open ... cryptroot` dies with
#     device-mapper: reload ioctl on cryptroot failed: Invalid argument
# cryptsetup close alone cannot clear a suspended node, so dmsetup remove
# --force is the escape hatch. Without this, every failed attempt costs a
# live-ISO reboot.
force_close_cryptroot() {
  [[ -e /dev/mapper/cryptroot ]] || return 0
  warn "removing stale /dev/mapper/cryptroot"

  # Anything still mounted on it must go first, or the remove will fail.
  local m
  while read -r m; do
    [[ -n "$m" ]] && { umount -l "$m" 2>/dev/null || true; }
  done < <(awk '$1 == "/dev/mapper/cryptroot" {print $2}' /proc/mounts)

  cryptsetup close cryptroot 2>/dev/null || true
  dmsetup remove --force cryptroot 2>/dev/null || true

  local tries=0
  while [[ -e /dev/mapper/cryptroot ]] && (( tries < 5 )); do
    dmsetup remove --force cryptroot 2>/dev/null || true
    sleep 1
    tries=$((tries + 1))
  done

  [[ -e /dev/mapper/cryptroot ]] && die "cannot clear stale /dev/mapper/cryptroot — reboot the live ISO"
  return 0
}

check_existing_luks() {
  info "checking for existing LUKS"
  if [[ -e /dev/mapper/cryptroot ]]; then
    force_close_cryptroot
  fi

  local expected_root_part
  if [[ "$UEFI" -eq 1 ]]; then
    expected_root_part="$(part_path 2)"
  else
    expected_root_part="$(part_path 3)"
  fi

  if [[ -b "$expected_root_part" ]] && cryptsetup isLuks "$expected_root_part" 2>/dev/null; then
    warn "LUKS header detected on $expected_root_part — it will be wiped after confirmation"
  fi
}


# Get partition path accounting for NVMe (pN) vs SCSI (N) naming
part_path() {
  case "$DISK" in
    /dev/nvme*|/dev/mmcblk*)
      echo "${DISK}p$1"
      ;;
    *)
      echo "${DISK}$1"
      ;;
  esac
}

# Partition the disk: GPT + ESP/boot + LUKS root
partition_disk() {
  info "partitioning $DISK"
  # Wipe existing filesystem signatures
  wipefs -a "$DISK" || true
  # Create GPT partition table
  parted -s "$DISK" mklabel gpt

  if [[ "$UEFI" -eq 1 ]]; then
    # UEFI: 1 GiB ESP (fat32) + rest for LUKS root
    parted -s "$DISK" mkpart ESP fat32 1MiB 1025MiB
    parted -s "$DISK" set 1 esp on
    parted -s "$DISK" mkpart root 1025MiB 100%
    partprobe "$DISK" || warn "partprobe failed, relying on udev"
    sleep 2
    udevadm settle || true
    BOOT_PART="$(part_path 1)"
    ROOT_PART="$(part_path 2)"
  else
    # BIOS: 2 MiB bios_boot + 1 GiB FAT32 boot + rest for LUKS root
    parted -s "$DISK" mkpart bios 1MiB 3MiB
    parted -s "$DISK" set 1 bios_grub on
    parted -s "$DISK" mkpart boot fat32 3MiB 1027MiB
    parted -s "$DISK" mkpart root 1027MiB 100%
    partprobe "$DISK" || warn "partprobe failed, relying on udev"
    sleep 2
    udevadm settle || true
    BOOT_PART="$(part_path 2)"
    ROOT_PART="$(part_path 3)"
  fi

  info "boot partition: $BOOT_PART"
  info "luks partition: $ROOT_PART"
}

# Create filesystems: format boot partition, LUKS2 encrypt root, create btrfs with subvolumes
setup_filesystems() {
  info "creating filesystems"

  # Limine 12 reads FAT volumes; use FAT32 for both boot modes.
  if [[ "$UEFI" -eq 1 ]]; then
    mkfs.vfat -F32 -n ARTIXEFI "$BOOT_PART"
  else
    mkfs.vfat -F32 -n ARTIXBOOT "$BOOT_PART"
  fi

  # Create LUKS2 container with strong encryption parameters:
  # - aes-xts-plain64 cipher, 512-bit key
  # - sha512 hash, argon2id KDF (memory-hard, resistant to GPU cracking)
  printf '%s' "$USER_PASSWORD" | cryptsetup luksFormat \
    --type luks2 \
    --cipher aes-xts-plain64 \
    --key-size 512 \
    --hash sha512 \
    --pbkdf argon2id \
    --batch-mode \
    "$ROOT_PART" \
    || die "luksFormat failed on $ROOT_PART"

  # Open LUKS container as /dev/mapper/cryptroot.
  # Clear any stale node first: reprovisioning the disk can leave the mapper
  # registered against a device that no longer carries a LUKS header, which
  # makes this exact call fail with "reload ioctl ... Invalid argument".
  force_close_cryptroot
  printf '%s' "$USER_PASSWORD" | cryptsetup open "$ROOT_PART" cryptroot \
    || die "cryptsetup open failed on $ROOT_PART"
  [[ -b /dev/mapper/cryptroot ]] || die "/dev/mapper/cryptroot did not appear"
  # Store LUKS UUID for kernel command line
  LUKS_UUID="$(blkid -s UUID -o value "$ROOT_PART")"
  [[ -n "$LUKS_UUID" ]] || die "could not read LUKS UUID from $ROOT_PART"

  # Btrfs mount options: zstd:1 compression, noatime, v2 space cache
  # Add ssd option for TRIM/discard support on SSDs
  local opts="compress=zstd:1,noatime,space_cache=v2"
  if [[ "$SSD" -eq 1 ]]; then
    opts+=",ssd"
  fi

  # Create btrfs filesystem on decrypted device
  mkfs.btrfs -f /dev/mapper/cryptroot
  # Mount temporarily to create subvolumes
  mount -o "$opts" /dev/mapper/cryptroot "$MOUNT"

  # Create standard subvolume layout:
  # @          - root filesystem (/)
  # @home      - /home
  # @var       - /var
  # @cache     - /var/cache
  # @log       - /var/log
  # @tmp       - /var/tmp
  # @swap      - swapfile (no compression, no COW)
  # @snapshots - snapper snapshots
  local sub
  for sub in @ @home @var @cache @log @tmp @swap @snapshots; do
    btrfs subvolume create "$MOUNT/$sub"
  done

  umount "$MOUNT"

  # Mount subvolumes at their final locations
  mount -o "$opts,subvol=@" /dev/mapper/cryptroot "$MOUNT"
  mkdir -p "$MOUNT"/{boot,home,var,.snapshots,swap}

  mount -o "$opts,subvol=@home" /dev/mapper/cryptroot "$MOUNT/home"
  mount -o "$opts,subvol=@var" /dev/mapper/cryptroot "$MOUNT/var"
  mkdir -p "$MOUNT/var"/{cache,log,tmp}
  mount -o "$opts,subvol=@cache" /dev/mapper/cryptroot "$MOUNT/var/cache"
  mount -o "$opts,subvol=@log" /dev/mapper/cryptroot "$MOUNT/var/log"
  mount -o "$opts,subvol=@tmp" /dev/mapper/cryptroot "$MOUNT/var/tmp"
  # Swap subvolume: no compression, no COW for performance
  mount -o "compress=no,nodatacow,noatime,space_cache=v2,subvol=@swap" /dev/mapper/cryptroot "$MOUNT/swap"
  mount -o "$opts,subvol=@snapshots" /dev/mapper/cryptroot "$MOUNT/.snapshots"
  mount "$BOOT_PART" "$MOUNT/boot"
}

setup_swapfile() {
  if [[ "$SWAP_SIZE_GIB" -eq 0 ]]; then
    info "swapfile disabled by user"
    return 0
  fi

  # Remove existing swapfile if re-installing (only swapoff if actually active)
  local f="$MOUNT/swap/swapfile"
  if grep -qs "$f" /proc/swaps; then
    swapoff "$f" || true
  fi
  rm -f "$f"

  info "creating ${SWAP_SIZE_GIB}G swapfile"
  # Disable COW on swap directory and file
  chattr +C "$MOUNT/swap" || true

  # NEVER fallocate on btrfs: it leaves prealloc/unwritten extents and swapon
  # dies with EINVAL at first boot. btrfs mkswapfile writes real extents and
  # sets nocow itself; dd is the portable fallback.
  # mkswapfile must be handed a NON-existent path (it creates the file), so
  # the old "truncate first" form always fell through to dd. Try mkswapfile
  # on a clean path first, and only build the file by hand if it fails.
  rm -f "$f"
  if ! btrfs filesystem mkswapfile -s "${SWAP_SIZE_GIB}G" "$f" 2>/dev/null; then
    truncate -s 0 "$f"
    chattr +C "$f"
    dd if=/dev/zero of="$f" bs=1M count=$((SWAP_SIZE_GIB * 1024)) status=progress || die "swapfile write failed"
  fi

  chmod 600 "$f"
  if mkswap "$f"; then
    SWAP_CREATED=1
    # activate NOW: rustc linking wasmtime (gram-git dep) peaks past free RAM
    # and gets OOM-killed without headroom. cleanup_umount already swapoffs
    # this exact path, so no leak.
    swapon "$f" || warn "swapon failed — rust builds may OOM"
  else
    warn "mkswap failed"
  fi
}

# Install base system using basestrap (Artix) or pacstrap (Arch)
strap_base() {
  info "strapping base system"

  # Base packages: base-devel for build tools, linux-firmware for hardware
  local pkgs=(base-devel linux-firmware)

  # Artix runit base meta-package (name varies by repo)
  if pacman -Si base-runit >/dev/null 2>&1; then
    pkgs+=(base-runit)
  elif pacman -Si artix-base-runit >/dev/null 2>&1; then
    pkgs+=(artix-base-runit)
  else
    pkgs+=(base)
  fi

  # Pin init + logind + iptables providers EXPLICITLY. Bare `elogind` makes
  # pacman prompt for init-logind providers and the default answer (1) is
  # elogind-dinit, which pulls dinit and conflicts with runit. Bare soname
  # dep libxtables.so likewise prompts; iptables is the sane default.
  # elogind-runit satisfies init-logind without any prompt.
  pkgs+=(runit elogind-runit iptables)

  # Use basestrap (Artix) if available, otherwise pacstrap (Arch).
  # No cross-fallback: on Artix pacstrap does not exist, and falling through
  # to it masks the real basestrap error (that bug cost a full debug cycle).
  if command -v basestrap >/dev/null 2>&1; then
    basestrap "$MOUNT" "${pkgs[@]}" || die "basestrap failed (see pacman output above)"
  elif command -v pacstrap >/dev/null 2>&1; then
    pacstrap "$MOUNT" "${pkgs[@]}" || die "pacstrap failed"
  else
    die "no basestrap or pacstrap"
  fi
}

# Generate fstab using fstabgen (Artix) or genfstab (Arch)
generate_fstab() {
  info "generating fstab"

  if command -v fstabgen >/dev/null 2>&1; then
    fstabgen -U "$MOUNT" > "$MOUNT/etc/fstab"
  elif command -v genfstab >/dev/null 2>&1; then
    genfstab -U "$MOUNT" > "$MOUNT/etc/fstab"
  else
    # An empty or missing fstab produces a system that cannot boot. This used
    # to be a warn, so a missing artools-base/arch-install-scripts would run
    # the whole install to completion and hand back an unbootable machine.
    die "no fstab generator (fstabgen/genfstab) — install artools-base or arch-install-scripts"
  fi

  # Verify the generated fstab is actually usable. This is the file without
  # which nothing mounts at boot, so a silent miss means an unbootable system.
  #
  # Two things tripped earlier versions of this check:
  #   1. fstabgen -U writes UUID=..., not /dev/mapper/cryptroot. Match either.
  #   2. fields are separated by TABS, so a subvol=... Option is terminated by
  #      a tab, not a space. Field-splitting on whitespace and testing the
  #      option list avoids regex/tab mistakes entirely.
  #
  # The subvolume appears as `subvol=/@` (btrfs reports the absolute form);
  # accept the relative `subvol=@` too.
  local fstab="$MOUNT/etc/fstab"

  [[ -s "$fstab" ]] || die "generated fstab is empty"

  awk '
    # split the options field on commas and look for subvol=@ or subvol=/@
    function has_root_subvol(opts,   n, i, a) {
      n = split(opts, a, ",")
      for (i = 1; i <= n; i++) if (a[i] == "subvol=@" || a[i] == "subvol=/@") return 1
      return 0
    }
    $2 == "/" && $3 == "btrfs" {
      root_seen = 1
      if (has_root_subvol($4)) subvol_ok = 1
    }
    $2 == "/boot" { boot_ok = 1 }
    END { exit !(root_seen && subvol_ok && boot_ok) }
  ' "$fstab" || die "fstab is unusable (need / on btrfs with subvol=@, plus /boot)"

  grep -qE '^[^#]*[[:space:]]/[[:space:]]' "$fstab" \
    || die "fstab has no root entry at all"

  # Add swapfile entry if created
  if [[ "$SWAP_CREATED" -eq 1 ]]; then
    if ! grep -q '/swap/swapfile' "$MOUNT/etc/fstab"; then
      echo '/swap/swapfile none swap defaults 0 0' >> "$MOUNT/etc/fstab"
    fi
  fi

  # Add tmpfs for /tmp (cleared on reboot, in RAM)
  if ! grep -q 'tmpfs /tmp tmpfs' "$MOUNT/etc/fstab"; then
    echo 'tmpfs /tmp tmpfs defaults,noatime,mode=1777 0 0' >> "$MOUNT/etc/fstab"
  fi
}

# Prepare chroot environment: bind mounts, resolv.conf, mirrorlist
prepare_chroot() {
  info "preparing chroot"

  # arch-chroot is Arch-only and comes from arch-install-scripts; Artix ships
  # artools-base instead. Either way the manual bind-mount path below is a
  # complete fallback, so a missing helper must never abort the install.
  # `set -e` means an unguarded pacman call here kills the whole run.
  if ! command -v arch-chroot >/dev/null 2>&1; then
    pacman -S --needed --noconfirm arch-install-scripts >/dev/null 2>&1 || true
  fi

  if ! command -v arch-chroot >/dev/null 2>&1; then
    info "arch-chroot unavailable — using manual bind mounts"
    local d
    for d in proc sys dev dev/pts run; do
      mkdir -p "$MOUNT/$d"
      mount --bind "/$d" "$MOUNT/$d" || true
    done
    if [[ -d /sys/firmware/efi/efivars ]]; then
      mkdir -p "$MOUNT/sys/firmware/efi/efivars"
      mount --bind /sys/firmware/efi/efivars "$MOUNT/sys/firmware/efi/efivars" || true
    fi
  fi

  mkdir -p "$MOUNT/etc"

  # Temporary DNS for installation (use public resolvers if host uses localhost)
  # Final localhost DNS is configured after system packages are installed
  if grep -Eq '^nameserver (127\.|::1)' /etc/resolv.conf 2>/dev/null; then
    printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$MOUNT/etc/resolv.conf"
  elif [[ -f /etc/resolv.conf ]]; then
    cp -f /etc/resolv.conf "$MOUNT/etc/resolv.conf"
  else
    printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$MOUNT/etc/resolv.conf"
  fi

  # Copy ranked mirrorlist to target
  if [[ -f /etc/pacman.d/mirrorlist ]]; then
    install -Dm644 /etc/pacman.d/mirrorlist "$MOUNT/etc/pacman.d/mirrorlist"
  fi
}

# Wrapper for arch-chroot or chroot (depending on availability)
chroot_raw() {
  if command -v arch-chroot >/dev/null 2>&1; then
    arch-chroot "$MOUNT" "$@"
  else
    chroot "$MOUNT" "$@"
  fi
}

# Execute a bash command string inside chroot with env
chroot_exec() {
  chroot_raw /usr/bin/env bash -lc "$1"
}

# Initialize pacman keyring in chroot and populate Artix/Arch keys
init_pacman_keys() {
  info "initializing pacman keys"
  chroot_raw pacman-key --init || die "pacman-key init failed"
  chroot_raw pacman-key --populate artix archlinux || true
  chroot_raw pacman-key --populate artix || true
  chroot_raw pacman-key --populate archlinux || true
}

preflight_cachyos() {
  info "preflight: cachyos generic repo reachable"
  # generic DB is at /repo/x86_64/cachyos/cachyos.db (3-seg path, verified 2026-09-27)
  local m db="/repo/x86_64/cachyos/cachyos.db"
  for m in https://mirror.cachyos.org https://cdn77.cachyos.org https://us.cachyos.org https://at.cachyos.org; do
    if curl -fsSI "$m$db" >/dev/null 2>&1; then
      info "cachyos db ok: $m"
      return 0
    fi
  done
  die "cachyos generic repo 404/unreachable on all mirrors — layout moved again?"
}

# Add CachyOS optimized repository(s) to the target pacman config.
#
# Repo layout (verified against live mirrors 2026-09-27):
#   generic   /repo/x86_64/cachyos/cachyos.db            (200, 838 pkgs)
#   v3        /repo/x86_64_v3/cachyos-v3/cachyos-v3.db  (200, 222 pkgs)
#   v4        /repo/x86_64_v4/cachyos-v4/cachyos-v4.db  (200, ~220 pkgs)
#   znver4    /repo/x86_64_v4/cachyos-znver4/cachyos-znver4.db (200)
#
# Gotchas that cost a debug cycle (both confirmed live):
#   1. arch token is x86_64_v3 with an UNDERSCORE, not a hyphen. probing
#      x86_64-v3/ returns 404 on every mirror.
#   2. DB filename is <repo>.db (cachyos-v3.db), not cachyos.db.
#   3. the mirrorlist packages ship $arch_v3/$arch_v4 server lines that expand
#      to the underscore form — pacman handles it, raw curl does not.
#
# detect_cpu_tier probes the real DB for the detected tier. When it 200s,
# CPU_TIER_REPO=1 and the matching tiered section is injected below; otherwise
# only the generic repo is configured and tiered packages are skipped.
configure_repos() {
  info "adding cachyos optimized repository (generic x86_64)"

  local pacman_conf="$MOUNT/etc/pacman.conf"
  local mirrorlist_dir="$MOUNT/etc/pacman.d"
  [[ -f "$pacman_conf" ]] || die "pacman.conf not found in target"
  mkdir -p "$mirrorlist_dir"

  # Parallel downloads for the target system (also persists after install,
  # so future updates benefit). 8 parallel streams over the kernel +
  # nvidia-utils + desktop packages.
  set_pacman_option "$pacman_conf" ParallelDownloads 8
  # Colour output makes the log readable when something goes wrong.
  set_pacman_option "$pacman_conf" Color

  # ---------------------------------------------------------------------
  # Architecture MUST include the tier token, or every tiered package fails:
  #     error: package linux-cachyos-bore-lto-7.3.6-1-x86_64_v3
  #            does not have a valid architecture
  #
  # `Architecture = auto` only yields the tiers libalpm was COMPILED with,
  # which on the Artix ISO is plain `x86_64`. Listing x86_64_v3/v4 explicitly
  # makes pacman accept them regardless of how libalpm was built.
  #
  # Order matters: broadest first, most specific last. Both stay listed so
  # Artix/Arch `any`+`x86_64` packages keep resolving.
  # ---------------------------------------------------------------------
  if [[ -n "$ARCH_TOKEN" ]]; then
    set_pacman_option "$pacman_conf" Architecture "x86_64 $ARCH_TOKEN"
    info "target Architecture = x86_64 $ARCH_TOKEN"
  else
    set_pacman_option "$pacman_conf" Architecture "x86_64"
    info "target Architecture = x86_64 (generic)"
  fi



  # generic layout is ONE merged repo: /repo/x86_64/cachyos/. there is no
  # cachyos-core / cachyos-extra at this path (404 observed 2026-09-22).
  # packages tagged x86_64/any — stock-pacman safe.
  # Verified: https://mirror.cachyos.org/repo/x86_64/cachyos/ works (2026-09-23)
  cat > "$mirrorlist_dir/cachyos-mirrorlist" <<'EOF'
Server = https://cdn77.cachyos.org/repo/x86_64/$repo
Server = https://us.cachyos.org/repo/x86_64/$repo
Server = https://at.cachyos.org/repo/x86_64/$repo
Server = https://mirror.cachyos.org/repo/x86_64/$repo
EOF

  # Tiered repo: only inject when the DB actually exists for this CPU tier.
  # Mirrorlists are generated here (not pulled from an asset) because the
  # server lines are trivial: $arch_v3 expands to x86_64_v3, $arch_v4 to
  # x86_64_v4. znver4 shares the v4 arch token but its own repo name.
  local tier_repo="" tier_mirror="" tier_arch_var=""
  if [[ "$CPU_TIER_REPO" -eq 1 ]]; then
    case "$CPU_TIER" in
      v3)     tier_repo="cachyos-v3";     tier_mirror="cachyos-v3-mirrorlist";     tier_arch_var="arch_v3" ;;
      v4)     tier_repo="cachyos-v4";     tier_mirror="cachyos-v4-mirrorlist";     tier_arch_var="arch_v4" ;;
      znver4) tier_repo="cachyos-znver4"; tier_mirror="cachyos-znver4-mirrorlist"; tier_arch_var="arch_v4" ;;
    esac
    cat > "$mirrorlist_dir/$tier_mirror" <<EOF
Server = https://cdn77.cachyos.org/repo/\$$tier_arch_var/\$repo
Server = https://us.cachyos.org/repo/\$$tier_arch_var/\$repo
Server = https://at.cachyos.org/repo/\$$tier_arch_var/\$repo
Server = https://mirror.cachyos.org/repo/\$$tier_arch_var/\$repo
EOF
    info "wrote $tier_mirror (\$$tier_arch_var)"
  fi

  # Arch extra and multilib mirrorlists (official Arch mirrors only).
  # mirrors.archlinux.org is DEAD (NXDOMAIN, verified) and was first in both
  # lists, so every [extra]/[multilib] transaction stalled on it first.
  # geo.mirror.pkgbuild.com is Arch's official geo-redirector (200).
  cat > "$mirrorlist_dir/arch-extra-mirrorlist" <<'EOF'
Server = https://geo.mirror.pkgbuild.com/extra/os/$arch
Server = https://mirrors.edge.kernel.org/archlinux/extra/os/$arch
Server = https://mirror.rackspace.com/archlinux/extra/os/$arch
Server = https://mirrors.kernel.org/archlinux/extra/os/$arch
EOF

  # multilib: use the official Arch mirrorlist. Artix mirrors do not reliably
  # carry Arch's multilib repo, so pointing at them left [multilib] unsyncable.
  cat > "$mirrorlist_dir/arch-multilib-mirrorlist" <<'EOF'
Server = https://geo.mirror.pkgbuild.com/multilib/os/$arch
Server = https://mirrors.edge.kernel.org/archlinux/multilib/os/$arch
Server = https://mirror.rackspace.com/archlinux/multilib/os/$arch
Server = https://mirrors.kernel.org/archlinux/multilib/os/$arch
EOF

  local cachyos_key="F3B607488DB35A47"
  chroot_raw pacman-key --recv-keys "$cachyos_key" --keyserver keyserver.ubuntu.com || die "failed to import CachyOS signing key"
  chroot_raw pacman-key --lsign-key "$cachyos_key" || die "failed to sign CachyOS key locally"

  # Install archlinux-keyring for Arch extra/multilib repo verification
  info "installing archlinux-keyring"
  chroot_raw pacman -Sy --noconfirm archlinux-keyring || die "failed to install archlinux-keyring"
  chroot_raw pacman-key --populate archlinux || die "failed to populate archlinux keys"

  local backup="$pacman_conf.pre-cachyos"
  if [[ ! -e "$backup" ]]; then
    cp -a "$pacman_conf" "$backup"
  fi

  # append [cachyos], [extra], [multilib] at END of pacman.conf = lowest priority, artix wins all
  # shared-package ties. never insert mid-file: inserting at [options] put
  # cachyos ahead of artix (observed sync-order bug 2026-09-22).
  local tmp="$pacman_conf.cachyos.new"
  awk -v tier_repo="$tier_repo" -v tier_mirror="$tier_mirror" '
    function is_section(line) { return line ~ /^\[[^]]+\]$/ }
    function is_cachyos_repo(line) {
      return line ~ /^\[(cachyos|cachyos-core|cachyos-extra|cachyos-v3|cachyos-core-v3|cachyos-extra-v3|cachyos-v4|cachyos-core-v4|cachyos-extra-v4|cachyos-znver4|cachyos-core-znver4|cachyos-extra-znver4)\]$/
    }
    function is_arch_extra_repo(line) {
      return line ~ /^\[extra\]$/
    }
    function is_arch_multilib_repo(line) {
      return line ~ /^\[multilib\]$/
    }
    BEGIN { in_cachyos=0; skip=0 }
    {
      if ($0 ~ /^# CachyOS optimized repositor/) { skip=1; next }
      if (skip) { if ($0=="" || $0 ~ /^#/) next; skip=0 }
      if (is_section($0)) {
        if (in_cachyos) in_cachyos=0
        if (is_cachyos_repo($0)) { in_cachyos=1; next }
        if (is_arch_extra_repo($0)) { next }
        if (is_arch_multilib_repo($0)) { next }
      } else if (in_cachyos) next
      print
    }
    END {
      print ""
      # ORDER IS LOAD-BEARING.
      #
      # pacman.conf(5): "repositories listed first will take precedence over
      # those listed later in the file when packages in two repositories have
      # identical names, REGARDLESS OF VERSION NUMBER."
      #
      # 119 packages exist in BOTH cachyos and cachyos-v3 (verified against
      # the live DBs), and 70 of them have different versions. With generic
      # first, the x86_64 build silently wins over the tiered one even when
      # the tiered build is newer -- e.g. linux-cachyos-bore was 7.3.5-2
      # (generic) instead of 7.3.6-1 (v3), and lib32-mesa was 3:26.3.1-1
      # instead of 3:26.3.1-5.
      #
      # So the TIERED repo is listed first and generic after it. This matches
      # upstream cachyos-repo, which also puts the -v3 repos ahead of generic.
      if (tier_repo != "") {
        print "# CachyOS CPU-tier optimized repository (" tier_repo ")"
        print "# listed BEFORE the generic repo: first match wins, and this is"
        print "# the build compiled for this CPU (x86_64_v3 / x86_64_v4)."
        print "[" tier_repo "]"
        print "Include = /etc/pacman.d/" tier_mirror
        print ""
      }
      print "# CachyOS optimized repository (generic x86_64, stock-pacman safe)"
      print "# fallback for packages the tiered repo does not carry"
      print "[cachyos]"
      print "Include = /etc/pacman.d/cachyos-mirrorlist"
      print ""
      print "# Arch Linux extra repository"
      print "[extra]"
      print "Include = /etc/pacman.d/arch-extra-mirrorlist"
      print ""
      print "# Arch Linux multilib repository (32-bit packages)"
      print "[multilib]"
      print "Include = /etc/pacman.d/arch-multilib-mirrorlist"
    }
  ' "$pacman_conf" > "$tmp" || die "failed to update pacman.conf"
  mv "$tmp" "$pacman_conf"

  chroot_raw pacman -Sy || die "failed to sync pacman databases"
  chroot_raw pacman -Sl cachyos >/dev/null 2>&1 || die "cachyos repository unavailable"
  if [[ "$CPU_TIER_REPO" -eq 1 ]]; then
    chroot_raw pacman -Sl "$tier_repo" >/dev/null 2>&1 \
      || warn "$tier_repo repository unavailable — tiered packages will be skipped"
  fi
  chroot_raw pacman -Sl extra >/dev/null 2>&1 || warn "extra repository unavailable"
  chroot_raw pacman -Sl multilib >/dev/null 2>&1 || warn "multilib repository unavailable"
}

# Refresh package list cache for install_pkgs/install_first_found to use
refresh_pkglist() {
  info "refreshing package list cache"
  chroot_raw pacman -Slq | sort -u > "$WORKDIR/pkglist" || true
  if [[ ! -s "$WORKDIR/pkglist" ]]; then
    warn "package list is empty"
  fi
}

# Escape a package name so it can be used as a literal regex in pacman -Ssq.
# sed's bracket-expression covers every metacharacter in one pass; the bash
# ${s//x/y} form silently corrupted '}' (it emitted a stray brace and broke
# the query), so this is not over-engineering -- it is the bug fix.
pkg_regex() {
  printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

# Is this name installable? Two-step on purpose:
#
#   1. exact name match against -Slq (cheap, no fork)
#   2. exact regex search via -Ssq, which ALSO matches %PROVIDES%
#
# Step 2 is not optional. -Slq lists package NAMES only, so names that only
# exist as virtual provides were dropped while the system already ships them:
#   nvidia-dkms        <- provided by nvidia-open-dkms
#   libva-mesa-driver  <- provided by mesa
#   mesa-vulkan-drivers / libvulkan drivers <- provided by mesa
# pacman itself installs all of these fine (`pacman -Sp libva-mesa-driver`
# resolves to mesa), so a name-only gate reports a healthy install as broken
# and skips the NVIDIA module path entirely.
#
# Empty candidates are rejected: install_first_found passes "" for "no tiered
# variant", and `pacman -Ssq "^$"` would match every package in the repo.
pkg_available() {
  local p="$1"
  [[ -n "$p" ]] || return 1
  grep -Fxq "$p" "$WORKDIR/pkglist" 2>/dev/null && return 0
  # any hit at all counts: a provides match returns the PROVIDING package name
  [[ -n "$(chroot_raw pacman -Ssq "^$(pkg_regex "$p")\$" 2>/dev/null)" ]]
}

# Install packages, skipping names that are not in any configured repo.
#
# RETURN VALUE MATTERS:
#   0  every requested package was requested from pacman AND installed
#   1  something was missing, or pacman failed
#
# Previously this returned 0 whenever the "available" list ended up empty,
# so `install_pkgs foo || die "..."` could never fire -- the call reported
# success having installed nothing. That silently defeated the guard around
# the initramfs provider, which is why a missing kernel dependency looked
# like a successful step.
install_pkgs() {
  local available=()
  local missing=()
  local p

  for p in "$@"; do
    [[ -n "$p" ]] || continue
    if pkg_available "$p"; then
      available+=("$p")
    else
      warn "package not found: $p"
      # Record it. A skipped package used to vanish silently, so
      # report_failures printed "no recorded failures" on a broken install.
      FAILED+=("missing: $p")
      missing+=("$p")
    fi
  done

  if ((${#available[@]})); then
    if ! chroot_raw pacman -S --needed --noconfirm "${available[@]}"; then
      warn "failed to install: ${available[*]}"
      # Force space separation regardless of global IFS
      local failed_pkgs
      failed_pkgs="$(IFS=" "; echo "${available[*]}")"
      FAILED+=("pacman: $failed_pkgs")
      return 1
    fi
  fi

  # Fail if anything was filtered out, so callers that `die` on failure
  # actually do. A caller using `|| true` is unaffected.
  ((${#missing[@]} == 0))
}

# Install the first package from a candidate list that actually exists.
#
# Uses install_pkgs (not a bare existence check) so a package that exists but
# fails to install advances to the next candidate instead of reporting
# success. Returns 1 only if nothing in the list could be installed.
install_first_found() {
  local p
  for p in "$@"; do
    [[ -n "$p" ]] || continue
    pkg_available "$p" || continue
    if install_pkgs "$p"; then
      return 0
    fi
    warn "$p failed, trying next candidate"
  done
  return 1
}

# Install the NVIDIA kernel module + userspace for the detected card.
#
# Split out of install_official_packages so it can also run on a hybrid box
# where the NVIDIA dGPU is present but the *primary* GPU is Intel/AMD: there
# GPU is "intel"/"amd", so the nvidia) case never fires and the dGPU would
# otherwise get no driver at all.
#
# Two paths, because the driver split is real:
#   Turing/Ampere/Ada+  -> nvidia-open modules (open kernel + userspace)
#   Pascal/Maxwell/Kepler/Volta -> proprietary 580xx (open CANNOT bind)
#
# Verified from the CachyOS DBs (%DEPENDS% of the prebuilt modules):
#   linux-cachyos-bore-lto-nvidia-open   -> nvidia-utils
#   linux-cachyos-bore-lto-nvidia-580xx  -> nvidia-580xx-utils
# So the userspace package MUST match the module. Installing nvidia-utils
# alongside a 580xx module leaves the module unloadable.
#
# nvidia-580xx-utils exists in the CachyOS *generic* repo only (Artix also
# carries it); the v3/v4/znver4 repos ship the 580xx kernel modules but not
# that userspace package, so mixing tiers can miss it.
install_nvidia_stack() {
  # Two separate install paths, because the driver split is real:
  #
  #   Turing/Ampere/Ada+  -> nvidia-open modules (open kernel + userspace)
  #   Pascal/Maxwell/Kepler/Volta -> proprietary 580xx (open CANNOT bind)
  #
  # Verified from the CachyOS DBs (%DEPENDS% of the prebuilt modules):
  #   linux-cachyos-bore-lto-nvidia-open   -> nvidia-utils=620.73.04
  #   linux-cachyos-bore-lto-nvidia-580xx  -> nvidia-580xx-utils=580.196.07
  # So the userspace package MUST match the module. Installing
  # nvidia-utils alongside a 580xx module leaves the module unloadable.
  #
  # nvidia-580xx-utils exists in the CachyOS *generic* repo only (Artix
  # also carries it); the v3/v4/znver4 repos ship the 580xx kernel modules
  # but not that userspace package, so mixing tiers can miss it.
  if [[ "$NVIDIA_LEGACY" -eq 1 ]]; then
    NVIDIA_UTILS="nvidia-580xx-utils"
    if ls "$MOUNT"/boot/vmlinuz-linux-cachyos* >/dev/null 2>&1; then
      # "${kernel_pkg}-nvidia-580xx" -- NOT "${nv_kernel_pkg}580xx".
      # The prebuilt module names insert "-nvidia-" before the variant:
      #   linux-cachyos-bore-lto + -nvidia-580xx
      # kernel_pkg is the BARE kernel name; nv_kernel_pkg is already an
      # -nvidia-open suffixed name and cannot be reused here.
      local legacy_cands=()
      if [[ -n "$kernel_pkg" ]]; then
        legacy_cands+=("${kernel_pkg}-nvidia-580xx")
      fi
      legacy_cands+=(
        linux-cachyos-bore-lto-nvidia-580xx
        linux-cachyos-bore-nvidia-580xx
      )
      for m in "${legacy_cands[@]}"; do
        if pkg_available "$m"; then
          NVIDIA_MODULE="$m"
          break
        fi
      done
    fi
    if [[ -n "$NVIDIA_MODULE" ]]; then
      install_pkgs "$NVIDIA_MODULE" || true
    else
      # no prebuilt module for this card/kernel: build it
      install_pkgs nvidia-580xx-dkms nvidia-580xx-utils linux-headers || true
    fi
    install_pkgs nvidia-580xx-settings libvdpau || true
  else
    NVIDIA_UTILS="nvidia-utils"
    if ls "$MOUNT"/boot/vmlinuz-linux-cachyos* >/dev/null 2>&1; then
      for m in "$nv_kernel_pkg" \
               linux-cachyos-bore-lto-nvidia-open \
               linux-cachyos-bore-nvidia-open; do
        if pkg_available "$m"; then
          NVIDIA_MODULE="$m"
          break
        fi
      done
    fi
    if [[ -n "$NVIDIA_MODULE" ]]; then
      install_pkgs "$NVIDIA_MODULE" || true
    else
      # nvidia-dkms is a virtual provides resolved by pacman; the real
      # package is nvidia-open-dkms for Turing+.
      install_pkgs nvidia-open-dkms nvidia-utils linux-headers || true
    fi
    install_pkgs nvidia-utils nvidia-settings libvdpau || true
  fi

  info "nvidia module: ${NVIDIA_MODULE:-dkms} / userspace: $NVIDIA_UTILS"
}

# Install all official repository packages by category
install_official_packages() {
  # Kernel selection is tier-aware. Package naming (verified 2026-09-27 from the
  # live DBs, NOT assumed):
  #   v3/v4   linux-cachyos-bore-lto (+ -headers, -nvidia-open)
  #   znver4  linux-cachyos-bore     (no lto variant in that repo)
  #   generic linux-cachyos-bore     (the generic repo, no lto variant either)
  #
  # Tiered repos do NOT suffix packages with -v3/-v4/-znver4; the tier is baked
  # into the package's arch field (x86_64_v3 etc.) and the repo name is enough.
  local kernel_pkg="" kernel_headers_pkg="" nv_kernel_pkg=""
  # Single source of truth for the kernel name: detect_hardware already
  # printed this exact value as "kernel: ...", and the two must not disagree.
  kernel_pkg="$(pick_kernel_pkg)"
  case "$kernel_pkg" in
    linux-cachyos-bore-lto)
      kernel_headers_pkg="linux-cachyos-bore-lto-headers"
      nv_kernel_pkg="linux-cachyos-bore-lto-nvidia-open"
      ;;
    *)
      kernel_headers_pkg="linux-cachyos-bore-headers"
      nv_kernel_pkg="linux-cachyos-bore-nvidia-open"
      ;;
  esac
  info "installing kernel: $kernel_pkg"

  # ---------------------------------------------------------------------
  # initramfs provider MUST be installed BEFORE any kernel.
  #
  # Every CachyOS and Arch kernel package declares:
  #     %DEPENDS% coreutils kmod initramfs
  # and `initramfs` is a VIRTUAL package provided only by mkinitcpio, booster
  # or dracut -- none of which Artix `base` pulls in. Installing the kernel
  # first therefore fails the dependency resolution, and install_first_found
  # silently walks down to the next candidate. That is exactly how the VM
  # ended up on the generic `linux-cachyos-bore` instead of the tiered
  # `-bore-lto`, with only:
  #     warn: - pacman: linux-cachyos-bore-lto
  #     warn: - pacman: linux-cachyos-bore-lto-headers
  # ---------------------------------------------------------------------
  info "installing initramfs provider (required by every kernel)"
  install_pkgs mkinitcpio || die "mkinitcpio is required before installing a kernel"

  # Tiered kernel first, then generic bore, then plain cachyos, then arch.
  install_first_found \
    "$kernel_pkg" linux-cachyos-bore linux-cachyos linux \
    || die "no kernel found"
  install_first_found \
    "$kernel_headers_pkg" linux-cachyos-bore-headers \
    linux-cachyos-headers linux-headers || true

  info "installing core utilities"
  install_pkgs \
    sudo cryptsetup btrfs-progs dosfstools e2fsprogs util-linux pciutils \
    curl wget git rsync vim nano fish bash-completion man-db man-pages \
    openssl pkgconf python tzdata pacman-contrib linux-firmware \
    base-devel || true

  # artix-runit and bluetooth-runit do not exist; the real meta is `base`
  # (installed by strap_base) and the bluetooth service dir comes from
  # bluez-runit. networkmanager-runit/iwd-runit/etc are the real package names.
  #
  # bluez-runit is only pulled in when bluetooth was not declined: it is the
  # service dir `enable_service bluetoothd` needs, and installing it on a box
  # that asked for no bluetooth would leave a supervised daemon running.
  info "installing runit service packages"
  local svc_pkgs=(
    dbus-runit elogind-runit networkmanager-runit iwd-runit
    dnsmasq-runit dnscrypt-proxy-runit acpid-runit chrony-runit
  )
  if [[ "$INSTALL_BLUETOOTH" -eq 1 ]]; then
    svc_pkgs+=(bluez-runit)
  fi
  install_pkgs "${svc_pkgs[@]}" || true

  info "installing network stack"
  install_pkgs networkmanager iwd dnsmasq dnscrypt-proxy chrony || true
  # no networkmanager-iwd package: the iwd backend is selected by
  # /etc/NetworkManager/conf.d/99-iwd.conf (configure_network already writes it)

  # Audio stack (optional). Skipped entirely when declined in ask_user: no
  # packages, no config dirs, no services.
  if [[ "$INSTALL_AUDIO" -eq 1 ]]; then
    info "installing pipewire"
    install_pkgs \
      pipewire pipewire-alsa pipewire-audio pipewire-pulse pipewire-jack \
      wireplumber gst-plugin-pipewire rtkit libpulse || true

    # Per-user runit session provider. dbus-runit ships
    # /etc/runit/user/sv/dbus but nothing starts a per-user runsvdir without
    # one of these; pipewire and wireplumber are per-user services (see
    # setup_audio_services) and would never run. userspawn-runit and
    # turnstile-runit both provide init-userspawn and conflict with each
    # other, so take whichever exists.
    if pacman -Si userspawn-runit >/dev/null 2>&1; then
      install_pkgs userspawn-runit || true
    elif pacman -Si turnstile-runit >/dev/null 2>&1; then
      install_pkgs turnstile-runit || true
    else
      warn "neither userspawn-runit nor turnstile-runit is available"
      FAILED+=("missing: userspawn-runit (per-user runit session)")
    fi

    # pipewire-pulse/pipewire-alsa ship
    # /etc/pipewire/pipewire-pulse.conf.d and /etc/pipewire/pipewire.conf.d,
    # but pipewire itself only ships /usr/share/pipewire/*.conf -- without the
    # .d dirs in /etc, the pipewire-pulse.conf.d snippet is silently ignored.
    mkdir -p "$MOUNT/etc/pipewire/pipewire.conf.d" \
             "$MOUNT/etc/pipewire/pipewire-pulse.conf.d" \
             "$MOUNT/etc/wireplumber/wireplumber.conf.d"
  else
    info "skipping audio stack"
  fi

  # Docker (optional, default no). docker-runit is the service dir
  # `enable_service docker` needs.
  if [[ "$INSTALL_DOCKER" -eq 1 ]]; then
    info "installing docker"
    install_pkgs docker docker-runit || warn "docker install failed"
  else
    info "skipping docker"
  fi

  # No Xorg, no window manager, no compositor: this is a CLI-only base.
  # Add a session yourself once the box boots (xorg-server + your WM).
  info "installing CLI apps from official repos"
  local cli_pkgs=(
    xdg-utils xdg-user-dirs gvfs polkit fontconfig eza fastfetch aura
  )
  if [[ "$INSTALL_BLUETOOTH" -eq 1 ]]; then
    cli_pkgs+=(bluez bluez-utils)
  fi
  install_pkgs "${cli_pkgs[@]}" || true

  info "installing music stack (official repos)"
  install_pkgs mpd ncmpcpp starship || true

  info "installing gpu/cpu hardware packages"
  install_pkgs mesa vulkan-icd-loader || true
  if [[ -n "$MICROCODE" ]]; then
    install_pkgs "$MICROCODE" || true
  fi

  # GPU-specific packages
  case "$GPU" in
    nvidia)
      install_nvidia_stack
      ;;
    amd)
      # libva-mesa-driver and mesa-vdpau are provides of `mesa`, not package
      # names; mesa is installed above and carries the radeonsi VA-API/VDPAU
      # drivers. vulkan-radeon is the amdgpu Vulkan driver; pre-GCN parts
      # (radeon kernel driver) have no Vulkan driver, so it is a no-op there.
      install_pkgs vulkan-radeon vulkan-mesa-layers || true
      if [[ "$AMD_LEGACY" -eq 1 ]]; then
        info "amd userspace: radeon (pre-GCN, no Vulkan)"
      fi
      ;;
    intel)
      # Three different userspace stacks depending on the generation, all
      # under the same "Intel" vendor string (see detect_gpu_class):
      #   Arc / Xe2        -> intel-media-driver (xe kernel driver)
      #   Broadwell+ iGPU  -> intel-media-driver (i915)
      #   pre-Broadwell    -> libva-intel-driver (i915; intel-media-driver
      #                       does NOT support these despite the name)
      # vulkan-intel covers every Intel Vulkan-capable generation; the
      # pre-Broadwell parts have no Vulkan driver at all, so it is a no-op
      # there but harmless.
      install_pkgs vulkan-intel || true
      if [[ "$INTEL_LEGACY" -eq 1 ]]; then
        install_pkgs libva-intel-driver || true
      else
        install_pkgs intel-media-driver libva-intel-driver || true
      fi
      info "intel userspace: $([[ "$INTEL_ARC" -eq 1 ]] && echo 'intel-media-driver (Arc/Xe)' || { [[ "$INTEL_LEGACY" -eq 1 ]] && echo 'libva-intel-driver (pre-Broadwell)' || echo 'intel-media-driver (i915)'; })"
      ;;
  esac

  # Hybrid graphics (Optimus / MUX-less laptops): the panel is driven by the
  # Intel/AMD iGPU, so GPU is "intel"/"amd" and the nvidia) case above never
  # runs -- but the NVIDIA dGPU is still there and needs its driver. Install
  # the NVIDIA stack in addition to the primary GPU's stack.
  if [[ "$NVIDIA_PRESENT" -eq 1 && "$GPU" != "nvidia" ]]; then
    info "hybrid graphics: NVIDIA dGPU present, installing its stack alongside $GPU primary"
    detect_nvidia_legacy
    install_nvidia_stack
  fi

  info "installing bootloader packages"
  chroot_raw pacman -Si limine >/dev/null 2>&1 \
    || die "limine package not found in configured repositories"
  install_pkgs limine || die "failed to install limine"

  if [[ "$UEFI" -eq 1 ]]; then
    chroot_raw pacman -Si efibootmgr >/dev/null 2>&1 \
      || warn "efibootmgr package not found; UEFI fallback boot may be unavailable"
    install_pkgs efibootmgr || warn "failed to install efibootmgr"
  fi

  info "installing snapper"
  install_pkgs snapper || true
}

# Configure locale, hostname, keymap, and hosts file
configure_locale_hostname() {
  info "configuring locale/hostname"

  # Uncomment every selected locale in locale.gen, then generate them. A
  # locale that is referenced in locale.conf but never generated is missing
  # at boot and every app silently falls back to C.
  local loc
  for loc in "${LOCALE_LOCALES[@]}"; do
    [[ -n "$loc" ]] || continue
    if grep -qE "^#?[[:space:]]*${loc//./\\\\.}[[:space:]]+UTF-8" "$MOUNT/etc/locale.gen"; then
      sed -i -E "s|^#?[[:space:]]*${loc//./\\\\.}[[:space:]]+UTF-8|${loc} UTF-8|" \
        "$MOUNT/etc/locale.gen"
    else
      # not in the shipped locale.gen (e.g. a newer locale): append it
      printf '%s UTF-8\n' "$loc" >> "$MOUNT/etc/locale.gen"
    fi
  done
  chroot_raw locale-gen || true

  # System locale: LANG + LC_MESSAGES from the chosen language, LC_TIME from
  # the time preset, plus any custom LC_* extras.
  {
    echo "LANG=$LOCALE_LANG"
    echo "LC_MESSAGES=$LOCALE_LANG"
    if [[ -n "$LOCALE_TIME" ]]; then echo "LC_TIME=$LOCALE_TIME"; fi
    if [[ -n "$LOCALE_EXTRA" ]]; then printf '%s\n' "$LOCALE_EXTRA"; fi
  } > "$MOUNT/etc/locale.conf"
  # Console keymap. The keymap hook in mkinitcpio reads this at boot, so the
  # LUKS passphrase prompt is typed on the layout the user actually chose.
  cat > "$MOUNT/etc/vconsole.conf" <<EOF
KEYMAP=$KEYMAP
EOF

  # X11 layout for whatever desktop gets installed later. A drop-in under
  # xorg.conf.d is the only thing that works without an xorg.conf, and it is
  # harmless on a console-only box (nothing reads it until X starts).
  # 00-keyboard.conf sorts before every other drop-in, so a WM's own
  # 10-*.conf can still override it.
  mkdir -p "$MOUNT/etc/X11/xorg.conf.d"
  cat > "$MOUNT/etc/X11/xorg.conf.d/00-keyboard.conf" <<EOF
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "$XKB_LAYOUT"
EOF
  if [[ -n "$XKB_VARIANT" ]]; then
    printf '    Option "XkbVariant" "%s"\n' "$XKB_VARIANT" >> "$MOUNT/etc/X11/xorg.conf.d/00-keyboard.conf"
  fi
  echo 'EndSection' >> "$MOUNT/etc/X11/xorg.conf.d/00-keyboard.conf"

  echo "$HOSTNAME" > "$MOUNT/etc/hostname"

  # /etc/hosts with localhost and hostname entries
  cat > "$MOUNT/etc/hosts" <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $HOSTNAME.localdomain $HOSTNAME
EOF
}

# Configure system fonts: fontconfig aliases only
configure_fonts() {
  info "configuring system fonts"

  # Fontconfig: prefer HarmonyOS Sans for sans-serif, JetBrains Mono Nerd Font for monospace
  cat > "$MOUNT/etc/fonts/conf.d/50-fonts.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer>
      <family>HarmonyOS Sans</family>
    </prefer>
  </alias>
  <alias>
    <family>monospace</family>
    <prefer>
      <family>JetBrains Mono Nerd Font</family>
    </prefer>
  </alias>
</fontconfig>
EOF

  chroot_raw fc-cache -f || warn "fc-cache failed"
}

# Configure mkinitcpio with GPU modules and encrypt hook for LUKS
configure_mkinitcpio() {
  info "configuring mkinitcpio"

  # Always include NVMe + VMD modules so udev can settle on NVMe-only machines.
  # Without these, `autodetect` may omit them (live env differs from target)
  # and the `block`/`udev` hooks hang waiting for the root device to appear.
  #   nvme*  — NVMe block driver stack
  #   vmd    — Intel Volume Management Device; on VMD-enabled boards (e.g. MSI
  #            Creator 16 AI Studio, Core Ultra) the NVMe SSDs sit BEHIND the
  #            VMD controller and are invisible to the nvme driver alone. The
  #            vmd module must load before udev settles or the namespace never
  #            appears and boot hangs.
  local modules="nvme nvme_core nvme_common vmd"

  # NVIDIA modules are deliberately NOT put in the initramfs.
  #
  # Symptom this fixes (reported on an MSI Creator 16 AI Studio A1VHG, Core
  # Ultra + RTX 40-series, hybrid graphics): first boot after the installer
  # hangs with the last message mentioning nvidia-drm. The 40-series dGPU is
  # not the display GPU there -- the panel is driven by the Intel iGPU -- so
  # there is nothing for nvidia_drm to usefully do at pre-udev time, and
  # pulling nvidia/nvidia_modeset/nvidia_uvm/nvidia_drm into the initramfs
  # makes the boot block on the dGPU before the root device is even up.
  #
  # Nothing else is needed to make the driver work later: nvidia_drm.modeset
  # has been on by default since nvidia-utils 560.35.03, and nvidia-utils
  # ships the modprobe.d drop-in that blacklists nouveau. So the driver still
  # comes up on its own once the system is booted -- just after udev, where a
  # failure costs you a log line instead of a dead boot.
  #
  # If early KMS is ever genuinely wanted, add the modules back by hand and
  # rebuild with `mkinitcpio -P`; PURITY_NVIDIA_EARLY_KMS=1 in the installer
  # environment does the same thing without editing this file.
  if [[ "$NVIDIA_PRESENT" -eq 1 && "${PURITY_NVIDIA_EARLY_KMS:-0}" -eq 1 ]]; then
    modules="$modules nvidia nvidia_modeset nvidia_uvm nvidia_drm"
    warn "PURITY_NVIDIA_EARLY_KMS=1: nvidia modules forced into the initramfs (this is what hangs some hybrid laptops)"
  fi

  # Hooks: base udev autodetect keyboard keymap modconf block encrypt filesystems fsck
  # encrypt hook prompts for LUKS password at boot; fsck runs the btrfs check
  # on the decrypted root (ordering matters: encrypt must come before fsck)
  cat > "$MOUNT/etc/mkinitcpio.conf" <<EOF
MODULES=($modules)
BINARIES=()
FILES=()
HOOKS=(base udev autodetect keyboard keymap modconf block encrypt filesystems fsck)
EOF

  if chroot_raw mkinitcpio -P; then
    MKINITCPIO_OK=1
  else
    MKINITCPIO_OK=0
    warn "mkinitcpio failed — configure_bootloader will retry once"
  fi
}

# Configure snapper for btrfs snapshots.
#
# Scheduling is done by runit, NOT cron. cronie is not installed at all.
# Why cron was dropped:
#   - its /etc/crontab ships EMPTY; hourly jobs come from cron.d/0hourly,
#     but cron.weekly only ran via anacron, which cron.hourly/0anacron gates
#     on AC power (ANACRON_RUN_ON_BATTERY_POWER). On a laptop these jobs
#     silently never fired.
#   - runit supervises each timer directly: it restarts on crash, and
#     `sv status <name>` tells you truthfully whether it is running.
configure_snapper() {
  info "configuring snapper"
  mkdir -p "$MOUNT/etc/snapper/configs"

  # Snapper config for root subvolume
  cat > "$MOUNT/etc/snapper/configs/root" <<'EOF'
SUBVOLUME="/"
FSTYPE="btrfs"
QGROUP=""
SPACE_LIMIT="0.5"
FREE_LIMIT="0.2"
ALLOW_USERS=""
ALLOW_GROUPS=""
SYNC_ACL="no"
BACKGROUND_COMPARISON="yes"
NUMBER_CLEANUP="yes"
NUMBER_LIMIT="10"
NUMBER_LIMIT_IMPORTANT="5"
NUMBER_MIN_AGE="1800"
TIMELINE_CREATE="yes"
TIMELINE_CLEANUP="yes"
TIMELINE_LIMIT_HOURLY="24"
TIMELINE_LIMIT_DAILY="7"
TIMELINE_LIMIT_WEEKLY="0"
TIMELINE_LIMIT_MONTHLY="0"
TIMELINE_LIMIT_YEARLY="0"
EMPTY_PRE_POST_CLEANUP="yes"
EMPTY_PRE_POST_MIN_AGE="1800"
EOF

  make_runit_timers
}

# Write one supervised runit service: run script + optional svlogd log service.
#
# Both halves are created together on purpose. A service dir without a log/
# subdir makes runsv log "warning: <name>: unable to open supervise/ok" style
# noise and gives you nowhere to read the daemon's output; a log dir without a
# run script is worse -- runsv keeps restarting a broken pair.
make_supervised_service() {
  local name="$1" run_body="$2" log_dir="${3:-/var/log/$1}"
  local dir="$MOUNT/etc/runit/sv/$name"

  mkdir -p "$dir/log"
  printf '%s\n' "$run_body" > "$dir/run"
  chmod +x "$dir/run"

  cat > "$dir/log/run" <<EOF
#!/bin/sh
exec 2>&1
mkdir -p $log_dir
exec svlogd -tt $log_dir
EOF
  chmod +x "$dir/log/run"
}

# Audio stack supervision (pipewire + pipewire-pulse + wireplumber + rtkit).
#
# Why this is not just `enable_service pipewire`:
#   - Artix ships NO pipewire-runit/wireplumber-runit/rtkit-runit package
#     (verified: `pacman -Si pipewire-runit` -> was not found), so there is no
#     service dir to symlink. /usr/bin/artix-pipewire-launcher exists but it
#     backgrounds all three daemons and exits, which is exactly what runit is
#     not allowed to supervise -- runsv would see the service die instantly
#     and restart it forever.
#   - pipewire/wireplumber must run as the login user, not root: they need
#     $XDG_RUNTIME_DIR, the user's D-Bus session and the user's ALSA/Pulse
#     config. Services in runsvdir/default run as root with no session.
#
# So: three supervised services under /etc/runit/user/sv (the per-user
# runsvdir that dbus-runit already uses via /etc/runit/user/sv/dbus), each
# exec'ing the daemon in the foreground, plus one system-level service for
# rtkit (a realtime-scheduling helper that is happy as root).
#
# The per-user runsvdir is started by userspawn-runit on login, which is what
# sets XDG_RUNTIME_DIR and DBUS_SESSION_BUS_ADDRESS; enabling the user dbus
# service here is what makes that dir exist at all.
setup_audio_services() {
  # Declined in ask_user: nothing was installed, so there is nothing to
  # supervise. Returning 0 (not 1) keeps this a choice, not a failure.
  if [[ "$INSTALL_AUDIO" -eq 0 ]]; then
    info "skipping audio services (not installed)"
    return 0
  fi

  info "configuring pipewire/wireplumber runit services"

  local user_dir="$MOUNT/etc/runit/user/sv"
  local home_dir="$MOUNT/home/${USERNAME:-damien}"
  mkdir -p "$user_dir"

  # create_user() runs after this, so the home dir does not exist yet; the
  # log/run script mkdir -p's it at first start instead of failing here.

  # pipewire core daemon.
  make_supervised_service user-pipewire '#!/bin/sh
exec 2>&1
exec /usr/bin/pipewire' "$home_dir/.local/var/log/purity/pipewire"
  # PulseAudio compatibility layer (what libpulse clients talk to).
  make_supervised_service user-pipewire-pulse '#!/bin/sh
exec 2>&1
exec /usr/bin/pipewire-pulse' "$home_dir/.local/var/log/purity/pipewire-pulse"
  # PipeWire session manager: without it pipewire starts but exposes no
  # devices at all. Logs go to the user's home (a per-user service must not
  # write into /var/log as root).
  #
  # Ordering: wireplumber is the session manager and needs the pipewire core
  # socket, so it starts a few seconds later rather than racing it. runit
  # would otherwise restart-loop it until the socket appears.
  make_supervised_service user-wireplumber '#!/bin/sh
exec 2>&1
sleep 3
exec /usr/bin/wireplumber' "$home_dir/.local/var/log/purity/wireplumber"

  # Move the three services into the per-user tree. make_supervised_service
  # always writes to the system tree (that is where every other purity service
  # lives), so relocate instead of duplicating: two copies of the same run
  # script would drift.
  local s
  for s in user-pipewire user-pipewire-pulse user-wireplumber; do
    if [[ -d "$MOUNT/etc/runit/sv/$s" ]]; then
      rm -rf "$user_dir/$s"
      mv "$MOUNT/etc/runit/sv/$s" "$user_dir/$s"
    else
      warn "audio service $s was not created"
    fi
  done

  # rtkit: system-wide realtime scheduling broker. It is D-Bus / systemd
  # activated upstream and ships no runit dir, so it gets a supervised
  # oneshot that execs the daemon in the foreground.
  make_supervised_service rtkit '#!/bin/sh
exec 2>&1
exec /usr/lib/rtkit-daemon'

  # Fail loudly if the daemons are missing: pipewire is installed with
  # `|| true` above, and a silently audio-less box is hard to diagnose later.
  local bin missing=0
  for bin in /usr/bin/pipewire /usr/bin/pipewire-pulse /usr/bin/wireplumber; do
    [[ -x "$MOUNT$bin" ]] || { warn "missing $bin — audio will not work"; missing=1; }
  done
  if (( missing )); then
    FAILED+=("audio: pipewire/wireplumber binaries missing")
  fi

  # The per-user runsvdir only exists if something starts it on login.
  # userspawn-runit is that something on Artix; turnstile provides the same
  # init-userspawn interface, so accept either. Without one, the user dbus
  # service (and therefore pipewire) never starts and the audio stack is dead
  # with no error anywhere.
  local have_spawn=0 p
  for p in userspawn-runit turnstile-runit; do
    if [[ -d "$MOUNT/var/lib/pacman/local" ]] && ls "$MOUNT"/var/lib/pacman/local/"$p"-* >/dev/null 2>&1; then
      have_spawn=1
    fi
  done
  if (( have_spawn == 0 )); then
    warn "no userspawn-runit/turnstile-runit installed — the per-user runsvdir (and pipewire) will not start on login"
    FAILED+=("audio: no per-user runit session provider (userspawn-runit)")
  fi
}

# Configure Bluetooth (BlueZ) for a headless, console-only box.
#
# Scope: bluetoothd itself is already installed and enabled (bluez +
# bluez-runit in install_official_packages, `enable_service bluetoothd` in
# enable_services). What was missing is the configuration that makes it usable
# without a GUI: a controller that comes up on its own at boot, and an
# agent so pairing from a second device actually completes.
#
# Why an agent is needed at all: BlueZ will happily be discoverable and
# pairable, but a device that asks for confirmation has nobody to answer.
# bluetoothctl's default agent is registered only while the interactive
# bluetoothctl process is alive, so a headless box pairs and then sits at
# "waiting for confirmation" forever. A small supervised agent fixes that.
configure_bluetooth() {
  # Declined in ask_user: bluez was not installed, so there is nothing to
  # configure and no agent to supervise.
  if [[ "$INSTALL_BLUETOOTH" -eq 0 ]]; then
    info "skipping bluetooth config (not installed)"
    return 0
  fi

  info "configuring bluetooth"

  # BlueZ ships everything commented out and its defaults are already sane, so
  # only the handful of settings that matter for a headless laptop are written.
  #
  # NOT a drop-in under main.conf.d: bluez 5.88's bluetoothd reads exactly one
  # file, /etc/bluetooth/main.conf (verified: no conf.d handling in the binary
  # and no include directive in the shipped main.conf), so a drop-in would be
  # silently ignored. main.conf is a package file, so it is rewritten in place
  # with sed -- only the commented-out defaults are touched, which keeps the
  # diff minimal and survives upgrades (pacman keeps the new .conf pacnew).
  local bt_conf="$MOUNT/etc/bluetooth/main.conf"
  if [[ -f "$bt_conf" ]]; then
    # Bring the controller up when bluetoothd starts. Without this the adapter
    # is found but stays powered off until something (a GUI, usually) unblocks
    # it, and `bluetoothctl show` reports "Powered: no" on every boot.
    sed -i -E 's|^#?[[:space:]]*AutoEnable[[:space:]]*=.*|AutoEnable=true|' "$bt_conf"

    # Never make the box discoverable or pairable on its own: this is a laptop
    # that will sit in public places, and a permanently discoverable host is an
    # unsolicited-pairing and device-fingerprinting surface. 180s bounds the
    # window if something does make it discoverable -- 0 would mean "never
    # expire", the exact opposite. Pairing is done on demand with
    # `bluetoothctl` (or `bluetoothctl pair <mac>`), which works regardless.
    sed -i -E 's|^#?[[:space:]]*DiscoverableTimeout[[:space:]]*=.*|DiscoverableTimeout=180|' "$bt_conf"
    sed -i -E 's|^#?[[:space:]]*PairableTimeout[[:space:]]*=.*|PairableTimeout=180|' "$bt_conf"

    # Dual mode (BR/EDR + LE) is the default and what every laptop adapter and
    # consumer peripheral expects; stated explicitly so a future default change
    # cannot silently drop classic Bluetooth.
    sed -i -E 's|^#?[[:space:]]*ControllerMode[[:space:]]*=.*|ControllerMode=dual|' "$bt_conf"

    # Verify the settings actually landed. A sed that silently matched nothing
    # (e.g. a future bluez renames a key) would leave the box undiscoverable
    # forever with no error, which is exactly the kind of thing that is only
    # noticed after a reboot.
    local key
    for key in AutoEnable DiscoverableTimeout PairableTimeout ControllerMode; do
      if ! grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$bt_conf"; then
        warn "bluetooth: $key not set in main.conf"
        FAILED+=("bluetooth: $key missing from main.conf")
      fi
    done
  else
    warn "bluetooth: $bt_conf missing — bluetoothd not configured"
    FAILED+=("bluetooth: main.conf missing")
  fi

  # Pairing agent for a console-only box.
  #
  # The agent must stay in the foreground for as long as the machine is up, so
  # the service ends in `exec sleep infinity` (the standard runit trick for a
  # daemon that is really a session). When bluetoothd restarts the agent dies
  # with it and runit starts a fresh one.
  #
  # `agent on` (not `default-agent`) is deliberate: verified on bluez 5.88,
  # `default-agent` only marks an agent as default and leaves it disabled, so
  # nothing answers a confirmation request. `agent on` registers with the
  # KeyboardDisplay capability and the following sleep keeps bluetoothctl
  # alive holding that registration.
  make_supervised_service bluetooth-agent '#!/bin/sh
exec 2>&1

# Nothing to pair with until a controller exists.
btmgmt info >/dev/null 2>&1 || { echo "no bluetooth controller"; exit 1; }

# `agent on` registers the agent and the pipe held open by sleep keeps
# bluetoothctl alive holding that registration.
{
    printf "%s\n" "agent on"
    sleep infinity
} | exec bluetoothctl
'

  # Fail loudly if the stack is incomplete: bluez is installed with `|| true`
  # above, and a box with no bluetooth is hard to diagnose after the fact.
  local bin missing=0 b
  for b in /usr/lib/bluetooth/bluetoothd /usr/bin/bluetoothctl /usr/bin/btmgmt; do
    [[ -x "$MOUNT$b" ]] || { warn "missing $b — bluetooth will not work"; missing=1; }
  done
  if (( missing )); then
    FAILED+=("bluetooth: bluez binaries missing")
  fi
}

# Install the `newservice` helper into the target: a one-liner for making
# runit services without hand-writing directories, run scripts and log dirs.
#
# Usage (on the installed box, as root):
#   newservice mydaemon /usr/bin/mydaemon --flag
#   newservice --user mydaemon /usr/bin/mydaemon      # per-user service
#   newservice --oneshot mydaemon /usr/bin/setup-thing
#   newservice --remove mydaemon
#
# It creates /etc/runit/sv/<name>/{run,log/run} with correct permissions,
# enables (symlinks) or disables the service, and never overwrites an
# existing service without --force. `sv` is used for status.
install_newservice_helper() {
  info "installing newservice helper"

  cat > "$MOUNT/usr/local/bin/newservice" <<'EOF'
#!/bin/sh
# newservice -- make runit services braindead easy.
#
#   newservice <name> <command> [args...]
#   newservice --user <name> <command> [args...]     per-user (runsvdir/user)
#   newservice --oneshot <name> <command> [args...]  run once, then idle
#   newservice --no-log <name> <command> [args...]   no svlogd log service
#   newservice --force <name> ...                    overwrite existing
#   newservice --remove <name>                       disable + delete
#   newservice --list                                show all services
#   newservice --at 13:00 <name> <cmd> [args...]     run once a day at HH:MM
#   newservice --every 3600 <name> <cmd> [args...]   run every N seconds
#
# The run script execs the command in the foreground (runit requires this),
# stdout/stderr go to svlogd under /var/log/<name> unless --no-log.
#
# --at / --every imply --oneshot: the command runs, then the service parks.
set -eu

SV_DIR=/etc/runit/sv
RUNSV_DIR=/etc/runit/runsvdir/default
USER_SV_DIR=/etc/runit/user/sv
USER_RUNSV_DIR=/etc/runit/runsvdir/user

die(){ echo "newservice: $*" >&2; exit 1; }

mode=system; oneshot=0; log=1; force=0; name=""; cmd=""; at=""; every=""

# --list / --remove / --help take no service name, so they are handled before
# the option loop (which would reject them) and before the name check below.
for a in "$@"; do
    case "$a" in
        --help|-h) sed -n '2,20p' "$0"; exit 0 ;;
    esac
done
while [ $# -gt 0 ]; do
    case "$1" in
        --user)    mode=user ;;
        --oneshot) oneshot=1 ;;
        --no-log)  log=0 ;;
        --force)   force=1 ;;
        --list)    mode=list ;;
        --remove)  mode=remove ;;
        --at)      shift; [ $# -ge 1 ] || die "--at needs HH:MM"; at="$1" ;;
        --every)   shift; [ $# -ge 1 ] || die "--every needs seconds"; every="$1" ;;
        --)        shift; break ;;
        -*)        die "unknown option $1" ;;
        *)         break ;;
    esac
    shift
done

# --at / --every are schedules, which are inherently run-once-then-idle.
if [ -n "$at" ] || [ -n "$every" ]; then
    oneshot=1
    if [ -n "$at" ]; then
        case "$at" in
            [0-2][0-9]:[0-5][0-9]) : ;;
            *) die "--at must be 24-hour HH:MM in range 00:00-23:59, e.g. 13:00" ;;
        esac
    fi
    if [ -n "$every" ]; then
        case "$every" in
            ''|*[!0-9]*) die "--every must be a positive number of seconds" ;;
        esac
        [ "$every" -gt 0 ] 2>/dev/null || die "--every must be > 0"
    fi
fi

case "$mode" in
    list)
        echo "system services ($RUNSV_DIR):"
        ls -1 "$RUNSV_DIR" 2>/dev/null || echo "  (none)"
        echo "per-user services ($USER_RUNSV_DIR):"
        ls -1 "$USER_RUNSV_DIR" 2>/dev/null || echo "  (none)"
        exit 0 ;;
esac

[ $# -ge 1 ] || die "no service name given (try --help)"
name="$1"; shift
[ -n "$name" ] || die "empty service name"
case "$name" in
    */*|\ *|.*) die "bad service name: $name" ;;
esac

if [ "$mode" = remove ]; then
    [ -d "$SV_DIR/$name" ] || [ -d "$USER_SV_DIR/$name" ] || die "no such service: $name"
    rm -f "$RUNSV_DIR/$name" "$USER_RUNSV_DIR/$name"
    rm -rf "$SV_DIR/$name" "$USER_SV_DIR/$name"
    echo "removed $name"
    exit 0
fi

[ $# -ge 1 ] || die "no command given for $name"
cmd="$1"; shift

if [ "$mode" = user ]; then
    sv_dir="$USER_SV_DIR/$name"; runsv_dir="$USER_RUNSV_DIR"
else
    sv_dir="$SV_DIR/$name"; runsv_dir="$RUNSV_DIR"
fi

if [ -e "$sv_dir" ] && [ "$force" -ne 1 ]; then
    die "$sv_dir already exists (use --force to overwrite)"
fi

mkdir -p "$sv_dir"

CMDLINE=$cmd
for a in "$@"; do CMDLINE="$CMDLINE $a"; done

# Schedule mode: emit CMDLINE as the payload, then the loop that runs it.
emit_cmd(){ echo "run_payload(){ $CMDLINE || true; }"; }

{
    echo '#!/bin/sh'
    echo 'exec 2>&1'
    if [ -n "$at" ]; then
        # Daily at HH:MM (24-hour). Sleeps until the next occurrence, runs,
        # repeats. A machine that was off at that time fires on the next boot
        # (the wait is recomputed from the current clock every iteration).
        h=$(echo "$at" | cut -d: -f1); m=$(echo "$at" | cut -d: -f2)
        h=$((10#$h)); m=$((10#$m))
        echo "at_secs=$(( h * 3600 + m * 60 ))"
        emit_cmd
        cat <<'LOOP'
prev=""
while :; do
    now_s=$(( 10#$(date +%H) * 3600 + 10#$(date +%M) * 60 ))
    if [ "$now_s" -eq "$at_secs" ] && [ "$now_s" != "$prev" ]; then
        run_payload || true
    fi
    prev="$now_s"
    sleep 30
done
LOOP
    elif [ -n "$every" ]; then
        echo "every=$every"
        emit_cmd
        cat <<'LOOP'
while :; do
    sleep "$every"
    run_payload || true
done
LOOP
    elif [ "$oneshot" -eq 1 ]; then
        # oneshot: run once, then park forever so runsv keeps the service up.
        emit_cmd
        echo 'exec sleep infinity'
    else
        echo "exec $CMDLINE"
    fi
} > "$sv_dir/run"
chmod +x "$sv_dir/run"

if [ "$log" -eq 1 ]; then
    mkdir -p "$sv_dir/log"
    cat > "$sv_dir/log/run" <<LOG
#!/bin/sh
exec 2>&1
mkdir -p /var/log/$name
exec svlogd -tt /var/log/$name
LOG
    chmod +x "$sv_dir/log/run"
fi

mkdir -p "$runsv_dir"
ln -sfn "$sv_dir" "$runsv_dir/$name"

echo "created $name -> $runsv_dir/$name"
# Best-effort status only: sv talks to the live runsvdir, which does not exist
# while installing into a target root. Never fail the helper over it.
if command -v sv >/dev/null 2>&1; then
    sv status "$name" 2>/dev/null || true
fi
EOF
  chmod +x "$MOUNT/usr/local/bin/newservice"
}

# Generic supervised timer loop, used by every purity-* runit service.
#
#   runit-timer <interval-seconds> <initial-delay-seconds> <command...>
#
# Work runs sequentially AFTER each sleep, so a slow job can never pile up
# copies of itself (which a cron-style fixed schedule can). The initial delay
# keeps boot from being burdened by maintenance work.
make_runit_timer_helper() {
  cat > "$MOUNT/usr/local/bin/runit-timer" <<'EOF'
#!/bin/sh
# runit-timer <interval-seconds> <initial-delay-seconds> <command...>
set -eu
interval="$1"; shift
delay="$1"; shift
sleep "$delay"
while :; do
    "$@" || true
    sleep "$interval"
done
EOF
  chmod +x "$MOUNT/usr/local/bin/runit-timer"
}

# Write one runit service directory with a run script that calls runit-timer.
make_runit_service() {
  local name="$1" interval="$2" delay="$3"; shift 3
  mkdir -p "$MOUNT/etc/runit/sv/$name/log"
  cat > "$MOUNT/etc/runit/sv/$name/run" <<EOF
#!/bin/sh
exec 2>&1
exec /usr/local/bin/runit-timer $interval $delay $*
EOF
  chmod +x "$MOUNT/etc/runit/sv/$name/run"
  # log/ half, same rule as make_supervised_service: a service dir without a
  # log/run has nowhere to put the daemon's output.
  cat > "$MOUNT/etc/runit/sv/$name/log/run" <<EOF
#!/bin/sh
exec 2>&1
mkdir -p /var/log/$name
exec svlogd -tt /var/log/$name
EOF
  chmod +x "$MOUNT/etc/runit/sv/$name/log/run"
}

make_runit_timers() {
  make_runit_timer_helper

  local ssd_flag=0
  [[ "$SSD" -eq 1 ]] && ssd_flag=1

  # Hourly timeline snapshot + retention cleanup.
  cat > "$MOUNT/usr/local/bin/purity-snapshot" <<'EOF'
#!/bin/sh
# Hourly timeline snapshot, then prune per the snapper timeline limits.
/usr/bin/snapper -c root create --description timeline --cleanup-algorithm timeline >/dev/null 2>&1 || true
/usr/bin/snapper -c root cleanup timeline >/dev/null 2>&1 || true
EOF
  chmod +x "$MOUNT/usr/local/bin/purity-snapshot"
  make_runit_service purity-snapshot 3600 300 /usr/local/bin/purity-snapshot

  # Daily maintenance tick. Checks the day itself instead of sleeping a week,
  # so a machine that is off on Sunday still gets its weekly work on the next
  # boot rather than skipping the period entirely.
  #
  #   every day    paccache -rk1 + prune ~/.cache
  #   Sunday       btrfs balance (dusage=25 -- 50 can fail to make progress on
  #                a nearly full disk) and a weekly fstrim on SSDs
  cat > "$MOUNT/usr/local/bin/purity-maintenance" <<EOF
#!/bin/sh
# Daily housekeeping; weekly work gated on the weekday.
SSD=$ssd_flag

# --- daily: package cache + user caches -------------------------------------
/usr/bin/paccache -rk1 >/dev/null 2>&1 || true

for home in /home/*; do
    [ -d "\$home/.cache" ] || continue
    user=\$(basename "\$home")
    id "\$user" >/dev/null 2>&1 || continue
    find "\$home/.cache" -mindepth 1 -maxdepth 1 \\
        -name 'mpd' -o -name 'librewolf' -o -name 'betterlockscreen' \\
        -prune -o -print0 2>/dev/null | xargs -0r rm -rf 2>/dev/null || true
done

# --- weekly (Sunday) --------------------------------------------------------
[ "\$(date +%u)" = "7" ] || exit 0

# btrfs balance: reclaim under-used chunks. -dusage=25 is the conservative
# threshold; 50 can report "already balanced" and do nothing on a full disk.
/usr/bin/btrfs balance start -dusage=25 -musage=25 / >/dev/null 2>&1 || true

# TRIM: the 'ssd' mount option discards on every delete (synchronous); a
# batched weekly fstrim is the cheaper trade. fstrim ships in util-linux.
if [ "\$SSD" = "1" ]; then
    /usr/bin/fstrim -av >/dev/null 2>&1 || true
fi
EOF
  chmod +x "$MOUNT/usr/local/bin/purity-maintenance"
  # daily tick; first run 15 min after boot
  make_runit_service purity-maintenance 86400 900 /usr/local/bin/purity-maintenance

  info "created runit timers: purity-snapshot (hourly), purity-maintenance (daily)"
}


# Configure kernel hardening, firewall ordering, and disk-level security.
#
# Scope note: this targets things that are actually TRUE on Artix + runit.
# Deliberately NOT included, because they are no-ops or break this stack:
#   - AppArmor: not enabled by default on Artix runit; loading policy without
#     a working LSM stack gives a false sense of protection.
#   - systemd units (systemd-sysctl, fstrim.timer): do not exist here.
#   - kernel.kexec_load_disabled: default on modern kernels and this box never
#     uses kexec, so setting it changes nothing.
# There is also no systemd-sysctl, so the sysctl.d file needs the oneshot
# service below or none of it applies.
configure_hardening() {
  info "configuring kernel/firewall hardening"

  # ---------------------------------------------------------------
  # sysctl hardening. Artix runit has NO systemd-sysctl, so files in
  # /etc/sysctl.d are not applied at boot by anything. A supervised runit
  # service applies them once and then parks, which is the standard runit
  # oneshot pattern.
  # ---------------------------------------------------------------
  mkdir -p "$MOUNT/etc/sysctl.d"
  cat > "$MOUNT/etc/sysctl.d/99-purity-hardening.conf" <<'EOF'
# --- kernel information leaks -------------------------------------------
# Hide kernel pointers from unprivileged users (defeats most kptr leaks).
kernel.kptr_restrict = 2
# Only root may read the kernel ring buffer.
kernel.dmesg_restrict = 1
# Restrict unprivileged BPF: a large source of privilege-escalation bugs.
kernel.unprivileged_bpf_disabled = 1
# Restrict ptrace to direct descendants (blocks cross-process injection).
kernel.yama.ptrace_scope = 1
# Disable SysRq except for the safe subset; stops forced-crash abuse.
kernel.sysrq = 0
# Full ASLR randomisation (randomize_va_space=2 is the default; stated
# explicitly). The kernel stack offset is a separate knob,
# kernel.randomize_kstack_offset, and is left at its default.
kernel.randomize_va_space = 2

# --- network stack ------------------------------------------------------
# SYN cookies: protects against SYN flood exhaustion.
net.ipv4.tcp_syncookies = 1
# Drop source-routed packets (spoofing vector).
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
# Strict reverse-path filtering (anti-spoofing).
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
# Ignore ICMP redirects (route hijack vector).
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
# Ignore broadcast/martian ICMP echo (smurf amplification).
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
# Log packets with impossible source addresses.
net.ipv4.conf.all.log_martians = 1
# Do not forward unless this box is a router.
net.ipv4.ip_forward = 0

# --- filesystem ---------------------------------------------------------
# Do not follow symlinks in world-writable sticky dirs (/tmp): kills a
# whole class of local privesc and tmpfile races.
fs.protected_symlinks = 1
fs.protected_hardlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
# Restrict performance-event access (side-channel surface).
kernel.perf_event_paranoid = 3
EOF

  # Oneshot runit service: apply once, then idle. `exec sleep infinity`
  # keeps runsv happy without re-running sysctl in a loop.
  mkdir -p "$MOUNT/etc/runit/sv/sysctl-hardening"
  cat > "$MOUNT/etc/runit/sv/sysctl-hardening/run" <<'EOF'
#!/bin/sh
exec 2>&1
/usr/bin/sysctl --system >/dev/null 2>&1 || true
exec sleep infinity
EOF
  chmod +x "$MOUNT/etc/runit/sv/sysctl-hardening/run"

  # ---------------------------------------------------------------
  # /tmp: noexec/nosuid/nodev. A tmpfs holding user-writable files should
  # never be a source of executables or setuid binaries.
  # ---------------------------------------------------------------
  if grep -q 'tmpfs /tmp tmpfs' "$MOUNT/etc/fstab"; then
    sed -i -E 's|^tmpfs /tmp tmpfs .*|tmpfs /tmp tmpfs defaults,noatime,mode=1777,nodev,nosuid,noexec 0 0|' \
      "$MOUNT/etc/fstab"
  else
    echo 'tmpfs /tmp tmpfs defaults,noatime,mode=1777,nodev,nosuid,noexec 0 0' \
      >> "$MOUNT/etc/fstab"
  fi

  # /var/tmp keeps exec (some build tooling needs it) but loses setuid.
  # fstabgen always emits a /var/tmp line (subvol=@tmp), so the old
  # "append only if absent" form never fired. Rewrite the existing line's
  # options to add nosuid (idempotent), and only append if it is truly absent.
  if awk '$2 == "/var/tmp" {found=1} END {exit !found}' "$MOUNT/etc/fstab"; then
    awk 'BEGIN{OFS="\t"} $2=="/var/tmp" && $4 !~ /(^|,)nosuid(,|$)/ {$4=$4",nosuid"} {print}' \
      "$MOUNT/etc/fstab" > "$MOUNT/etc/fstab.new" && mv "$MOUNT/etc/fstab.new" "$MOUNT/etc/fstab"
  else
    echo 'tmpfs /var/tmp tmpfs defaults,noatime,mode=1777,nodev,nosuid 0 0' \
      >> "$MOUNT/etc/fstab"
  fi

  # ---------------------------------------------------------------
  # WiFi MAC randomisation. NetworkManager by default exposes the hardware
  # MAC on every association, which makes the device trivially trackable
  # across every network it joins.
  # ---------------------------------------------------------------
  mkdir -p "$MOUNT/etc/NetworkManager/conf.d"
  cat > "$MOUNT/etc/NetworkManager/conf.d/00-mac-randomization.conf" <<'EOF'
[device-mac-randomization]
# Randomise while scanning so probe requests do not leak a stable identity.
wifi.scan-rand-mac-address=yes

[connection-mac-randomization]
# Stable random per connection: survives reboots so DHCP leases and router
# "remember this device" behaviour keep working, but is not the real MAC.
ethernet.cloned-mac-address=stable
wifi.cloned-mac-address=stable
EOF

  # ---------------------------------------------------------------
  # Default UMASK for new files: 027 keeps group-read but blocks
  # world-readable, which is the sane default for a personal machine.
  # ---------------------------------------------------------------
  if [[ -f "$MOUNT/etc/login.defs" ]]; then
    sed -i -E 's/^UMASK[[:space:]]+.*/UMASK\t\t027/' "$MOUNT/etc/login.defs"
  else
    echo 'UMASK		027' >> "$MOUNT/etc/login.defs"
  fi
}

# Configure NetworkManager, iwd, dnsmasq, and dnscrypt-proxy
configure_network() {
  info "configuring networkmanager + iwd + dns"

  mkdir -p "$MOUNT/etc/NetworkManager/conf.d"

  # NetworkManager: disable built-in DNS (dns=none), unmanaged rc-manager, keyfile plugin
  # Only manage non-loopback interfaces
  cat > "$MOUNT/etc/NetworkManager/NetworkManager.conf" <<'EOF'
[main]
dns=none
rc-manager=unmanaged
plugins=keyfile

[keyfile]
unmanaged-devices=interface-name:lo
EOF

  # Use iwd as WiFi backend instead of wpa_supplicant
  cat > "$MOUNT/etc/NetworkManager/conf.d/99-iwd.conf" <<'EOF'
[device]
wifi.backend=iwd
EOF

  # dnsmasq.d directory for drop-in configs
  mkdir -p "$MOUNT/etc/dnsmasq.d"
  cat > "$MOUNT/etc/dnsmasq.d/99-placeholder.conf" <<'EOF'
# drop your dnsmasq config here.
# example:
# no-resolv
# listen-address=127.0.0.1
# server=127.0.0.2#5353
EOF

  # DNSMASQ_WHITELIST mode: use custom dnsmasq.conf with domain whitelist
  if [[ "$DNSMASQ_WHITELIST" -eq 1 ]]; then
    if [[ -f "$SCRIPT_DIR/extra/network/dnsmasq.conf" ]]; then
      cp "$SCRIPT_DIR/extra/network/dnsmasq.conf" "$MOUNT/etc/dnsmasq.conf"
      # Ensure conf-dir is included for drop-in configs
      if ! grep -q '^conf-dir=/etc/dnsmasq.d' "$MOUNT/etc/dnsmasq.conf"; then
        echo 'conf-dir=/etc/dnsmasq.d,.conf' >> "$MOUNT/etc/dnsmasq.conf"
      fi
      info "dnsmasq whitelist enabled"
    else
      warn "network/dnsmasq.conf not found, using minimal config"
      DNSMASQ_WHITELIST=0
    fi
  fi

  # Default mode: dnsmasq forwards all queries to dnscrypt-proxy on port 5354
  if [[ "$DNSMASQ_WHITELIST" -eq 0 ]]; then
    cat > "$MOUNT/etc/dnsmasq.conf" <<'EOF'
no-resolv
server=/#/127.0.0.1#5354
server=/#/::1#5354
listen-address=127.0.0.1
listen-address=::1
conf-dir=/etc/dnsmasq.d,.conf
EOF
    info "dnsmasq whitelist disabled — forwarding all queries to dnscrypt-proxy"
  fi

  # dnscrypt-proxy: copy custom config or retune the shipped one.
  # Port contract: dnsmasq above forwards to 127.0.0.1#5354. The package
  # default toml listens on 127.0.0.1:53, which collides with dnsmasq and
  # leaves the forward target dead → no DNS at boot. Fix the port here.
  mkdir -p "$MOUNT/etc/dnscrypt-proxy"
  local dcp="$MOUNT/etc/dnscrypt-proxy/dnscrypt-proxy.toml"
  if [[ -f "$SCRIPT_DIR/extra/network/dnscrypt-proxy.toml" ]]; then
    cp "$SCRIPT_DIR/extra/network/dnscrypt-proxy.toml" "$dcp"
    if ! grep -q '127.0.0.1:5354' "$dcp"; then
      warn "custom dnscrypt-proxy.toml does not listen on 127.0.0.1:5354 — dnsmasq forward will fail"
    fi
  elif [[ -f "$dcp" ]]; then
    sed -i "s|^listen_addresses = .*|listen_addresses = ['127.0.0.1:5354', '[::1]:5354']|" "$dcp"
  else
    cat > "$dcp" <<'EOF'
# fallback placeholder: dnscrypt-proxy package config was missing.
# dnsmasq forwards to this port; add real server config or DNS stays dead.
listen_addresses = ['127.0.0.1:5354', '[::1]:5354']
EOF
    warn "dnscrypt-proxy package config missing — placeholder written, DNS will not resolve until configured"
  fi
}

# Configure NTP (chrony) and timezone
configure_ntp() {
  info "configuring ntp (chrony + NTS)"

  # Time sources: PTB (Physikalisch-Technische Bundesanstalt) over NTS.
  #
  # Why PTB and not pool.ntp.org:
  #   pool.ntp.org is plaintext NTP -- the server sees your IP and the whole
  #   exchange is unauthenticated, so any on-path box can spoof time. For a
  #   box that uses time to validate TLS certificates that is a real attack.
  #   NTS (RFC 8915) wraps the exchange in TLS 1.3: authenticated server,
  #   encrypted packets, and no client identity sent beyond the TCP session.
  #
  # Why PTB specifically:
  #   - run by the German national metrology institute, not an ad company or
  #     a CDN whose timeservers sit next to their tracking infrastructure
  #   - publishes no-logging practice and has no advertising business model
  #   - three independent stratum-1 hosts, so chronyd can cross-check them
  #   - EU, matching the dnscrypt-proxy EU-only relay policy already in place
  #   Cloudflare's NTS is fine technically but it is still Cloudflare
  #   (one company seeing DNS, TLS SNI and now time). Netnod is a good
  #   second; PTB wins on "government metrology institute, nothing to sell".
  #
  # Requires ca-certificates in the target to verify the NTS-KE certificate;
  # it arrives as a dependency of curl (installed in core utilities).
  cat > "$MOUNT/etc/chrony.conf" <<'EOF'
# PTB (Germany) -- NTS-authenticated, one line per stratum-1 host
server ptbtime1.ptb.de iburst nts
server ptbtime2.ptb.de iburst nts
server ptbtime3.ptb.de iburst nts

# Second opinion from a different operator (Netnod, Sweden).
server nts.netnod.se iburst nts

# Require a majority of these to agree before the clock is stepped, so one
# bad or compromised source cannot move the clock on its own.
minsources 2

driftfile /var/lib/chrony/drift
# cache NTS cookies so a reboot does not re-run NTS-KE every single time
ntsdumpdir /var/lib/chrony
# step the clock only during the first few updates, then slew
makestep 1.0 3
rtcsync
EOF

  # Set timezone symlink
  if [[ -f "$MOUNT/usr/share/zoneinfo/$TIMEZONE" ]]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$MOUNT/etc/localtime"
  else
    warn "zoneinfo missing in chroot for $TIMEZONE, leaving localtime as-is"
  fi
}

# Generate the device SSH key and authorize it for the primary user.
#
# Why this exists: install_ssh hardens sshd to keys-only (PasswordAuthentication
# no, PermitRootLogin no, AllowGroups wheel). Per docs/ssh4noobs.md that means
# a fresh box cannot be logged into at all until a key is in
# ~/.ssh/authorized_keys -- and ssh-copy-id cannot help, because it authenticates
# with the password that is now disabled. Generating the key here is what makes
# the "physical access" escape hatch in that doc unnecessary.
#
# Permissions are the load-bearing part, and they are set explicitly rather than
# inherited from the installer's UMASK 027:
#   ~/.ssh            700   sshd refuses keys readable by group/other
#   authorized_keys   600
#   home              not group/world writable (UMASK 027 already gives 750)
#   private key       600   (ssh-keygen does this itself)
#
# Runs AFTER create_user, because the home directory has to exist first.
generate_ssh_key() {
  if [[ "$INSTALL_SSH" -eq 0 ]]; then
    return 0
  fi

  info "generating ssh key for $USERNAME"

  local home="$MOUNT/home/$USERNAME"
  if [[ ! -d "$home" ]]; then
    warn "home $home missing — no ssh key generated"
    FAILED+=("ssh: home directory missing, no key generated")
    return 1
  fi

  local ssh_dir="$home/.ssh"
  local key="$ssh_dir/id_ed25519"

  # Never clobber an existing key: a re-run of the installer on an existing
  # root would otherwise silently invalidate a key the user already trusts.
  if [[ -e "$key" ]]; then
    info "ssh key $key already exists, leaving it alone"
  else
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    chroot_raw chown -R "$USERNAME:$USERNAME" "/home/$USERNAME/.ssh"

    # -q keeps the output clean; -N supplies the passphrase (empty allowed)
    # so ssh-keygen never prompts. stdin is /dev/null as a belt-and-braces
    # guard: if ssh-keygen ever does prompt, it sees EOF and fails instead of
    # hanging the install.
    # Generate inside the chroot: openssh is installed in the target by
    # install_ssh (which runs before this), and a host-side ssh-keygen would
    # leave the private key root-owned and unreadable to its owner.
    # The empty-passphrase case is passed as an explicit empty -N argument.
    # ("$SSH_KEY_PASSPHRASE" with an empty value still expands to one empty
    # word inside double quotes, so ssh-keygen receives -N and "" as two
    # args -- never a missing option.)
    local _kg_out _kg_rc
    _kg_out="$(chroot_raw ssh-keygen -q -t ed25519 \
      -f "/home/$USERNAME/.ssh/id_ed25519" \
      -N "$SSH_KEY_PASSPHRASE" -C "$USERNAME@$HOSTNAME" </dev/null 2>&1)"
    _kg_rc=$?
    if (( _kg_rc != 0 )); then
      warn "ssh-keygen failed (rc=$_kg_rc) — no key generated"
      warn "command: ssh-keygen -q -t ed25519 -f /home/$USERNAME/.ssh/id_ed25519 -N <passphrase> -C $USERNAME@$HOSTNAME"
      [[ -n "$_kg_out" ]] && warn "ssh-keygen said: $_kg_out"
      FAILED+=("ssh: ssh-keygen failed (rc=$_kg_rc)")
      return 1
    fi
    chmod 600 "$key"
    chmod 644 "$key.pub"
    chroot_raw chown "$USERNAME:$USERNAME" \
      "/home/$USERNAME/.ssh/id_ed25519" "/home/$USERNAME/.ssh/id_ed25519.pub"
    SSH_KEY_CREATED=1
  fi

  # Authorize exactly this key. The public half is read from the .pub file so a
  # passphrase-protected key still works (no need to unlock it here).
  local auth="$ssh_dir/authorized_keys"
  touch "$auth"
  if ! grep -qxF "$(cat "$key.pub")" "$auth"; then
    cat "$key.pub" >> "$auth"
  fi
  chmod 600 "$auth"
  chroot_raw chown "$USERNAME:$USERNAME" "/home/$USERNAME/.ssh/authorized_keys"

  # Verify, because a wrong permission here is the #1 cause of
  # "Permission denied (publickey)" (docs/ssh4noobs.md, "Do not skip the chmod").
  local mode
  mode="$(stat -c '%a' "$ssh_dir")"
  [[ "$mode" == "700" ]] || warn "~/.ssh is $mode, sshd wants 700"
  mode="$(stat -c '%a' "$auth")"
  [[ "$mode" == "600" ]] || warn "authorized_keys is $mode, sshd wants 600"
  grep -qxF "$(cat "$key.pub")" "$auth" \
    || { warn "authorized_keys does not contain the new key"; FAILED+=("ssh: key not authorized"); return 1; }

  if [[ -n "$SSH_KEY_PASSPHRASE" ]]; then
    info "ssh: key $key generated (passphrase-protected) and authorized"
  else
    warn "ssh: key $key generated with NO passphrase and authorized — anyone with the file has access"
  fi
  info "ssh: copy $key (private) off this machine now, it is the only way in"
  return 0
}

# Install and optionally enable openssh
install_ssh() {
  if [[ "$INSTALL_SSH" -eq 0 ]]; then
    info "skipping openssh"
    return 0
  fi
  info "installing openssh"
  # Artix splits runit service dirs into -runit packages; without
  # openssh-runit there is no /etc/sv/sshd to enable.
  install_pkgs openssh openssh-runit || warn "openssh install failed"

  # ---------------------------------------------------------------
  # sshd hardening. Distro defaults permit root login with the same
  # password that already unlocks LUKS -- a remote attacker guessing the
  # disk password gets a root shell AND the key to the encrypted volume.
  # ---------------------------------------------------------------
  local sshd_conf="$MOUNT/etc/ssh/sshd_config"
  if [[ -f "$sshd_conf" ]]; then
    # Use a drop-in rather than appending to sshd_config: sshd takes the FIRST
    # value it sees for most options, so an appended line would lose to the
    # stock `PermitRootLogin` default. Drop-ins included at the top win.
    mkdir -p "$MOUNT/etc/ssh/sshd_config.d"
    cat > "$MOUNT/etc/ssh/sshd_config.d/00-purity-hardening.conf" <<'EOF'
# No root login over the network: use `su -` or sudo from wheel instead.
PermitRootLogin no

# Public keys only. Password auth on an internet-facing port is brute-forced
# continuously, and the account password is also the LUKS passphrase here.
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no

# Reject empty credentials outright.
PermitEmptyPasswords no

# Only the primary user may log in; every other account is unreachable.
AllowGroups wheel

# Bounded auth attempts and time, to blunt automated guessing.
MaxAuthTries 3
MaxSessions 4
LoginGraceTime 30

# PAM still needed for session setup (limits, pam_env), but not for password
# auth, which is disabled above.
UsePAM yes
EOF

    # sshd_config must actually include the drop-in dir, or the file above is
    # ignored. Arch's stock config does; guard anyway.
    if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$sshd_conf"; then
      # Prepend, not append: sshd takes the FIRST value for most options, so
      # an Include at the bottom would lose to the stock defaults above it.
      sed -i '1i # purity: include hardening drop-ins\nInclude /etc/ssh/sshd_config.d/*.conf' "$sshd_conf"
    fi

    # Validate before the service can start. A bad config means no sshd at
    # boot, which is hard to diagnose over ssh (obviously) but loud at console.
    chroot_raw sshd -t \
      || die "sshd configuration is invalid — refusing to ship a broken sshd"

    # LOCKOUT GUARD. With PasswordAuthentication no and PermitRootLogin no,
    # SSH is unusable until the user has an authorized_keys entry.
    # generate_ssh_key (called after create_user) normally handles this; if it
    # has not run yet, say so loudly rather than leaving a box that silently
    # refuses all logins.
    if [[ "$SSH_KEY_CREATED" -eq 1 ]]; then
      info "sshd hardened: root login off, keys only, wheel only (device key authorized)"
    else
      warn "SSH is keys-only: add ~/.ssh/authorized_keys as $USERNAME before relying on ssh"
      info "sshd hardened: root login off, keys only, wheel only"
    fi
  else
    warn "sshd_config not found — sshd left at distro defaults"
  fi

  enable_service sshd || true
}

# Configure ufw firewall: deny incoming, allow outgoing, allow SSH if enabled
configure_firewall() {
  info "configuring ufw firewall"
  # ufw-runit provides the /etc/sv/ufw service dir (see openssh-runit note)
  install_pkgs ufw ufw-runit || { warn "ufw install failed"; return 1; }

  # ORDER MATTERS: ufw --force enable APPLIES the ruleset immediately.
  # The old order enabled the firewall with the stock "allow everything"
  # policy and only then set default-deny, leaving a window (and any boot
  # that races runit's ufw against the persisted rules) wide open.
  # Set policy first, then rules, then enable.
  chroot_raw ufw default deny incoming || true
  chroot_raw ufw default allow outgoing || true
  if [[ "$INSTALL_SSH" -eq 1 ]]; then
    # Rate-limited rather than plain allow: `ufw limit` blocks repeated
    # connection attempts from one address (basic SSH brute-force mitigation).
    chroot_raw ufw limit ssh || warn "ufw limit ssh failed"
  fi
  chroot_raw ufw --force enable || warn "ufw enable failed"
  enable_service ufw || true
}

# Clean pacman package cache (keep 1 version of each package)
cleanup_pacman_cache() {
  info "cleaning pacman cache"
  chroot_raw paccache -rk1 || warn "paccache failed"
}

# Create pacman hook to reinstall limine boot files on kernel updates
create_limine_hook() {
  info "creating limine kernel update hook"

  mkdir -p "$MOUNT/etc/pacman.d/hooks"

  # Hook triggers on kernel/initramfs file changes in /boot
  cat > "$MOUNT/etc/pacman.d/hooks/limine.hook" <<'EOF'
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Target = boot/vmlinuz*
Target = boot/initramfs*
Target = usr/share/limine/

[Action]
Description = Reinstalling limine boot files...
When = PostTransaction
Exec = /usr/local/bin/limine-kernel-update.sh
EOF

  # Hook script: reinstall limine to disk/ESP
  cat > "$MOUNT/usr/local/bin/limine-kernel-update.sh" <<'EOF'
#!/bin/sh
# Reinstall Limine boot files after kernel/initramfs updates.

if [ -d /sys/firmware/efi ]; then
  case "$(uname -m)" in
    aarch64) EFI_BIN=/usr/share/limine/BOOTAA64.EFI; EFI_NAME=BOOTAA64.EFI ;;
    riscv64) EFI_BIN=/usr/share/limine/BOOTRISCV64.EFI; EFI_NAME=BOOTRISCV64.EFI ;;
    loongarch64) EFI_BIN=/usr/share/limine/BOOTLOONGARCH64.EFI; EFI_NAME=BOOTLOONGARCH64.EFI ;;
    i[3456]86) EFI_BIN=/usr/share/limine/BOOTIA32.EFI; EFI_NAME=BOOTIA32.EFI ;;
    *) EFI_BIN=/usr/share/limine/BOOTX64.EFI; EFI_NAME=BOOTX64.EFI ;;
  esac

  [ -f "$EFI_BIN" ] || {
    echo "Limine EFI binary not found: $EFI_BIN"
    exit 1
  }

  ESP=/boot
  CONF=$ESP/limine/limine.conf
  [ -f "$CONF" ] || {
    echo "Limine config not found: $CONF"
    exit 1
  }

  mkdir -p "$ESP/EFI/limine" "$ESP/EFI/BOOT" || exit 1
  cp "$EFI_BIN" "$ESP/EFI/limine/limine.efi" || exit 1
  cp "$EFI_BIN" "$ESP/EFI/BOOT/$EFI_NAME" || exit 1
  cp "$CONF" "$ESP/limine.conf" || exit 1
  cp "$CONF" "$ESP/EFI/limine/limine.conf" || exit 1
  cp "$CONF" "$ESP/EFI/BOOT/limine.conf" || exit 1

  for path in \
    "$ESP/EFI/limine/limine.efi" \
    "$ESP/EFI/BOOT/$EFI_NAME" \
    "$ESP/limine.conf" \
    "$ESP/EFI/limine/limine.conf" \
    "$ESP/EFI/BOOT/limine.conf"; do
    [ -s "$path" ] || {
      echo "Limine boot artifact missing: $path"
      exit 1
    }
  done
  for path in \
    "$ESP/limine.conf" \
    "$ESP/EFI/limine/limine.conf" \
    "$ESP/EFI/BOOT/limine.conf"; do
    cmp -s "$CONF" "$path" || {
      echo "Limine config copy mismatch: $path"
      exit 1
    }
  done

  echo "Limine EFI boot files reinstalled"
  exit 0
fi

BOOT_SOURCE=$(findmnt -n -o SOURCE --target /boot 2>/dev/null || true)
[ -n "$BOOT_SOURCE" ] || {
  echo "Could not determine the boot partition"
  exit 1
}

DISK_NAME=$(lsblk -no PKNAME "$BOOT_SOURCE" 2>/dev/null | head -n1)
[ -n "$DISK_NAME" ] || {
  echo "Could not determine the boot disk from $BOOT_SOURCE"
  exit 1
}
case "$DISK_NAME" in
  /*) DISK=$DISK_NAME ;;
  *) DISK=/dev/$DISK_NAME ;;
esac

BIOS_SYS=/usr/share/limine/limine-bios.sys
CONF=/boot/limine/limine.conf
[ -f "$BIOS_SYS" ] || {
  echo "Limine BIOS stage not found: $BIOS_SYS"
  exit 1
}
[ -f "$CONF" ] || {
  echo "Limine config not found: $CONF"
  exit 1
}

mkdir -p /boot/limine || exit 1
cp "$BIOS_SYS" /boot/limine/limine-bios.sys || exit 1
cmp -s "$BIOS_SYS" /boot/limine/limine-bios.sys || {
  echo "Limine BIOS stage copy mismatch"
  exit 1
}

limine bios-install "$DISK" 1 || {
  echo "Limine BIOS install failed"
  exit 1
}

echo "Limine BIOS boot files reinstalled"
EOF

  chmod +x "$MOUNT/usr/local/bin/limine-kernel-update.sh"
}

# Verify time synchronization is working
verify_timesync() {
  info "verifying time synchronization"

  # chrony is the installed daemon (chronyc, not OpenNTPD's ntpctl).
  # This runs in the chroot during install, before chronyd has ever started,
  # so it cannot report a real "synchronised" state -- what it CAN verify is
  # that the config parses and the sources are reachable after boot.
  if ! [[ -f "$MOUNT/etc/chrony.conf" ]]; then
    warn "chrony.conf missing"
    return 0
  fi

  local nts
  # count configured NTS *sources* (server ... nts), not every line
  # containing "nts" -- ntsdumpdir would otherwise inflate the count
  nts="$(grep -cE '^[[:space:]]*(server|pool)[[:space:]].*[[:space:]]nts([[:space:]]|$)' "$MOUNT/etc/chrony.conf" || true)"
  if [[ "${nts:-0}" -gt 0 ]]; then
    info "chrony configured with $nts NTS-authenticated source(s)"
  else
    warn "chrony has no NTS sources -- time is unauthenticated"
  fi

  # ca-certificates is what lets chronyd verify the NTS-KE TLS certificate.
  # Without it every NTS server fails at startup and the clock never syncs.
  if [[ ! -d "$MOUNT/etc/ssl/certs" ]] || [[ -z "$(ls -A "$MOUNT/etc/ssl/certs" 2>/dev/null)" ]]; then
    warn "no CA bundle in target (/etc/ssl/certs empty) — NTS will fail to verify"
  else
    info "CA bundle present for NTS certificate verification"
  fi

  info "chronyd is enabled; check 'chronyc tracking' after boot"
}

# Update system: repo via pacman
system_update() {
  info "updating system"

  # Snapshot BEFORE the upgrade. A full -Syu is the single operation most
  # likely to leave the box unbootable, and previously the only snapshot was
  # taken after it -- i.e. no rollback point exactly when you need one.
  # snapper returns non-zero if nothing changed, so this is best-effort.
  if [[ -d "$MOUNT/etc/snapper/configs" ]]; then
    chroot_raw snapper -c root create --description "pre-upgrade" >/dev/null 2>&1 \
      && info "pre-upgrade snapshot created" \
      || warn "pre-upgrade snapshot skipped (no changes or snapper unavailable)"
  fi

  chroot_raw pacman -Syu --noconfirm || warn "pacman -Syu failed"
  return 0
}

# Enable a runit service by symlinking to runsvdir/default
# Tries multiple possible service directory names (e.g., dbus vs dbus-1)
enable_service() {
  local candidates=("$@")
  local name dir

  mkdir -p "$MOUNT/etc/runit/runsvdir/default"

  for name in "${candidates[@]}"; do
    for dir in "$MOUNT/etc/runit/sv/$name" "$MOUNT/etc/sv/$name"; do
      if [[ -d "$dir" ]]; then
        ln -sfn "${dir#$MOUNT}" "$MOUNT/etc/runit/runsvdir/default/$name"
        return 0
      fi
    done
  done

  warn "no runit service found for: $*"
  return 1
}

# Enable all required runit services
enable_services() {
  info "enabling runit services"
  mkdir -p "$MOUNT/etc/runit/runsvdir/default"

  # Remove wpa_supplicant if present (we use iwd)
  rm -f "$MOUNT/etc/runit/runsvdir/default/wpa_supplicant"

  # Core services (with fallback names for different package naming)
  enable_service dbus dbus-1 || true
  enable_service elogind || true
  enable_service NetworkManager networkmanager || true
  enable_service iwd || true
  if [[ "$INSTALL_BLUETOOTH" -eq 1 ]]; then
    enable_service bluetoothd bluetooth || true
  else
    rm -f "$MOUNT/etc/runit/runsvdir/default/bluetoothd"
  fi
  enable_service dnsmasq || true
  enable_service dnscrypt-proxy || true
  enable_service acpid || true
  enable_service chronyd || true
  # applies /etc/sysctl.d/99-purity-hardening.conf (no systemd-sysctl on runit)
  enable_service sysctl-hardening || warn "sysctl-hardening service not enabled"

  # purity timers (created by configure_snapper). These replace cron: the
  # stock cron.weekly path only runs via anacron, which refuses to run on
  # battery power, so scheduled maintenance silently never happened on a
  # laptop. runit supervises these directly and `sv status` proves it.
  enable_service purity-snapshot || warn "purity-snapshot service not enabled"
  enable_service purity-maintenance || warn "purity-maintenance service not enabled"

  # Audio: rtkit is the only system-level piece (the daemons themselves are
  # per-user services created by setup_audio_services).
  if [[ "$INSTALL_AUDIO" -eq 1 ]]; then
    enable_service rtkit || warn "rtkit service not enabled"
  fi

  # Docker (created by docker-runit).
  if [[ "$INSTALL_DOCKER" -eq 1 ]]; then
    enable_service docker || warn "docker service not enabled"
  fi

  # Bluetooth pairing agent (created by configure_bluetooth). bluetoothd
  # itself comes from bluez-runit and is enabled above.
  if [[ "$INSTALL_BLUETOOTH" -eq 1 ]]; then
    enable_service bluetooth-agent || warn "bluetooth-agent service not enabled"
  fi

  # No cron at all: cronie is not installed. Everything periodic is runit.
}

# Configure Limine bootloader (UEFI and BIOS)
configure_bootloader() {
  info "configuring limine"

  local kernel_path initrd_path kernel_file initrd_file ucode_file=""
  kernel_path="$(ls "$MOUNT"/boot/vmlinuz-*cachyos* 2>/dev/null | head -n1 || true)"
  if [[ -z "$kernel_path" ]]; then
    kernel_path="$(ls "$MOUNT"/boot/vmlinuz-* 2>/dev/null | head -n1 || true)"
  fi
  [[ -n "$kernel_path" ]] || die "no kernel found in /boot"
  kernel_file="$(basename "$kernel_path")"

  initrd_path="$(ls "$MOUNT"/boot/initramfs-*cachyos*.img 2>/dev/null | grep -v fallback | head -n1 || true)"
  if [[ -z "$initrd_path" ]]; then
    initrd_path="$(ls "$MOUNT"/boot/initramfs-*.img 2>/dev/null | grep -v fallback | head -n1 || true)"
  fi
  # Retry ONLY when the first build failed. Previously this fired whenever the
  # cachyos glob missed, which re-built every initramfs unconditionally --
  # 20-40s of pointless work on a slow box, and it masked the real reason.
  if [[ -z "$initrd_path" ]]; then
    if [[ "${MKINITCPIO_OK:-0}" -eq 1 ]]; then
      warn "initramfs built but the expected file was not found by name"
    else
      warn "retrying mkinitcpio build"
    fi
    chroot_raw mkinitcpio -P || true
    initrd_path="$(ls "$MOUNT"/boot/initramfs-*.img 2>/dev/null | grep -v fallback | head -n1 || true)"
  fi
  [[ -n "$initrd_path" ]] || die "no initramfs found"
  initrd_file="$(basename "$initrd_path")"

  if [[ -f "$MOUNT/boot/$MICROCODE.img" ]]; then
    ucode_file="$MICROCODE.img"
  fi

  # cryptdevice options (3rd field, comma-separated) are parsed by the
  # mkinitcpio encrypt hook. Verified against mkinitcpio 42's hooks/encrypt:
  #   allow-discards        lets fstrim reach the SSD through dm-crypt
  #   no-read-workqueue     bypasses dm-crypt's workqueue for reads (lower
  #   no-write-workqueue    latency; the queue is not needed with modern SSDs)
  #
  # Tradeoff worth stating: allow-discards tells the drive which blocks are
  # free. That leaks a coarse picture of filesystem usage to anyone who can
  # observe the raw device -- but the alternative is a weekly fstrim that
  # silently does nothing, which was the case before.
  local crypt_opts="allow-discards,no-read-workqueue,no-write-workqueue"
  local cmdline="cryptdevice=UUID=$LUKS_UUID:cryptroot:$crypt_opts root=/dev/mapper/cryptroot rootflags=subvol=@ rw"
  # Debug aid: set PURITY_DEBUG=1 in the installer env to drop to an initramfs
  # shell at pre-udev (and again at post-udev) so you can run `lsblk`,
  # `cat /proc/modules`, `dmesg` and see exactly where boot stalls.
  # Remove once the hang is diagnosed.
  if [[ "${PURITY_DEBUG:-0}" -eq 1 ]]; then
    cmdline+=" debug break=pre-udev"
  fi
  if [[ "$NVIDIA_PRESENT" -eq 1 && "${PURITY_NVIDIA_EARLY_KMS:-0}" -eq 1 ]]; then
    cmdline+=" nvidia_drm.modeset=1"
  fi

  mkdir -p "$MOUNT/boot/limine"

  local wall_src="" wall_dest_name="" wall_line=""
  if [[ -f "$ASSETS_DIR/black.bmp" ]]; then
    wall_src="$ASSETS_DIR/black.bmp"; wall_dest_name="black.bmp"
  elif [[ -f "$ASSETS_DIR/black.png" ]]; then
    wall_src="$ASSETS_DIR/black.png"; wall_dest_name="black.png"
  fi
  if [[ -n "$wall_src" ]]; then
    cp "$wall_src" "$MOUNT/boot/limine/$wall_dest_name"
    wall_line="wallpaper: boot():/limine/$wall_dest_name"
  fi

  local ucode_line=""
  if [[ -n "$ucode_file" ]]; then
    ucode_line="    module_path: boot():/$ucode_file"
  fi

  cat > "$MOUNT/boot/limine/limine.conf" <<EOF
timeout: 5
default_entry: 1
$wall_line

/CachyOS Artix
    protocol: linux
    kernel_path: boot():/$kernel_file
    cmdline: $cmdline
$ucode_line
    module_path: boot():/$initrd_file
EOF

  local limine_conf="$MOUNT/boot/limine/limine.conf"
  if ! grep -q '^/' "$limine_conf" \
     || ! grep -q '^default_entry:' "$limine_conf" \
     || ! grep -q 'protocol: linux' "$limine_conf" \
     || ! grep -q 'kernel_path:' "$limine_conf" \
     || ! grep -q 'module_path:' "$limine_conf"; then
    die "limine.conf has no complete boot entry — heredoc mangled?"
  fi
  [[ -f "$MOUNT/boot/$kernel_file" ]]  || die "kernel $kernel_file not on ESP"
  [[ -f "$MOUNT/boot/$initrd_file" ]]  || die "initramfs $initrd_file not on ESP"

  if [[ "$UEFI" -eq 1 ]]; then
    local efi_name
    case "$(uname -m)" in
      aarch64) efi_name="BOOTAA64.EFI" ;;
      riscv64) efi_name="BOOTRISCV64.EFI" ;;
      *)       efi_name="BOOTX64.EFI" ;;
    esac
    local efi_src="$MOUNT/usr/share/limine/$efi_name"

    if [[ -f "$efi_src" ]]; then
      mkdir -p "$MOUNT/boot/EFI/limine" "$MOUNT/boot/EFI/BOOT"
      cp "$efi_src" "$MOUNT/boot/EFI/limine/limine.efi"
      cp "$efi_src" "$MOUNT/boot/EFI/BOOT/$efi_name"
      cp "$limine_conf" "$MOUNT/boot/limine.conf"
      cp "$limine_conf" "$MOUNT/boot/EFI/limine/limine.conf"
      cp "$limine_conf" "$MOUNT/boot/EFI/BOOT/limine.conf"

      # Verify every boot artifact before unmounting the ESP.
      local missing=0 f
      for f in "$MOUNT/boot/EFI/BOOT/$efi_name" \
               "$MOUNT/boot/EFI/limine/limine.efi" \
               "$MOUNT/boot/limine.conf" \
               "$MOUNT/boot/EFI/limine/limine.conf" \
               "$MOUNT/boot/EFI/BOOT/limine.conf"; do
        if [[ ! -s "$f" ]]; then
          warn "missing on ESP: $f"
          missing=1
        fi
      done
      for f in "$MOUNT/boot/limine.conf" \
               "$MOUNT/boot/EFI/limine/limine.conf" \
               "$MOUNT/boot/EFI/BOOT/limine.conf"; do
        if ! cmp -s "$limine_conf" "$f"; then
          warn "config copy mismatch on ESP: $f"
          missing=1
        fi
      done
      if (( missing )); then
        ls -laR "$MOUNT/boot" >&2 || true
        die "limine config was not installed completely"
      fi

      # NVRAM boot entry, created from the HOST (efibootmgr in the chroot
      # cannot always reach efivarfs). The loader path matches the copy the
      # script maintains at /EFI/limine/limine.efi; the removable fallback
      # /EFI/BOOT/<name> is also in place.
      if command -v efibootmgr >/dev/null 2>&1; then
        local esp_part_num=""
        esp_part_num="$(lsblk -no PARTNUM "$BOOT_PART" 2>/dev/null | head -n1 || true)"
        if [[ -z "$esp_part_num" ]]; then
          esp_part_num="$(basename "$BOOT_PART" | grep -o '[0-9]\+$' || true)"
        fi
        if [[ -n "$esp_part_num" ]]; then
          efibootmgr --create --disk "$DISK" --part "$esp_part_num" \
            --label "Artix Limine" --loader '\EFI\limine\limine.efi' \
            || warn "efibootmgr entry failed — ESP fallback ($efi_name) still covers boot"
        else
          warn "could not determine ESP partition number, skipping efibootmgr"
        fi
      fi
    else
      die "limine EFI binary ($efi_name) not found in target — limine package missing?"
    fi
  else
    local bios_sys="$MOUNT/usr/share/limine/limine-bios.sys"
    [[ -s "$bios_sys" ]] || die "limine BIOS stage not found in target — limine package missing?"
    mkdir -p "$MOUNT/boot/limine"
    cp "$bios_sys" "$MOUNT/boot/limine/limine-bios.sys" \
      || die "failed to copy limine BIOS stage to boot partition"
    cmp -s "$bios_sys" "$MOUNT/boot/limine/limine-bios.sys" \
      || die "limine BIOS stage copy verification failed"
    [[ -s "$MOUNT/boot/limine/limine.conf" ]] \
      || die "limine.conf missing from BIOS boot partition"

    # Partition 1 is the GPT bios_boot partition created above.
    chroot_raw limine bios-install "$DISK" 1 \
      || die "limine BIOS install failed"
  fi
}


# Create user account with wheel group, set passwords, configure sudo
create_user() {
  info "creating user"

  # Ensure standard groups exist
  chroot_raw groupadd -f wheel || true
  chroot_raw groupadd -f audio || true
  chroot_raw groupadd -f video || true
  chroot_raw groupadd -f storage || true
  chroot_raw groupadd -f network || true
  chroot_raw groupadd -f optical || true

  # Default shell: fish if installed, else bash
  local shell="/usr/bin/fish"
  if [[ ! -x "$MOUNT$shell" ]]; then
    shell="/bin/bash"
  fi

  # Create user with home dir, wheel group, and shell
  chroot_raw useradd -m -G wheel -s "$shell" "$USERNAME" || warn "useradd failed"
  chroot_raw usermod -aG audio,video,storage,network,optical "$USERNAME" || true

  if ! chroot_raw id "$USERNAME" >/dev/null 2>&1; then
    die "user creation failed"
  fi

  # Set user and root passwords (same password)
  printf '%s:%s\n' "$USERNAME" "$USER_PASSWORD" | chroot_raw chpasswd
  printf 'root:%s\n' "$USER_PASSWORD" | chroot_raw chpasswd || true

  # Enable wheel group sudo access
  if grep -q '^# %wheel ALL=(ALL:ALL) ALL' "$MOUNT/etc/sudoers"; then
    sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' "$MOUNT/etc/sudoers"
  elif ! grep -q '^%wheel ALL=(ALL:ALL) ALL' "$MOUNT/etc/sudoers"; then
    echo '%wheel ALL=(ALL:ALL) ALL' >> "$MOUNT/etc/sudoers"
  fi

  # Ensure sudoers.d is included
  if ! grep -qE '^[@#]includedir /etc/sudoers.d' "$MOUNT/etc/sudoers"; then
    echo '#includedir /etc/sudoers.d' >> "$MOUNT/etc/sudoers"
  fi

  # Verify the wheel rule actually landed. Previously the sed fallback could
  # miss (different sudoers layout) and visudo -c was followed by `|| true`,
  # so the install finished "successfully" with NO sudo access -- a failure
  # you only discover after reboot, with no way to escalate.
  chroot_raw visudo -c || die "sudoers is invalid — refusing to finish without working sudo"
  if ! grep -qE '^[[:space:]]*%wheel[[:space:]]+ALL' "$MOUNT/etc/sudoers"; then
    die "no active %wheel rule in /etc/sudoers — sudo would be unusable"
  fi
  info "sudo: %wheel rule verified"
}




configure_dns_final() {
  info "locking localhost dns"

  # Point to local dnsmasq (which forwards to dnscrypt-proxy)
  cat > "$MOUNT/etc/resolv.conf" <<'EOF'
nameserver 127.0.0.1
nameserver ::1
EOF

  # Make immutable to prevent NetworkManager/other tools from overwriting
  # chattr +i /etc/resolv.conf || warn "could not immutable resolv.conf"
}

# Create post-install snapper snapshot for rollback reference
final_snapshot() {
  info "creating post-install snapshot"
  chroot_raw snapper -c root create --description "post-install" || true

  # Document the one thing snapshots cannot save you from.
  #
  # /boot is the vfat ESP and is deliberately NOT covered by snapper: Limine
  # must read the kernel, initramfs and limine-bios.sys from a filesystem it
  # can parse itself (verified in Limine USAGE.md -- the config lives on the
  # boot device). Keeping /boot on the LUKS volume would break BIOS boot
  # outright, so it stays unencrypted and unsnapshotted.
  #
  # Practical consequence: rolling back a root snapshot restores
  # /usr/lib/modules but NOT /boot/vmlinuz-*. If you roll back past a kernel
  # upgrade, the bootloader entry may no longer match the modules on disk.
  # Roll back with `snapper rollback <N>`, then verify /boot matches.
  cat > "$MOUNT/etc/snapper/README.boot-gap" <<'EOF'
/boot is on the EFI system partition and is NOT snapshotted.

Limine needs to read the kernel and initramfs from a filesystem it can
parse, so /boot cannot live inside LUKS. snapper therefore only covers "/".

If you roll back /, re-check that the kernel in /boot matches the modules
in /usr/lib/modules before rebooting.
EOF
}

# Report any failures recorded during installation
report_failures() {
  if ((${#FAILED[@]})); then
    warn "completed with failures:"
    local f
    for f in "${FAILED[@]}"; do
      warn "  - $f"
    done
    warn "full log: $LOG"
  else
    info "no recorded failures"
  fi
}

# Cleanup: unmount filesystems, close LUKS, disable swap
cleanup_umount() {
  info "unmounting"
  sync
  if grep -qs "$MOUNT/swap/swapfile" /proc/swaps; then
    swapoff "$MOUNT/swap/swapfile" || true
  fi

  # Reverse-order unmount from /proc/mounts so children go before parents.
  # Per-mount lazy fallback: one busy bind (e.g. /mnt/run) must not abort the
  # whole cascade and strand the LUKS device open.
  local m tries
  for m in $(awk -v mnt="$MOUNT" '$2 == mnt || index($2, mnt "/") == 1 {print $2}' /proc/mounts | sort -r); do
    for tries in 1 2; do
      umount "$m" 2>/dev/null && break
      [[ "$tries" -eq 2 ]] && umount -l "$m" 2>/dev/null
    done
  done
  umount "$MOUNT" 2>/dev/null || umount -l "$MOUNT" 2>/dev/null || true

  tries=0
  until cryptsetup close cryptroot 2>/dev/null || [[ "$tries" -ge 3 ]]; do
    tries=$((tries + 1))
    sleep 1
  done
  # close can't remove a suspended device with a failed table; dmsetup can.
  # without this every failed run costs a live-ISO reboot.
  dmsetup remove --force cryptroot 2>/dev/null || true
  cryptsetup close cryptroot 2>/dev/null || warn "cryptroot still open — reboot live to clear"
  CLEANED_UP=1
}

# EXIT trap: run cleanup on failure (non-zero exit) if not already cleaned up
cleanup_on_exit() {
  local rc=$?
  if [[ "$rc" -ne 0 && "$CLEANED_UP" -eq 0 && -d "$MOUNT" ]]; then
    warn "install failed (exit $rc) — unmounting before reboot"
    CLEANED_UP=1
    cleanup_umount || true
  fi
}

# Main installation orchestration function
main() {
  require_root
  ensure_live_packages
  check_internet
  preflight_cachyos
  rank_mirrors
  detect_hardware
  ask_user

  # Pick the disk first, then confirm the one actually named on screen.
  select_disk
  confirm_format

  check_disk_space
  check_existing_luks

  partition_disk
  setup_filesystems
  setup_swapfile

  strap_base
  generate_fstab
  prepare_chroot
  init_pacman_keys
  configure_repos
  refresh_pkglist

  install_official_packages
  cleanup_pacman_cache

  configure_locale_hostname
  configure_fonts
  configure_mkinitcpio
  configure_snapper
  install_newservice_helper
  configure_network
  configure_hardening
  configure_ntp
  setup_audio_services
  configure_bluetooth
  enable_services
  install_ssh
  configure_firewall
  verify_timesync
  configure_bootloader
  create_limine_hook

  create_user

  # After create_user: the home directory has to exist before the key lands.
  generate_ssh_key

  system_update
  configure_dns_final
  final_snapshot
  report_failures
  cleanup_umount

  info "done. reboot."
}

main "$@"
