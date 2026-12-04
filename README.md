# purity

HEAVILY Opinionated Artix Linux runit installer. Targets **Artix + runit + CachyOS bore-lto kernel + Limine + LUKS2 + btrfs**.

**Minimal / console-only.** No Xorg, no window manager, no compositor. It boots to a tty.

Destructive — run from an Artix live environment as root.

Bring your own desktop. The base system is deliberately bare so you can put whatever you want on top.

[insert sick ass workflow video here later im probably not gonna do this, at the very least ill put some screenshots, also probably not gonna do that]

## Quick Start
*DO NOT UPDATE SYSTEM BEFORE RUNNING, the script handles everything*
```bash
pacman -Sy git
git clone https://github.com/damien1141/purity
cd purity
chmod +x run.sh
./run.sh
```

The script is fully interactive. Prompts for:
- **Username** (default: `damien`)
- **Swap size** in GiB (default: matches RAM)
- **User + LUKS password** (typed twice, hidden)
- **Timezone** (default: `America/Chicago`)
- **Locale** — `?` lists presets: 1) English + Chinese time/date (default), 2) English everything, 3) English + Spanish, then common single-language locales, and a fully custom path (LANG / LC_TIME / extra `LC_*`). Every chosen locale is generated and written to `/etc/locale.conf`
- **Keyboard layout** — `?` lists the common ones (qwerty, intl, alt-intl, dvorak, mac, pl, de, fr); pick a number or type a keymap. Writes the console keymap (`/etc/vconsole.conf`, used at the LUKS prompt) and the X11 layout (`/etc/X11/xorg.conf.d/00-keyboard.conf`)
- **openssh** — not installed here; `purity-post-install` installs, hardens and adds a device key after first boot
- **dnsmasq whitelist** — enable domain blocking (default: no)
- **Audio stack** — pipewire + wireplumber (default: yes)
- **Bluetooth** — bluez + pairing agent (default: yes)
- **Docker** — engine + runit service (default: no)

Then it shows the disks it found, you **pick the one to delete**, and only *after* that does it ask you to type `YES` for the exact device it just named. Blowing away the wrong disk now takes two deliberate steps instead of one confident keystroke.

## What It Installs

| Component | Details |
|-----------|---------|
| **Kernel** | `linux-cachyos-bore-lto` (tier-aware; falls back to `linux-cachyos-bore`, `linux-cachyos`, `linux` — the one you get is printed during detection, no more guessing) |
| **Bootloader** | Limine (UEFI + BIOS) |
| **Encryption** | LUKS2 (aes-xts-plain64, 512-bit key, argon2id PBKDF2, SHA-512) |
| **Filesystem** | Btrfs (zstd:1, noatime, space_cache=v2) with subvolumes: `@`, `@home`, `@var`, `@cache`, `@log`, `@tmp`, `@swap`, `@snapshots` |
| **Init** | runit |
| **Display** | none — console only (add your own WM/DE) |
| **DNS** | dnsmasq + dnscrypt-proxy (optional whitelist, geo-fenced to EU) |
| **NTP** | chrony over **NTS** (RFC 8915) — PTB (Germany) + Netnod, authenticated + encrypted, `minsources 2` |
| **CLI apps** | eza, fastfetch, vim, nano, fish, mpd, ncmpcpp, starship, xdg-utils |
| **Locale** | chosen at install time (presets or fully custom LANG/LC_TIME/LC_*); all needed locales are generated |
| **Keymap** | chosen at install time; console + X11, so the LUKS prompt matches your keyboard |
| **Audio** (optional) | PipeWire + pipewire-pulse + wireplumber + rtkit, supervised per-user by runit |
| **Bluetooth** (optional) | bluez + a supervised pairing agent (`agent on`), controller auto-enabled, not discoverable |
| **Docker** (optional) | `docker` + `docker-runit`, enabled at boot; off by default |
| **newservice** | `/usr/local/bin/newservice` — one command to add a runit service (system or per-user, daemon/oneshot, `--at HH:MM` daily or `--every N` seconds, with svlogd logging) |
| **AUR** | not installed automatically — `aura` is present so you can add them yourself |

