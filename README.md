<p align="center">
  <img src="logo.png" width="240" alt="pixie-cachy — a winged boot arrow rising above a stack of btrfs snapshot layers">
</p>

<h1 align="center">pixie-cachy</h1>

<p align="center">
  <img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue.svg">
  <img alt="Arch Linux based" src="https://img.shields.io/badge/base-Arch%20Linux-1793d1.svg">
  <img alt="Single-file bootstrap" src="https://img.shields.io/badge/bootstrap-single--file-brightgreen.svg">
</p>

<p align="center">
  Zero-touch network-boot provisioning of AI-manageable CachyOS machines.<br>
  PXE boot → key-only SSH → full install with btrfs snapshot protection.
  <b>No passwords, no USB sticks, no ISO rebuilds.</b>
</p>

---

## The name

*Pixie* — the little sprite that does the work while you sleep. *Cachy* — from
French **caché**, “hidden.” A hidden pixie: no USB stick, no console, no hands
on the keyboard. It flies over your LAN and leaves a fully-managed CachyOS
machine behind.

(And yes, PXE has always been pronounced *“pixie”* — the name just finally
catched up with the sound.)

## What it does

Point an empty machine at your LAN and power it on. It network-boots into a
minimal initrd that opens a **key-only SSH** shell to the agent machine. The
agent (human or AI) then installs a complete CachyOS system — btrfs subvolume
layout, snapper snapshot protection, GRUB bootable snapshots, firewall — and
reboots into it. From that point on, every change the agent makes is protected
by a one-command snapshot/rollback workflow.

| Requirement | How pixie-cachy meets it |
|---|---|
| Easy to build & maintain | A kernel + ~50 MB initrd served from a local web server. Change a script, rebuild the initrd, next boot picks it up. No ISO toolchain. |
| Zero credentials to manage | One ed25519 keypair, generated once by the bootstrap. The public key is baked into the initrd image and written to the target during install. No passwords exist anywhere. |
| No interaction on the new machine | Set BIOS to "Boot from Network" once (or via IPMI/Redfish). After that it's fully hands-off. |
| Agent-initiated, minimal work | `agent/provision.sh <MAC>` — waits for the boot, connects, installs, reboots, verifies. One command. |

## Why not fork the CachyOS ISO?

Because a new distro doesn't close the gap — it just makes what you have to
carry across it bigger. The hard part of putting Linux on a machine ends
*before the OS exists*: between power-on and first boot there is no disk to
install onto, no network config, no shell — just firmware talking TFTP at a
NIC. Every forked ISO quietly assumes someone already got past that gap by
hand: a USB stick, a KVM console, an ISO mount. Forking CachyOS moves the
problem into a 4 GB image instead of solving it.

pixie-cachy attacks the gap itself: 50 MB of initrd, one key, zero hands on
the keyboard.

| Forked ISO | pixie-cachy |
|---|---|
| Rebuild + re-flash a ~4 GB ISO on every update | Edit 1–2 scripts, rebuild a 50 MB initrd (seconds) |
| Physical media per target (or PXE anyway) | Network only, zero physical media |
| Key rotation = rebuild the whole ISO | Rebuild initrd, or append to `authorized_keys` on live targets |
| Opaque image, hard to audit | Plain shell scripts you can read and review |

### And a word on Omarchy

People ask why not just use DHH's distro, so let's be blunt: **fuck DHH.**
He spent a year and $18.5M of other people's money shipping "opinionated
Arch" — which his own critics describe as mostly configuration layered over
Arch — while the actual hard part of putting Linux on a new machine (the 90
seconds between power-on and your OS existing) went completely untouched.
Then he published a doctrine of "benevolent dictatorship", rejected codes of
conduct, and his blog post calling for the deportation of Romani people in
Europe — comparing it to shooting wolves — got his corporate sponsors into a
mess their own customers had to publicly distance themselves from. We would
rather spend our time on the 50 MB that actually boots your machine than on
ideology.

## How it works

