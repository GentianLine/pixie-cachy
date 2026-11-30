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
  Solves the first problem everyone has with Linux: getting an OS onto a machine.<br>
  Two ways in — <b>PXE network boot</b> or a <b>USB ISO</b> — both end at the same place:<br>
  key-only SSH, a full CachyOS install, and btrfs snapshot protection. <b>No passwords, ever.</b>
</p>

---

## The name

*Pixie* — the little sprite that does the work while you sleep. *Cachy* — from
French **caché**, “hidden.” A hidden pixie: no console, no hands on the
keyboard. It gets an OS onto a machine and leaves a fully-managed CachyOS
system behind.

(And yes, PXE has always been pronounced *“pixie”* — the name just finally
catched up with the sound.)

## Two ways to get there

pixie-cachy turns an empty disk into a managed CachyOS machine through two
interchangeable paths. Pick the one that fits your situation; both converge on
the same result — **key-only SSH, btrfs subvolumes, snapper snapshot protection,
and GRUB bootable snapshots** — and then you manage it from one command.

| | **Option A — PXE network boot** | **Option B — USB ISO** |
|---|---|---|
| You need | A machine on your LAN + a small provisioning server (dnsmasq + nginx) | Just a USB stick (or Ventoy) |
| Runs a server? | Yes — it serves the DHCP/TFTP/HTTP boot chain | No |
| Best for | Racks, fleets, machines you can point at a VLAN | Laptops, desktops, your own box, no-server setups |
| Who installs | A separate agent machine (human or AI) over SSH | Either: `agent=remote` (the PXE flow minus the server), **or** `agent=local` — the machine runs its own LLM agent and no other computer is involved at all |
| Physical media | None (network only) | One stick you flash once |
| To get going | `bootstrap.sh` + start the service | Build the ISO, `dd` it to a stick, boot from USB |

Both share the same core: a ~50 MB initrd that boots, opens **key-only SSH**
(one ed25519 keypair — no passwords exist anywhere), and hands over to an agent
that runs `provision.sh`: partition → btrfs subvolumes (`@ @home @root @srv
@cache @log`) → pacstrap CachyOS → snapper snapshots → GRUB with snapshot boot
entries → reboot.

**Choose Option A (PXE)** when you already run — or want to run — a provisioning
server and have machines on the network. **Choose Option B (USB ISO)** when you
don't want to run a server, or the machine should be its own agent
(`agent=local`: an LLM API key in `pixie.conf` drives the install on the spot).