### runit services without the busywork

Every service on the box is made with `newservice`:

```bash
newservice mydaemon /usr/bin/mydaemon --flag    # system service + svlogd log
newservice --user mydaemon /usr/bin/mydaemon    # per-user service
newservice --oneshot setup /usr/bin/setup-thing # run once, then park
newservice --at 13:00 mailer /usr/bin/send-mail # every day at 13:00 (24h)
newservice --every 3600 ticker /usr/bin/thing   # every hour
newservice --list                               # what's running
newservice --remove mydaemon                    # gone
```

No arcane `sv` incantations, no forgetting the `log/run` dir and wondering why there's no output.

## Project Structure

```
purity/
├── install.sh              # Main installer
├── run.sh                  # Parse-check wrapper, then execs install.sh
├── extra/
│   ├── newservice.sh       # /usr/local/bin/newservice — add a runit service in one command
│   ├── purity-post-install.sh # /usr/local/bin/purity-post-install — ssh + optional bits, idempotent
│   ├── purity-snapshot     # /usr/local/bin/purity-snapshot — hourly snapper timeline
│   ├── purity-maintenance  # /usr/local/bin/purity-maintenance — daily/weekly housekeeping
│   ├── services/           # runit service dirs fetched by `purity-post-install update`
│   │   ├── manifest        #   <dir>/payload -> /usr/local/bin/<helper> [__TOKEN__]
│   │   ├── purity-snapshot/{run,log/run,payload}
│   │   └── purity-maintenance/{run,log/run,payload}
│   ├── limine-assets/black.bmp
│   ├── mirror-rank.sh      # Standalone mirrorlist ranker
│   └── network/
│       ├── dnsmasq.conf
│       └── dnscrypt-proxy.toml
├── docs/
│   └── ssh4noobs.md        # post-install SSH guide (keys-only lockout recovery)
```

There are no vendored fonts or dotfiles. This is a clean-slate installer: it gives you a working base and nothing else.

After install, two helpers are on the box (in `/usr/local/bin`, so `sudo <name>` works from anywhere): `purity-post-install` (ssh + the optional bits, idempotent) and `newservice` (add a runit service in one command).

## DNS Pipeline

```
Application → 127.0.0.1:53 (dnsmasq) → 127.0.0.1:5354 (dnscrypt-proxy) → upstream
```

- **Whitelist enabled**: dnsmasq allows ~224 domains; everything else returns `0.0.0.0`
- **Whitelist disabled** (default): all queries forwarded to dnscrypt-proxy (no blocking)
- dnscrypt-proxy: anonymized relays, DNSSEC required, EU servers only (FR/DE/CH/NL/DK) (your isp is gonna have a hard time seeing what you goon to lmfao)
- `/etc/resolv.conf` locked immutable to `127.0.0.1`/`::1` post-install

## Hardware Detection