```
AGENT MACHINE (where the AI runs)
┌──────────────────────────────────────────────────────────────┐
│  dnsmasq (DHCP+TFTP)   nginx (HTTP)      agent/ scripts     │
│  serves ipxe.pxe       serves:           provision,         │
│                         - boot.ipxe        snapshot,        │
│                         - vmlinuz          rollback, status │
│                         - initrd.img                             │
└───────────────────────────────┬──────────────────────────────┘
                                │ LAN (dedicated VLAN recommended)
                                ▼
TARGET MACHINE (empty disk, BIOS: "Boot from Network")
  NIC PXE ROM → DHCP → TFTP(ipxe.pxe) → HTTP(boot.ipxe)
    → HTTP(vmlinuz + initrd.img) → kernel → /init
      1. tmpfs root                    4. wait for agent
      2. DHCP on eth0                  (key-only SSH, pubkey
      3. start sshd                      pre-baked in the image)

Agent connects → provision.sh:
  partition → btrfs subvolumes (@ @home @root @srv @cache @log)
  → pacstrap CachyOS + tools → snapper (20 snaps / 5 important)
  → GRUB with snapshot entries → reboot → verify
```

## No server? Use the USB ISO

Don't want to run a PXE server (or you're provisioning your own machine)?
`usb/build-usb-iso.sh` wraps the same initrd in a BIOS+UEFI-bootable ISO you
dd onto a stick. At boot it reads **`pixie.conf`** (from the stick, an HTTP
URL, or embedded) and hands over to an agent:

* **`agent=remote`** — waits with key-only SSH for an existing pixie-cachy
  agent. The PXE flow minus the network server.
* **`agent=local`** — the machine is its own agent: an LLM API key in the
  config drives the install on the spot. No other computer needed, and the
  agent capability persists onto the installed system.

Key-only SSH everywhere, no passwords ever. See [docs/usb-iso.md](docs/usb-iso.md)
for the full config reference, build modes, and testing.

## Quick start

```bash
# 1. One-time: set up the provisioning server on the agent machine
git clone https://github.com/GentianLine/pixie-cachy
cd pixie-cachy
./bootstrap.sh --prepare                                        # safe phase only
#    -> installs deps, generates the agent key, downloads kernel + iPXE,
#       builds the initrd. Touches NO /etc or systemd config.
#    Stop here and explore: http/, server/tftp/, agent-auth/, the scripts.
./bootstrap.sh --iface eth0 --subnet 10.0.99.0/24 --server-ip 10.0.99.1
#    -> dangerous phase: writes /etc/dnsmasq-pxe.conf, nginx vhost,
#       pxe-provision.service + daemon-reload + enable.
systemctl start pxe-provision

# Alternative to the last two steps — test WITHOUT any system changes:
# foreground dnsmasq+nginx with logs in your terminal, Ctrl-C stops it all.
sudo ./server/run-debug.sh --iface eth0 --subnet 10.0.99.0/24 --server-ip 10.0.99.1

# 2. One-time on the target: BIOS → "Boot from Network" (or IPMI/Redfish)

# 3. Provision a machine — one command does everything
./agent/provision.sh AA:BB:CC:DD:EE:FF
```

Prefer to hand a single file to an AI agent? `bootstrap.sh` is fully
self-contained — copy just that file to any Linux box and run it; it creates
the whole project tree next to itself.

## Repository layout

```
├── bootstrap.sh            # self-contained installer (repo tree + service setup)
├── http/
│   └── boot.ipxe           # iPXE script: loads kernel+initrd, passes MAC/host
│   ├── vmlinuz             # (fetched at setup, gitignored)
│   └── initrd.img          # (built at setup, gitignored)
├── server/tftp/
│   └── ipxe.pxe / ipxe.efi # (downloaded at setup, gitignored)
├── initrd/
│   ├── build-initrd.sh     # packages the provisioning initramfs (~50 MB)
│   ├── init                # PID 1: tmpfs, DHCP, sshd — waits for the agent
│   ├── provision.sh        # full install: partition→btrfs→pacstrap→snapper→GRUB
│   └── post-install.sh     # chroot config: hostname, DHCP, key-only SSH, ufw
├── agent/
│   ├── lib.sh              # shared helpers (SSH opts, wait_for_target)
│   ├── provision.sh        # main entry: wait for MAC → install → verify
│   ├── snapshot.sh         # create a named btrfs snapshot before changes
│   ├── rollback.sh         # restore from a snapshot (reboots target)
│   └── status.sh           # system state, disk usage, recent snapshots
├── test/
│   └── qemu-fastloop.sh    # end-to-end VM test: boots our initrd in QEMU,
│                           # installs into a qcow2, verifies the result
├── docs/
│   └── sandbox-handoff-prompt.md  # self-contained prompt for handing setup
│                                 # to a fresh agent on a permanent machine
└── agent-auth/             # the ed25519 keypair (generated, gitignored, mode 700)
```

