#!/usr/bin/env bash
#
# purity-post-install -- configure the bits you might want to change after install.
#
#   sudo purity-post-install            # interactive menu
#   sudo purity-post-install --all      # re-apply every section with its current values
#   sudo purity-post-install --list     # show what each section would do
#   sudo purity-post-install update     # fetch the latest purity runit services
#                                       #   from GitHub and install them
#
# Idempotent: every section keeps its current value unless you change it, so
# re-running is safe. The ssh key is generated AS YOUR USER (not root), so it
# is owned by you and usable for outbound ssh too.

set -Eeuo pipefail
IFS=$'\n\t'

LOG=/root/purity-post-install.log
exec > >(tee -a "$LOG") 2>&1

info(){ printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok(){   printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn(){ printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die(){  printf '\033[1;31mfatal:\033[0m %s\n' "$*" >&2; exit 1; }
title(){ printf '\n\033[1m%s\033[0m\n' "$*"; }

[[ "$(id -u)" -eq 0 ]] || die "run as root:  sudo purity-post-install"

# The primary user: $USERNAME from the installer, else the first wheel member.
PRIMARY_USER="${USERNAME:-}"
if [[ -z "$PRIMARY_USER" ]]; then
  PRIMARY_USER="$(getent group wheel | cut -d: -f4 | cut -d, -f1)"
fi
[[ -n "$PRIMARY_USER" ]] || die "could not determine the primary user (expected a wheel member)"
PRIMARY_HOME="$(getent passwd "$PRIMARY_USER" | cut -d: -f6)"
[[ -n "$PRIMARY_HOME" ]] || die "no home directory for $PRIMARY_USER"

# Current value of a section, for the menu.
cur_hostname(){ cat /etc/hostname 2>/dev/null || echo "(unset)"; }
cur_timezone(){ readlink -f /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||' || echo "(unset)"; }
cur_locale(){ sed -n 's/^LANG=//p' /etc/locale.conf 2>/dev/null || echo "(unset)"; }
cur_keymap(){ sed -n 's/^KEYMAP=//p' /etc/vconsole.conf 2>/dev/null || echo "(unset)"; }
cur_ssh(){ pacman -Qq openssh >/dev/null 2>&1 && { grep -q '^PasswordAuthentication no' /etc/ssh/sshd_config.d/00-purity-hardening.conf 2>/dev/null && echo "hardened" || echo "installed (not hardened)"; } || echo "not installed"; }
cur_dnsmasq(){ pacman -Qq dnsmasq >/dev/null 2>&1 && { grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf 2>/dev/null && echo "whitelist on" || echo "whitelist off"; } || echo "not installed"; }
cur_pkg(){ pacman -Qq "$1" >/dev/null 2>&1 && echo installed || echo "not installed"; }

# ---------------------------------------------------------------------------
# 1. Hostname
# ---------------------------------------------------------------------------
do_hostname(){
  title "Hostname"
  read -rp "hostname [$(cur_hostname)]: " v || v=""
  v="${v:-$(cur_hostname)}"
  [[ "$v" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || die "bad hostname: $v"
  echo "$v" > /etc/hostname
  sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $v.localdomain $v/" /etc/hosts
  ok "hostname = $v"
}

# ---------------------------------------------------------------------------
# 2. Timezone
# ---------------------------------------------------------------------------
do_timezone(){
  title "Timezone"
  read -rp "timezone [$(cur_timezone)]: " v || v=""
  v="${v:-$(cur_timezone)}"
  [[ -f "/usr/share/zoneinfo/$v" ]] || die "unknown timezone: $v"
  ln -sf "/usr/share/zoneinfo/$v" /etc/localtime
  ok "timezone = $v"
}

# ---------------------------------------------------------------------------
# 3. Locale
# ---------------------------------------------------------------------------
do_locale(){
  title "Locale"
  read -rp "LANG [$(cur_locale)]: " v || v=""
  v="${v:-$(cur_locale)}"
  read -rp "LC_TIME (blank = same as LANG): " vt || vt=""
  read -rp "extra LC_* vars (blank for none): " ve || ve=""
  local loc
  for loc in "$v" $vt $ve; do
    loc="${loc#*=}"
    [[ -n "$loc" ]] || continue
    if grep -qE "^#?[[:space:]]*${loc//./\\.}[[:space:]]+UTF-8" /etc/locale.gen; then
      sed -i -E "s|^#?[[:space:]]*${loc//./\\.}[[:space:]]+UTF-8|${loc} UTF-8|" /etc/locale.gen
    else
      printf '%s UTF-8\n' "$loc" >> /etc/locale.gen
    fi
  done
  locale-gen >/dev/null
  {
    echo "LANG=$v"
    echo "LC_MESSAGES=$v"
    [[ -n "$vt" ]] && echo "LC_TIME=$vt"
    [[ -n "$ve" ]] && printf '%s\n' "$ve"
  } > /etc/locale.conf
  ok "locale = LANG=$v${vt:+ LC_TIME=$vt}"
}

# ---------------------------------------------------------------------------
# 4. Keyboard layout
# ---------------------------------------------------------------------------
do_keymap(){
  title "Keyboard layout"
  read -rp "keymap [$(cur_keymap)] (? = common: us, us(intl), us(alt-intl), dvorak, us(mac), pl, de, fr): " v || v=""
  [[ "$v" == "?" ]] && read -rp "keymap: " v
  v="${v:-$(cur_keymap)}"
  local keymap="${v%%(*}" variant=""
  [[ "$v" == *"("*")" ]] && variant="${v#*(}"; variant="${variant%)}"
  if ! find /usr/share/kbd/keymaps -name "${keymap}.map.gz" -print -quit 2>/dev/null | grep -q .; then
    warn "keymap '$keymap' not found, using us"; keymap="us"; variant=""
  fi
  printf 'KEYMAP=%s\n' "$keymap" > /etc/vconsole.conf
  mkdir -p /etc/X11/xorg.conf.d
  {
    echo 'Section "InputClass"'
    echo '    Identifier "system-keyboard"'
    echo '    MatchIsKeyboard "on"'
    echo "    Option \"XkbLayout\" \"$keymap\""
    [[ -n "$variant" ]] && printf '    Option "XkbVariant" "%s"\n' "$variant"
    echo 'EndSection'
  } > /etc/X11/xorg.conf.d/00-keyboard.conf
  ok "keymap = $keymap${variant:+ (variant $variant)}"
}

# ---------------------------------------------------------------------------
# 5. OpenSSH (install + harden + device key as the user)
# ---------------------------------------------------------------------------
do_ssh(){
  title "OpenSSH (keys only)"
  pacman -S --needed --noconfirm openssh openssh-runit || warn "openssh install failed"
  mkdir -p /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/00-purity-hardening.conf <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitEmptyPasswords no
AllowGroups wheel
MaxAuthTries 3
MaxSessions 4
LoginGraceTime 30
UsePAM yes
EOF
  if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
    sed -i '1i # purity: include hardening drop-ins\nInclude /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
  fi
  # Generate the host keys if they are missing: a fresh install whose
  # ssh-keygen/A path never ran has none, and sshd exits with
  # "no host keys available -- exiting".
  if ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    ssh-keygen -A || warn "ssh-keygen -A failed"
  fi
  # sshd -t, not -T: -T also validates the host keys and dies with
  # "no host keys available" if ssh-keygen -A has not run yet.
  sshd -t || die "sshd config invalid — not restarting sshd"
  # Show the effective config (sshd -T) so a misread drop-in is visible.
  sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|permitrootlogin|allowgroups|authorizedkeysfile|strictmodes)' || true
  # ~/.ssh 700, home not group/world writable (docs/ssh4noobs.md: sshd
  # refuses keys whose permissions are too open).
  install -d -m 700 -o "$PRIMARY_USER" -g "$PRIMARY_USER" "$PRIMARY_HOME/.ssh"
  chmod 750 "$PRIMARY_HOME"
  if [[ ! -e "$PRIMARY_HOME/.ssh/id_ed25519" ]]; then
    local p1 p2
    read -rsp "passphrase for $PRIMARY_USER's new ssh key (empty for none): " p1 || p1=""
    echo
    read -rsp "confirm passphrase: " p2 || p2=""
    echo
    [[ "$p1" == "$p2" ]] || die "passphrases do not match"
    runuser -u "$PRIMARY_USER" -- ssh-keygen -q -t ed25519 \
      -f "$PRIMARY_HOME/.ssh/id_ed25519" -N "$p1" -C "$PRIMARY_USER@$(cat /etc/hostname)" </dev/null \
      || die "ssh-keygen failed as $PRIMARY_USER"
    ok "key generated for $PRIMARY_USER"
  else
    ok "key already exists, left alone"
  fi
  touch "$PRIMARY_HOME/.ssh/authorized_keys"
  grep -qxF "$(cat "$PRIMARY_HOME/.ssh/id_ed25519.pub")" "$PRIMARY_HOME/.ssh/authorized_keys" \
    || cat "$PRIMARY_HOME/.ssh/id_ed25519.pub" >> "$PRIMARY_HOME/.ssh/authorized_keys"
  chown "$PRIMARY_USER:$PRIMARY_USER" "$PRIMARY_HOME/.ssh/authorized_keys" \
    "$PRIMARY_HOME/.ssh/id_ed25519" "$PRIMARY_HOME/.ssh/id_ed25519.pub"
  chmod 600 "$PRIMARY_HOME/.ssh/authorized_keys" "$PRIMARY_HOME/.ssh/id_ed25519"
  chmod 644 "$PRIMARY_HOME/.ssh/id_ed25519.pub"
  ln -sfn /etc/runit/sv/sshd /etc/runit/runsvdir/default/sshd 2>/dev/null || true
  ufw limit ssh 2>/dev/null || true
  sv restart sshd 2>/dev/null || sv start sshd 2>/dev/null || true

  # Verify perms the way docs/ssh4noobs.md says to: wrong perms are the #1
  # cause of "Permission denied (publickey)" (sshd StrictModes=yes refuses
  # group/world-writable homes and .ssh).
  local m
  m="$(stat -c '%a' "$PRIMARY_HOME")"; [[ "$m" == "750" || "$m" == "700" ]] || warn "home is $m, sshd StrictModes wants 750/700"
  m="$(stat -c '%a' "$PRIMARY_HOME/.ssh")"; [[ "$m" == "700" ]] || warn "~/.ssh is $m, sshd wants 700"
  m="$(stat -c '%a' "$PRIMARY_HOME/.ssh/authorized_keys")"; [[ "$m" == "600" ]] || warn "authorized_keys is $m, sshd wants 600"
  grep -qxF "$(cat "$PRIMARY_HOME/.ssh/id_ed25519.pub")" "$PRIMARY_HOME/.ssh/authorized_keys" \
    || die "authorized_keys does not contain the new key"
  # sshd -T must show the key file and keys-only auth, or logins will fail.
  sshd -T 2>/dev/null | grep -q 'authorizedkeysfile .ssh/authorized_keys' \
    || warn "sshd -T does not show .ssh/authorized_keys"

  ok "sshd hardened; copy $PRIMARY_HOME/.ssh/id_ed25519 off this box"
  printf '\n  Now, on the machine you will connect FROM (docs/ssh4noobs.md):\n'
  printf '    mkdir -p ~/.ssh && chmod 700 ~/.ssh\n'
  printf '    nano ~/.ssh/id_ed25519_purity   # paste the private key printed below\n'
  printf '    chmod 600 ~/.ssh/id_ed25519_purity\n'
  printf '    ssh -i ~/.ssh/id_ed25519_purity %s@%s\n\n' "$PRIMARY_USER" "$(cat /etc/hostname)"
  printf '  Private key (copy it somewhere safe, then clear your screen):\n'
  cat "$PRIMARY_HOME/.ssh/id_ed25519"
}

# ---------------------------------------------------------------------------
# 6. dnsmasq whitelist (+ dynamic mirror drop-in)
# ---------------------------------------------------------------------------
do_dnsmasq(){
  title "dnsmasq whitelist"
  read -rp "enable whitelist (blocks everything not listed)? [y/N]: " v || v=""
  if [[ "$v" =~ ^[Yy]$ ]]; then
    if [[ -f /usr/share/purity/network/dnsmasq.conf ]]; then
      cp /usr/share/purity/network/dnsmasq.conf /etc/dnsmasq.conf
      grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf || echo 'conf-dir=/etc/dnsmasq.d,.conf' >> /etc/dnsmasq.conf
      ok "whitelist on"
    else
      warn "/usr/share/purity/network/dnsmasq.conf missing; not changing"
      return
    fi
  else
    cat > /etc/dnsmasq.conf <<'EOF'
no-resolv
server=/#/127.0.0.1#5354
server=/#/::1#5354
listen-address=127.0.0.1
listen-address=::1
conf-dir=/etc/dnsmasq.d,.conf
EOF
    ok "whitelist off (forwarding all to dnscrypt-proxy)"
  fi
  # dynamic mirror whitelist (same block the weekly maintenance runs)
  if command -v dnsmasq >/dev/null 2>&1 && sv status dnsmasq >/dev/null 2>&1; then
    local DNAMES=/etc/dnsmasq.d/10-mirrors.conf
    {
      echo "# GENERATED by purity-post-install -- do not edit."
      grep -E '^[[:space:]]*Server[[:space:]]*=' /etc/pacman.d/mirrorlist 2>/dev/null \
        | sed -E 's|^[[:space:]]*Server[[:space:]]*=[[:space:]]*https?://([^/]+)/.*|\1|' \
        | sort -u | sed -E 's|^|server=/|; s|$|/127.0.0.1#5354|'
    } > "${DNAMES}.new" && mv "${DNAMES}.new" "$DNAMES"
    ok "mirror whitelist refreshed"
  fi
  sv restart dnsmasq 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 7/8/9. Audio / Bluetooth / Docker
# ---------------------------------------------------------------------------
do_audio(){
  title "Audio stack (pipewire + wireplumber)"
  pacman -S --needed --noconfirm pipewire pipewire-alsa pipewire-audio pipewire-pulse pipewire-jack wireplumber gst-plugin-pipewire rtkit libpulse || warn "audio install failed"
  mkdir -p /etc/pipewire/pipewire.conf.d /etc/pipewire/pipewire-pulse.conf.d /etc/wireplumber/wireplumber.conf.d
  ok "audio installed (per-user services start on login)"
}
do_bluetooth(){
  title "Bluetooth (bluez + pairing agent)"
  pacman -S --needed --noconfirm bluez bluez-utils bluez-runit || warn "bluetooth install failed"
  ln -sfn /etc/runit/sv/bluetoothd /etc/runit/runsvdir/default/bluetoothd 2>/dev/null || true
  sv start bluetoothd 2>/dev/null || true
  ok "bluetooth installed"
}
do_docker(){
  title "Docker (engine + runit)"
  pacman -S --needed --noconfirm docker docker-runit || warn "docker install failed"
  ln -sfn /etc/runit/sv/docker /etc/runit/runsvdir/default/docker 2>/dev/null || true
  sv start docker 2>/dev/null || true
  ok "docker installed"
}

# ---------------------------------------------------------------------------
# 10. Update: pull the latest purity runit services from GitHub
# ---------------------------------------------------------------------------
# Why this exists: an "old" purity box has whatever runit services were in the
# repo at install time. Service definitions and the helper scripts they call
# drift afterwards, and there was no way to get the new ones without reinstalling.
#
# What it touches (and nothing else):
#   /etc/runit/sv/<name>/{run,log/run}   from extra/services/<name>/
#   /usr/local/bin/<helper>              from extra/services/<name>/payload
#   /etc/runit/runsvdir/default/<name>   symlink, only if it was already enabled
#
# Deliberately NOT touched: services you added yourself with newservice (anything
# not listed in extra/services/manifest), your hostname/locale/ssh config, and
# any service dir that is not part of the manifest.
# Empty on a real box. Tests set it to a scratch dir so the whole runit tree
# can be faked without touching the live system.
PURITY_ROOT="${PURITY_ROOT-}"
PURETY_REPO_RAW="${PURETY_REPO_RAW-https://raw.githubusercontent.com/damien1141/purity/main}"
PURETY_SERVICES_DIR="${PURETY_SERVICES_DIR-${PURITY_ROOT}/usr/local/share/purity/services}"

# Current value of the update section, for the menu.
cur_update(){
  if [[ -f "${PURITY_ROOT}/etc/purity-update.conf" ]]; then
    tr '\n' ' ' < "${PURITY_ROOT}/etc/purity-update.conf" | sed 's/[[:space:]]*$//'
  else
    echo "not configured (default repo)"
  fi
}

# Fetch one path from the repo to stdout. Dies with a readable message: a
# network failure here must not look like a broken script.
_purity_fetch(){
  # Deliberately not a one-liner "local base=..." : keep the declaration and
  # the assignment on separate lines (see the note at PURETY_REPO_RAW above).
  local rel dest base
  rel="$1"; dest="$2"
  # Plain if-blocks on purpose. A self-referencing ${VAR:-...} / ${VAR-...}
  # expansion is unreliable under `set -u` in this script's context.
  base="$PURETY_REPO_RAW"
  if [[ -z "$base" ]]; then
    base="https://raw.githubusercontent.com/damien1141/purity/main"
  fi
  base="${base%/}"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 30 "$base/$rel" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 30 -O "$dest" "$base/$rel"
  else
    die "need curl or wget to fetch $rel"
  fi
}

# Strip CR (in case the repo ever ships CRLF) and drop comments/blank lines.
# Always ends with a newline: while-read silently drops a final unterminated
# line, which would skip the last service in the manifest.
_purity_manifest_lines(){
  sed -e 's/\r$//' "$1" | grep -vE '^[[:space:]]*(#|$)' || true
}

# Download the services tree into $PURETY_SERVICES_DIR (a staging dir, never
# straight into /etc/runit). Returns 1 if the manifest itself cannot be had,
# which is the "repo unreachable / no services dir" case.
_purity_fetch_services(){
  # Separate declaration/assignment: "local x=$GLOBAL/y" is evaluated in the
  # function scope, where the global is not yet visible under `set -u`.
  local manifest
  manifest="$PURETY_SERVICES_DIR/manifest"
  rm -rf "$PURETY_SERVICES_DIR"
  mkdir -p "$PURETY_SERVICES_DIR"
  if ! _purity_fetch "extra/services/manifest" "$manifest.new"; then
    rm -f "$manifest.new"
    return 1
  fi
  mv "$manifest.new" "$manifest"

  # Every <dir>/payload line in the manifest is a file we need. The manifest is
  # untrusted network data: only a plain <dir>/payload path is accepted.
  local line src rel ok=0
  while read -r line; do
    [[ -n "$line" ]] || continue
    src="${line%%[[:space:]]*}"
    case "$src" in
      */payload) : ;;
      *) warn "manifest: bad entry '$src', skipped"; continue ;;
    esac
    rel="extra/services/$src"
    mkdir -p "$PURETY_SERVICES_DIR/$(dirname "$src")"
    if ! _purity_fetch "$rel" "$PURETY_SERVICES_DIR/$src"; then
      warn "could not fetch $rel"
      ok=1
    fi
  done < <(_purity_manifest_lines "$manifest")

  # The run/log halves of every service dir. log/run is optional upstream, so a
  # 404 there is not fatal; run is.
  local d
  for d in "$PURETY_SERVICES_DIR"/*/; do
    [[ -d "$d" ]] || continue
    d="${d%/}"
    mkdir -p "$d/log"
    if ! _purity_fetch "extra/services/$(basename "$d")/run" "$d/run.new"; then
      warn "could not fetch run for $(basename "$d")"
      rm -f "$d/run.new"
      ok=1
      continue
    fi
    mv "$d/run.new" "$d/run"
    if _purity_fetch "extra/services/$(basename "$d")/log/run" "$d/log/run.new" 2>/dev/null; then
      mv "$d/log/run.new" "$d/log/run"
    else
      rm -f "$d/log/run.new"
    fi
  done
  return "$ok"
}

# Install one service: copy run/log into /etc/runit/sv, refresh the helper the
# payload calls, re-enable the service only if it was already enabled.
do_update(){
  title "Update purity runit services from GitHub"
  # Remembers the repo base from the last run. Sourced with set +u: the file
  # is written by us, but a partial/corrupt one must not kill the script.
  if [[ -f "${PURITY_ROOT}/etc/purity-update.conf" ]]; then
    set +u
    # shellcheck disable=SC1091
    . "${PURITY_ROOT}/etc/purity-update.conf"
    set -u
  fi
  # Prompt default: the remembered repo if we have one, else upstream.
  # Explicit IFS: the script-wide IFS (newline+tab) has no space, which would
  # strip the space out of the prompt and mangle the typed URL.
  # NOT "local _update_base=$PURETY_REPO_RAW": a local whose initializer
  # references a global is unreliable under `set -u` here. Declare, then assign.
  local _update_base
  _update_base="$PURETY_REPO_RAW"
  if [[ -z "$_update_base" ]]; then
    _update_base="https://raw.githubusercontent.com/damien1141/purity/main"
  fi
  IFS= read -rp "repo raw base (blank = ${_update_base}): " v || v=""
  if [[ -n "$v" ]]; then
    _update_base="$v"
  fi
  PURETY_REPO_RAW="$_update_base"
  info "fetching services from $PURETY_REPO_RAW"
  if ! _purity_fetch_services; then
    warn "could not fetch the services tree from $PURETY_REPO_RAW"
    warn "nothing changed (is the repo reachable, and does extra/services exist on it?)"
    return 1
  fi

  # Read the manifest and install each entry. The manifest is data from the
  # network: paths are re-validated here, never trusted.
  local line dir helper tok src svdir name enabled=0 n=0
  while read -r line; do
    [[ -n "$line" ]] || continue
    dir="${line%%/*}"
    case "$dir" in
      ''|.*|*/*|*\ *|*\**) warn "manifest: bad service dir '$dir', skipped"; continue ;; esac
    src="$PURETY_SERVICES_DIR/$dir"
    [[ -f "$src/run" ]] || { warn "manifest: $dir has no run script, skipped"; continue; }
    [[ -d "${PURITY_ROOT}/etc/runit/sv/$dir" || -L "${PURITY_ROOT}/etc/runit/runsvdir/default/$dir" ]] \
      || { warn "service $dir is not on this box (was it removed on purpose?); run: newservice $dir ..."; continue; }

    # payload -> /usr/local/bin/<helper> [__TOKEN__]
    helper=""; tok=""
    if [[ -f "$src/payload" ]]; then
      # "<dir>/payload -> <helper> [token]": strip the "-> " and read the
      # helper path plus the optional substitution token.
      # Explicit IFS: the script-wide IFS (newline+tab) has no space, so
      # without this the whole remainder lands in $helper.
      IFS=' ' read -r helper tok _ < <(awk -v d="$dir" '
        $1 == d"/payload" { sub(/^[^ ]+[[:space:]]*->[[:space:]]*/, ""); print; exit }' \
        < <(_purity_manifest_lines "$PURETY_SERVICES_DIR/manifest"))
      case "$helper" in
        /usr/local/bin/*) : ;;
        *) warn "manifest: bad helper path '$helper' for $dir, skipping payload"; helper="" ;;
      esac
      if [[ -n "$helper" ]]; then
        # __SSD__ (the only placeholder) keeps the box's current setting: the
        # installed script already has it substituted, so reuse that value.
        if [[ "$tok" == "__SSD__" ]]; then
          tok="$(sed -n 's/^SSD=\([01]\)$/\1/p' "${PURITY_ROOT}${helper}" 2>/dev/null | head -n1)"
          [[ -n "$tok" ]] || tok=0
        else
          tok=""
        fi
        # $PURITY_ROOT is empty on a real box; tests point it at a fake root.
        sed "s/__SSD__/${tok}/" "$src/payload" > "${PURITY_ROOT}${helper}.new" \
          && chmod 755 "${PURITY_ROOT}${helper}.new" \
          && mv "${PURITY_ROOT}${helper}.new" "${PURITY_ROOT}${helper}" \
          || { rm -f "${PURITY_ROOT}${helper}.new"; warn "could not install $helper"; }
      fi
    fi

    # run + log/run. A service whose dir came from a package (sshd) has only
    # the runsvdir symlink and no sv/ dir: there is nothing to rewrite there,
    # but the helper above was still refreshed.
    svdir="${PURITY_ROOT}/etc/runit/sv/$dir"
    if [[ -d "$svdir" ]]; then
      install -m755 "$src/run" "$svdir/run.new" && mv "$svdir/run.new" "$svdir/run" \
        || { rm -f "$svdir/run.new"; warn "could not install $dir/run"; }
      if [[ -f "$src/log/run" ]]; then
        mkdir -p "$svdir/log"
        install -m755 "$src/log/run" "$svdir/log/run.new" && mv "$svdir/log/run.new" "$svdir/log/run" \
          || { rm -f "$svdir/log/run.new"; warn "could not install $dir/log/run"; }
      fi
    fi

    name="$dir"
    if [[ -L "${PURITY_ROOT}/etc/runit/runsvdir/default/$name" ]]; then enabled=1; else enabled=0; fi
    if (( enabled )); then
      ln -sfn "/etc/runit/sv/$name" "${PURITY_ROOT}/etc/runit/runsvdir/default/$name"
      # sv talks to the live runsvdir; while updating from a chroot/pre-boot
      # there is none, and it prints "unable to open supervise/control".
      sv restart "$name" >/dev/null 2>&1 || sv start "$name" >/dev/null 2>&1 || true
    fi
    ok "$name updated$( (( enabled )) && echo ' (enabled, restarted)' || echo ' (not enabled, left alone)')"
    n=$((n + 1))
  done < <(_purity_manifest_lines "$PURETY_SERVICES_DIR/manifest")

  # Remember the repo so a later run defaults to it.
  { echo "PURITY_REPO_RAW=$PURETY_REPO_RAW"; } > "${PURITY_ROOT}/etc/purity-update.conf"

  if (( n == 0 )); then
    warn "no services were updated"
    return 1
  fi
  ok "$n service(s) updated from $PURETY_REPO_RAW"
}

SECTIONS=(hostname timezone locale keymap ssh dnsmasq audio bluetooth docker update)
do_section(){ case "$1" in
  hostname) do_hostname;; timezone) do_timezone;; locale) do_locale;; keymap) do_keymap;;
  ssh) do_ssh;; dnsmasq) do_dnsmasq;; audio) do_audio;; bluetooth) do_bluetooth;; docker) do_docker;;
  update) do_update;; esac; }
cur_section(){ case "$1" in
  hostname) cur_hostname;; timezone) cur_timezone;; locale) cur_locale;; keymap) cur_keymap;;
  ssh) cur_ssh;; dnsmasq) cur_dnsmasq;; audio) cur_pkg pipewire;; bluetooth) cur_pkg bluez;; docker) cur_pkg docker;;
  update) cur_update;; esac; }

case "${1:-}" in
  --update|update)
    # Non-interactive entry point: an old box can pull the current services
    # without walking the menu. Same code path as menu item 10.
    do_update
    exit $? ;;
  --list)
    for s in "${SECTIONS[@]}"; do printf '  %-10s %s\n' "$s" "$(cur_section "$s")"; done
    exit 0 ;;
  --all)
    for s in "${SECTIONS[@]}"; do do_section "$s"; done
    info "done (log: $LOG)"
    exit 0 ;;
esac

info "purity-post-install -- log: $LOG"
info "primary user: $PRIMARY_USER"
while :; do
  printf '\n'
  i=1
  for s in "${SECTIONS[@]}"; do
    printf '\033[1m%2d)\033[0m %-10s %s\n' "$i" "$s" "$(cur_section "$s")"
    i=$((i + 1))
  done
  printf '\033[1m 0)\033[0m done\n'
  read -rp "choose (0-${#SECTIONS[@]}): " c || c="0"
  case "$c" in
    0|"") break ;;
    [1-9]|[1-9][0-9])
      if (( c >= 1 && c <= ${#SECTIONS[@]} )); then
        do_section "${SECTIONS[$((c - 1))]}"
      else
        warn "pick 0-${#SECTIONS[@]}"
      fi ;;
    *) warn "pick 0-${#SECTIONS[@]}" ;;
  esac
done
info "done (log: $LOG)"