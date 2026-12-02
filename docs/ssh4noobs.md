# SSH for noobs

A guide to getting SSH working on purity **after** install, without locking
yourself out.

purity installs OpenSSH and enables it, but the keys-only hardening and the
device key are applied by `purity-post-install` after first boot — a bad sshd
drop-in in the installer would make the box unbootable. Run it once:

```bash
sudo purity-post-install
```

It writes the keys-only drop-in, generates `~/.ssh/id_ed25519` as your user,
installs the public half into `~/.ssh/authorized_keys` (700/600), validates
with `sshd -t`, and restarts sshd. **Copy the private key off the machine.**
Until then, **SSH does not work** — only keys can log in, and there is no key
yet. Read the "You already have a problem" section first.

---

## The key post-install made

`sudo purity-post-install` asks for a passphrase (empty = none) and generates:

```
~/.ssh/id_ed25519        private key   (600)
~/.ssh/id_ed25519.pub    public key    (644)
~/.ssh/authorized_keys   the same public key, already installed (600)
```

`~/.ssh` is `700`. Those permissions are not cosmetic — sshd refuses keys that
are group/world readable, and wrong permissions are the single most common
cause of `Permission denied (publickey)`.

**Do this now:** copy the private key somewhere else (another
machine, a USB stick, your password manager).

```bash
# on the purity machine
cat ~/.ssh/id_ed25519
```

Then on the machine you will connect **from**, save it and lock it down:

```bash
mkdir -p ~/.ssh && chmod 700 ~/.ssh
nano ~/.ssh/id_ed25519_purity     # paste, save
chmod 600 ~/.ssh/id_ed25519_purity
ssh-keygen -y -f ~/.ssh/id_ed25519_purity    # verify it parses (asks for passphrase)
```

Log in with it explicitly:

```bash
ssh -i ~/.ssh/id_ed25519_purity you@your-machine
```

If you chose an empty passphrase, anyone who gets that file gets your machine.
There is no recovery path if you lose it and have no physical access —
see "You already have a problem".

---

## What purity actually configured

Everything lives in one drop-in file:

```
/etc/ssh/sshd_config.d/00-purity-hardening.conf
```

| setting | value | consequence |
|---|---|---|
| `PermitRootLogin` | `no` | root can never log in over SSH. Use `sudo`. |
| `PasswordAuthentication` | `no` | **passwords do not work. only keys do.** |
| `KbdInteractiveAuthentication` | `no` | no PAM password fallback either |
| `PermitEmptyPasswords` | `no` | accounts with no password can't get in |
| `AllowGroups` | `wheel` | only wheel members may log in |
| `MaxAuthTries` | `3` | three bad keys then the connection drops |
| `MaxSessions` | `4` | four concurrent sessions per connection |
| `LoginGraceTime` | `30` | 30 seconds to authenticate |

Your user is in `wheel` (the installer creates it that way), so that part is
already handled.

Firewall: `ufw limit ssh` — port 22 is open but rate-limited. Repeated
connection attempts from one address get throttled.

Service: runit supervises it as `sshd`.

---

## You already have a problem

This applies if you declined the openssh prompt's key step, or the installer
reported `ssh: ssh-keygen failed`, or you lost the key.

`PasswordAuthentication no` means:

```
user@remote:~ $ ssh you@your-machine
Permission denied (publickey).
```

That is not a bug. There is no key in `~/.ssh/authorized_keys` yet, and
passwords are refused.

You cannot use `ssh-copy-id` to fix this either, because **`ssh-copy-id`
authenticates with a password** — the exact thing that is turned off. This is
the deadlock.

You have three ways out. Pick one.

---

## Option 1: physical access (recommended)

Sit at the machine. Copy your public key in by hand.

**Step 1 — on the machine with your key** (your laptop, say), show the public
key:

```bash
cat ~/.ssh/id_ed25519.pub
```

Output looks like:

```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... you@laptop
```

**Step 2 — on the purity machine**, as your user:

```bash
mkdir -p ~/.ssh
chmod 700 ~/.ssh

# paste the line from step 1 here, in quotes:
echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... you@laptop' >> ~/.ssh/authorized_keys

chmod 600 ~/.ssh/authorized_keys
```

**Step 3 — test from your laptop:**

```bash
ssh you@your-machine
```

### Do not skip the chmod

sshd refuses keys whose permissions are too open:

```bash
# if ssh still says "Permission denied", check this first
ls -la ~/.ssh
# want: drwx------ (700) for .ssh, -rw------- (600) for authorized_keys
```

If it is wrong:

```bash
chmod 700 ~/.ssh
chmod 600 ~/.ssh/authorized_keys
```

Also check the home directory itself is not group/world writable:

```bash
ls -ld ~
# should be drwx------ or drwxr-x---  (700 or 750), NOT drwxrwxr-x
```

---

## Option 2: temporarily allow passwords

If you have no physical access but you do have console/VM access, or you trust
your network for five minutes.

**On the purity machine**, edit the drop-in:

```bash
sudo nano /etc/ssh/sshd_config.d/00-purity-hardening.conf
```

Change one line:

```diff
-PasswordAuthentication no
+PasswordAuthentication yes
```

Validate the config **before** restarting. A broken config means no SSH at all:

```bash
sudo sshd -t && echo OK
```

Restart the service (runit, not systemctl):

```bash
sudo sv restart sshd
```

Now copy your key from your laptop:

```bash
ssh-copy-id you@your-machine
```

Then **turn passwords back off immediately**:

```bash
sudo sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' \
  /etc/ssh/sshd_config.d/00-purity-hardening.conf
sudo sshd -t && sudo sv restart sshd
```

Verify you can still log in with the key before you close your current
session. Leave the password-enabled session open until the key works.

---

## Option 3: you have no key at all

Generate one on the machine you will connect **from**:

```bash
ssh-keygen -t ed25519 -C "you@laptop"
```

Accept the default path (`~/.ssh/id_ed25519`). Use a passphrase if the machine
is portable.

`ed25519` is the right default: short keys, fast, no known weaknesses. Do not
use `-t rsa` unless you have a specific reason.

Then use option 1 or 2 to get `~/.ssh/id_ed25519.pub` onto the target.

---

## Running things

### Service control (runit, not systemd)

```bash
sudo sv status sshd      # is it running?
sudo sv restart sshd     # restart
sudo sv stop sshd        # stop
sudo sv start sshd       # start
sudo sv up sshd          # start even if marked down
```

`sv status` says `run: sshd: (pid 1234) 5s` when healthy.

If you accidentally disable it at boot, re-enable:

```bash
sudo ln -s /etc/runit/sv/sshd /etc/runit/runsvdir/default/
```

### Check what SSH thinks its config is

```bash
sudo sshd -T | grep -i passwordauth
sudo sshd -T | grep -i permitrootlogin
```

`sshd -T` prints the **effective** config after all includes. This is how you
confirm your drop-in actually took effect.

### Watch login attempts

```bash
sudo tail -f /var/log/messages | grep sshd
```

Artix runit logs to `/var/log/messages` by default, not `journalctl`.

---

## The firewall

```bash
sudo ufw status verbose
```

You want:

```
22/tcp    LIMIT IN    Anywhere
```

`LIMIT` means ufw throttles repeat attempts from one IP (6 in 30 seconds).
That is the brute-force mitigation.

### If you moved SSH to another port

The firewall rule needs to match:

```bash
sudo ufw delete limit ssh        # remove the old port-22 rule
sudo ufw limit 2222/tcp          # rate-limit the new port
```

And tell sshd to listen on the new port. The port is **not** in the drop-in
(the installer never sets one), so add it:

```bash
echo 'Port 2222' | sudo tee -a /etc/ssh/sshd_config.d/00-purity-hardening.conf
sudo sshd -t && sudo sv restart sshd
```

Verify it actually took effect — `sshd -T` prints the effective port:

```bash
sudo sshd -T | grep -i '^port'
```

Note: moving the port is **not** security. It only cuts log noise. Keys-only
auth is what actually protects you. Do not disable key auth because you
changed the port.

---

## Common failure messages

| message | meaning | fix |
|---|---|---|
| `Permission denied (publickey)` | no usable key | add the key to `authorized_keys` |
| `Permission denied (publickey)` after adding | permissions too open | `chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys` |
| `Connection refused` | sshd not running | `sudo sv status sshd`, then `sudo sv start sshd` |
| `Connection timed out` | firewall or wrong address | `sudo ufw status verbose` |
| password prompt then `Permission denied` | sshd has `PasswordAuthentication no` | that's intended — use a key |
| `Too many authentication failures` | sshd tried too many keys (`MaxAuthTries 3`) | `ssh -i ~/.ssh/id_ed25519 you@host` to pick one |

### `Too many authentication failures`

You probably have many keys, or an agent with several loaded. sshd offers
them one at a time and gives up after `MaxAuthTries 3`. Specify the key:

```bash
ssh -i ~/.ssh/id_ed25519 you@your-machine
```

Or tell your client to offer only that one, permanently — add to
`~/.ssh/config` on **your laptop**:

```
Host your-machine
    HostName 192.168.1.50
    User you
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
```

`IdentitiesOnly yes` is the important line: it stops ssh from offering
everything in your agent.

---

## Optional: shortcuts on your laptop

`~/.ssh/config`:

```
Host purity
    HostName 192.168.1.50
    User you
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    ServerAliveInterval 60
```

Then just:

```bash
ssh purity
```

`ServerAliveInterval 60` keeps idle sessions from being dropped by NAT.

---

## Turning SSH off entirely

On a personal machine that never needs remote access, the safest choice is to
not run sshd at all:

```bash
sudo sv down sshd
sudo rm /etc/runit/runsvdir/default/sshd
```

The second command removes the boot-time symlink, so it stays off.

To remove it completely:

```bash
sudo pacman -Rns openssh openssh-runit
```

---

## Quick reference

```bash
# generate a key (on your laptop)
ssh-keygen -t ed25519 -C "you@laptop"

# install the public key (needs a password-enabled window, or do it by hand)
ssh-copy-id you@your-machine

# log in
ssh you@your-machine

# service state
sudo sv status sshd

# effective config
sudo sshd -T | grep -iE 'passwordauth|permitrootlogin|allowgroups'

# firewall
sudo ufw status verbose
```

**The one rule:** never close your working session until you have opened a
**second** session and confirmed the new key works.