## Day-to-day management

The operating protocol for any change — human or AI:

```bash
./agent/snapshot.sh "before installing docker"   # 1. snapshot first
ssh -i agent-auth/agent_ed25519 root@TARGET ...  # 2. make the change
# 3. verify it works — if not:
./agent/rollback.sh <snapshot-id>                # 4. one-command undo + reboot

./agent/status.sh                                # health check anytime
./agent/rollback.sh --list                       # browse snapshots
```

Notes on the automatic protection you get for free:

- **`snap-pac` hooks** auto-create pre/post snapper pairs around every pacman
  install/upgrade/remove.
- **GRUB lists every snapshot as a boot entry** (`grub-btrfs-support`) — even
  a bricked system can boot into a known-good state.
- **Cleanup timer** prunes to 20 snapshots / 5 important, protecting the last
  hour (`NUMBER_MIN_AGE=3600`).

## Security model

- **No passwords exist.** The only credential is an ed25519 keypair generated
  by `bootstrap.sh` in `agent-auth/` (dir mode 700, private key mode 600).
- The public key is baked into the initrd image at build time and written to
  `/root/.ssh/authorized_keys` on the target during install.
- Targets run `PasswordAuthentication no`, `PermitRootLogin prohibit-password`,
  a ufw default-deny firewall with only port 22 inbound, and no other users.
- The PXE server should live on a dedicated provisioning VLAN/subnet.
- **Rotate** by generating a new keypair, rebuilding the initrd (bakes in the
  new pubkey), and appending it to `authorized_keys` on already-installed targets.

## Updating the provisioning environment

```bash
# Change what gets installed or configured:
$EDITOR initrd/provision.sh        # install steps, package list, subvolumes
$EDITOR initrd/post-install.sh     # target system configuration
./initrd/build-initrd.sh           # repack the initrd (seconds)

# New kernel:
cp /path/to/vmlinuz http/vmlinuz

# Verify the repo tree still matches bootstrap.sh's embedded copies:
./bootstrap.sh --check
```

Next PXE boot picks up all changes automatically. No ISO, no USB.

## Requirements

- **Agent machine:** Arch/any Linux with `dnsmasq`, `nginx`, `openssh`,
  `btrfs-progs` (installed automatically by `bootstrap.sh`).
- **Network:** a dedicated provisioning subnet/VLAN (defaults to `10.0.99.0/24`).
- **Target:** any x86-64 with a PXE-capable NIC; BIOS set to network boot;
  **Secure Boot disabled** (or CSM/legacy boot) — the chainloaded iPXE and
  kernel are unsigned.
- Optional: IPMI/iDRAC/Redfish so the agent can power on targets and set boot
  order remotely for true zero-touch.

## Testing without real hardware

Three tiers, cheapest first. All of them run from the agent machine.

### Tier 1 — Smoke test (no VM, ~30 s)

Verifies the server side is actually serving a bootable chain:

```bash
./bootstrap.sh --check                                   # repo tree in sync
curl -s http://localhost/boot.ipxe | head -5             # iPXE script served
curl -sI http://localhost/vmlinuz | grep -i content-length   # kernel present
zcat http/initrd.img | cpio -t 2>/dev/null | grep -E '^\./(init|root)' \
    | head        # initrd contains /init and the baked-in pubkey dir
```

### Tier 2 — Fast-loop VM test (~15 min, recommended)

```bash
pacman -S --noconfirm qemu-system-x86_64   # or apt: qemu-system-x86
./test/qemu-fastloop.sh 40                 # 40G virtual disk
```

This boots **our exact `http/vmlinuz` + `http/initrd.img`** directly in QEMU
(`-kernel`/`-initrd`, slirp network → guest at `10.0.2.15`), waits for the
initrd's sshd, runs `provision.sh` over SSH against a virtual disk, then
relaunches QEMU *without* `-kernel` so the VM boots from the freshly installed
qcow2 — and verifies hostname, snapper snapshots, and services.