- **GPU**: Detects the vendor by PCI ID and classifies the generation, because "Intel" is not one thing:
  - **NVIDIA** → Turing+ uses `nvidia-open`; pre-Turing (Pascal/Maxwell/Kepler/Volta) uses proprietary `580xx` (open cannot bind those, and a driver that can't bind is just a screensaver)
  - **Intel Arc / Xe2** → `xe` kernel driver + `intel-media-driver`
  - **Intel iGPU Broadwell+** → `i915` + `intel-media-driver`
  - **Intel iGPU pre-Broadwell** → `i915` + `libva-intel-driver` (`intel-media-driver` does *not* cover these despite the extremely confident name)
  - **AMD GCN/RDNA** → `amdgpu` + `vulkan-radeon`
  - **AMD pre-GCN** → `radeon`, no Vulkan (Vulkan was a whole-asset generation away)
- **CPU microcode**: AMD → `amd-ucode`, else `intel-ucode`
- **Kernel**: printed during detection (`kernel: linux-cachyos-bore-lto (cpu tier: v4, tiered repo: yes)`) — tier-aware CachyOS bore, falls back to generic
- **SSD/NVMe**: Enables btrfs `ssd` mount option
- **UEFI/BIOS**: Detects firmware type, configures Limine accordingly

## Maintenance (runit-supervised)

Two runit services, no cron. (cronie's stock `/etc/crontab` is empty and its
`cron.weekly` path only ran through anacron, which refuses to run on battery
power — maintenance silently never happened on a laptop, which is why cron
was dropped entirely.) runit supervises these directly and
`sv status purity-maintenance` reports the truth.

| Service | Schedule | Job |
|---------|----------|-----|
| `purity-snapshot` | hourly | `snapper create` + `snapper cleanup timeline` |
| `purity-maintenance` | daily tick | `paccache -rk1`, prune `~/.cache` (preserves mpd/librewolf) |
| `purity-maintenance` | Sundays only | mirror rerank (`rankmirrors -w -n 12` + `pacman -Sy`), regenerate the dnsmasq mirror whitelist from the new mirrorlist (only if dnsmasq is installed and running), `btrfs balance -dusage=25` + `fstrim -av` (SSD) |

The daily tick checks the weekday itself rather than sleeping a full week, so
a machine that is powered off on Sunday still does its weekly work on the next
boot. Work runs sequentially after each sleep, so a slow job can never stack
up copies of itself.

No cron is installed. Everything periodic is a runit service.

## SSH

SSH is installed **keys-only** — but the hardening and the device key are applied by `purity-post-install` after first boot, not by the installer. That split is deliberate: a bad sshd drop-in in the installer would make the box unbootable, while on a running system a mistake costs you one `sshd -t`.

After reboot:

```bash
sudo purity-post-install
```

It asks for a key passphrase and generates `~/.ssh/id_ed25519` **as your user**, installs the public half into `~/.ssh/authorized_keys` with `700`/`600`, writes the keys-only drop-in, validates with `sshd -t`, and restarts sshd. **Copy the private key off the machine** — it is the only way in.

The same script changes or removes hostname, timezone, locale, keymap, the dnsmasq whitelist, audio, bluetooth and docker. It is idempotent: re-running with the same answers is a no-op.

### Updating an already-installed box

An older purity install can pull the current runit services without reinstalling:

```bash
sudo purity-post-install update      # or: menu -> 10) update
```

It fetches `extra/services/` from the GitHub repo (`damien1141/purity`, `main` by default; press Enter at the prompt to accept, or type another raw base), then for each service in the manifest:

- rewrites `/etc/runit/sv/<name>/run` and `log/run`
- refreshes the helper script the service calls (`/usr/local/bin/purity-snapshot`, `purity-maintenance`)
- restarts the service **only if it was already enabled** — a disabled service stays disabled

`__SSD__` in the maintenance payload keeps the box's existing SSD setting, so an update never flips your trim behaviour. Services you added yourself with `newservice` are not in the manifest and are never touched. If the repo is unreachable the script changes nothing and exits non-zero.

Start at **[docs/ssh4noobs.md](docs/ssh4noobs.md)** if that surprises you.

## Requirements

- Artix Linux live ISO (or Arch-based live environment)
- Root access
- Internet connection
- Target disk (**will be completely destroyed**)

## Post-Install

After reboot:
1. DNS locked to localhost (dnsmasq → dnscrypt-proxy)
2. Fontconfig aliases are written (HarmonyOS Sans / JetBrains Mono Nerd Font) but **those fonts are not installed** — add them yourself if you install a WM
3. Services via runit: NetworkManager, iwd, dnsmasq, dnscrypt-proxy, elogind, chrony, acpid, purity-snapshot, purity-maintenance (plus bluetoothd/agent, rtkit and docker when you kept those)
4. Snapper hourly timeline snapshots
5. Boots straight to a tty (fish or bash) — no display manager, no X
6. `sudo purity-post-install` — harden ssh, add a device key, change/remove the optional bits