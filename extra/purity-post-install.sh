#!/usr/bin/env bash
#
# post-install.sh -- change-or-remove the easily-changed bits after install.
#
# Run as root on the installed box (sudo ./post-install.sh). Idempotent:
# re-running applies the same answers and changes nothing. Every section
# asks what to do (keep / change / remove) with the current value as the
# default, so a bare Enter is always a no-op.
#
# Covers: hostname, timezone, locale, keyboard layout, openssh (hardening +
# device key generated AS THE USER), dnsmasq whitelist, audio stack,
# bluetooth, docker.
#
# The sshd hardening lives here, not in install.sh, on purpose: a bad drop-in
# in the installer would make the box unbootable. Here it is applied to a
# running system and validated with `sshd -t` before the service is touched.

set -Eeuo pipefail
IFS=$'\n\t'

LOG=/root/artix-post-install.log
exec > >(tee -a "$LOG") 2>&1

info(){ printf '==> %s\n' "$*"; }
warn(){ printf 'warn: %s\n' "$*" >&2; }
die(){ printf 'fatal: %s\n' "$*" >&2; exit 1; }

[[ "$(id -u)" -eq 0 ]] || die "run as root (sudo ./post-install.sh)"

# The primary user: the one in wheel, or $USERNAME from the installer.
PRIMARY_USER="${USERNAME:-}"
if [[ -z "$PRIMARY_USER" ]]; then
  PRIMARY_USER="$(getent group wheel | cut -d: -f4 | cut -d, -f1)"
fi
[[ -n "$PRIMARY_USER" ]] || die "could not determine the primary user (expected a wheel member)"
PRIMARY_HOME="$(getent passwd "$PRIMARY_USER" | cut -d: -f6)"
[[ -n "$PRIMARY_HOME" ]] || die "no home directory for $PRIMARY_USER"
info "primary user: $PRIMARY_USER ($PRIMARY_HOME)"

# ask "keep / change / remove" -- sets $do_it=1 to change, 2 to remove.
ask_change(){
  local cur="$1" label="$2" ans
  read -rp "$label [keep: ${cur:-none}] (c=change, r=remove): " ans || ans=""
  case "$ans" in
    [Cc]*) do_it=1 ;;
    [Rr]*) do_it=2 ;;
    *)     do_it=0 ;;
  esac
}

# ---------------------------------------------------------------------------
# Hostname
# ---------------------------------------------------------------------------
cur="$(cat /etc/hostname 2>/dev/null || true)"
ask_change "$cur" "hostname"
if [[ "$do_it" -eq 1 ]]; then
  read -rp "new hostname: " new || die "eof"
  [[ "$new" =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ ]] || die "bad hostname"
  echo "$new" > /etc/hostname
  sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $new.localdomain $new/" /etc/hosts
  info "hostname -> $new"
elif [[ "$do_it" -eq 2 ]]; then
  warn "hostname cannot be removed; keeping $cur"
fi

# ---------------------------------------------------------------------------
# Timezone
# ---------------------------------------------------------------------------
cur="$(readlink -f /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||' || true)"
ask_change "$cur" "timezone"
if [[ "$do_it" -eq 1 ]]; then
  read -rp "new timezone: " new || die "eof"
  [[ -f "/usr/share/zoneinfo/$new" ]] || die "unknown timezone $new"
  ln -sf "/usr/share/zoneinfo/$new" /etc/localtime
  info "timezone -> $new"
fi

# ---------------------------------------------------------------------------
# Locale
# ---------------------------------------------------------------------------
cur="$(grep -E '^LANG=' /etc/locale.conf 2>/dev/null | cut -d= -f2 || true)"
ask_change "$cur" "locale (LANG)"
if [[ "$do_it" -eq 1 ]]; then
  read -rp "LANG [en_US.UTF-8]: " new || new=""
  new="${new:-en_US.UTF-8}"
  read -rp "LC_TIME (blank = same as LANG): " newtime || newtime=""
  read -rp "extra LC_* vars (blank for none): " newextra || newextra=""
  for loc in "$new" $newtime $newextra; do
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
    echo "LANG=$new"
    echo "LC_MESSAGES=$new"
    [[ -n "$newtime" ]] && echo "LC_TIME=$newtime"
    [[ -n "$newextra" ]] && printf '%s\n' "$newextra"
  } > /etc/locale.conf
  info "locale -> LANG=$new${newtime:+ LC_TIME=$newtime}"
