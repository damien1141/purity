#!/usr/bin/env bash
#
# purity-post-install -- configure the bits you might want to change after install.
#
#   sudo purity-post-install            # interactive menu
#   sudo purity-post-install --all      # re-apply every section with its current values
#   sudo purity-post-install --list     # show what each section would do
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

SECTIONS=(hostname timezone locale keymap ssh dnsmasq audio bluetooth docker)
do_section(){ case "$1" in
  hostname) do_hostname;; timezone) do_timezone;; locale) do_locale;; keymap) do_keymap;;
  ssh) do_ssh;; dnsmasq) do_dnsmasq;; audio) do_audio;; bluetooth) do_bluetooth;; docker) do_docker;; esac; }
cur_section(){ case "$1" in
  hostname) cur_hostname;; timezone) cur_timezone;; locale) cur_locale;; keymap) cur_keymap;;
  ssh) cur_ssh;; dnsmasq) cur_dnsmasq;; audio) cur_pkg pipewire;; bluetooth) cur_pkg bluez;; docker) cur_pkg docker;; esac; }

case "${1:-}" in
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