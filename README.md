# arch-linux-install

Host-parameterized Arch Linux install scripts for my machines. One shared
implementation in `common/`, per-machine settings in `hosts/`.

**Warning: these scripts irreversibly secure-erase NVMe drives and repartition
the target disk. Do not run them unless you have read them and they match your
hardware.**

## Layout

```
common/00-pre-chroot.sh    live ISO part: erase, partition, LUKS+LVM, pacstrap
common/01-post-chroot.sh   chroot part: system config, packages, services, user
common/lib.sh              shared helpers (logging, run, cache server, checks)
common/defaults.env        shared constants and package sets
hosts/pc.env               PC-Matthias (desktop, NVIDIA, 10GbE)
hosts/nb.env               NB-Matthias (laptop, AMD iGPU)
hosts/nb-nee.env           NB-Nicola (laptop, Intel iGPU)
```

## What the scripts do

`00-pre-chroot.sh` (run from the Arch live ISO):

- Optional NVMe secure erase per controller device (press Enter at the drive
  prompt to skip): `nvme format -s 2`, sanitize crypto-erase, sanitize
  block-erase, `nvme format -s 2` again, with progress polling via the
  human-readable sanitize log and a confirmation step that shows model and
  serial and requires typing `ERASE`.
- GPT partitioning of the target namespace device: 1M BIOS boot (ef02),
  1G EFI system partition, remainder LUKS2 (8309).
- LUKS2 with `--allow-discards` and the two no-workqueue performance flags
  persisted in the header, LVM on top (swap, root, home; 256M left
  unallocated for e2scrub snapshots), ext4 with labels, FAT32 ESP.
- CacheServer entries and reflector mirrorlist for the live system, then
  `pacstrap` and an fstab with `noatime`.
- Stages `01-post-chroot.sh` plus its env files into `/mnt/root/install` and
  offers to run it inside `arch-chroot` automatically.

`01-post-chroot.sh` (runs inside the chroot):

- Timezone, locales, keymap, hostname, hosts file, root password.
- systemd-boot with hibernation support (`resume=`) and boot entries built
  from the host config. CPU microcode is included in the initramfs via the
  mkinitcpio `microcode` hook.
- One interactive `pacman -Syyu --needed` transaction that force-refreshes the
  package databases, fully upgrades the new system and installs KDE Plasma,
  applications, and the GPU / power / timesync packages selected by the host
  env.
- mkinitcpio configured through `/etc/mkinitcpio.conf.d/90-install.conf`
  (systemd hooks, sd-encrypt, `kms` on amdgpu and intel, NVIDIA modules on nvidia) with a single `mkinitcpio -P`.
- Services: sshd, NetworkManager, plasmalogin (SDDM successor), firewalld,
  cups, avahi with mdns_minimal, bluetooth, fstrim.timer, reflector.service
  at boot and reflector.timer overridden via a systemd drop-in to run daily,
  plus the per-host timesync and power daemon. NVIDIA suspend/resume uses
  the defaults supplied by the current driver packages.
- sudo via a validated `/etc/sudoers.d/` drop-in, user creation with zsh,
  XDG user directories, pam_env XDG base dirs, KDE keyboard and locale
  defaults, root login over SSH disabled (password auth left on for initial
  setup, ready to switch to key-only).

## Usage

Boot the Arch live ISO in UEFI mode. On the ISO (curl, tar and jq are already included, nothing to
install first):

```
curl -L https://github.com/mschabhuettl/arch-linux-install/archive/main.tar.gz | tar xz --strip-components=1 && ./common/00-pre-chroot.sh pc
```

Use `nb` instead of `pc` for the laptop. This runs whatever is currently on
main; put a tag or commit in the archive URL instead if you ever need a
fixed revision.

Answer the prompts. At the end the script offers to run `01-post-chroot.sh`
inside `arch-chroot` automatically (default: yes). Afterwards:

```
umount -R /mnt
reboot
```

### Desktop games drive

The `pc` install also recreates a separate NVMe games disk. After the
optional controller secure erase, select the system namespace and the games
namespace. The installer displays both roles with model and serial and asks
you to repeat the games device path. Repartitioning and formatting still
happen if you skipped the controller secure erase.

The games disk gets one GPT partition, a fresh LUKS2 container and ext4
(label `games`, 0% reserved blocks). Set a new recovery passphrase when
prompted. A fresh root-only key on the encrypted system volume unlocks
`cryptgames` at boot. A header backup resides in `/root/luks-backups/`.
The installer writes the new UUIDs to crypttab and fstab and creates an
empty `/data/games/SteamLibrary` with inherited write access for the
`games` group. Select this folder in Steam's Storage settings after login.
No previous games key is needed to initialize the disk.

## Host configuration

Per-host switches in `hosts/<host>.env`:

| Variable        | Meaning                                              |
| --------------- | ---------------------------------------------------- |
| `HOSTNAME`      | System hostname                                      |
| `SWAP_SIZE`     | Swap LV size (sized for hibernation)                 |
| `ROOT_SIZE`     | Root LV size (home gets the rest)                    |
| `UCODE`         | `amd` or `intel` (microcode package + initramfs)     |
| `GPU`           | `nvidia`, `amdgpu` or `intel`                        |
| `TIMESYNC`      | `timesyncd` or `chrony`                              |
| `POWER`         | `ppd`, `tlp` or `tuned`               |
| `MODULES_EXTRA` | Extra initramfs modules (e.g. NIC drivers)           |
| `GAMING`        | Enable multilib, the shared Steam tools and the GameMode group |
| `EXTRA_PKGS`    | Host-only packages, same transaction as the rest     |
| `CMDLINE_EXTRA` | Appended to the kernel command line                  |

Shared constants (user name, VG name, timezone, cache server, package sets)
live in `common/defaults.env`. `USERNAME` and `USER_UID` can be overridden
per host, see `hosts/nb-nee.env`.

The `pc` and `nb` profiles also install Nextcloud Client, nmap, iw and
PyYAML. Both select Steam, Gamescope, MangoHud and GameMode. The desktop
requests the NVIDIA 32-bit driver and the notebook requests the Mesa/Radeon
drivers explicitly.

## Personal configuration

Place selected files under `home/`, with the same relative path they should
have in the new user's home directory. The installer applies these layers in
order after creating the user. If a path occurs in multiple layers, the last
layer replaces the entire file. Missing layers are skipped.

| Directory | Applies to | Example |
| --- | --- | --- |
| `home/common/` | Every host, including NB-Nicola | `.config/kxkbrc` and `.config/plasma-localerc` |
| `home/users/mss/` | PC-Matthias and NB-Matthias | `.zshrc` |
| `home/hosts/pc/` | PC-Matthias only | `.config/pulse/default.pa` |
| `home/hosts/nb/` | NB-Matthias only | Laptop-specific KDE settings |

For example, from the repository root on a configured machine, copy your
reviewed shell settings with:

```sh
install -Dm644 ~/.zshrc home/users/mss/.zshrc
```

This repository is public. Review files for tokens, passwords and private
paths before committing. The shared files set KDE keyboard and regional defaults. The mss profile
enables the OpenSSH agent socket for that user.
New files are owned by the installed user and private to that user.
The usual live-ISO installer command also applies these profiles when the
chroot step is run manually.

### Settings included for PC-Matthias and NB-Matthias

Both personal profiles build and install `yay` from the AUR as the new desktop
user. If sudo asks during `makepkg -si`, enter the password you just set for
that user. This step requires access to the AUR and upstream build sources.

Both personal profiles install the configured Oh My Zsh plugins, Powerlevel10k
and the four MesloLGS NF font faces for Konsole. Shell dependencies are cloned
as the desktop user on normal tracking branches. The Plymouth theme assets and
the fonts come from pinned upstream revisions. Installing these profiles
requires GitHub access from the chroot.

Plasma restores the panel and tray, keyboard shortcuts, Dolphin preferences,
Konsole profile, Breeze Dark and KWin settings for each machine. A fresh login
creates its own Plasma activity. The PC also restores its window rules, four
virtual desktops, 46-pixel panel, power settings and the captured disabled
automatic screen lock. The notebook keeps its own panel and single desktop.

The repository-maintained files under `system/users/<user>/` and
`system/hosts/<host>/` are installed relative to `/etc` after pacman and
before rebuilding the initramfs. These include parallel make jobs, the two
gaming sysctls, and Plymouth. Both personal machines use the captured Baloo
and PulseAudio service overrides. The PC uses a virtual PulseAudio output
named `combined` as its default, combining locally available sound cards.
It also provisions libvirt/KVM, masks power-profiles-daemon and selects Tuned's
`virtual-host` profile. The notebook uses TLP.

**Optional monitor layout.** From the extracted installer directory on the
live ISO, run this before starting the installer. Supply the matching archive
from a backup drive. Use `nb` and the NB archive for the notebook.

```sh
./tools/import-display.sh pc /path/to/arch-config-PC-Matthias.example.tar.gz
```

This stages just the monitor layout locally for the host. It is ignored by
Git. Without it, KWin detects the monitors at first login. VM disks, storage
keys, custom mount tables, app credentials and user data require separate
backups. The package inventory is not replayed as an install manifest.

## Notes

- SSH root login is disabled (`PermitRootLogin no`). Password authentication
  is left enabled for initial file transfers; `PasswordAuthentication no` sits
  commented out in `/etc/ssh/sshd_config.d/10-hardening.conf`. After deploying
  your public key, uncomment it and restart sshd to go key-only.
- pacman runs interactively by design; answer its prompts.
- `01-post-chroot.sh` is not idempotent. If it fails mid-run, fix the issue
  and continue manually via `arch-chroot /mnt` (the staged files are kept at
  `/mnt/root/install` in that case).
- The personal PC and notebook use Plymouth with the Arch OS theme and the
  Plymouth initramfs hook. Other host profiles keep the base boot setup.
