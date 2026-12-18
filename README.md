# omarchy

Personal playbook for [Omarchy](https://omarchy.org/).

Omarchy non-specifics systems use [`post-install-omarchy-generic.sh`](post-install-omarchy-generic.sh). That script is the hardware-agnostic baseline. See [Which script](#which-script).

## Laptops
- Dell XPS 17 9720 (GPU hybrid laptop)
- Dell Latitude 5540 (GPU hybrid laptop)

## Notes

### Pre-install: BIOS settings

Do these in the Dell firmware setup before the Omarchy ISO boots. Press F2 at the logo. The key and the menu names vary by model. This is a checklist so later firmware choices can be added here.

- [ ] **Touchscreen: off.** `post-install.sh` does this automatically on a Dell machine that exposes `dell-wmi-sysman`. The step skips with a log when `/sys/class/firmware-attributes/dell-wmi-sysman/attributes/Touchscreen` does not exist (another vendor, or the module is not loaded). It writes `Disabled` only when that word is in `possible_values`, `current_value` is not already `Disabled`, and `authentication/Admin/is_enabled` is `0`. On this XPS 17 9720, `possible_values` is `Disabled;Enabled;`, `current_value` is root-readable only, and the BIOS admin password is not set (`is_enabled` is `0`). The write is staged in firmware (`pending_reboot`) and takes effect after a reboot. If a BIOS admin password is set (`is_enabled` is `1`), the step skips: it does not handle passwords, and the touchscreen has to be turned off in BIOS setup. The manual fallback, and the way to do it before the OS is installed, is F2, then System Configuration or Integrated Devices, then Touchscreen, then Off. From a shell:

```bash
ls /sys/class/firmware-attributes/dell-wmi-sysman/attributes/ | grep -i touch
A=/sys/class/firmware-attributes/dell-wmi-sysman/attributes/Touchscreen
cat $A/current_value $A/possible_values
echo Disabled | sudo tee $A/current_value
```

`current_value` is not readable by the login user, so `cat` of that file needs sudo. `sudo cat` shows it. The `echo` line is what stages `Disabled`.

### Install-time config

Omarchy does not read a single preseed file from this repo. The Quattro ISO installs unattended when it finds a second drive labeled `cidata` (or `CIDATA`) and copies a fixed set of files into `/root`. That loader is `configs/airootfs/usr/local/bin/omarchy-cidata-load` in [omacom/omarchy-iso](https://github.com/omacom/omarchy-iso) (branch `quattro`). The required pair is `user_configuration.json` plus `user_credentials.json`. `user_encrypt_installation.txt` containing `true` is the flag the orchestrator reads for an encrypted install.

Those three files are in [`cidata/`](cidata/). They use only keys the Quattro configurator writes (`configs/airootfs/root/configurator` on `quattro`), for a full-disk encrypted install:

| Choice | Value | Why |
| --- | --- | --- |
| User | `maquis` | This machine |
| Hostname | `omarchy` | Setup form default when the hostname prompt is left empty (`OMARCHY_HOSTNAME_DEFAULT` in `install/provisioning/setup-form.sh`) |
| Timezone | `America/Los_Angeles` | This machine |
| Keyboard | `us`, input method `none` | English (US) row in the shared setup form |
| Kernel | `linux-omarchy` | `detect_kernel` on x86_64 that is not a T2 Mac |
| Boot | Limine, ESP at `/boot`, `limine_x64.efi` | Quattro full-disk encrypted path |
| Disk | Btrfs subvolumes on LUKS, `wipe: true`, device filled in by the renderer | The template names no device. One internal disk is selected. Two or more need `TARGET_DISK`. The XPS Data drive stays out of this file |

`encryption_password` is the plaintext LUKS passphrase. The account and root passwords are the SHA-512 crypt (`openssl passwd -6`) of that same string. Both plaintext copies are the temporary default `2ChangeMe!`: the top-level field in [`cidata/user_credentials.json`](cidata/user_credentials.json), and `disk_config.disk_encryption.encryption_password` in [`cidata/user_configuration.json`](cidata/user_configuration.json). `root_enc_password` and the `maquis` user's `enc_password` are the SHA-512 hash of that same password. The loader copies these JSON files verbatim. Nothing in them is expanded at install time. [`cidata/render-user-configuration.sh`](cidata/render-user-configuration.sh) fills in the disk path, the logical sector size, and the partition byte sizes before the cidata drive is built. It leaves the encryption password and the partition `obj_id` values as they are.

**This repository is public, so `2ChangeMe!` is a known default, not a secret.** Anyone who can read the repo can unlock a machine that still uses it. The first boot stops at the disk passphrase. Type `2ChangeMe!`, then log in as `maquis` with the same password, and run `./post-install.sh` immediately, before the laptop leaves home or a trusted network.

`passwd` changes only the login password. It does not change the LUKS passphrase, so the disk stays encrypted with `2ChangeMe!` until `cryptsetup luksChangeKey` runs. That is why the first step of `post-install.sh` does both, then locks `root`. A later run checks the `maquis` hash in `/etc/shadow` and tests each LUKS device, and it skips a prompt once that secret is no longer the temporary default.

Archinstall applies the top-level `encryption_password` from the credentials file (the credentials JSON is merged on top of the configuration). Omarchy's deferred-provisioning helper prefers the nested `disk_encryption.encryption_password`. This config does not defer provisioning. Both copies are `2ChangeMe!` so neither path installs a different public placeholder.

The checked-in [`cidata/user_configuration.json`](cidata/user_configuration.json) is the layout template. `disk_config.device_modifications[0].device` is `null`, and the root partition's `size.value` is `0`. [`cidata/render-user-configuration.sh`](cidata/render-user-configuration.sh) fills those in on a machine that can see the target disk. Copying the template onto a cidata drive without that step does not name a disk.

The loader never asks which disk to use. When the cidata drive is present, `.automated_script.sh` runs `omarchy-cidata-load`, exports `OMARCHY_UI_INTERACTIVE=no`, and skips `./configurator`. Archinstall then applies `device_modifications` as written. An empty device is skipped (`DiskLayoutConfiguration.parse_arg` continues when `get_device` misses). The LUKS block names partition `obj_id` `8c2c2b92-1070-455d-b76a-56263bab24aa`. That id resolves only when the same id is on a partition in `device_modifications`. Dropping `device_modifications` so the wizard can prompt does not work on this path: the wizard is already skipped, and LUKS setup requires the referenced partition.

Archinstall's device table is keyed by the kernel path (`/dev/sda`, `/dev/vda`, `/dev/nvme0n1`, `/dev/mmcblk0`). A `/dev/disk/by-id/...` symlink is absent from that table, the modification is dropped, and the install can fill the live ISO's own root ([omacom/omarchy-iso#262](https://github.com/omacom/omarchy-iso/issues/262)). `TARGET_DISK` may be a by-id link. The helper resolves it with `readlink -f` and writes the kernel path `lsblk` reports.

Partition bytes follow the Quattro configurator (`configs/airootfs/root/configurator`): a 1 MiB gap for the GPT header, a 2 GiB FAT32 ESP mounted at `/boot`, then the btrfs root. The disk size is floored to a whole MiB, and 1 MiB is left at the end for the backup GPT header. The root `size.value` is that remainder. Archinstall checks that each start and length is 1 MiB aligned and that the last partition does not pass `total_size` minus 1 MiB. A root size of `0` is a zero-length partition: parted cannot add it, and archinstall does not read it as the remainder of the disk. `sector_size` is the disk's logical sector size (`lsblk` `LOG-SEC`: 512 on 512e disks, 4096 on 4K-native). Parted converts the byte lengths with that logical size. The helper leaves both `obj_id` values in place, so `disk_encryption.partitions` still names the btrfs partition, and it leaves `encryption_password` as it is.

Eligible disks are whole disks that are not removable, not USB, not read-only, not ram, zram, loop, or floppy, and not the live ISO at `/run/archiso/bootmnt`. One eligible disk is the target. The helper prints it, including that the rendered file wipes that disk. More than one eligible disk is a stop: the helper lists path, size, transport, and model, and it does not pick the largest. On a terminal, type one of the listed paths. With no terminal, set `TARGET_DISK` and re-run. A USB or removable disk is used only when `TARGET_DISK` names it, and the helper says so. The live install medium is refused even when named.

Boot the Omarchy ISO without a cidata drive (or use any Linux that can see the disk), then:

```bash
./cidata/render-user-configuration.sh -o "$HOME/cidata-build/user_configuration.json"
```

On a machine with more than one internal disk:

```bash
TARGET_DISK=/dev/disk/by-id/nvme-eui.0011223344556677 \
  ./cidata/render-user-configuration.sh -o "$HOME/cidata-build/user_configuration.json"
```

`./cidata/render-user-configuration-test.sh` checks the selection rules and the rendered JSON.

The password in the JSON is already the temporary default. Build the cidata drive from the rendered file. Credentials and the encrypt flag stay the copies in `cidata/`:

```bash
mkdir -p cidata-iso
cp "$HOME/cidata-build/user_configuration.json" \
  cidata/user_credentials.json \
  cidata/user_encrypt_installation.txt \
  cidata-iso/
genisoimage -output cidata.iso -volid cidata -joliet -rock cidata-iso/
```

Attach that ISO next to the Omarchy ISO and reboot. With no cidata drive, the wizard runs as usual.

The rendered file wipes the disk it names. Quattro's interactive installer can instead use free space and leave other partitions alone, but that path partitions in the configurator and then writes `pre_mounted_config`. The cidata loader skips the configurator, so a free-space install cannot be reproduced by these JSON files.

On the XPS 17 9720 the OS disk and the Data drive are both internal NVMe devices, so the helper stops until `TARGET_DISK` names the OS disk. The Data drive is `/dev/nvme1n1`. It is not in `disk_config`. `post-install.sh` is what mounts it. The layout left on that drive is:

| Partition | Size | Role |
| --- | --- | --- |
| `/dev/nvme1n1p1` | 1M | Leftover Windows partition. The script never touches it |
| `/dev/nvme1n1p2` | 15M | Leftover Windows partition. The script never touches it |
| `/dev/nvme1n1p3` | about 1.8T | Btrfs label `Data`, subvolume `@data`, mounted at `/data` |

`/data` is not encrypted. The root filesystem is LUKS. Do not move `/home` onto `/data`. The UUID is not stored in this repo. A reformat changes it, so the script reads it from `blkid` at runtime. The partition path is the variable `DATA_PART` (default `/dev/nvme1n1p3`).

An encrypted unattended install still stops at the LUKS passphrase on first boot. That passphrase is the public temporary default above, in plaintext in the JSON. Treat the cidata drive as a copy of the same known password, and rotate it with `post-install.sh` before the machine leaves a trusted network.

Git name and email are not part of the install. After first login: `omarchy setup git --name "Your Name" --email you@example.com`.

### Post-install

#### Which script

| Machine | Script |
| --- | --- |
| Any Omarchy system | [`post-install-omarchy-generic.sh`](post-install-omarchy-generic.sh) |
| Dell XPS 17 9720 | [`post-install-dell-xps-17-9720.sh`](post-install-dell-xps-17-9720.sh) |
| Dell Latitude 5540 | [`post-install-dell-latitude-5540.sh`](post-install-dell-latitude-5540.sh) |

[`prepare-child-laptop.sh`](prepare-child-laptop.sh) is separate. It prepares a laptop for a child. See [Child laptop](#child-laptop).

Use `post-install-omarchy-generic.sh` for any other Omarchy system, and when you want only the shared steps. Run it as the login user, not as root:

```bash
./post-install-omarchy-generic.sh --dry-run
./post-install-omarchy-generic.sh
./post-install-omarchy-generic.sh --yes
```

On a terminal, a plain run asks Yes, No, or Skip for each item. Yes does that item. No and Skip leave it and continue. `--yes` is the full run with no questions. `--dry-run` prints the plan and does not change the system. With `--yes`, `--dry-run` prints the full plan. The script checks each step before it changes anything. It appends to `~/.local/state/omarchy-playbook/post-install.log`.

The generic script rotates the temporary `2ChangeMe!` login password and LUKS passphrase when they are still the public default, then locks root. The login name is whichever account runs the script. It then runs `omarchy update -y` and installs `omarchy-agents-nostarters` so the Agents bar drops the "Make something cool" starter tiles. Package adds are geeqie, Anki (`anki` from Arch extra), Flea, Remmina and FreeRDP (`remmina` and `freerdp` from Arch extra, the RDP client for connecting to Windows), Ladybird (`ladybird-bin` from the Omarchy package repository; pre-alpha, so a failed install logs a warning and the script continues, and it is not set as the default browser), and Steam. Steam goes through Omarchy's lib32 driver step for the detected GPU, then `omarchy pkg add steam`. Flea runs `flea --default` when `flea` is on `PATH`. VLC stays commented out. The package step then drops `obsidian`. The next step removes Claude Code and Claude desktop. It sets `hwdec=vaapi` in mpv, points Sony ARW/SR2/SRF at Geeqie, installs and enables Matrix Screens in the tray with the screensaver on, enables Pulse, installs and enables Omarchy Plugin Manager (`kel.plugin-manager`) on the right of the bar, and installs the latest RAWmakase `.pkg.tar.zst` after `SHA256SUMS`. When `~/.config/omarchy/shell.json` already has Matrix Screens in another section, it runs `omarchy bar move io.github.whiskeytangofussell.matrixscreens --section tray`. An icon already in the tray is left there. It writes the Hyprland bindings in `~/.config/hypr/bindings.lua` and reloads Hyprland when that file changes and Hyprland is running. When `tailscale` is on `PATH` and the node is logged in, it sets the Tailscale operator to the account that runs the script. If Tailscale is not up, it logs the command and continues. See [Tailscale operator](#tailscale-operator).

It leaves firmware, the touchscreen, `nvidia-prime`, data-drive mounts such as `/data`, the Steam library path, monitors, scale, and the hostname alone. The XPS and Latitude scripts still contain their own copies of the shared steps, including the Tailscale operator step. [`postflight-Dell-XPS-17-9720.sh`](postflight-Dell-XPS-17-9720.sh) mirrors the XPS package list, the shared plugin steps, and the Tailscale operator step.

The steps below are the XPS 17 9720 playbook.

On the installed system:

```bash
git clone https://github.com/DavidGeeraerts/omarchy.git
cd omarchy
./post-install.sh --dry-run
./post-install.sh
```

Run it as `maquis`, not as root. The script uses sudo for the credential check, for packages, for the `/data` fstab entry and mount, for the Dell touchscreen attribute, and, only if you ask, for erasing the Data partition.

Do this on the first login, while the laptop is still at home. The repo is public and the install password is the known default `2ChangeMe!`.

The first step rotates those temporary credentials before any package work. If the `maquis` hash in `/etc/shadow` still matches `2ChangeMe!`, the script runs `passwd`. If a LUKS device still opens with that passphrase (`cryptsetup open --test-passphrase`), it prints the current passphrase and runs `sudo cryptsetup luksChangeKey` on each such device. `passwd` does not change the disk passphrase, which is why the LUKS command is separate. It then locks `root` with `sudo passwd -l root` when `passwd -S root` says the account is not already locked. A second run skips `passwd` and `luksChangeKey` once those checks show the temporary password is gone, and it leaves `root` locked. `--dry-run` prints that plan and does not change the password, the passphrase, or the lock.

`./post-install.sh` then updates via `omarchy update -y` and, next, installs `omarchy-agents-nostarters` and runs it so the Agents bar drops the "Make something cool" starter tiles. It installs geeqie, Anki (`anki` from Arch extra), Flea (`flea` from the Omarchy package repository), Remmina and FreeRDP (`remmina` and `freerdp` from Arch extra, the RDP client for connecting to Windows), Ladybird (`ladybird-bin` from the Omarchy package repository; pre-alpha, so a failed install logs a warning and the script continues, and it is not set as the default browser), Steam (through Omarchy's lib32 driver step, then `omarchy pkg add steam`), and `nvidia-prime` (`prime-run`). Anki is installed by post-install.sh, or run `sudo pacman -S anki`. The script does not open Anki. It prints the path of `flashcards/*.apkg` so you can import it with File → Import. Flea is a GUI file manager ([thisisgm/flea](https://github.com/thisisgm/flea)). The script skips `omarchy pkg add flea` when `pacman -Q flea` already succeeds. If `flea` is on `PATH`, it runs `flea --default` once, which makes Flea the default file manager, the file chooser, and the app opened by Super+Shift+F. `--dry-run` prints that command and does not run it. If `flea` is not on `PATH`, it logs a skip. VLC is optional and the install line is commented out. It then removes Obsidian, which Omarchy installs by default, and removes Claude Code and Claude desktop. See [Removed packages](#removed-packages). It sets `hwdec=vaapi` for mpv, points Sony ARW/SR2/SRF at Geeqie, installs and enables Matrix Screens in the tray with the screensaver on, enables Pulse, installs and enables Omarchy Plugin Manager (`kel.plugin-manager`) on the right of the bar, and installs the latest RAWmakase `.pkg.tar.zst` after `SHA256SUMS`. When `~/.config/omarchy/shell.json` already has Matrix Screens in another section, it runs `omarchy bar move io.github.whiskeytangofussell.matrixscreens --section tray`. An icon already in the tray is left there. On a Dell machine it then disables the touchscreen through `dell-wmi-sysman`, as described in the BIOS checklist above. That firmware change needs a reboot. When `tailscale` is on `PATH` and the node is logged in, it sets the Tailscale operator to `maquis`. If Tailscale is not up, it logs the command and continues. See [Tailscale operator](#tailscale-operator).

### Removed packages

| Package | Why it is gone |
| --- | --- |
| `obsidian` | Notes app from Arch extra. Omarchy installs it by default. This setup does not keep it. |
| `claude` | Claude Code CLI. Omarchy 4.5 provides it as a mise tool. This setup does not keep it. |
| `claude-desktop` | Claude desktop app. This setup does not keep it. |

After `omarchy update -y`, the package step runs `omarchy pkg drop obsidian`. Quattro's `omarchy-pkg-drop` (`bin/omarchy-pkg-drop`) removes a named package only when it is installed, with `sudo pacman -Rns --noconfirm`. When `pacman -Q obsidian` fails, the script logs that and does not call drop. `--dry-run` prints `omarchy pkg drop obsidian` when the package is installed, and does not remove it. `omarchy update` may not install Obsidian again. The drop still runs on every post-install, so a copy that is present is removed.

The same step is in [`post-install-omarchy-generic.sh`](post-install-omarchy-generic.sh), [`post-install-dell-xps-17-9720.sh`](post-install-dell-xps-17-9720.sh), [`post-install-dell-latitude-5540.sh`](post-install-dell-latitude-5540.sh), and [`postflight-Dell-XPS-17-9720.sh`](postflight-Dell-XPS-17-9720.sh). Obsidian is not on an install list in this repo.

Claude Code is declared for mise in `/etc/mise/conf.d/omarchy-tools.toml`. That file belongs to the `omarchy-settings` package, and the post-install step does not edit it. The step writes `disable_tools = ["claude"]` under `[settings]` in `~/.config/mise/config.toml`. When `XDG_CONFIG_HOME` is set, the file is `$XDG_CONFIG_HOME/mise/config.toml`. It creates the file and the `[settings]` section when they are missing. When `disable_tools` is already a list, it appends `"claude"` unless that entry is already there. It backs up the file before it writes. It then runs `pkill -x claude`, `mise uninstall --all claude` when `mise ls claude` prints something, and `mise reshim`. It removes `~/.claude`, `~/.claude.json`, and `~/.cache/claude-cli-nodejs` (`$XDG_CACHE_HOME/claude-cli-nodejs` when that variable is set). A leftover `claude` wrapper from `/etc/mise/conf.d/omarchy-agent-accounts.toml` stays on PATH and only errors harmlessly.

Claude desktop is the pacman package `claude-desktop`. The same step runs `omarchy pkg drop claude-desktop` when `pacman -Q claude-desktop` succeeds, then removes `~/.config/Claude` and `~/.cache/Claude`. `--dry-run` prints those actions and does not change the config, the mise install, the package, or the files. When `mise` is not on `PATH`, the mise commands are skipped and the config and file removal still run.

That step is in [`post-install-omarchy-generic.sh`](post-install-omarchy-generic.sh), [`post-install-dell-xps-17-9720.sh`](post-install-dell-xps-17-9720.sh), and [`post-install-dell-latitude-5540.sh`](post-install-dell-latitude-5540.sh).

The keybinding snapshot was not regenerated. It still records the upstream chord `SUPER + SHIFT + O` as Obsidian (`flashcards/source/applications.lua`, `flashcards/omarchy-keybindings.csv`). The JIS zoom override in `flashcards/source/jis.lua` still sends Ctrl+^ to a window class of `obsidian`.

### Agents panel

The Agents bar panel shows "Make something cool" starter tiles: theme, plugin, and app. Omarchy 4.6 adds a game tile, and its per-line make buttons read the same list. Omarchy has no setting to hide them. The panel is `/usr/share/omarchy/shell/plugins/agents`, which the omarchy package owns, so a direct edit is overwritten on the next `omarchy update`.

After `omarchy update`, `post-install.sh` copies [`bin/omarchy-agents-nostarters`](bin/omarchy-agents-nostarters) to `~/.local/bin/omarchy-agents-nostarters` and runs it. The script builds a user-plugin copy at `~/.config/omarchy/plugins/local.agents` (id `local.agents`, display name "Agents (no starters)") and changes the bar entry in `~/.config/omarchy/shell.json` from `omarchy.agents` to `local.agents`. When it rewrites `shell.json`, it saves a copy next to it as `shell.json.bak.<unix time>`. If `/usr/share/omarchy/shell/plugins/agents` is not there, the step logs a skip and does not change the bar.

That copy does not receive later Agents-panel changes until you run `omarchy-agents-nostarters` again. `post-install.sh` does that after every `omarchy update`. After an update you ran by hand, run `omarchy-agents-nostarters` yourself.

The helper empties `starterPrompts`. Before Omarchy 4.6 it also sets the two `visible: root.addStage === "" && !root.blankSlate` lines under the `Make something` marker to `visible: false`. On 4.6 those lines are `visible: root.starterShown`, and the helper sets `readonly property bool starterShown` to `false`, then sets those bindings to `visible: false` as well. `openMakes` calls `starterPrompts[0].kind`. An empty array throws in QML's JavaScript, so the patched `openMakes` returns immediately when the list is empty.

When the installed `Panel.qml` has no recognized visibility anchor, the helper exits before it replaces `~/.config/omarchy/plugins/local.agents` or edits `shell.json`. The post-install step logs `WARNING: Agents panel patch skipped: upstream layout changed` and continues with the rest of the playbook. Run by hand, `omarchy-agents-nostarters` exits with that error and leaves the bar config untouched.

To revert, change the bar entry id back to `omarchy.agents` in `~/.config/omarchy/shell.json` and delete `~/.config/omarchy/plugins/local.agents`.

### Data drive

A normal run does not format anything. If `/dev/nvme1n1p3` is already Btrfs labeled `Data` and has an `@data` subvolume, the script mounts it at `/data`. Any other filesystem is left alone, with a warning.

The UUID is not hardcoded. When `/etc/fstab` has no line whose mount point is `/data`, the script appends the line it read from `blkid`:

```
UUID=<uuid>  /data  btrfs  rw,noatime,compress=zstd:3,ssd,discard=async,space_cache=v2,subvol=/@data,nofail  0 0
```

It then runs `systemctl daemon-reload`, `mount /data`, and `chown` of `/data` to the login user. It adds one Nautilus bookmark, the line `file:///data Data` in `~/.config/gtk-3.0/bookmarks`. `nofail` keeps a missing drive from stopping boot. `/data` is unencrypted, unlike the LUKS root. Do not move `/home` there.

```bash
./post-install.sh --reformat-data
```

`--reformat-data` erases the Data drive. It does that only when the filesystem is NTFS (`ntfs` or `ntfs3`). It asks you to type `WIPE /dev/nvme1n1p3`, then runs `mkfs.btrfs -f -L Data` on `/dev/nvme1n1p3`, mounts the new filesystem, runs `btrfs subvolume create @data`, and unmounts. A volume that is already Btrfs labeled `Data` is not formatted again. If that volume is missing `@data`, the flag creates the subvolume and does not run `mkfs`. The flag refuses `nvme1n1p1`, `nvme1n1p2`, any partition of the encrypted OS disk `nvme0n1`, a partition mounted at `/`, `/boot`, `/efi`, or `/home`, `crypto_LUKS`, and a partition smaller than 1 GiB. `--dry-run` prints the plan and does not format.

### Steam library

When `/data` is the Data drive, the script creates `/data/SteamLibrary/steamapps` for the login user.

If `~/.local/share/Steam/steamapps/libraryfolders.vdf` exists and Steam is not running, the script copies it to a dated `.bak` beside it and rewrites `/run/media/<user>/Data/SteamLibrary` to `/data/SteamLibrary`. `<user>` is the account that runs the script. If the file has no `/data/SteamLibrary` entry, the script does not invent one. Add `/data/SteamLibrary` in Steam > Settings > Storage and make it the default. Quit Steam before a re-run that still has to edit the file.

### Keybindings

Omarchy 4.5 keeps personal bindings in `~/.config/hypr/bindings.lua`, loaded after the defaults. A new key uses `o.bind`. A key Omarchy already binds uses `o.rebind`. These are Lua calls, not Hyprland `bind=` lines in a `.conf` file. `SUPER + ALT + F` was already an `o.bind` line in that file. It maximizes the focused window.

The script keeps each of these lines once. It backs up `bindings.lua` before it writes, and it runs `hyprctl reload` when Hyprland is running:

```lua
o.bind("SUPER + ALT + F", "Maximize", "hyprctl dispatch fullscreen 1")
-- Launch Grok Bot instead of the Grok web app.
o.rebind("SUPER + SHIFT + ALT + A", "Grok Bot", { launch = "grok-bot", focus = "^grok-bot$" })
o.rebind("SUPER + SHIFT + A", "Grok", { webapp = "https://grok.com" })
```

`SUPER + SHIFT + A` was the ChatGPT web app and is now the Grok web app. `SUPER + SHIFT + ALT + A` was the Grok web app and is now Grok Bot. The Grok Bot line is written only when `grok-bot` is on `PATH`. Otherwise the script logs a skip and leaves an existing Bot line in place.

A log is appended to `~/.local/state/omarchy-playbook/post-install.log`. The script ends with what changed and whether a reboot is needed. A bindings change does not need a reboot. Disabling the touchscreen does: `dell-wmi-sysman` keeps it in `pending_reboot` until the next boot.

### Tailscale operator

Omarchy 4.6 runs `omarchy-tailscale-receive` as the login user. That program calls `tailscale file get` and, when the call fails, sleeps 10 seconds and tries again. Until the login user is the Tailscale operator, Taildrop answers `Access denied: file access denied` and points at `sudo tailscale set --operator=$USER`. In a root shell, `$USER` is root, which is the wrong account.

[`post-install-omarchy-generic.sh`](post-install-omarchy-generic.sh) and [`post-install-dell-latitude-5540.sh`](post-install-dell-latitude-5540.sh) pass the account that runs the script. [`post-install-dell-xps-17-9720.sh`](post-install-dell-xps-17-9720.sh) and [`postflight-Dell-XPS-17-9720.sh`](postflight-Dell-XPS-17-9720.sh) pass `maquis`. The name is expanded before sudo, then the command is `sudo tailscale set --operator=<that user>`.

The step runs only when `tailscale` is on `PATH` and `tailscale status --json` reports `BackendState` `Running` or `Starting`. A missing CLI, a stopped `tailscaled`, or any other backend state is a skip: the script logs the command to run later and continues. It reads the current operator with `tailscale get operator`. When that subcommand is missing, it reads `OperatorUser` from `tailscale debug prefs` and does not log the rest of that JSON. A matching operator is left alone. `--dry-run` prints the `tailscale set` line and does not change the preference. These scripts do not install Tailscale.

### Flash cards

Printable 3×5 index cards and an Anki deck for every binding, including the two Grok overrides above, are in [flashcards/README.md](flashcards/README.md). They were generated from the Omarchy 4.5.0-3 Hyprland Lua files in `flashcards/source/`. Anki is installed by post-install.sh, or run `sudo pacman -S anki`.

### Child laptop

[`prepare-child-laptop.sh`](prepare-child-laptop.sh) prepares an Omarchy laptop for a child. It is not a post-install script. It does not change BIOS settings, Secure Boot, or a bootloader password. It does not install packages. It removes agent apps and agent plugins, and leaves other software installed.

It has to run as root. Started by a normal user, it says so and runs itself again with sudo. `--dry-run` prints the plan, asks nothing, and changes nothing.

```bash
./prepare-child-laptop.sh --dry-run
./prepare-child-laptop.sh
```

The firewall step denies outgoing traffic except DHCP, DNS, and the ports `omarchy update` and pacman use. HTTPS stays open. HTTP is opened only when an uncommented pacman `Server` line is `http://`. A browser can use those same ports. The hosts list and the family DNS still apply to names. Chat and sync ports stay closed.

The script asks before each change. It lists the regular accounts (uid 1000–65533) and asks which one is the child. It does not assume a name.

1. **Root password.** `passwd root` prompts twice and does not echo. The script never reads the password and does not store it. `passwd -S` state `P` means the account can log in. Post-install locks root with `passwd -l root`. This step unlocks it by setting a password. Do not run post-install again afterwards: that locks root, and the child no longer has sudo.

2. **Sudo.** Removes the child from the `wheel` group, and from any other group named in a sudoers grant other than the account's primary group. It also removes that account from direct grants in `/etc/sudoers` and `/etc/sudoers.d`, including files pulled in with `#include`, `#includedir`, `@include`, or `@includedir`. A line that names several users loses only the child. `visudo -c` has to accept the result, or the files are restored from the backup just written. Before any of that, the script asks you to log in as root on a text console (`Ctrl+Alt+F3`, then `Ctrl+Alt+F1` or `Ctrl+Alt+F2` to come back) and type `ROOT LOGIN WORKS`. SSH does not count. It refuses when root has no usable password and no other account can sudo, because that is the last admin path.

3. **Agent apps and plugins.** One question covers the whole removal. No skips only this step. Packages that are already installed are removed with `omarchy-pkg-drop` when that command is on `PATH`, otherwise with `pacman -Rns --noconfirm`. Neither downloads anything. The packages are the coding-agent CLIs (`pi-coding-agent` from the base install, plus the optional CLI packages named by `omarchy-install-ai-cli`), the Install > AI > Desktop apps, `omarchy-local-ai`, and Ollama when one of its packages is installed. Herdr Desktop is removed from the child's home (`~/.local/share/herdr-app`). The `herdr` package stays: it is the persistent terminal Omarchy opens, and the desktop depends on that command. Sign-ins, history, and app config that belong only to a removed app are deleted from the child's home. `disable_tools` in the child's mise config includes `claude`, and a mise install of an agent tool is uninstalled. The Agents bar widget (`omarchy.agents`), this repo's patched copy (`local.agents`), and other AI or agent plugins under the child's `~/.config/omarchy/plugins` are removed or turned off. Matrix Screens, Pulse, and Omarchy Plugin Manager stay. `omarchy.local-models` is first-party, so it is listed in `disabledPlugins` rather than uninstalled. The Agent dock pin is removed, and the Agent hotkeys in the child's Hyprland bindings are pointed at `true`. Files under `/usr/share/omarchy` are not deleted. `omarchy update` runs `pacman -Syu`, which does not reinstall a removed package. A migration that has not run yet can still install `pi-coding-agent` or `omarchy-local-ai`. Omarchy has no package hold that stops that install.

4. **Hosts.** `/etc/hosts` is the local name table, consulted before DNS. The step asks, then downloads [StevenBlack's fakenews-gambling-porn-social list](https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/fakenews-gambling-porn-social/hosts) over HTTPS. That file is kept only when its title line names that variant and it contains `0.0.0.0` block lines. A failed download, or a file that is not that list, leaves `/etc/hosts` unchanged. The SHA256 of the download is written into the file, and a later run that gets the same bytes does not rewrite it. StevenBlack's own header stays inside the marker. Existing localhost and hostname lines, and other addresses that are not block entries, stay above the marker. The file is backed up first. A name looked up over IPv6 is not covered by an `0.0.0.0` line. The download needs HTTPS, so it runs before the firewall step.

5. **DNS.** Cloudflare for Families blocks malware, phishing, and adult content: `1.1.1.3`, `1.0.0.3`, `2606:4700:4700::1113`, and `2606:4700:4700::1003`. These are not `1.1.1.1`, which is Cloudflare's unfiltered resolver. Omarchy's `omarchy-dns` writes `/etc/NetworkManager/conf.d/20-omarchy-dns.conf`, the Wi-Fi and Ethernet connection DNS, and `/etc/systemd/resolved.conf`. This script checks NetworkManager, systemd-resolved, and systemd-networkd, and writes the family resolvers where that manager will keep them. systemd-resolved gets `/etc/systemd/resolved.conf.d/omarchy-child-dns.conf`, with `DNSOverTLS=no`, because DNS over TLS uses port 853 and the firewall allows port 53. Changed files are backed up. `omarchy dns Cloudflare` puts unfiltered `1.1.1.1` back; run this script again after that. The filter only affects lookups. With web ports denied, a browser still cannot connect. The resolvers are set so the filter is already there if those ports are opened later.

6. **Firewall.** Omarchy's `install/config/firewall.sh` sets UFW to deny incoming and allow outgoing, and allows LocalSend and Docker DNS in. This step changes outgoing only: the default becomes deny. It allows DHCP (`67,68/udp`), DNS (`53/udp` and `53/tcp`), DHCPv6 (`546,547/udp`), and HTTPS (`443/tcp`). HTTPS is how pacman reaches `pkgs.omarchy.org` and the mirror lists, how `omarchy update` pulls git, the AUR, and mise tools, and how GnuPG's web key directory fetches `pkgs@omarchy.org`. Port 11371 is not opened: the keyring step does not use an HKP keyserver, and `pacman-key --populate` reads keys from the package. Port 80 is added only when `/etc/pacman.conf` or a file it includes has an uncommented `Server = http://` line. Git port 9418 and SSH port 22 stay closed. Incoming rules are left as they are. It checks that `/etc/ufw/before.rules` (and `before6.rules` when `IPV6=yes`) still accepts loopback output and established output, and it refuses the policy change when those lines are missing. It does not install UFW. UFW cannot tell a browser from pacman on 80 or 443.

7. **Wi-Fi.** The chosen account cannot connect, switch, or disconnect Wi-Fi. A connection that is already up stays up, and NetworkManager can still autoconnect a saved network by itself. Only root can connect or disconnect afterwards. Omarchy's network panel (`Super+Ctrl+N`), `nmtui`, and `omarchy network wifi` call `nmcli`, and NetworkManager asks polkit. `/etc/polkit-1/rules.d/00-omarchy-child-wifi.rules` returns no for that account, so the desktop password prompt is not offered. Root is allowed without polkit. Scanning stays allowed. The radio switch, `nmcli radio wifi off`, `nmcli networking off`, joining, forgetting, and a checkpoint rollback are refused. NetworkManager uses one permission for every device, so that account also cannot connect or disconnect Ethernet by hand. Plugging in a cable still works, because NetworkManager does that as root, and an Ethernet link that is already up stays up. `rfkill block wifi` drops the radio without NetworkManager. systemd gives the logged-in user `/dev/rfkill`. `/etc/udev/rules.d/72-omarchy-child-rfkill.rules` makes that device root-only, before `73-seat-late.rules` grants the `uaccess` tag. The Bluetooth power switch uses the same device, so that switch stops working for the account. Root can still use it. Omarchy disables `iwd`. `/etc/dbus-1/system.d/omarchy-child-iwd.conf` denies that account the iwd bus name, which covers `iwctl` and impala if iwd is started later. iwd is not stopped. Impala is not part of Omarchy. Membership of `rfkill` or `netdev` is removed when present. If the account can still sudo, `sudo nmcli` is root and bypasses the rule. The sudo step is what removes that. Undo is in the summary: delete the three files, reload udev and dbus, and put the account back in `rfkill` or `netdev` if it was removed.

The summary lists what changed and the command that undoes each change. A later run skips a step that is already done. The log is `$HOME/.local/state/omarchy-playbook/prepare-child-laptop.log` for the root account that ran it.

## Sources

- [Omarchy manual](https://omarchy.org/manual/), including [Unattended installs](https://omarchy.org/manual/unattended-installs/)
- [learn.omacom.io/2/the-omarchy-manual](https://learn.omacom.io/2/the-omarchy-manual) is the legacy Omarchy 3 manual. It points Quattro readers at omarchy.org and does not document cidata.
- [omacom/omarchy](https://github.com/omacom/omarchy) branch `quattro`: `bin/omarchy-update`, `bin/omarchy-pkg-add`, `bin/omarchy-install-gaming-steam`, `bin/omarchy-install-gaming-gpu-lib32`, `bin/omarchy-plugin-add`, `bin/omarchy-plugin-enable`, `bin/omarchy-bar`, `shell/plugins/agents` (`Panel.qml`, `manifest.json`), `config/hypr/bindings.lua`, `default/hypr/helpers.lua`, `default/hypr/bindings/applications.lua`, `default/hypr/nvidia.lua`, `default/pacman/pacman-stable.conf`, `install/provisioning/setup-form.sh`
- Linux `dell-wmi-sysman` firmware attributes: `/sys/class/firmware-attributes/dell-wmi-sysman/attributes/Touchscreen` (`current_value`, `possible_values`), `authentication/Admin/is_enabled`, and `pending_reboot`
- [omacom/omarchy-iso](https://github.com/omacom/omarchy-iso) branch `quattro`: `configs/airootfs/usr/local/bin/omarchy-cidata-load`, `configs/airootfs/root/.automated_script.sh`, `configs/airootfs/root/configurator` (1 MiB GPT start, 2 GiB ESP, root is the remainder after a 1 MiB backup GPT reserve)
- archinstall `DiskLayoutConfiguration.parse_arg` and `device_handler.get_device` (kernel-path lookup), `DeviceHandler._setup_partition` (byte lengths converted with the device logical sector size), `DiskEncryption.parse_arg` (partition `obj_id` match). [omacom/omarchy-iso#262](https://github.com/omacom/omarchy-iso/issues/262): a `/dev/disk/by-id` device path is skipped
- [WhiskeyTangoFussell/omarchy-matrix-screens](https://github.com/WhiskeyTangoFussell/omarchy-matrix-screens). The bar icon id is `io.github.whiskeytangofussell.matrixscreens`. `omarchy bar move` puts it in the tray.
- [SanchoKusika/omarchy-pulse](https://github.com/SanchoKusika/omarchy-pulse)
- [kelmankenberg/Omarchy-Plugin-Manager](https://github.com/kelmankenberg/Omarchy-Plugin-Manager): bar widget `kel.plugin-manager`. `omarchy plugin add` of that repository, then `omarchy plugin enable kel.plugin-manager --section right`.
- [pch/rawmakase](https://github.com/pch/rawmakase) releases (`SHA256SUMS`, `sudo pacman -U` of the Arch package)
- [thisisgm/flea](https://github.com/thisisgm/flea): GUI file manager, Omarchy package repository only. `omarchy pkg add flea && flea --default` sets the default file manager, file chooser, and Super+Shift+F app. `flea --default off` undoes that.
- [Remmina](https://www.remmina.org) and [FreeRDP](https://www.freerdp.com/): RDP client for connecting to Windows. Both are in Arch extra (`remmina`, `freerdp`). `omarchy pkg add` installs each with `pacman -S --needed --noconfirm`. FreeRDP is optional for Remmina, so both packages are named.
- [Ladybird](https://ladybird.org): pre-alpha web browser. The Omarchy package repository ships `ladybird-bin` (a repack of the upstream Linux build). `omarchy pkg add ladybird-bin` installs it. A failure is logged and the playbook continues. The scripts do not set it as the default browser.
- [omacom/omarchy](https://github.com/omacom/omarchy) `bin/omarchy-tailscale-receive`: on a failed `tailscale file get`, the receiver sleeps 10 seconds and retries. `bin/omarchy-install-service-tailscale` runs `sudo tailscale set --operator="$USER"`.
- [Tailscale CLI](https://tailscale.com/docs/reference/tailscale-cli): `tailscale set --operator` grants one local user access to the daemon, including Taildrop file commands. `tailscale status --json` field `BackendState` is `Running` or `Starting` when the node is up. `tailscale get operator` and `tailscale debug prefs` (`OperatorUser`) show the current operator.
- [omacom/omarchy](https://github.com/omacom/omarchy) `bin/omarchy-dns`: writes `/etc/NetworkManager/conf.d/20-omarchy-dns.conf`, per-connection `ipv4.dns` and `ipv6.dns`, and `/etc/systemd/resolved.conf`. `install/config/firewall.sh` sets UFW to deny incoming and allow outgoing.
- [omacom/omarchy](https://github.com/omacom/omarchy) branch `quattro`: `manual/36-networking.md` (NetworkManager, the network panel, `nmtui`, `omarchy network wifi`), `bin/omarchy-network-wifi` (`nmcli`), `shell/plugins/panels/network/Panel.qml` (connect, disconnect, and the radio switch), `install/hardware/network.sh` (disables `iwd`). NetworkManager allows uid 0 without polkit. Connect and disconnect use `org.freedesktop.NetworkManager.network-control`, which is not split by device type. systemd tags `/dev/rfkill` with `uaccess` in `70-uaccess.rules`, and `73-seat-late.rules` grants it. iwd's bus policy allows the `wheel` and `netdev` groups. A user policy overrides those group allows.
- [Cloudflare for Families](https://developers.cloudflare.com/1.1.1.1/setup/): `1.1.1.3` and `1.0.0.3`, IPv6 `2606:4700:4700::1113` and `2606:4700:4700::1003`, block malware and adult content. `1.1.1.1` does not.
