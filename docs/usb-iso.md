# USB ISO mode

PXE is great when you already run a provisioning server. This is the same
pixie-cachy flow as a **flashable USB drive** for everyone else: one machine,
no server, no VLAN — and the target machine can even be its own agent.

```
USB stick (dd'd ISO) or Ventoy
  firmware → GRUB (BIOS El Torito / UEFI) → vmlinuz + initrd.img
    /init:
      1. find & mount the boot medium, load pixie.conf
         (medium copy > config_url fetch > embedded copy)
      2. modprobe storage drivers (full builds), bring up network
         (dhcp or static from config)
      3. start key-only sshd (baked-in agent key + optional ssh_pubkey)
      4. hand over:
           agent=remote → wait for an existing pixie-cachy agent over SSH
                           (exactly the PXE flow, minus the network server)
           agent=local  → run local-agent.sh ON THE MACHINE: an LLM with an
                           API key drives the install via a JSON command loop
    /usr/local/bin/provision.sh does the actual install (same script as PXE:
    btrfs subvolumes, pacstrap CachyOS repos, snapper, GRUB).
```

## pixie.conf

`usb/pixie.conf.example` is fully commented. Keys: `hostname`, `disk`
(`auto` = largest non-removable disk), `net` (`dhcp`/`static` + `ip`/`gw`/`dns`),
`agent` (`remote`/`local`), `ssh_pubkey`, `llm_base_url`, `llm_api_key`,
`llm_model`, `packages`, `timezone`, `config_url`. Inline `#` comments are
ignored. Config precedence at boot:

1. `/pixie.conf` on the boot medium (edit it on a Ventoy data partition,
   or rebuild: `usb/build-usb-iso.sh my.conf`)
2. `config_url` from the embedded config (fetched over HTTP)
3. the copy embedded in the ISO at build time

## Agent modes

**`agent=remote`** — for people who already have a pixie-cachy server or an
AI machine on the LAN. The USB boot waits with key-only SSH; you run
`provision.sh` against it like any PXE target (the parsed config is readable
at `/run/pixie/pixie.conf` over SSH). Zero new credentials.

**`agent=local`** — for everyone else. Put an LLM API key in `pixie.conf`
(any OpenAI-compatible endpoint: OpenRouter, OpenAI, Groq, local Ollama/vLLM)
and the machine runs its own agent inside the throwaway initrd. The agent
verifies hardware/config, runs `provision.sh`, and the install reboots into
the finished system. Safety rails: boot medium is untouchable (guarded in
`local-agent.sh`), no users/passwords are ever created, everything is logged
to `/var/log/pixie-agent.log` on the console.

After a local-mode install, the agent capability **persists** onto the new
system (`/usr/local/bin/local-agent.sh`, `/etc/pixie/pixie.conf`, and a
disabled-by-default `pixie-agent.service`) — so the machine can keep
managing itself. The installed system is also reachable by any remote
pixie-cachy agent (same key-only SSH), where `snapshot.sh` / `rollback.sh`
work as usual.

## Building

```sh
usb/build-usb-iso.sh [pixie.conf] [output.iso]
```

* As **root** on an Arch/CachyOS machine: packages are installed into the
  rootfs with `pacman --root`, including the kernel package's modules (so
  NVMe/USB target disks are visible in the initrd). This is the build you
  want for real sticks.
* **Non-root / restricted sandbox**: an ldd-closure builder copies the needed
  binaries + shared libraries from the host instead (no pacman metadata
  required).
* `PIXIE_SLIM=1` skips kernel modules for a smaller image (useful on
  size-limited build sandboxes; the QEMU smoke test uses this).
* Requires: `grub` (grub-mkrescue), an installed linux kernel, and the tools
  in the closure list (`gptfdisk` for sgdisk is optional at build time —
  root builds install it).

## Flashing & using

```sh
dd if=usb/pixie-usb.iso of=/dev/sdX bs=4M conv=fsync && sync
```

or copy the `.iso` onto a Ventoy drive (then drop your own `pixie.conf` on
Ventoy's data partition to override the embedded one). Boot from USB, and
either watch the local agent work, or connect from your agent machine.

## Testing

```sh
usb/test-usb-boot.sh [iso] [timeout_s]   # QEMU smoke test (BIOS)
```

Boots the ISO in QEMU and asserts init finds the config, starts sshd (or the
local agent). Note: the test uses `-cpu max` because rootfs binaries from
optimized CachyOS builds may contain AVX-512 instructions that QEMU's
default CPU cannot execute. The smoke test verifies boot + config + sshd;
a full end-to-end install over USB is the next tier (same shape as
`test/qemu-fastloop.sh`, needs a virtual target disk and ~15 min).