**And before either one touches a disk:** the agent scans the machine (read-only),
shows you a **plan** — which disk, which hostname (with cute-name suggestions if you'd
rather not think) — and waits for your **approval** before installing. You can change
the disk or hostname, or cancel. Full details:
[docs/usb-iso.md](docs/usb-iso.md#plan--confirm).

## What it does

Point an empty machine at your LAN and power it on — or boot it from a USB stick.
Either way it lands in a minimal initrd that opens a **key-only SSH** shell to
the agent (or runs its own local agent). The agent then installs a complete
CachyOS system — btrfs subvolume layout, snapper snapshot protection, GRUB
bootable snapshots, firewall — and reboots into it. From that point on, every
change the agent makes is protected by a one-command snapshot/rollback workflow.

| Requirement | How pixie-cachy meets it |
|---|---|
| Easy to build & maintain | A kernel + ~50 MB initrd, served from a local web server (PXE) or packed into an ISO you flash once (USB). Change a script, rebuild in seconds. No 4 GB ISO toolchain. |
| Zero credentials to manage | One ed25519 keypair, generated once by the bootstrap. The public key is baked into the image and written to the target during install. No passwords exist anywhere. |
| No interaction on the new machine | PXE: set BIOS to "Boot from Network" once (or via IPMI/Redfish). USB: boot from the stick once. After that it's fully hands-off. |
| Agent-initiated, minimal work | `agent/provision.sh <MAC>` (PXE) — or watch the local agent work on its own (USB, `agent=local`). One command either way. |

## Why not fork the CachyOS ISO?

Because a new distro doesn't close the gap — it just makes what you have to
carry across it bigger. The hard part of putting Linux on a machine ends
*before the OS exists*: between power-on and first boot there is no disk to
install onto, no network config, no shell — just firmware talking TFTP at a
NIC, or a blank stick with nothing on it. Every forked ISO quietly assumes
someone already got past that gap by hand: a USB stick, a KVM console, an ISO
mount. Forking CachyOS moves the problem into a 4 GB image instead of solving it.

pixie-cachy attacks the gap itself: 50 MB of initrd, one key, zero hands on
the keyboard.

| Forked ISO | pixie-cachy |
|---|---|
| Rebuild + re-flash a ~4 GB ISO on every update | Edit 1–2 scripts, rebuild a 50 MB initrd (seconds) — or an ISO you flash once |
| Physical media per target (or PXE anyway) | Network only (PXE), or one stick for everyone (USB) |
| Key rotation = rebuild the whole ISO | Rebuild the initrd/ISO, or append to `authorized_keys` on live targets |
| Opaque image, hard to audit | Plain shell scripts you can read and review |

### And a word on Omarchy

People ask why not just use DHH's distro, so let's be blunt: **fuck DHH.**
He spent a year and $18.5M of other people's money shipping "opinionated
Arch" — which his own critics describe as mostly configuration layered over
Arch — while the first problem everyone has with Linux (getting an OS onto a
machine in the first place) went completely untouched. Then he published a
doctrine of "benevolent dictatorship", rejected codes of conduct, and his blog
post calling for the deportation of Romani people in Europe — comparing it to
shooting wolves — got his corporate sponsors into a mess their own customers
had to publicly distance themselves from. We would rather spend our time on
the 50 MB that actually boots your machine than on ideology.

## How it works

**Option A — PXE network boot:**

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

**Option B — USB ISO:** the same initrd, packaged as a BIOS+UEFI-bootable ISO.
No server — the machine boots from the stick:

```
USB STICK (dd'd ISO) or Ventoy
  firmware → GRUB (BIOS El Torito / UEFI) → vmlinuz + initrd.img → /init
    1. mount the boot medium, load pixie.conf
       (medium copy > config_url fetch > embedded copy)
    2. modprobe storage drivers, bring up network (dhcp or static from config)
    3. start key-only sshd (baked-in agent key + optional ssh_pubkey)
    4. hand over:
         agent=remote → wait for an existing pixie-cachy agent over SSH
                        (exactly the PXE flow, minus the network server)
         agent=local  → run local-agent.sh ON THE MACHINE: an LLM with an
                        API key drives the install via a JSON command loop

provision.sh does the actual install (same script as PXE).
```

Full config reference, build modes, and flashing notes: [docs/usb-iso.md](docs/usb-iso.md).

## Quick start

**Option A — PXE network boot** (agent machine):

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

**Option B — USB ISO** (any Linux box, no server):

```bash
# 1. Build the ISO (root+Arch for a real stick; non-root/sandbox uses an ldd-closure build)
usb/build-usb-iso.sh usb/pixie.conf.example usb/pixie-usb.iso

# 2. Flash it to a stick (or copy onto a Ventoy drive)
dd if=usb/pixie-usb.iso of=/dev/sdX bs=4M conv=fsync && sync

# 3. Boot the target from USB. Then either:
#    agent=remote → run ./agent/provision.sh <MAC> from your agent machine, or
#    agent=local  → put an llm_api_key in pixie.conf and watch the machine install itself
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
├── usb/                    # Option B: USB ISO mode
│   ├── build-usb-iso.sh    # packs the same initrd into a BIOS+UEFI-bootable ISO
│   ├── init                # PID 1 for USB boot: load pixie.conf, sshd, hand over
│   ├── local-agent.sh      # agent=local: an LLM drives the install on this machine
│   ├── pixie.conf.example  # commented config (hostname, disk, net, agent, llm_*)
│   └── test-usb-boot.sh    # QEMU smoke test for the ISO
├── agent/
│   ├── lib.sh              # shared helpers (SSH opts, wait_for_target)
│   ├── provision.sh        # main entry: wait for MAC → install → verify
│   ├── snapshot.sh         # create a named btrfs snapshot before changes
│   ├── rollback.sh         # restore from a snapshot (reboots target)
│   └── status.sh           # system state, disk usage, recent snapshots
├── test/
│   ├── qemu-fastloop.sh    # end-to-end VM test: initrd → install into qcow2 → verify
│   └── qemu-pxe-boot.sh    # PXE-boots a QEMU guest via slirp TFTP (no TAP/root)
├── docs/
│   ├── usb-iso.md            # USB ISO mode: config reference, build modes, testing
│   └── sandbox-handoff-prompt.md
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
- The public key is baked into the image at build time and written to
  `/root/.ssh/authorized_keys` on the target during install.
- Targets run `PasswordAuthentication no`, `PermitRootLogin prohibit-password`,
  a ufw default-deny firewall with only port 22 inbound, and no other users.
- The PXE server should live on a dedicated provisioning VLAN/subnet. For USB
  mode there is no server — the trust boundary is the stick and the key.
- **Rotate** by generating a new keypair, rebuilding the initrd/ISO (bakes in
  the new pubkey), and appending it to `authorized_keys` on already-installed targets.

## Updating the provisioning environment

```bash
# Change what gets installed or configured:
$EDITOR initrd/provision.sh        # install steps, package list, subvolumes
$EDITOR initrd/post-install.sh     # target system configuration
./initrd/build-initrd.sh           # repack the initrd (seconds)

# New kernel:
cp /path/to/vmlinuz http/vmlinuz

# Rebuild a USB ISO with the new initrd:
usb/build-usb-iso.sh usb/pixie.conf.example usb/pixie-usb.iso

# Verify the repo tree still matches bootstrap.sh's embedded copies:
./bootstrap.sh --check
```

The next PXE boot — or the next machine you boot from the rebuilt ISO — picks up
all changes automatically. No 4 GB distro ISO to rebuild.

## Requirements

- **Agent machine (PXE):** Arch/any Linux with `dnsmasq`, `nginx`, `openssh`,
  `btrfs-progs` (installed automatically by `bootstrap.sh`).
- **USB build machine:** any Linux with `grub` (grub-mkrescue) and an installed
  kernel; root+Arch/CachyOS for a full package-based rootfs, or non-root for the
  ldd-closure build.
- **Network (PXE only):** a dedicated provisioning subnet/VLAN (defaults to `10.0.99.0/24`).
- **Target:** any x86-64. PXE: NIC with a PXE ROM, BIOS set to network boot.
  USB: a machine that can boot from USB. **Secure Boot disabled** (or CSM/legacy
  boot) for the unsigned chainloaded iPXE/kernel in PXE mode.
- Optional: IPMI/iDRAC/Redfish so the agent can power on targets and set boot
  order remotely for true zero-touch.

## What's been tested, what hasn't

Honest status as of this branch. "Verified" means it ran green here; "needs
hardware/API" means the code path is in place but not yet exercised end-to-end
in this environment.

**Verified in QEMU / sandbox:**

- **PXE — full chain in a VM.** `test/qemu-pxe-boot.sh` PXE-boots a QEMU guest
  over slirp's DHCP+TFTP, loads the real `ipxe.pxe` → `vmlinuz` +
  `initrd.img`, and reaches the initrd's sshd. The iPXE→kernel→initrd→sshd path
  is proven against real firmware (SeaBIOS) in a VM.
- **PXE — install into a VM.** `test/qemu-fastloop.sh` boots our exact kernel+
  initrd, runs `provision.sh` over SSH into a qcow2, then reboots the VM from
  the installed disk and verifies hostname, snapper snapshots, and services.
- **USB — boot + config + sshd.** `usb/test-usb-boot.sh` smoke test (PASS): the
  ISO boots in QEMU, `/init` finds `pixie.conf`, and starts key-only sshd.
- **USB — end-to-end agent conversation.** `usb/e2e-selftest.sh` (PASS): boots
  the ISO, connects as the agent over key-only SSH, and runs the setup
  conversation turn-by-turn against a virtual target disk — config check →
  disk/network survey → partition → format + standard layout → verify remount.
- **Plan & confirm.** `machine-scan.sh` reads the real hardware (disks, mounts,
  network, CPU/RAM) and writes `/run/pixie/plan.json` + a human summary with cute
  hostname suggestions; nothing installs until the agent gets an explicit `approve`
  in `/run/pixie/decision` (or a terminal prompt, for remote).
- **USB — local LLM-agent: plan → confirm → (dry-run) install.**
  `usb/e2e-local-agent.sh` (PASS): boots with `agent=local`, the on-machine agent
  scans, a mock LLM proposes `{disk, hostname}`, we approve over SSH, and the agent
  logs the exact `provision.sh <disk> <hostname>` it would run (`dry_run=1`).

**Not yet tested — needs real hardware or a live API:**

- **Real-metal PXE boot.** Tier 3: NIC PXE ROM over an actual provisioning VLAN
  with a TAP bridge. The chain is verified in QEMU's slirp, not against physical
  firmware on the wire.
- **Full `pacstrap` install to completion.** The sandbox proves partition/format/
  verify on small disks (no outbound network for a full CachyOS package pull);
  a complete pacstrap + first boot of an installed system on real disk is the
  remaining leg of both options.
- **Physical USB stick.** Building the ISO and booting it in QEMU is proven;
  `dd`'ing to real metal and BIOS/UEFI boot from an actual stick (and Ventoy) is
  not yet exercised here.
- **`agent=local` against a real LLM (and a real install).** Only a mock endpoint
  was driven, and only with `dry_run`. A live OpenRouter/OpenAI/Groq/Ollama key
  proposing a plan that you then approve for a real pacstrap install is the open leg.

## Testing without real hardware

Cheapest first, all from the agent machine. Each tier notes which option it covers.

### Tier 1 — Smoke test (no VM, ~30 s) — *PXE*

Verifies the server side is actually serving a bootable chain:

```bash
./bootstrap.sh --check                                   # repo tree in sync
curl -s http://localhost/boot.ipxe | head -5             # iPXE script served
curl -sI http://localhost/vmlinuz | grep -i content-length   # kernel present
zcat http/initrd.img | cpio -t 2>/dev/null | grep -E '^\./(init|root)' \
    | head        # initrd contains /init and the baked-in pubkey dir
```

### Tier 2 — Fast-loop VM test (~15 min, recommended) — *PXE*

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

### Tier 2b — QEMU PXE boot + server kept open (no TAP, no root) — *PXE*

```bash
./test/qemu-pxe-boot.sh            # start the full server in the background,
                                   # PXE-boot a QEMU guest, verify sshd, leave both running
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

### Tier 2c — USB ISO in QEMU — *USB*

```bash
usb/test-usb-boot.sh               # smoke: boot the ISO, find config, start sshd
timeout 600 usb/e2e-selftest.sh    # agent connects over SSH and sets up a virtual disk (T1-T5)
usb/e2e-local-agent.sh             # agent=local: on-machine LLM agent runs scripted turns to done
```

These boot the ISO in QEMU with a virtual target disk and prove the USB path
end-to-end (config → sshd → agent conversation, or local LLM loop). The small-disk
sandbox variants use ext4 + the standard layout; on a larger disk they use btrfs
subvolumes.

### Tier 3 — Full PXE chain (highest fidelity) — *PXE*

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

Containers can't PXE-boot (no firmware), so they're only useful for Tier 1 smoke
tests and for developing the scripts themselves. For any end-to-end verification
use Tier 2, 2b, 2c, or 3 — the fast loop is close enough to real hardware that a
pass there means the initrd, install scripts, and installed-system config are all
sound. (Tier 2b's slirp TFTP path does work inside containers, since QEMU provides
the firmware + DHCP + TFTP itself.)

## Help wanted — try it on a machine you don't care about

This is early. The VM paths are green, but the real-metal legs are not proven yet.
**Please test on systems that are not mission critical** — an old laptop, a spare
desktop, a decommissioned box, or a throwaway VM. `provision.sh` wipes its target
disk at the start of every run, so use hardware you can afford to lose.

Specifically, we want confirmation on:

- **Real-metal PXE boot** (Tier 3): does your NIC's PXE ROM actually chainload
  `ipxe.pxe` over an actual VLAN, and does the install complete?
- **Flashing the USB ISO to a stick** and booting it — both **BIOS/legacy** and
  **UEFI** machines. Does GRUB come up and hand over cleanly?
- **`agent=local` with a real LLM API key** on a throwaway machine: does the
  on-machine agent drive a full install to a working system?

Report what worked and what didn't — open an issue or PR, or just tell us. The
more real boxes we put Linux on without touching a keyboard, the better this gets.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Target never appears in `wait_for_target` | Check `/var/lib/dnsmasq.leases`, confirm `interface=` in `/etc/dnsmasq-pxe.conf` matches the provisioning NIC, and that the target actually PXE-boots (serial/console). |
| Lease appears but SSH times out | The initrd's sshd may not be up yet — `wait_for_target` retries for 60 s. If it persists, console into the target: `/tmp/pixie-cachy-ready` should contain `READY <ip> <host>`. |
| USB: nothing after "sshd up" (agent=remote) | Confirm you're connecting with the baked-in key: `ssh -i agent-auth/agent_ed25519 -p <port> root@<target-ip>`. The parsed config is at `/run/pixie/pixie.conf` once you're in. |
| USB: local agent stalls on an API call | Check the `llm_base_url`/`llm_api_key` in `pixie.conf`; the full transcript is on the console and in `/var/log/pixie-agent.log`. |
| `vmlinuz` missing after setup | Copy any x86_64 kernel to `http/vmlinuz` and re-run `bootstrap.sh`. |
| UEFI machine won't chainload iPXE | Disable Secure Boot or enable CSM; stock PXE ROMs only load unsigned option ROMs when SB is off. |
| Install fails mid-pacstrap | Reboot the target (it PXE-boots again, or re-boot the USB), re-run `agent/provision.sh <MAC>`. The disk is wiped at the start of every run — provisioning is idempotent from a cold boot. |

## License

[MIT](LICENSE) — do whatever you want, no warranty.