fi

# ---------------------------------------------------------------------------
# Keyboard layout (console + X11)
# ---------------------------------------------------------------------------
cur="$(grep -E '^KEYMAP=' /etc/vconsole.conf 2>/dev/null | cut -d= -f2 || true)"
ask_change "$cur" "keyboard layout"
if [[ "$do_it" -eq 1 ]]; then
  read -rp "keymap [us] (? = common list): " new || new=""
  case "$new" in
    "?") printf 'us, us(intl), us(alt-intl), dvorak, dvorak(intl), us(mac), pl, de, fr\n'
         read -rp "keymap: " new ;;
  esac
  new="${new:-us}"
  keymap="${new%%(*}"; variant=""
  [[ "$new" == *"("*")" ]] && variant="${new#*(}"; variant="${variant%)}"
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
  info "keymap -> $keymap${variant:+ (variant $variant)}"
fi

# ---------------------------------------------------------------------------
# OpenSSH: hardening + device key (key generated AS THE USER)
# ---------------------------------------------------------------------------
if pacman -Si openssh >/dev/null 2>&1; then
  ask_change "keys-only" "openssh (hardening + device key)"
  if [[ "$do_it" -eq 1 ]]; then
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
    sshd -t || die "sshd config invalid — not restarting sshd"
    # device key, as the user, so it is owned by them and usable for outbound ssh
    install -d -m 700 -o "$PRIMARY_USER" -g "$PRIMARY_USER" "$PRIMARY_HOME/.ssh"
    if [[ ! -e "$PRIMARY_HOME/.ssh/id_ed25519" ]]; then
      read -rsp "passphrase for the new ssh key (empty for none): " p1 || p1=""
      echo
      read -rsp "confirm passphrase: " p2 || p2=""
      echo
      [[ "$p1" == "$p2" ]] || die "passphrases do not match"
      runuser -u "$PRIMARY_USER" -- ssh-keygen -q -t ed25519 \
        -f "$PRIMARY_HOME/.ssh/id_ed25519" -N "$p1" -C "$PRIMARY_USER@$(cat /etc/hostname)" </dev/null \
        || die "ssh-keygen failed as $PRIMARY_USER"
    else
      info "ssh key already exists, leaving it alone"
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
    info "sshd hardened (keys only); key at $PRIMARY_HOME/.ssh/id_ed25519 -- copy it off this box"
  elif [[ "$do_it" -eq 2 ]]; then
    rm -f /etc/ssh/sshd_config.d/00-purity-hardening.conf
    sshd -t || warn "sshd config now invalid"
    sv restart sshd 2>/dev/null || true
    info "sshd hardening removed (distro defaults)"
  fi
else
  info "openssh not installed; skipping (install it first: pacman -S openssh openssh-runit)"
fi

# ---------------------------------------------------------------------------
# dnsmasq whitelist
# ---------------------------------------------------------------------------
if pacman -Si dnsmasq >/dev/null 2>&1; then
  cur="on"; grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf 2>/dev/null || cur="off"
  ask_change "$cur" "dnsmasq whitelist"
  if [[ "$do_it" -eq 1 ]]; then
    if [[ -f /usr/share/purity/network/dnsmasq.conf ]]; then
      cp /usr/share/purity/network/dnsmasq.conf /etc/dnsmasq.conf
      grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf || echo 'conf-dir=/etc/dnsmasq.d,.conf' >> /etc/dnsmasq.conf
      info "dnsmasq whitelist enabled"
    else
      warn "/usr/share/purity/network/dnsmasq.conf missing; not changing"
    fi
  elif [[ "$do_it" -eq 2 ]]; then
    cat > /etc/dnsmasq.conf <<'EOF'
