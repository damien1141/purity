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
- **Hostname** (default: `artix`)
- **Swap size** in GiB (default: matches RAM)
- **User + LUKS password** (typed twice, hidden)
- **Timezone** (default: `America/Chicago`)
- **dnsmasq whitelist** — enable/disable domain blocking (default: enabled)

Before partitioning, it displays the target disk and requires typing `YES` to confirm.

## What It Installs

| Component | Details |
|-----------|---------|
| **Kernel** | `linux-cachyos-bore-lto` (fallback: `linux-cachyos-bore`, `linux-cachyos`, `linux`) |
| **Bootloader** | Limine (UEFI + BIOS) |
| **Encryption** | LUKS2 (aes-xts-plain64, 512-bit key, argon2id PBKDF2, SHA-512) |
| **Filesystem** | Btrfs (zstd:1, noatime, space_cache=v2) with subvolumes: `@`, `@home`, `@var`, `@cache`, `@log`, `@tmp`, `@swap`, `@snapshots` |
| **Init** | runit |
| **Display** | none — console only (add your own WM/DE) |
| **DNS** | dnsmasq + dnscrypt-proxy (whitelist-based, geo-fenced to EU) |
| **NTP** | chrony over **NTS** (RFC 8915) — PTB (Germany) + Netnod, authenticated + encrypted, `minsources 2` |
| **CLI apps** | eza, fastfetch, vim, nano, fish, mpd, ncmpcpp, starship, Bluez, xdg-utils |
| **AUR** | not installed automatically — `aura` is present so you can add them yourself |

## Project Structure

```
purity/
├── install.sh              # Main installer
├── run.sh                  # Parse-check wrapper, then execs install.sh
├── docs/
│   └── ssh4noobs.md        # post-install SSH guide (keys-only lockout recovery)
├── extra/
│   ├── limine-assets/black.bmp
│   ├── mirror-rank.sh      # Standalone mirrorlist ranker
│   └── network/
│       ├── dnsmasq.conf
│       └── dnscrypt-proxy.toml
```

There are no vendored fonts or dotfiles. This is a clean-slate installer: it gives you a working base and nothing else.

## DNS Pipeline

```
Application → 127.0.0.1:53 (dnsmasq) → 127.0.0.1:5354 (dnscrypt-proxy) → upstream
```

- **Whitelist enabled** (default): dnsmasq allows ~224 domains; everything else returns `0.0.0.0`
- **Whitelist disabled**: all queries forwarded to dnscrypt-proxy (no blocking)
- dnscrypt-proxy: anonymized relays, DNSSEC required, EU servers only (FR/DE/CH/NL/DK) (your isp is gonna have a hard time seeing what you goon to lmfao)
- `/etc/resolv.conf` locked immutable to `127.0.0.1`/`::1` post-install

## Hardware Detection

- **GPU**: Auto-detects NVIDIA/AMD/Intel → installs matching drivers (nvidia-dkms, mesa, vulkan)
- **CPU microcode**: AMD → `amd-ucode`, else `intel-ucode`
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
| `purity-maintenance` | Sundays only | `btrfs balance -dusage=25` + `fstrim -av` (SSD) |

The daily tick checks the weekday itself rather than sleeping a full week, so
a machine that is powered off on Sunday still does its weekly work on the next
boot. Work runs sequentially after each sleep, so a slow job can never stack
up copies of itself.

No cron is installed. Everything periodic is a runit service.

## SSH

SSH is installed **keys-only**: password auth and root login are both disabled,
and only `wheel` members may connect. This means **ssh does not work until you
add a public key** — and `ssh-copy-id` cannot help, because it authenticates
with the password that is now disabled.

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
3. Services via runit: NetworkManager, iwd, dnsmasq, dnscrypt-proxy, elogind, chrony, bluetoothd, acpid, purity-snapshot, purity-maintenance
4. Snapper hourly timeline snapshots
5. Boots straight to a tty (fish or bash) — no display manager, no X