It exercises everything a real target would run (initrd → sshd → full install
→ first boot of the installed system) with zero PXE firmware involved. Logs
land in `test/run/` (`phase1.log`, `provision.log`, `phase2.log`).

### Tier 2b — QEMU PXE boot + server kept open (no TAP, no root)

```bash
./test/qemu-pxe-boot.sh            # start the full server in the background,
PXE-boot a QEMU guest, verify sshd, leave both running
./test/qemu-pxe-boot.sh --install  # ...then run the FULL provision inside the VM
./test/qemu-pxe-boot.sh --stop     # stop everything the script started
```

One command does two things:

1. **Keeps the real server open** — `server/run-debug.sh` (dnsmasq DHCP+TFTP +
   nginx HTTP) runs under `nohup`, so a real LAN machine can PXE-boot at any
   moment while you work. Log: `test/run/server.log`.
2. **PXE-boots QEMU** — the guest's firmware fetches `ipxe.pxe` over TFTP from
   QEMU's slirp network (slirp ships its own DHCP+TFTP), then iPXE loads the
   *same* `vmlinuz` + `initrd.img` our LAN server serves. This verifies the
   iPXE→kernel→initrd→sshd chain without a TAP interface or touching /etc.

The guest's sshd is reached via QEMU port-forward: `ssh -i agent-auth/agent_ed25519 -p 2222 root@127.0.0.1`.
(Hosts can't reach slirp guests directly — only through `hostfwd`.)

### Tier 3 — Full PXE chain (highest fidelity)

Tests the actual firmware boot path: NIC PXE ROM → DHCP → TFTP(ipxe.pxe) →
HTTP(boot.ipxe) → kernel+initrd. Needs a TAP interface on the provisioning
subnet so dnsmasq sees the VM exactly like real hardware:

```bash
# 1. TAP bridge onto the provisioning subnet (adjust to match /etc/dnsmasq-pxe.conf)
sudo ip tuntap add user $(whoami) mode tap pixie0
sudo ip addr add 10.0.99.2/24 dev pixie0 && sudo ip link set up pixie0

# 2. QEMU VM with a PXE-capable NIC, boot order: network first
qemu-img create -f qcow2 target.qcow2 40G
qemu-system-x86_64 -enable-kvm -m 4G -smp 2 \
    -drive file=target.qcow2,format=qcow2 \
    -netdev tap,id=n0,ifname=pixie0,script=no,downscript=no \
    -device virtio-net-pci,netdev=n0 \
    -boot n -nographic
```

SeaBIOS's PXE ROM chainloads TFTP `ipxe.pxe` from dnsmasq and the rest is the
real path — including `agent/provision.sh <MAC>` working unmodified (the VM's
default virtio MAC is `52:54:00:12:34:56`). After provisioning, power off,
remove `-boot n`, and boot from disk.

### Container note

Containers can't PXE-boot (no firmware), so they're only useful for Tier 1
smoke tests and for developing the scripts themselves. For any end-to-end
verification use Tier 2, 2b, or 3 — the fast loop is close enough to real
hardware that a pass there means the initrd, install scripts, and
installed-system config are all sound. (Tier 2b's slirp TFTP path does work
inside containers, since QEMU provides the firmware + DHCP + TFTP itself.)

## Troubleshooting

| Symptom | Fix |
|---|---|
| Target never appears in `wait_for_target` | Check `/var/lib/dnsmasq.leases`, confirm `interface=` in `/etc/dnsmasq-pxe.conf` matches the provisioning NIC, and that the target actually PXE-boots (serial/console). |
| Lease appears but SSH times out | The initrd's sshd may not be up yet — `wait_for_target` retries for 60 s. If it persists, console into the target: `/tmp/pixie-cachy-ready` should contain `READY <ip> <host>`. |
| `vmlinuz` missing after setup | Copy any x86_64 kernel to `http/vmlinuz` and re-run `bootstrap.sh`. |
| UEFI machine won't chainload iPXE | Disable Secure Boot or enable CSM; stock PXE ROMs only load unsigned option ROMs when SB is off. |
| Install fails mid-pacstrap | Reboot the target (it PXE-boots again), re-run `agent/provision.sh <MAC>`. The disk is wiped at the start of every run — provisioning is idempotent from a cold boot. |

## License

[MIT](LICENSE) — do whatever you want, no warranty.
