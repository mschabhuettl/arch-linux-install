# arch-linux-install

Host-parameterized Arch Linux install scripts for my machines. One shared
implementation in `common/`, per-machine settings in `hosts/`.

**The installer can irreversibly secure-erase NVMe drives. It repartitions
the selected disks and replaces every UEFI firmware boot entry on the
machine.** On all host profiles, the `ERASE` confirmation covers old boot
entries for other disks, Windows, USB and network boot.
All included profiles also enroll fresh, machine-specific Secure Boot keys.
Prepare the firmware as described under [Secure Boot](#secure-boot) before starting.

## Layout

```
common/00-pre-chroot.sh            live ISO part: erase, partition, LUKS+LVM, pacstrap
common/01-post-chroot.sh           chroot part: system config, packages, services, user
common/preflight.sh                checks packages, AUR and Oh My Zsh before any disk is erased
common/lib.sh                      shared helpers (logging, run, host settings, cache server, UKI, DKMS, boot entries)
common/defaults.env                shared constants and package sets
common/secure-boot.sh              Secure Boot check, signing and key enrollment
common/nvme-erase.sh               hardware erase of an NVMe namespace (format and sanitize)
common/games-drive.sh              encrypted games disk of the desktop
common/setup-zsh.sh                Oh My Zsh, zsh plugins and Powerlevel10k for mss and nee
common/setup-home-cache.sh         sets up the Pacoloco cache selection
common/pacman-home-cache           NetworkManager dispatcher and NAS enrollment command
common/pacman-home-cache-monitor   route monitor of the desktop, with its .service unit
common/verify-nas-host-key         NAS host key check without an SSH login
hosts/pc.env                       PC-Matthias (desktop, NVIDIA, 10GbE)
hosts/nb.env                       NB-Matthias (laptop, AMD iGPU)
hosts/nb-nee.env                   NB-Nicola (laptop, Intel iGPU)
system/                            files installed under /etc, per user and per host
home/                              files copied into the new user's home, shared and per user
nas/                               identity container of the NAS (TrueNAS custom app)
tests/                             shell tests, also run by CI
tests/vm/                          installs a host in a QEMU guest (run by hand)
.github/workflows/checks.yml       CI: shellcheck and tests in an Arch Linux container
```

## What the scripts do

`00-pre-chroot.sh` (run from the Arch live ISO):

- Stop at once unless the machine runs the Arch live ISO. On an installed
  system the installer changes nothing, also when started as root.
- Before the first disk prompt: check that `arch-chroot` has the `-S` option,
  add the CacheServer entries, write the reflector mirrorlist and update
  `archlinux-keyring` on the live system, so that an ISO of last month knows
  the current packager keys. A failure here leaves the disks untouched.
- Run the preflight before the first disk prompt. `common/preflight.sh`
  checks what the installation needs from outside this repository: pacman
  must resolve every package of `pacstrap` and of the chroot transaction and
find no conflict between them (it runs the transaction into an empty
directory with a download command that fails, so nothing is installed) and
must not have to ask which of several providers of a dependency to take, the
  AUR must have yay and every package in `AUR_PKGS`, and Oh My Zsh must still
  serve its installer, the `plugins=(git)` line of its template and every
  plugin of the list. It reports all problems at once and changes nothing. It
  downloads the package databases into a temporary directory and leaves those
  of the system alone, so it also runs on an installed system, for example
  before a reinstall: `sudo bash common/preflight.sh pc`.
- Apply the console keymap before passwords. Select the disks by role, check
  their size and usage, and confirm the complete plan with model and serial.
  The system disk must exceed root plus swap plus `HOME_MIN_SIZE` (16G by
  default) plus 1344 MiB for the ESP, LVM reserve and metadata; the games
  disk must have at least 1 GiB.
  Press Enter at each drive prompt to run the full four-step erase on that drive:
  Format NVM with cryptographic erase (`SES=2`), Sanitize Crypto Erase,
  Sanitize Block Erase, then Format NVM with cryptographic erase (`SES=2`).
  Both formats preserve the selected namespace's LBA format, metadata placement
  and protection settings. Each Sanitize must report successful completion of
  the requested action before the next step starts. Type `n` to skip all four
  steps for that drive. Its partitions and filesystems will still be recreated.
  The installer checks support for the entire sequence on every selected erase
  target before the final `ERASE` confirmation, then disables all live swap
  and checks that none remains active before touching a disk. Each target
  must be the only allocated namespace on a local PCIe subsystem with one
  visible controller.
- GPT partitioning of the target namespace device: 1M BIOS boot (ef02),
  1G EFI system partition, remainder LUKS2 (8309).
- LUKS2 with `--allow-discards` and the two no-workqueue performance flags
  persisted in the header, LVM on top (swap, root, home; 256M left
  unallocated for e2scrub snapshots), ext4 with labels, FAT32 ESP. Enter the
  system passphrase once to set it and a second time to unlock the new volume.
- `pacstrap` and an fstab with `noatime`.
- A LUKS header backup of the system disk in
  `/root/luks-backups/cryptlvm-<UUID>.img`, readable by root only. If the
  header gets damaged, the data is lost without such a backup. The copy on
  the disk itself does not help then, so copy it to encrypted storage, such as
  a USB stick or the NAS, after the installation. A header backup unlocks the disk
  with the passphrase it was made with. After changing that passphrase, create
  a new one with `sudo cryptsetup luksHeaderBackup` and delete the old copies.
- Stages `01-post-chroot.sh` plus its env files into `/mnt/root/install` and
  offers to run it inside `arch-chroot -S` automatically.

`01-post-chroot.sh` (runs inside the chroot):

- Timezone, locales, keymap, hostname, hosts file, root password.
- systemd-boot with hibernation support (`resume=`) and two unified kernel
  images (UKIs) on the ESP: `EFI/Linux/arch-linux.efi` for the `linux`
  kernel and `EFI/Linux/arch-linux-lts.efi` for `linux-lts` as a fallback.
  mkinitcpio builds each from its kernel, the initramfs with CPU microcode
  (`microcode` hook) and the kernel command line in `/etc/kernel/cmdline`,
  which the host config determines. systemd-boot finds both UKIs without
  entry files, shows its menu for one second (`timeout 1`) and then starts
  `arch-linux.efi`. Press the Down key in that second and Enter to start
  the LTS kernel when a new `linux` release does not boot. The installer writes its
  own `/etc/mkinitcpio.d/linux.preset` and `linux-lts.preset`, which kernel
  updates keep, and removes the separate initramfs that pacstrap created.
  Like Arch's default presets, they build no fallback image. To add one to
  `linux.preset`, put `'fallback'` into `PRESETS` and set
  `fallback_uki="/boot/EFI/Linux/arch-linux-fallback.efi"` and
  `fallback_options="-S autodetect"`. After the rest of the chroot setup
  succeeds, the installer checks the normal and fallback EFI loaders, the
  loader configuration and both UKIs on the selected ESP.
  It registers systemd-boot first and verifies that an active entry points
  to the loader on this ESP. After Secure Boot setup, if enabled, succeeds,
  it requires the recorded loader IDs to still be active on this ESP,
  sets BootOrder to exactly those IDs, clears BootNext if present and checks
  that it is gone, then reads back BootOrder. Only when it matches does the
  installer remove all other firmware `Boot####` options (including inactive
  and unordered entries). The final check requires exactly the recorded
  loaders, the same BootOrder and no BootNext.
  Versions of bootctl that also register a Fallback Linux
  Boot Manager can place that entry second on the same ESP. This firmware
  option points to `EFI/systemd/systemd-boot-fallbackx64.efi`. The LTS UKI
  and a fallback UKI, if you add one, are separate choices inside
  systemd-boot. Firmware can recreate device options at the next power-on.
  Entries of the firmware itself, such as its setup or its boot menu, are
  removed as well. Before the installation, find out which key opens the
  firmware setup at power-on on this machine, because no boot entry leads
  there afterwards. From the installed system,
  `systemctl reboot --firmware-setup` opens it too.
  If boot entry registration fails, the installer stops before shutdown
  before old-entry removal or Secure Boot setup. Registration may already
  have changed firmware variables. Inspect `efibootmgr -v`, then release
  the target and start again from the beginning as for earlier failures
  under [Usage](#usage).
  If removal fails, inspect `efibootmgr -v` and the recorded IDs in
  `/mnt/root/install/loader-ids`. Before deleting anything, confirm that
  every recorded loader is active on this ESP, set BootOrder to those IDs
  with `efibootmgr -o XXXX` (or `XXXX,YYYY` with the fallback second), clear
  BootNext with `efibootmgr -N` if present, and verify both selections.
  Then remove leftover entries with `efibootmgr -b XXXX -B`, keeping every
  recorded loader. A failure before these checks leaves old entries in
  place; a later failure can leave some already deleted. Verify the final
  entries and boot selections again.
- One interactive `pacman -Syyu --needed` transaction that force-refreshes the
  package databases, fully upgrades the new system and installs KDE Plasma,
  applications, and the GPU / power / timesync packages selected by the host
  env.
- mkinitcpio configured through `/etc/mkinitcpio.conf.d/90-install.conf`
  (systemd hooks, sd-encrypt, `kms` on amdgpu and intel, NVIDIA modules on nvidia).
  The `keyboard` hook stands before `autodetect`, so each image holds the
  drivers of all keyboards and the passphrase prompt also works with a
  keyboard that was not connected during installation.
  The installer builds bootable UKIs before the AUR stage. With
  `PLYMOUTH=1`, as in all included profiles, it then selects the `arch-os` Plymouth theme at scale 1, rebuilds
  the UKIs and checks that the theme is inside each.
- IPv6 disabled in the kernel (`ipv6.disable=1`) on every host. Network
  profiles created later, such as Wi-Fi networks, keep NetworkManager's
  default IPv6 method, which has no effect without IPv6 in the kernel.
  NetworkManager has no global default for the method.
- Services: sshd, NetworkManager, plasmalogin (SDDM successor), firewalld,
  cups, avahi with mdns_minimal, bluetooth, fstrim.timer, paccache.timer
  (removes all but the three newest versions of each package from the
  pacman cache once a week), systemd-boot-update.service (after a systemd
  update, the next boot copies the new boot loader to the ESP, with Secure
  Boot the signed copy), reflector.timer overridden via a systemd drop-in
  to run daily and catch up missed runs, with the countries of
  `REFLECTOR_COUNTRIES`, plus the per-host
  timesync and power daemon. NVIDIA suspend/resume uses
  the defaults supplied by the current driver packages.
- Firewall: the public zone of firewalld stays as shipped on the notebooks;
  pc replaces it with its own zone file allowing only SSH. `.local` names
  and printer discovery need the mdns service allowed in the zone of a
  trusted network, and the installer does not do this for nb and nb-nee. pc allows it
  on its LAN connection, see [PC network and virtual machines](#pc-network-and-virtual-machines).
- sudo via a validated `/etc/sudoers.d/` drop-in, user creation with zsh,
  XDG user directories, pam_env XDG base dirs, KDE keyboard and locale
  defaults. SSH server access follows the packaged OpenSSH configuration.

## Usage

Boot the Arch live ISO in UEFI mode. On the ISO (curl, tar and jq are already included, nothing to
install first):

```
curl -L https://github.com/mschabhuettl/arch-linux-install/archive/main.tar.gz | tar xz --strip-components=1 && ./common/00-pre-chroot.sh pc
```

Use `nb` or `nb-nee` instead of `pc` for the laptops. This runs whatever is currently on
main.

If the installation stops after the `ERASE` confirmation, by an error or by
Ctrl-C, it does not resume. For a failure during Secure Boot setup or
removal of old entries, keep the target mounted and follow the recovery
text under What the scripts do or Secure Boot below.
For earlier failures, start again from the beginning. The stopped
run has left the target mounted and unlocked, and a new run refuses a disk
that is in use. Release it first. The installer prints these commands when
it stops (`cryptgames` only on `pc`); a command for something that is not
open fails harmlessly:

```
swapoff /dev/vg/swap
umount -R /mnt
cryptsetup close cryptgames
vgchange -an vg
cryptsetup close cryptlvm
```

At the chroot prompt, press Enter to run `01-post-chroot.sh`. After a
successful installation, press Enter at the final prompt to unmount
`/mnt` recursively and power off the machine. Enter `n` to keep the
target mounted for inspection. If the unmount fails, the installer lists what
is still mounted and which processes hold it, and stops.
It returns to the live ISO. If only unmounting or power-off failed, the
installation is complete. Finish by hand: `umount -R /mnt` if `/mnt` is still mounted, then
`poweroff`.

### Secure Boot

For a fresh install of any included profile, select **Reset to Setup Mode**
in the firmware's Secure Boot menu where offered: it removes the Platform
Key and keeps the revocation list (dbx). Otherwise use **Clear All Secure
Boot Keys**, which can also empty dbx. Confirm, save and boot the Arch USB
in UEFI mode. On the ThinkPad this menu is under **Security → Secure Boot**.
Before disk selection the installer checks that SetupMode is 1 and
SecureBoot is 0. The fresh installation uses newly generated keys for that
machine and requires no backup of the previous keys.

With `SECURE_BOOT=1`, the installer installs fwupd in the live system and
fetches the LVFS metadata before the disks are erased. After the keys are
enrolled, it installs the current UEFI dbx with `fwupdtool` and checks that
the list is not empty. This needs the network at the end. If it fails, the
installation stops there. The system is complete and boots; fill the list
later on the running system with `fwupdmgr refresh` and `fwupdmgr update`.
Inspect the list with `sudo efi-readvar -v dbx`.

After the final boot loader install, the target system creates its own keys on
the encrypted root volume. It signs both UKIs, both installed loader copies,
the optional systemd-boot update fallback when present, and a signed source for
future `bootctl` updates. It registers those files with sbctl for package
updates, and the mkinitcpio hook of sbctl signs every rebuilt UKI. The
signature thus covers the initramfs and the kernel command line too. No bare
kernel lies on the ESP: the mkinitcpio presets keep pacman's copy of each
kernel in `/usr/lib/kernel-copy` on the encrypted root volume. If writing a
UKI fails, for example on a full ESP, the hook of sbctl signs that copy
instead, and a signed bare kernel on the ESP would start with any initramfs
and command line.
After verifying each signed image with the new db certificate, the installer
enrolls its keys with `sbctl enroll-keys -m` (includes Microsoft
certificates) and checks PK, KEK and db against the certificates in firmware.

Press Enter at the usual power-off prompt. At the next power-on, remove the USB,
enable Secure Boot in firmware and boot Arch from the internal drive. Check
`sudo sbctl status` for **Secure Boot enabled** and **Setup Mode disabled**.
The installer fills dbx after `sbctl enroll-keys -m`, which writes PK, KEK
and db only. For future reinstalls you can keep an encrypted copy of the
newly generated `/var/lib/sbctl/` off the machine.

Every host installs fwupd for firmware updates from LVFS, for example for the
UEFI firmware, SSDs and the dbx. Check with `fwupdmgr refresh` and
`fwupdmgr get-updates`, install with `fwupdmgr update`. A UEFI capsule update
needs fwupd's loader `fwupdx64.efi` at the next boot. With Secure Boot
enabled, fwupd only starts its signed copy `fwupdx64.efi.signed`. With
`SECURE_BOOT=1`, the installer creates that copy with the new db key and registers it
with sbctl, which signs it again after fwupd-efi updates. Because these
systems boot without shim, it also sets `DisableShimForSecureBoot=true` in the
`[uefi_capsule]` section of `/etc/fwupd/fwupd.conf`.

If enrollment or readback fails, leave the USB in place and the target mounted.
The new loader is already registered and the old boot entries are still
present. The machine can start the new system with Secure Boot off.
From the live ISO, open `arch-chroot -S /mnt` and inspect `sbctl status`,
`sbctl list-enrolled-keys` and `sbctl list-files` before retrying. Keep the keys
already generated in the target. An enrollment error can occur after some
firmware variables have already been written.

### Desktop games drive

The `pc` install recreates a separate NVMe games disk. Confirm both disk
roles before partitioning, even when you skip optional hardware sanitize.

The games disk gets one GPT partition, a fresh LUKS2 container and ext4
(label `games`, 0% reserved blocks). The installer creates a random keyfile
at `/etc/luks-keys/cryptgames.key` on the encrypted system volume. This is the
only key for `cryptgames` and unlocks it automatically at boot. To retain
access to the games disk after losing the system disk, keep an external
encrypted backup of the keyfile. Its LUKS header backup is in `/root/luks-backups/`,
next to the one of the system disk.
The installer writes the new UUIDs to crypttab and fstab, grants the
`games` group inherited write access under `/data/games` and creates an empty
`/data/games/SteamLibrary`. After login, install Steam and select that folder
in its Storage settings.
No previous games key is needed to initialize the disk.

The games disk is optional at boot. Its crypttab and fstab lines carry
`nofail` and a device timeout (10 seconds for the encrypted partition, 30
for the filesystem inside), so the system starts without `/data/games` when
the disk is missing or broken, and the login does not wait for it. The empty
mount point below is immutable (`chattr +i`): nothing can be written there
by mistake while the disk is missing, not even by root.

### After the first boot

What is left to do by hand, in this order. The sections named in brackets
have the details.

On every host:

1. Check `systemctl --failed`. It should list no units.
2. Copy the LUKS header backups from `/root/luks-backups/` to encrypted
   storage off the machine. Only root can read them. They help only from
   outside this disk.
3. Look for firmware updates with `fwupdmgr refresh` and
   `fwupdmgr get-updates` (Secure Boot).
4. sshd runs with the packaged configuration, which accepts password logins.
   Set up key authentication if you want to turn them off.

5. At home, enable the NAS check once the identity container runs:
   `sudo /usr/local/sbin/pacman-home-cache --trust-nas`. Until then, pacman
   uses the static cache list (Pacoloco at home).

With `SECURE_BOOT=1`, as in all included profiles:

6. Before this boot, enable Secure Boot in the firmware. Then
   `sudo sbctl status` should report **Secure Boot enabled** and **Setup Mode
   disabled**, `sudo sbctl verify` should list every file as signed, and `sudo bootctl list` should show
   `arch-linux.efi` as the default next to `arch-linux-lts.efi`. The installer
   fills dbx before power-off (Secure Boot).
   Set a password for the firmware setup as well. Secure Boot protects
   only as long as nobody at the machine can switch it off there.
7. For your Powerlevel10k prompt, restore your own `~/.zshrc` and
   `~/.p10k.zsh` (Personal configuration). Without them, zsh starts with the
   `robbyrussell` theme and the plugin list of the installer.
8. Select the printer connection in CUPS. If you skipped the Git identity
   during installation, set it with `git config --global user.name` and
   `user.email`.

On `pc` only:

9. Copy `/etc/luks-keys/cryptgames.key` to encrypted storage off the machine
   if the games disk should survive the loss of the system disk (Desktop
   games drive). Install Steam and select `/data/games/SteamLibrary`.
10. Check the network and the VM setup with
    `nmcli connection show --active`, `ip -4 route get 192.168.160.103`,
    `virsh net-list --all` and `virsh pool-list --all --details` (PC network
    and virtual machines).
11. Start a VirtualBox VM once. VirtualBox and KVM share the CPU's
    virtualization extension. If the VM fails with `VERR_SVM_IN_USE`, the
    kernel parameter `kvm.enable_virt_at_load` decides whether KVM claims
    the extension as soon as its module loads. Which value VirtualBox needs
    has changed between its versions. Set it in `/etc/kernel/cmdline`,
    rebuild the UKIs with `sudo mkinitcpio -P` and keep it in
    `CMDLINE_EXTRA` of `hosts/pc.env` for the next installation.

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
| `SECURE_BOOT`   | `1`: require Setup Mode, sign the boot files and enroll own keys |
| `PLYMOUTH`      | `1`: boot splash with the `arch-os` theme, which must be in `AUR_PKGS` |
| `HOME_CACHE`    | `lan`: cache selection by network; `transfer`: the same, with the transfer VLAN first; `static`: fixed cache entry |
| `EXTRA_GROUPS`  | Groups of the user beyond the common ones            |
| `GAMING`        | Enable multilib, the shared gaming tools and the GameMode group |
| `EXTRA_PKGS`    | Host-only packages, same transaction as the rest     |
| `AUR_PKGS`      | AUR packages, built with yay if there are any                 |
| `CMDLINE_EXTRA` | Appended to the kernel command line                  |

Before the first disk prompt, the installer checks every value of the host
env and of `common/defaults.env`, also those that only `01-post-chroot.sh`
reads: required values must be set and well-formed, switches must have one
of their listed values, and package and module lists must be arrays. It
reports all problems at once and changes nothing. The preflight runs the
same check.

Shared constants (user name, VG name, timezone, cache server, package sets)
live in `common/defaults.env`. Hosts can override `USERNAME` and `USER_UID`.
`pc` and `nb` create `mss` with the fixed UID 1000 and `nb-nee` creates `nee`
with the fixed UID 1001, so that both match the owners of the files on the
NAS. The primary group is `users` of the Arch base system, whose
GID the installer does not set. When restoring files with numeric ownership,
compare their owner and group with the new account's (`id`).

All included profiles share the development, serial, network and
archive tools in `MATTHIAS_PKGS`, including btrfs-progs and Prism Launcher.
`nb-nee` takes the package selection of `nb`, with the Vulkan drivers of its
Intel GPU and with sof-firmware for its sound.
All install the KDE network applications individually to omit KDE Connect.
All install iperf3, bind, openbsd-netcat, ioping, gptfdisk, Discord, pdftk,
fastfetch and dialog. They bootstrap yay as the new user and install the
Brother MFC-J5910DW CUPS driver, the Arch OS Plymouth theme, Meslo Nerd Font
for Powerlevel10k, Powerlevel10k itself (`zsh-theme-powerlevel10k-git`),
Arduino IDE, cc65-git, code-features, code-marketplace,
the prebuilt OrcaSlicer AppImage (`orca-slicer-bin`), Ventoy and the Microsoft
Windows 11 fonts (`ttf-ms-win11-auto`). If yay or
an AUR package fails to build, the installation stops.
All profiles pair cc65-git with the VICE emulator
from the official repositories. The desktop also installs virtio-win for Windows guests.
Select the printer connection in CUPS after login. On all profiles,
yay cleans all selected build directories, shows no PKGBUILD diffs
(`answerdiff` is `None` in its `config.json`, so updates of AUR packages are
built without their changes being shown) and keeps build
dependencies. These settings apply during installation and on later
yay runs. For pacman, including calls from makepkg and yay, sudo waits for
password input without a time limit. The desktop adds CUDA, OpenCL, OpenRCT2 and VirtualBox
with DKMS modules alongside libvirt and virt-manager. It installs the headers
of both kernels, so DKMS builds the NVIDIA and VirtualBox modules for each.
It also installs guestfs-tools and hashcat. All profiles install Gamescope,
MangoHud, GameMode and `ntsync-autoload`. The latter loads the kernel's
`ntsync` module at boot for compatible Wine and Proton versions. The desktop
requests the NVIDIA 32-bit driver, `nb` the Mesa/Radeon drivers and `nb-nee`
the Mesa/Intel drivers explicitly.

`ttf-ms-win11-auto` takes the fonts from a Windows 11 Enterprise evaluation
ISO that the build downloads from Microsoft (5 GiB). It needs about 10 GiB
free under `/home` during the build and leaves under 200 MiB there.
Its PKGBUILD notes that using Microsoft fonts outside a running Windows
system is prohibited by the EULA and asks to consult the Microsoft licence;
the licence text is installed as
`/usr/share/licenses/ttf-ms-win11-auto/license.rtf`.
The build depends on that download link: if Microsoft removes or changes the
file, the build fails and, like every error, stops the installation. In that
case, remove `ttf-ms-win11-auto` from `MATTHIAS_AUR_PKGS` in
`common/defaults.env` and start again. Its build dependencies (udisks2, 7zip,
httpdirfs, fuse3 and udftools, plus meson, doxygen, graphviz and help2man for
httpdirfs) stay installed like other build dependencies.

On an installed machine, a build started from a desktop session tries to
mount the ISO over HTTP through udisks instead, and that way does not work
everywhere. To make it download the ISO, hide the system bus from the build:

```sh
DBUS_SYSTEM_BUS_ADDRESS=unix:path=/nonexistent yay -S ttf-ms-win11-auto
```

udisksctl then fails at once and the build takes the download path, the same
one the installer takes.

## Personal configuration

The shared KDE defaults are the Austrian keyboard layout in `kxkbrc` and
the regional formats in `plasma-localerc`. Configure the desktop in Plasma
after first login.

The NVIDIA PC sets `__GLX_VENDOR_LIBRARY_NAME=nvidia` in `/etc/environment`
for GLX clients. Firefox (since version 121) and Thunderbird (since 128) use
Wayland by default in a Wayland session, so no profile sets
`MOZ_ENABLE_WAYLAND`.

`mss` and `nee` get the same setup and the same files: `home/users/nee` and
`system/users/nee` are links to the directories of `mss`. Nothing in them
names a person.

For both users, new Git repositories start on `main`. During installation, enter
your commit author name and email to save them in your personal Git config,
or press Enter to configure the identity later.

Their profile enables the packaged SSH agent socket and sets
`SSH_AUTH_SOCK` in `.zprofile` when that socket is available. It runs the
official Oh My Zsh installer as the desktop user with `--unattended --keep-zshrc`.
A fresh account gets the upstream `~/.zshrc` with the `robbyrussell` theme.
Existing checkouts get the same template if their `~/.zshrc` is missing. In
it, the setup replaces `plugins=(git)` with the plugin list in
`common/setup-zsh.sh`, for example archlinux, git, history, nmap, sudo, tmux
and z. A `~/.zshrc` of your own, or a link to one, stays as it is.
zsh-syntax-highlighting comes last, followed only by history-substring-search,
whose README asks for that order. Oh My Zsh ships history-substring-search,
which binds the Up and Down keys, so it needs no package. The
command-not-found plugin looks up missing commands with `pkgfile`, whose
database the installer downloads once. `pkgfile-update.timer` refreshes it
daily.
copypath and copyfile use `wl-copy` from `wl-clipboard`. zsh-autosuggestions and zsh-syntax-highlighting come
from the Arch repositories on every host, an installation that both projects
document and that pacman updates. For each, the setup writes a one-line
plugin under `~/.oh-my-zsh/custom/plugins`, so `plugins=(...)` loads the
packaged version by its usual name. Powerlevel10k has no package in the Arch
repositories. It comes from the AUR package `zsh-theme-powerlevel10k-git`,
which its README names as official and its author maintains. The link
`~/.oh-my-zsh/custom/themes/powerlevel10k` points to the package, so
`ZSH_THEME="powerlevel10k/powerlevel10k"` loads it. Update it with
`yay -S zsh-theme-powerlevel10k-git`, as its README describes. Oh My Zsh has
no package in the Arch repositories either, and its project documents only
the installer and a manual clone. It therefore stays in `~/.oh-my-zsh` and
updates with `omz update`. If the zsh setup fails, for example without
network, the installation stops.
Konsole opens `Profile 1` by default with `/bin/zsh` and the installed
MesloLGS NF font at 16 pt.
To use your existing Powerlevel10k prompt, restore your own `~/.zshrc`
and `~/.p10k.zsh` after installation. The former selects the theme and
plugins and sources the latter for the prompt layout.

Files under `system/users/<user>/` and `system/hosts/<host>/` are installed
relative to `/etc`. All profiles configure parallel make jobs and
the split-lock sysctl and set `vm.max_map_count = 2147483642` for gaming.
All profiles grant serial port access via
`uucp` for Arduino and pySerial. The desktop selects Tuned's `virtual-host` profile. The notebooks use TLP.

For `mss` and `nee`, a PulseAudio user-service drop-in limits GStreamer
discovery to the selected audio plugins and gives PulseAudio its own plugin cache.
The desktop autostart entry of PulseAudio (`app-pulseaudio@autostart.service`,
which runs `start-pulseaudio-x11`) is masked for the same users: with it, some
logins waited 30 seconds at the splash screen. PulseAudio itself does not
need it to start.

### Pacoloco at home

During installation, all profiles use the shared LAN cache. The
installer asks the cache once before `pacstrap` and once in the chroot. If
it does not answer within three seconds, the installation stops with a
message. Otherwise pacman would wait for a connection timeout on every
package. The first question comes before any disk is touched. After a stop
at the second one, start the installation again from the beginning.
After setup, pacman tries the servers below in order until you explicitly
enable verification, including while a VPN is connected or the notebook is away.

| Machine and phase | First cache | Second cache | Fallback |
| --- | --- | --- | --- |
| All machines during installation (ISO and chroot) | `192.168.112.103:9129` | none | HTTPS mirrors |
| Installed PC | `192.168.160.103:9129` | `192.168.112.103:9129` | HTTPS mirrors |
| Installed notebooks | `192.168.112.103:9129` | none | HTTPS mirrors |

This applies to packages from `core`, `extra` and enabled `multilib`, including
repository dependencies installed by yay. Repository databases come from the
mirrors. AUR build sources use the URLs from each package's PKGBUILD.

Both `pacstrap` and the chroot use the live ISO's network. The installer
copies the PC's VLAN 160 profile into the target after the main pacman
transaction. NetworkManager activates it at boot. After boot, use
`ip -4 route get 192.168.160.103` to check the route.

The NAS proves its identity with a dedicated OpenSSH server in a container,
because the OpenSSH of TrueNAS has no post-quantum host keys yet. The
container runs Arch Linux with the current OpenSSH, offers only hybrid
post-quantum host keys on port 2222 and accepts no logins. The regular SSH
service of TrueNAS stays as it is. On the NAS console, first check
`zfs get -H -o value acltype gallifrey/apps`. If it prints `nfsv4`, create
`gallifrey/apps/nas-identity` as a dataset of its own with the Generic
preset, because inherited NFSv4 ACLs can make the host keys look too open
for sshd. Then create the directory, if it does not exist yet, and download
`nas/identity-sshd` into it:

```sh
install -d -m 700 /mnt/gallifrey/apps/nas-identity
curl -fsSLo /mnt/gallifrey/apps/nas-identity/identity-sshd \
  https://raw.githubusercontent.com/mschabhuettl/arch-linux-install/main/nas/identity-sshd
```

Install `nas/compose.yaml` under Apps > Discover Apps > Custom App > Install
via YAML. On its first start, the container installs OpenSSH, creates the
host keys in that directory and writes their fingerprints to its log. To pick up a newer
OpenSSH, such as a release with `ssh-mldsa87-p384`, update or redeploy the
app. A new key type gets its key on that start. If port 2222 is already taken
on the NAS, change the published port in `nas/compose.yaml` and `nas_port` in
`common/pacman-home-cache`.

To enable verification on a particular machine, wait until it is installed
and connected to the home LAN or Wi-Fi. On the trusted NAS console, print the
fingerprint of the strongest host key of the container. The OpenSSH of
TrueNAS cannot read these keys, so the command uses openssl:

```sh
for key in mldsa87_p384 mldsa44_ed25519; do
  f=/mnt/gallifrey/apps/nas-identity/keys/ssh_host_${key}_key.pub
  [ -e "$f" ] && { echo "SHA256:$(cut -d' ' -f2 "$f" | base64 -d |
    openssl dgst -sha256 -binary | base64 | tr -d =)"; break; }
done
```

On the PC or notebook, run this command and enter that fingerprint at the
local prompt:

```sh
sudo /usr/local/sbin/pacman-home-cache --trust-nas
```

The first successful check switches that machine to verified cache selection
across reboots. Cancelling the first enrollment or entering the wrong
fingerprint keeps the static configuration. Once enrolled, pacman uses public
mirrors when no cache qualifies. The NAS proves its identity without an SSH login.
Pacoloco serves packages over HTTP in both modes. Repeat enrollment at home
if the host key of the container changes.

The check asks for the strongest hybrid post-quantum host key first:
`ssh-mldsa87-p384` (ML-DSA-87 with ECDSA P-384, enabled in OpenSSH's
development branch), then `ssh-mldsa44-ed25519` (ML-DSA-44 with Ed25519,
OpenSSH 10.6 and later). Both parts of a hybrid signature must verify. A
server without such a key proves its Ed25519 key instead. The enrolled
fingerprint decides which key the NAS must prove. Whenever the container
gains a stronger host key, the previous enrollment no longer matches, and
pacman uses the mirrors until you enroll again with the new fingerprint. With
python-paramiko 5.1 or later, the check also requires the post-quantum key
exchange `mlkem768x25519-sha256`, which OpenSSH 9.9 and later offer, and it
always uses AES-256-GCM.

On the PC, the preferred cache uses the directly connected `transfer` VLAN
160 on `bridge0`. The second cache uses the LAN route over `bridge0`. The PC
can verify the NAS at `192.168.160.103:2222` directly. If the container is
unreachable there, a successful check of `192.168.112.2:2222` over the same
parent bridge can confirm the home network. A different host key on the
transfer address excludes that cache. The PC checks each package route separately when the
kernel reports route or policy-rule changes, including changes made outside
NetworkManager. A VPN can take over one path while the other continues to
serve packages. If neither qualifies, new transactions use the mirrors.

The notebooks enable only the
`192.168.112.103:9129` cache when that address and the NAS at
`192.168.112.2:2222` use the same active Ethernet or WPA Wi-Fi connection.
Pacman reads its configuration at startup, so finish a running transaction
before switching networks.

To apply the change to an existing installation, run these commands from this
checkout at home. Use `lan` in place of `transfer` on the notebooks.

```sh
sudo bash common/setup-home-cache.sh transfer &&
  sudo pacman -Syu --needed python-paramiko
```

Check the selected cache URLs in priority order with
`pacman-conf --repo core CacheServer`. Empty output means regular mirrors,
including while a network change is being checked. To repeat a check on an
enrolled machine, run `sudo /usr/local/sbin/pacman-home-cache`.

### PC network and virtual machines

On PC-Matthias, NetworkManager starts the DHCP bridge `bridge0` on
`enp5s0` and VLAN 160 (`transfer`, `192.168.160.100/24`, no default route).
Before disk setup, the installer reads the permanent MAC of `enp5s0`.
It assigns that MAC to `bridge0` and uses it for the DHCPv4 client ID, so
the router can reuse the physical port's DHCP reservation after a reinstall.
The installer generates a fresh UUID for each NetworkManager profile and
saves it in the installed keyfile. On first load, libvirt generates and
saves the two network UUIDs and the NAT bridge MAC.
The direct DHCP profile for `enp5s0` is available for manual activation.
The other two Ethernet ports use DHCP when connected. Libvirt autostarts
`default` (NAT on `virbr0`, `192.168.122.0/24`) and `nwbridge` (guests on
`bridge0`). Firewalld puts `bridge0`, which carries the LAN address, into
the home zone with only the SSH and mDNS services enabled (mDNS is UDP port
5353). Everything else, the transfer VLAN included, is in the public zone
with only the SSH service enabled. The NAT bridge
uses the libvirt zone. IPv6 is off: every host boots with `ipv6.disable=1`,
and all PC profiles set the IPv6 method `disabled`. After boot, check the active links with
`nmcli connection show --active`, the VM networks with
`virsh -c qemu:///system net-list --all` and zone membership with
`sudo firewall-cmd --get-active-zones`.

On the desktop, `virsh uri` defaults to `qemu:///system`. The directory
pools `default` (`/var/lib/libvirt/images`), `ISOs` (`~/VMs/isos`) and
`VMs` (`~/VMs/disks`) autostart with locally generated UUIDs. The QEMU
account can traverse the home directory and has inherited read/write access
in the VM tree. Check the result after boot with `virsh pool-list --all --details`.

## Tests

The scripts in `tests/` check the host settings and their validation, the live ISO check, the preflight, the boot,
Secure Boot, firmware entry, DKMS, package cache and NAS identity helpers
without touching the machine. The cache selection test replaces ip, nmcli and
the NAS check with stubs. The preflight test replaces pacman with a stub and
the AUR and Oh My Zsh with a local web server. The DKMS test runs the real
dkms on a module tree in a temporary directory. Run them with
`(set -e; for test in tests/*.sh; do bash "$test"; done)`, which stops at
the first test that fails and returns its status. They need openssh, jq,
openssl, diffutils, python-paramiko, zsh and curl. Tests for key types that the
local OpenSSH cannot create are skipped; the test fails if no key type could
be tested. The DKMS test is skipped without dkms.

GitHub Actions runs shellcheck and these tests in an Arch Linux container on
every push to main and every pull request. A second job runs the preflight
for all three hosts against the real Arch repositories, the AUR and Oh My
Zsh, and makes sure that it rejects a host with packages that do not exist.
Both jobs also run every Monday, so a package that left the repositories
or the AUR, or a change in Oh My Zsh, shows up as a failed run before the
next installation. GitHub disables the schedule of a public repository after
60 days without activity. The weekly run therefore enables its own workflow
again.

### Installation in a virtual machine

`tests/vm/install.sh` runs the whole installer in a QEMU guest and starts the
installed system from its disk:

```
mkdir ~/vm-install
bash tests/vm/install.sh nb ~/archlinux-x86_64.iso ~/vm-install
```

The arguments are the host, the Arch ISO and a directory for the guest's
files. The script only writes into that directory. The guest's disks are
image files that the script creates there, and it stops if anything that
QEMU would open is not a regular file: it never passes a disk of the machine
it runs on to the guest. An earlier run for the same host in the same
directory is replaced.

The guest starts the ISO with UEFI firmware in Secure Boot setup mode and
gets the committed state of the repository. `tests/vm/answers.exp` types the
answers: the first NVMe disk (and the second as games disk for `pc`), no
hardware erase because QEMU's NVMe device cannot do it, `ERASE`, one password
for everything and Enter at every question of pacman and yay. After the
installation the guest starts from the image. The script types the
passphrase and checks over SSH that the system reaches the state `running`,
that root is on LUKS, the user has the profile's UID, the resume device names
the swap volume, swap is active, the X11 keyboard layout is `at`, the firewall
runs with the expected zones and no bare kernel lies on the ESP. For `pc`,
it also checks the games mount and the LAN bridge's home zone. With
`SECURE_BOOT=1`, it checks that Secure Boot is enabled, `sbctl verify`
finds every file signed and a dbx variable exists with more than four bytes.
It prints the used and free space of `/home` and `sbctl status`,
then starts a second time with the LTS kernel and checks Secure Boot again
when enabled. It prints one line per check and returns 1 if one fails. The
installer's output is in `<host>-install.log` in the directory.

It needs KVM, QEMU, OVMF with Secure Boot support and empty variables (the
setup mode), expect, sshpass, python, dosfstools, mtools and git: on Arch
Linux the packages `qemu-base edk2-ovmf expect sshpass python dosfstools
mtools git openssh`. Other distributions keep the firmware elsewhere; set
`OVMF_CODE` and `OVMF_VARS`. A run downloads all packages, needs about 25 GB
in the directory for `nb` and takes half an hour or more. `DISK_SIZE`, `GAMES_SIZE`,
`ROOT_SIZE`, `SWAP_SIZE`, `CPUS`, `MEM`, `SSH_PORT` and `PASSWORD` change the
guest, see the head of the script. The system disk defaults to 60G, with a
30G root and 2G swap. `PASSWORD` may contain digits and lowercase letters
except `y` and `z`, because the guest uses a German console layout. The guest
reaches the network of the machine it runs on and needs the package cache
like a real installation, so it only completes at home. CI does not run this.

## Notes

- pacman runs interactively by design; answer its prompts.
- Every error stops the installation. The preflight finds what can be
  known in advance before any disk is erased. pacman only prints errors of
  its hooks and continues, so the installer checks their results itself: the
  UKIs must exist and contain their modules, and DKMS must have installed
  every module with sources in `/usr/src` for each kernel with headers.
- `01-post-chroot.sh` is not idempotent. Only failures during Secure Boot
  setup or removal of old entries have special recovery instructions above;
  keep the target mounted for those. For other failures, release the target
  as described under [Usage](#usage) and start again from the beginning.
