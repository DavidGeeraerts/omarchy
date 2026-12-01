# Additional software

| Software / package | What it is | How the post-install scripts add it | Script(s) |
| --- | --- | --- | --- |
| `geeqie` | Image viewer; set as the default opener for Sony ARW/SR2/SRF files | `omarchy pkg add geeqie` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `anki` | Flashcard application | `omarchy pkg add anki` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `flea` | GUI file manager; `flea --default` sets it as the default file manager and file chooser | `omarchy pkg add flea` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `remmina` | RDP client for connecting to Windows | `omarchy pkg add remmina` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `freerdp` | FreeRDP client (`xfreerdp`); Remmina's RDP plugin | `omarchy pkg add freerdp` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `steam` | Game client | Installs detected lib32 GPU drivers with `omarchy install gaming gpu-lib32`, then runs `omarchy pkg add steam` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `nvidia-prime` | NVIDIA PRIME offloading utility (`prime-run`) | `omarchy pkg add nvidia-prime` | [XPS 17 9720](./post-install-dell-xps-17-9720.sh) only |
| `rawmakase` | Sony RAW photo workflow application | Downloads the latest x86_64 Arch package from GitHub, verifies it against `SHA256SUMS`, then installs it with `pacman -U`. Skips this if `rawmakase-bin` is already installed. | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| Matrix Screens | Omarchy bar plugin and screensaver | Adds and enables the plugin in the tray, and turns on its screensaver. When `~/.config/omarchy/shell.json` already has the icon in another section, `omarchy bar move io.github.whiskeytangofussell.matrixscreens --section tray` moves it | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh), [XPS postflight](./postflight-Dell-XPS-17-9720.sh) |
| Pulse | Omarchy bar plugin | Adds and enables the Pulse plugin | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh), [XPS postflight](./postflight-Dell-XPS-17-9720.sh) |
| Omarchy Plugin Manager | Bar widget for enabling, disabling, and uninstalling plugins (`kel.plugin-manager`) | `omarchy plugin add https://github.com/kelmankenberg/Omarchy-Plugin-Manager`, then enable in the right section | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh), [XPS postflight](./postflight-Dell-XPS-17-9720.sh) |
| `omarchy-agents-nostarters` | Local helper that replaces the Agents panel with a copy that omits its starter tiles | Copies the repository script to `~/.local/bin` and runs it | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |

Package installs are skipped when the package is already installed. The lib32 GPU driver packages are selected at runtime for the detected GPU, so their individual package names are not fixed in the scripts. VLC is optional and its install command is commented out.

Remmina and FreeRDP are the installed RDP client for connecting to Windows. Both packages are in Arch extra. FreeRDP is an optional dependency of Remmina, so each script installs `freerdp` by name as well as `remmina`. `omarchy pkg add` installs with `pacman -S --needed --noconfirm`.

Matrix Screens is placed in the tray. The plugin id is `io.github.whiskeytangofussell.matrixscreens`. A new install enables it with `--section tray`. When `~/.config/omarchy/shell.json` already lists that id in another section, the script runs `omarchy bar move io.github.whiskeytangofussell.matrixscreens --section tray`. An icon that is already in the tray is left there. The screensaver step is unchanged.

Omarchy Plugin Manager is the bar widget from [kelmankenberg/Omarchy-Plugin-Manager](https://github.com/kelmankenberg/Omarchy-Plugin-Manager). Its id is `kel.plugin-manager`. The scripts add that git URL and enable it on the right, which is the manifest default. The same step is in the XPS postflight script.

ThinkOrSwim is used in the browser at [trade.thinkorswim.com](https://trade.thinkorswim.com). These scripts do not install a desktop client or a JDK for it.

[`post-install-omarchy-generic.sh`](./post-install-omarchy-generic.sh) is the hardware-agnostic baseline. Use it for any other Omarchy system, and when you want only the shared steps. It installs every package in the table above except `nvidia-prime`, and it drops `obsidian` and removes Claude Code and Claude desktop. It does not update firmware, disable a touchscreen, mount a data drive, or set a Steam library path, a monitor, a scale, or a hostname.

## Removed packages

Omarchy installs these by default. The post-install scripts remove them after `omarchy update`. For a pacman package, `omarchy pkg drop` removes the name only when it is installed (`sudo pacman -Rns --noconfirm`). Claude Code is a mise tool; its row is the user config and `mise uninstall` path. `--dry-run` prints the commands and does not remove anything. `omarchy update` may not install them again; the removal still runs on every post-install.

| Software / package | What it is | How the post-install scripts remove it | Script(s) |
| --- | --- | --- | --- |
| `obsidian` | Notes app from Arch extra | `omarchy pkg drop obsidian` when `pacman -Q obsidian` succeeds | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh), [XPS postflight](./postflight-Dell-XPS-17-9720.sh) |
| `claude` | Claude Code CLI. Omarchy 4.5 provides it as a mise tool. | `disable_tools = ["claude"]` in `~/.config/mise/config.toml`, then `mise uninstall --all claude` when `mise ls claude` shows an install, `mise reshim`, and removal of `~/.claude`, `~/.claude.json`, and `~/.cache/claude-cli-nodejs` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
| `claude-desktop` | Claude desktop app | `omarchy pkg drop claude-desktop` when `pacman -Q claude-desktop` succeeds, then removal of `~/.config/Claude` and `~/.cache/Claude` | [generic](./post-install-omarchy-generic.sh), [XPS 17 9720](./post-install-dell-xps-17-9720.sh), [Latitude 5540](./post-install-dell-latitude-5540.sh) |