no-resolv
server=/#/127.0.0.1#5354
server=/#/::1#5354
listen-address=127.0.0.1
listen-address=::1
conf-dir=/etc/dnsmasq.d,.conf
EOF
    info "dnsmasq whitelist disabled (forwarding all to dnscrypt-proxy)"
  fi
  sv restart dnsmasq 2>/dev/null || true
fi

# Dynamic mirror whitelist for dnsmasq: same block the maintenance timer runs
# weekly, but applied now so the whitelist is correct immediately after a
# change. Only if dnsmasq is installed and running.
if command -v dnsmasq >/dev/null 2>&1 && sv status dnsmasq >/dev/null 2>&1; then
  MIRRORLIST=/etc/pacman.d/mirrorlist
  DNAMES=/etc/dnsmasq.d/10-mirrors.conf
  {
    echo "# GENERATED by purity-post-install -- do not edit."
    echo "# Mirror domains from /etc/pacman.d/mirrorlist."
    grep -E '^[[:space:]]*Server[[:space:]]*=' "$MIRRORLIST" 2>/dev/null \
      | sed -E 's|^[[:space:]]*Server[[:space:]]*=[[:space:]]*https?://([^/]+)/.*|\1|' \
      | sort -u \
      | sed -E 's|^|server=/|; s|$|/127.0.0.1#5354|'
  } > "${DNAMES}.new" && mv "${DNAMES}.new" "$DNAMES"
  dnsmasq --test >/dev/null 2>&1 || warn "dnsmasq config test failed after mirror whitelist"
  sv restart dnsmasq 2>/dev/null || true
  info "dynamic mirror whitelist refreshed ($DNAMES)"
fi

# ---------------------------------------------------------------------------
# Audio / Bluetooth / Docker (install or remove)
# ---------------------------------------------------------------------------
pkg_state(){ pacman -Qq "$1" >/dev/null 2>&1 && echo installed || echo not-installed; }

cur="$(pkg_state pipewire)"; ask_change "$cur" "audio stack (pipewire + wireplumber)"
if [[ "$do_it" -eq 1 ]]; then
  pacman -S --needed --noconfirm pipewire pipewire-alsa pipewire-audio pipewire-pulse pipewire-jack wireplumber gst-plugin-pipewire rtkit libpulse || warn "audio install failed"
  mkdir -p /etc/pipewire/pipewire.conf.d /etc/pipewire/pipewire-pulse.conf.d /etc/wireplumber/wireplumber.conf.d
  info "audio stack installed (services are per-user; log in to start them)"
elif [[ "$do_it" -eq 2 ]]; then
  pacman -Rns --noconfirm pipewire pipewire-pulse pipewire-audio pipewire-alsa pipewire-jack wireplumber || warn "audio remove failed"
  info "audio stack removed"
fi

cur="$(pkg_state bluez)"; ask_change "$cur" "bluetooth (bluez + agent)"
if [[ "$do_it" -eq 1 ]]; then
  pacman -S --needed --noconfirm bluez bluez-utils bluez-runit || warn "bluetooth install failed"
  ln -sfn /etc/runit/sv/bluetoothd /etc/runit/runsvdir/default/bluetoothd 2>/dev/null || true
  sv start bluetoothd 2>/dev/null || true
  info "bluetooth installed"
elif [[ "$do_it" -eq 2 ]]; then
  rm -f /etc/runit/runsvdir/default/bluetoothd
  pacman -Rns --noconfirm bluez bluez-utils bluez-runit || warn "bluetooth remove failed"
  info "bluetooth removed"
fi

cur="$(pkg_state docker)"; ask_change "$cur" "docker (engine + runit)"
if [[ "$do_it" -eq 1 ]]; then
  pacman -S --needed --noconfirm docker docker-runit || warn "docker install failed"
  ln -sfn /etc/runit/sv/docker /etc/runit/runsvdir/default/docker 2>/dev/null || true
  sv start docker 2>/dev/null || true
  info "docker installed"
elif [[ "$do_it" -eq 2 ]]; then
  rm -f /etc/runit/runsvdir/default/docker
  pacman -Rns --noconfirm docker docker-runit || warn "docker remove failed"
  info "docker removed"
fi

info "done. changes applied; re-running with the same answers is a no-op."