#!/usr/bin/env bash
# Hardware-agnostic post-install baseline for any Omarchy system (Quattro / 4.x).
# Shared packages, app config, keybindings, plugins, and the Tailscale
# operator. Not tied to one model.
# It does not change Dell WMI or other firmware, a touchscreen, NVIDIA or hybrid
# GPU packages, a data drive or Steam library path, a monitor or scale, or a hostname.
#
# The XPS 17 9720 and Latitude 5540 playbooks stay separate and do not call this
# file. Steps that also live in those scripts are duplicated here on purpose.
#
# Idempotent: each step checks current state before it changes anything.
# Refuses to run as root. Uses sudo for credential checks and packages.
#
# On a terminal, a run with no mode flag asks about each item, one at a time,
# with Yes, No, and Skip. Credential rotation is first. --yes (or
# --non-interactive) is the old full run, with no questions. vlc stays off
# on that run. --dry-run prints and does not change the system. With no
# terminal and no --yes, a changing run stops instead of hanging. --steps
# names a subset. --packages limits the actions inside step_packages.
#
# Sources for the Omarchy commands are cited next to the steps that call them.

set -euo pipefail

DRY_RUN=0
INTERACTIVE=0
# --yes or --non-interactive. The full run, with no questions.
UNATTENDED=0
HYPR_RELOAD=0
HYPR_RELOADED=0
# full is the unattended run. menu asks per item. steps is a named subset.
RUN_MODE=full
# Set when --packages was passed. The menu uses it to decide which packages to offer.
PACKAGES_SET=0
# 1 after a menu item has already run. Esc then leaves later items unrun.
# Choosing No does not set this and does not stop the menu.
MENU_DID_RUN=0
TOOLCHAIN_READY=0
# 0 keeps step_packages on its original path, including the vlc log line.
# 1 runs only the names in PACKAGE_FILTER, still in PACKAGE_ORDER.
PACKAGE_SELECT=0
PACKAGE_FILTER=()
declare -A STEP_SELECTED=()
# Set by the menu after the login and LUKS checks. --yes never reads it.
# step_rotate_credentials does its own checks.
TEMP_CREDENTIALS_ACTIVE=0
# Yes, No, or Skip from the latest item question. --yes never reads it.
SECURITY_ANSWER=

# A plain run calls these functions in this order. --steps and --interactive
# use the same order, skipping anything that was not selected.
STEP_ORDER=(
  step_rotate_credentials
  step_update
  step_agents_nostarters
  step_packages
  step_remove_claude
  step_mpv
  step_default_apps
  step_plugins
  step_rawmakase
  step_bindings
  step_tailscale_operator
  step_summary
)

# Actions inside step_packages, in the order that function already uses.
# vlc is last and is not part of a default run.
PACKAGE_ORDER=(
  geeqie
  anki
  flea
  remmina
  freerdp
  ladybird-bin
  multilib
  steam
  obsidian
  vlc
)

# Public temporary password. The cidata loader copies user_credentials.json
# verbatim from this public repo, so the install cannot start from a secret.
TEMP_PASSWORD='2ChangeMe!'
LOGIN_USER=$(id -un)

MATRIX_ID="io.github.whiskeytangofussell.matrixscreens"
MATRIX_URL="https://github.com/WhiskeyTangoFussell/omarchy-matrix-screens"
# tray is the tray drawer (bin/omarchy-bar). The manifest default is right.
MATRIX_SECTION="tray"
PULSE_ID="io.github.sanchokusika.pulse"
PULSE_URL="https://github.com/SanchoKusika/omarchy-pulse"
PULSE_SECTION="left"
PLUGIN_MANAGER_ID="kel.plugin-manager"
PLUGIN_MANAGER_URL="https://github.com/kelmankenberg/Omarchy-Plugin-Manager"
PLUGIN_MANAGER_SECTION="right"

GEEQIE_DESKTOP="org.geeqie.Geeqie.desktop"
MPV_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/mpv/mpv.conf"
BINDINGS="${XDG_CONFIG_HOME:-$HOME/.config}/hypr/bindings.lua"
# Omarchy 4.5 reads this Lua file (o.bind / o.rebind), not Hyprland bind= lines.
# SUPER + ALT + F is a new binding. The Grok chords already exist, so those use
# o.rebind: SUPER+SHIFT+A was ChatGPT, SUPER+SHIFT+ALT+A was the Grok web app.
BIND_LINE='o.bind("SUPER + ALT + F", "Maximize", "hyprctl dispatch fullscreen 1")'
GROK_BOT_COMMENT='-- Launch Grok Bot instead of the Grok web app.'
GROK_BOT_LINE='o.rebind("SUPER + SHIFT + ALT + A", "Grok Bot", { launch = "grok-bot", focus = "^grok-bot$" })'
GROK_WEB_LINE='o.rebind("SUPER + SHIFT + A", "Grok", { webapp = "https://grok.com" })'
MATRIX_SETTINGS="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/matrix-screens/settings.json"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy-playbook"
LOG_FILE="$STATE_DIR/post-install.log"

CHANGES=()

usage() {
  local name
  cat <<EOF
Usage: ./post-install-omarchy-generic.sh [--dry-run]
       ./post-install-omarchy-generic.sh [--dry-run] --yes
       ./post-install-omarchy-generic.sh [--dry-run] --steps NAME[,NAME...] [--packages NAME[,NAME...]]
       ./post-install-omarchy-generic.sh [--dry-run] --packages NAME[,NAME...]

  --dry-run           Print the actions. Do not change the system.
  --yes               Run every step, with no questions. --non-interactive is the same flag.
  --interactive       Ask on a terminal. A plain run on a terminal already does this.
  --steps LIST        Run these steps in the order below. Unknown names are an error.
  --packages LIST     Inside step_packages, run only these actions, in the order
                      below. Without this flag the package step is unchanged and
                      vlc stays off. On a terminal menu, only these packages are offered.

On a terminal, a run with no --yes and no --steps asks about each item, one
at a time. Credential rotation is first. gum must already be on PATH. This
script does not install it. With no terminal, a changing run stops and names
--yes. --dry-run with no terminal prints the full unattended plan.

Yes does that item now. No and Skip both leave that item and continue with
the next one. Neither one stops the script. Enter accepts the highlighted
row. Esc cancels, and later items do not run. Items that are already done
are still shown. The step still checks state before it changes anything.

Credential rotation and Claude removal are security items. Rotation starts
on Yes. Claude removal starts on Skip and lists what it removes before the
choice. vlc is optional and starts on Skip unless --packages names it.
Other items start on Yes. --yes does the historical full run, including
Claude removal, and leaves vlc uninstalled.

--yes cannot be combined with --steps or --interactive.
--packages together with --steps requires step_packages in the step list.
--packages replaces the default package actions for an unattended run. Name
every action to keep, including the usual ones. vlc is not in that default.

Steps:
EOF
  for name in "${STEP_ORDER[@]}"; do
    printf '  %-28s %s\n' "$name" "$(step_blurb "$name")"
  done
  cat <<EOF

Package actions:
EOF
  for name in "${PACKAGE_ORDER[@]}"; do
    printf '  %-16s %s\n' "$name" "$(package_blurb "$name")"
  done
  cat <<EOF

Hardware-agnostic baseline. It does not change firmware, a touchscreen,
nvidia-prime, a data-drive mount, a Steam library path, a monitor, a scale,
or a hostname. The login name is the account that runs the script.

The first step checks whether the temporary password ${TEMP_PASSWORD} is still
the ${LOGIN_USER} login password or a LUKS passphrase. When it is, the step runs
passwd and cryptsetup luksChangeKey. It also locks root. --dry-run prints
that plan and does not change credentials.

When tailscale is on PATH and the node is logged in, the Tailscale operator
is set to ${LOGIN_USER} so omarchy-tailscale-receive can receive Taildrop
files. If Tailscale is not up yet, the step logs
sudo tailscale set --operator=${LOGIN_USER}
and continues. --dry-run prints that command and does not change the setting.

Run as the Omarchy user (not root). sudo is used where a step needs it.
EOF
}

# Short labels for usage and the gum checklist. No commas: gum --selected
# splits on commas, and every default line is passed as --selected.
step_blurb() {
  case $1 in
    step_rotate_credentials)
      printf '%s\n' "SECURITY. Rotate the temporary login password and LUKS passphrase and lock root."
      ;;
    step_update)
      printf '%s\n' "System update (omarchy update -y)."
      ;;
    step_agents_nostarters)
      printf '%s\n' "Agents panel without the starter tiles."
      ;;
    step_packages)
      printf '%s\n' "Package installs and the obsidian removal."
      ;;
    step_remove_claude)
      printf '%s\n' "SECURITY. Remove Claude Code and Claude desktop."
      ;;
    step_mpv)
      printf '%s\n' "mpv hardware decoding (hwdec=vaapi)."
      ;;
    step_default_apps)
      printf '%s\n' "Open Sony RAW in Geeqie."
      ;;
    step_plugins)
      printf '%s\n' "Matrix Screens plus Pulse and Plugin Manager."
      ;;
    step_rawmakase)
      printf '%s\n' "Install RAWmakase from the GitHub release."
      ;;
    step_bindings)
      printf '%s\n' "Hyprland keybindings."
      ;;
    step_tailscale_operator)
      printf '%s\n' "Set the Tailscale operator to this login."
      ;;
    step_summary)
      printf '%s\n' "Print what changed."
      ;;
    *)
      printf '%s\n' "$1"
      ;;
  esac
}

package_blurb() {
  case $1 in
    geeqie) printf '%s\n' "install" ;;
    anki) printf '%s\n' "install and print the deck path" ;;
    flea) printf '%s\n' "install then run flea --default" ;;
    remmina) printf '%s\n' "install" ;;
    freerdp) printf '%s\n' "install" ;;
    ladybird-bin) printf '%s\n' "install; a failure warns and the run continues" ;;
    multilib) printf '%s\n' "enable [multilib] when it is commented out" ;;
    steam) printf '%s\n' "install lib32 GPU drivers then steam" ;;
    obsidian) printf '%s\n' "remove" ;;
    vlc) printf '%s\n' "install; off unless selected" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '%s\n' "$*" | tee -a "$LOG_FILE"
}

step() {
  log ""
  log "==> $*"
}

changed() {
  if [[ $DRY_RUN -eq 1 ]]; then
    CHANGES+=("would: $*")
  else
    CHANGES+=("$*")
  fi
}

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    local line
    line=$(printf 'dry-run:'
      printf ' %q' "$@"
      printf '\n')
    log "$line"
    return 0
  fi
  "$@"
}

require_cmd() {
  local cmd=$1
  command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
}

pkg_installed() {
  pacman -Q "$1" >/dev/null 2>&1
}

pkg_add() {
  local pkg=$1
  if pkg_installed "$pkg"; then
    log "$pkg already installed"
    return 0
  fi
  # omarchy-pkg-add (quattro bin/omarchy-pkg-add) installs with
  # pacman -S --needed --noconfirm and checks the package landed.
  run omarchy pkg add "$pkg"
  changed "installed $pkg"
}

# Same install as pkg_add. A failure logs a warning and returns success.
# Ladybird is pre-alpha, so a missing package must not stop the playbook.
# --dry-run prints `omarchy pkg add` and does not install.
pkg_add_optional() {
  local pkg=$1
  if pkg_installed "$pkg"; then
    log "$pkg already installed"
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    run omarchy pkg add "$pkg"
    changed "installed $pkg"
    return 0
  fi
  if omarchy pkg add "$pkg"; then
    changed "installed $pkg"
    return 0
  fi
  log "WARNING: omarchy pkg add $pkg failed. Continuing."
  return 0
}

# Default Omarchy packages this setup does not keep. obsidian is in Arch
# extra and is part of the Omarchy install set. It is not in any install list
# in this repo. omarchy update may not put it back; the drop still runs after
# every update so a copy that is present is removed.
PACKAGES_DROP=(
  obsidian
)

pkg_drop() {
  local pkg
  for pkg in "$@"; do
    if ! pkg_installed "$pkg"; then
      log "$pkg is not installed"
      continue
    fi
    # omarchy-pkg-drop (quattro bin/omarchy-pkg-drop) removes the named
    # packages only when they are installed, via sudo pacman -Rns --noconfirm.
    # run prints the command on --dry-run and does not remove anything.
    run omarchy pkg drop "$pkg"
    changed "removed $pkg"
  done
}

# Claude Code on Omarchy 4.5 is not a pacman package. It is a lazy,
# auto-updating mise tool declared in /etc/mise/conf.d/omarchy-tools.toml,
# which the omarchy-settings package owns. This step does not edit that file.
# disable_tools in the user mise config stops mise from installing it again.
# A leftover claude wrapper from /etc/mise/conf.d/omarchy-agent-accounts.toml
# stays on PATH. Invoking it only errors harmlessly.
ensure_mise_claude_disabled() {
  local file=$1
  local tmp rc
  if [[ ! -f $file ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      log "would create $file with [settings] disable_tools = [\"claude\"]"
      changed "disable claude in $file"
      return 0
    fi
    mkdir -p -- "$(dirname -- "$file")"
    printf '%s\n' '[settings]' 'disable_tools = ["claude"]' >"$file"
    changed "disabled claude in $file"
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || die "python3 is required to edit $file"
  tmp=$(mktemp)
  rc=0
  python3 - "$file" >"$tmp" <<'PY' || rc=$?
import sys

TOOL = "claude"


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(1)


def parse_quoted(text, i):
    quote = text[i]
    i += 1
    chars = []
    if quote == "'":
        while i < len(text):
            if text[i] == "'":
                return "".join(chars), i + 1
            chars.append(text[i])
            i += 1
        die("unterminated string while reading disable_tools")
    while i < len(text):
        c = text[i]
        if c == "\\":
            if i + 1 >= len(text):
                die("truncated escape while reading disable_tools")
            nxt = text[i + 1]
            mapping = {"n": "\n", "t": "\t", "\\": "\\", '"': '"', "r": "\r"}
            chars.append(mapping.get(nxt, nxt))
            i += 2
            continue
        if c == '"':
            return "".join(chars), i + 1
        chars.append(c)
        i += 1
    die("unterminated string while reading disable_tools")


def line_end(text, index):
    nxt = text.find("\n", index)
    return len(text) if nxt < 0 else nxt


def table_name(line):
    stripped = line.strip()
    if not stripped.startswith("[") or stripped.startswith("[["):
        return None
    out = []
    in_str = None
    for c in stripped:
        if in_str:
            out.append(c)
            if c == in_str:
                in_str = None
            continue
        if c in "\"'":
            in_str = c
            out.append(c)
            continue
        if c == "#":
            break
        out.append(c)
    body = "".join(out).strip()
    if not (body.startswith("[") and body.endswith("]")):
        return None
    return body[1:-1].strip()


def find_sections(text):
    """Return (root_end, sections).

    Each section is (name, header_end, body_start, body_end). header_end is the
    index of the header line's newline, or len(text) when the header is the
    last line and has no newline. body_start is the first index after that
    header line. body_end is the start of the next header, or len(text).
    """
    sections = []
    root_end = len(text)
    current = None
    i = 0
    n = len(text)
    while i < n:
        le = line_end(text, i)
        name = table_name(text[i:le])
        if name is not None:
            if current is None and not sections:
                root_end = i
            if current is not None:
                sections.append((current[0], current[1], current[2], i))
            body_start = le + 1 if le < n and text[le] == "\n" else le
            current = (name, le, body_start)
            i = body_start
            continue
        i = le + 1 if le < n else n
    if current is not None:
        sections.append((current[0], current[1], current[2], n))
    elif not sections:
        root_end = n
    return root_end, sections


def skip_gap(text, i, limit):
    while i < limit:
        if text[i] in " \t\r\n":
            i += 1
            continue
        if text[i] == "#":
            i = line_end(text, i)
            if i < limit and text[i] == "\n":
                i += 1
            continue
        break
    return i


def statement_span(text, i, limit):
    """Return (start, end) of one assignment starting at i, end exclusive of the trailing newline."""
    start = i
    depth = 0
    in_str = None
    while i < limit:
        c = text[i]
        if in_str:
            if in_str == '"' and c == "\\":
                i += 2
                continue
            if c == in_str:
                in_str = None
            i += 1
            continue
        if c in "\"'":
            in_str = c
            i += 1
            continue
        if c == "#":
            while i < limit and text[i] != "\n":
                i += 1
            continue
        if c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
        elif c == "\n" and depth <= 0:
            return start, i
        i += 1
    return start, i


def split_key_value(statement):
    in_str = None
    for i, c in enumerate(statement):
        if in_str:
            if in_str == '"' and c == "\\":
                continue
            if c == in_str:
                in_str = None
            continue
        if c in "\"'":
            in_str = c
            continue
        if c == "#":
            break
        if c == "=":
            return statement[:i].strip(), statement[i + 1 :]
    return None, None


def normalize_key(key):
    if len(key) >= 2 and key[0] == key[-1] and key[0] in "\"'":
        return key[1:-1]
    return key


def assignments(text, start, end):
    found = []
    i = start
    while i < end:
        i = skip_gap(text, i, end)
        if i >= end:
            break
        stmt_start, stmt_end = statement_span(text, i, end)
        statement = text[stmt_start:stmt_end]
        key, value = split_key_value(statement)
        if key is not None:
            found.append((stmt_start, stmt_end, normalize_key(key), value))
        i = stmt_end + 1 if stmt_end < len(text) and text[stmt_end : stmt_end + 1] == "\n" else stmt_end
        if i <= stmt_start:
            i = stmt_end + 1
    return found


def array_bounds(text, value_abs, value):
    open_rel = None
    in_str = None
    for i, c in enumerate(value):
        if in_str:
            if in_str == '"' and c == "\\":
                continue
            if c == in_str:
                in_str = None
            continue
        if c in "\"'":
            in_str = c
            continue
        if c == "#":
            die("disable_tools is not a list of strings")
        if c == "[":
            open_rel = i
            break
        if not c.isspace():
            die("disable_tools is not a list of strings")
    if open_rel is None:
        die("disable_tools is not a list of strings")
    open_abs = value_abs + open_rel
    close_abs = find_close(text, open_abs)
    # Nothing but a comment may follow the array on this assignment.
    after = text[close_abs + 1 :]
    # Only inspect until the statement ends. The caller passes value that may
    # include the rest of the statement, so `after` relative to the value is enough.
    rest = value[open_rel + (close_abs - open_abs) + 1 :]
    in_str = None
    for c in rest:
        if in_str:
            if in_str == '"' and c == "\\":
                continue
            if c == in_str:
                in_str = None
            continue
        if c in "\"'":
            in_str = c
            continue
        if c == "#":
            break
        if not c.isspace():
            die("disable_tools is not a list of strings")
    return open_abs, close_abs


def find_close(text, open_abs):
    i = open_abs + 1
    depth = 1
    in_str = None
    while i < len(text):
        c = text[i]
        if in_str:
            if in_str == '"' and c == "\\":
                i += 2
                continue
            if c == in_str:
                in_str = None
            i += 1
            continue
        if c in "\"'":
            in_str = c
            i += 1
            continue
        if c == "#":
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        if c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    die("disable_tools array is missing a closing bracket")


def array_strings(text, open_abs, close_abs):
    vals = []
    i = open_abs + 1
    while i < close_abs:
        i = skip_gap(text, i, close_abs)
        if i >= close_abs:
            break
        if text[i] in "\"'":
            val, i = parse_quoted(text, i)
            vals.append(val)
            i = skip_gap(text, i, close_abs)
            if i < close_abs and text[i] == ",":
                i += 1
                continue
            if i < close_abs:
                die("disable_tools is not a list of strings")
            break
        if text[i] == ",":
            i += 1
            continue
        die("disable_tools is not a list of strings")
    return vals


def indent_of_last_item(text, open_abs, close_abs):
    inner = text[open_abs + 1 : close_abs]
    lines = inner.split("\n")
    for line in reversed(lines):
        if line.strip():
            stripped = line.lstrip(" \t")
            return line[: len(line) - len(stripped)] or "  "
    return "  "


def edits_for_array(text, open_abs, close_abs):
    vals = array_strings(text, open_abs, close_abs)
    if TOOL in vals:
        return []
    inner = text[open_abs + 1 : close_abs]
    if inner.strip() == "":
        return [(open_abs, close_abs + 1, '["claude"]')]
    if "\n" in inner:
        close_line = text.rfind("\n", 0, close_abs) + 1
        # A closing bracket that shares its line with an element is still an append.
        if text[close_line:close_abs].strip():
            if inner.rstrip().endswith(","):
                return [(close_abs, close_abs, ' "claude"')]
            return [(close_abs, close_abs, ', "claude"')]
        edits = []
        if not inner.rstrip().endswith(","):
            comma_at = open_abs + 1 + len(inner.rstrip())
            edits.append((comma_at, comma_at, ","))
        indent = indent_of_last_item(text, open_abs, close_abs)
        edits.append((close_line, close_line, f'{indent}"claude",\n'))
        return edits
    if inner.rstrip().endswith(","):
        return [(close_abs, close_abs, ' "claude"')]
    return [(close_abs, close_abs, ', "claude"')]


def apply_edits(text, edits):
    # edits are (start, end, replacement), end exclusive. Apply from the right.
    for start, end, repl in sorted(edits, key=lambda item: item[0], reverse=True):
        text = text[:start] + repl + text[end:]
    return text


def ensure_claude_disabled(text):
    root_end, sections = find_sections(text)
    targets = []
    settings_sections = []
    for name, header_end, body_start, body_end in sections:
        if name == "settings":
            settings_sections.append((header_end, body_start))
            for stmt_start, _stmt_end, key, value in assignments(text, body_start, body_end):
                if key == "disable_tools":
                    eq = split_eq_index(text[stmt_start:_stmt_end])
                    value_abs = stmt_start + eq + 1
                    open_abs, close_abs = array_bounds(text, value_abs, text[value_abs:_stmt_end])
                    targets.append((open_abs, close_abs))
                elif key == "settings":
                    die(f"{key} under [settings] is not a disable_tools list this script can edit")
    for stmt_start, stmt_end, key, value in assignments(text, 0, root_end):
        if key == "settings.disable_tools":
            eq = split_eq_index(text[stmt_start:stmt_end])
            value_abs = stmt_start + eq + 1
            open_abs, close_abs = array_bounds(text, value_abs, text[value_abs:stmt_end])
            targets.append((open_abs, close_abs))
        elif key == "settings":
            die(
                "settings is an inline table. Add disable_tools = [\"claude\"] under a [settings] table instead"
            )
    if targets:
        edits = []
        for open_abs, close_abs in targets:
            edits.extend(edits_for_array(text, open_abs, close_abs))
        if not edits:
            return "unchanged", text
        return "updated", apply_edits(text, edits)
    if settings_sections:
        _header_end, body_start = settings_sections[0]
        if body_start > 0 and text[body_start - 1] != "\n":
            addition = '\ndisable_tools = ["claude"]\n'
        else:
            addition = 'disable_tools = ["claude"]\n'
        return "updated", text[:body_start] + addition + text[body_start:]
    addition = '[settings]\ndisable_tools = ["claude"]\n'
    if text == "":
        return "updated", addition
    prefix = text
    if not prefix.endswith("\n"):
        prefix += "\n"
    if not prefix.endswith("\n\n"):
        prefix += "\n"
    return "updated", prefix + addition


def split_eq_index(statement):
    in_str = None
    for i, c in enumerate(statement):
        if in_str:
            if in_str == '"' and c == "\\":
                continue
            if c == in_str:
                in_str = None
            continue
        if c in "\"'":
            in_str = c
            continue
        if c == "#":
            break
        if c == "=":
            return i
    die("disable_tools assignment has no '='")

if len(sys.argv) != 2:
    die("internal error: config path missing")
config_path = sys.argv[1]
with open(config_path, "r", encoding="utf-8") as fh:
    original = fh.read()
status, updated = ensure_claude_disabled(original)
if status == "updated":
    sys.stdout.write(updated)
    raise SystemExit(10)
raise SystemExit(0)
PY
  if [[ $rc -eq 0 ]]; then
    rm -f -- "$tmp"
    log "disable_tools already includes claude in $file"
    return 0
  fi
  if [[ $rc -ne 10 ]]; then
    rm -f -- "$tmp"
    die "could not edit $file"
  fi
  if [[ ! -s $tmp ]]; then
    rm -f -- "$tmp"
    die "refusing to replace $file with an empty config"
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    rm -f -- "$tmp"
    log "would back up $file"
    log "would add claude to disable_tools in $file"
    changed "disable claude in $file"
    return 0
  fi
  backup_file "$file"
  chmod --reference="$file" "$tmp"
  mv -f -- "$tmp" "$file"
  changed "disabled claude in $file"
}

# command ls, not ls, so an alias cannot change the check. -d names the path
# itself, including a symlink whose target is already gone, and does not list
# the inside of a directory.
remove_claude_path() {
  local path=$1
  case $path in
    "$HOME"/*) ;;
    *) die "refusing to remove $path" ;;
  esac
  if command ls -d -- "$path" >/dev/null 2>&1; then
    run rm -rf -- "$path"
    changed "removed $path"
    return 0
  fi
  log "already absent: $path"
}

# The confirmation prompt and this step share these paths. A prompt that
# lists a different set would be wrong.
claude_mise_config() {
  printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
}

claude_code_paths() {
  local -n _code=$1
  _code=(
    "$HOME/.claude"
    "$HOME/.claude.json"
    "${XDG_CACHE_HOME:-$HOME/.cache}/claude-cli-nodejs"
  )
}

claude_desktop_paths() {
  local -n _desktop=$1
  _desktop=(
    "${XDG_CONFIG_HOME:-$HOME/.config}/Claude"
    "${XDG_CACHE_HOME:-$HOME/.cache}/Claude"
  )
}

step_remove_claude() {
  local mise_config err listing rc path
  local -a claude_paths=()
  local -a desktop_paths=()

  step "Remove Claude Code"
  mise_config=$(claude_mise_config)
  ensure_mise_claude_disabled "$mise_config"

  if ! command -v mise >/dev/null 2>&1; then
    log "mise is not on PATH. Skipping mise ls, uninstall, and reshim."
  else
    err=$(mktemp)
    set +e
    listing=$(mise ls claude 2>"$err")
    rc=$?
    set -e
    if [[ $rc -ne 0 ]]; then
      log "mise ls claude exited $rc: $(tr '\n' ' ' <"$err")"
      rm -f -- "$err"
      if [[ -n ${listing//[[:space:]]/} ]]; then
        die "mise ls claude failed"
      fi
      log "Skipping mise uninstall."
    else
      rm -f -- "$err"
      if [[ -z ${listing//[[:space:]]/} ]]; then
        log "mise ls claude shows nothing. Skipping mise uninstall."
      else
        log "stopping claude, then mise uninstall --all claude, then mise reshim"
        if [[ $DRY_RUN -eq 0 ]] && ! command -v pkill >/dev/null 2>&1; then
          die "pkill is required to stop claude before mise uninstall"
        fi
        # pkill exits 1 when claude is not running. That is not a failure.
        run pkill -x claude || true
        run mise uninstall --all claude
        run mise reshim
        changed "uninstalled the mise claude tool"
      fi
    fi
  fi

  claude_code_paths claude_paths
  for path in "${claude_paths[@]}"; do
    remove_claude_path "$path"
  done

  # claude-desktop is the desktop app. pkg_drop removes it only when
  # pacman -Q sees it. --dry-run prints the command and does not remove it.
  pkg_drop claude-desktop

  claude_desktop_paths desktop_paths
  for path in "${desktop_paths[@]}"; do
    remove_claude_path "$path"
  done
}

ensure_line() {
  local file=$1
  local line=$2
  local dir
  dir=$(dirname "$file")
  if [[ -f $file ]] && grep -qxF -- "$line" "$file"; then
    log "already present in $file"
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "would append to $file: $line"
    changed "append to $file: $line"
    return 0
  fi
  mkdir -p "$dir"
  printf '%s\n' "$line" >>"$file"
  changed "appended to $file: $line"
}

# --- temporary credentials ---------------------------------------------------
# The install password is a known default. passwd changes the login password
# only, so the LUKS passphrase has to be rotated with luksChangeKey.

ensure_sudo() {
  if sudo -n true 2>/dev/null; then
    return 0
  fi
  if [[ ! -r /dev/tty ]]; then
    die "sudo is required to check temporary credentials, and no terminal is available"
  fi
  log "sudo is required to read /etc/shadow and to test the disk passphrase"
  # sudo reads its own password from the terminal, not from stdin.
  sudo -v
  sudo -n true
}

print_temp_credential_warning() {
  cat <<EOF | tee -a "$LOG_FILE" >&2

!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
!! TEMPORARY CREDENTIALS ARE STILL ACTIVE
!!
!! This repository is public. The password ${TEMP_PASSWORD} is a known
!! default for the ${LOGIN_USER} login and for the disk passphrase.
!! Anyone who has read the repo can use a machine that still has it.
!!
!! Change them before this laptop leaves home or a trusted network.
!! passwd changes only the login password. The disk passphrase stays
!! the same until cryptsetup luksChangeKey runs.
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
EOF
}

# Returns 0 when the hash verifies, 1 when it does not.
# python3 crypt, then passlib, then openssl passwd -6 -salt.
hash_matches_password() {
  local hash=$1
  local password=$2
  local result rc salt computed

  if command -v python3 >/dev/null 2>&1; then
    set +e
    result=$(
      HASH="$hash" PASSWORD="$password" PYTHONWARNINGS='ignore::DeprecationWarning' \
        python3 - <<'PY'
import os
import sys

password = os.environ["PASSWORD"]
shadow = os.environ["HASH"]
if not shadow.startswith("$6$"):
    print("no")
    raise SystemExit(0)

crypt = None
try:
    import crypt as crypt_mod
    crypt = crypt_mod
except ImportError:
    crypt = None

if crypt is not None:
    try:
        got = crypt.crypt(password, shadow)
    except (OSError, ValueError):
        got = None
    if got:
        print("yes" if got == shadow else "no")
        raise SystemExit(0)

try:
    from passlib.hash import sha512_crypt
    print("yes" if sha512_crypt.verify(password, shadow) else "no")
except ImportError:
    raise SystemExit(2)
except Exception:
    raise SystemExit(2)
PY
    )
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
      [[ $result == yes ]]
      return
    fi
    if [[ $rc -ne 2 ]]; then
      die "python could not check the shadow hash (exit $rc)"
    fi
  fi

  command -v openssl >/dev/null 2>&1 || die "python crypt/passlib and openssl are unavailable; cannot check the temporary password"
  case $hash in
    *\$rounds=*)
      die "the shadow hash uses an explicit rounds count, and python crypt/passlib could not check it"
      ;;
  esac
  salt=$(printf '%s\n' "$hash" | awk -F'$' 'NF < 4 { exit 1 } { print $3; exit }')
  [[ -n $salt ]] || die "could not read the salt from the shadow hash for $LOGIN_USER"
  computed=$(printf '%s' "$password" | openssl passwd -6 -salt "$salt" -stdin)
  [[ $computed == "$hash" ]]
}

user_password_is_temporary() {
  local hash rc
  set +e
  hash=$(sudo -n awk -F: -v user="$LOGIN_USER" '$1 == user { print $2; found = 1; exit } END { if (!found) exit 1 }' /etc/shadow)
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    die "could not read the shadow entry for $LOGIN_USER"
  fi
  if [[ -z $hash ]]; then
    return 1
  fi
  case $hash in
    \$6\$*) ;;
    *) return 1 ;;
  esac
  hash_matches_password "$hash" "$TEMP_PASSWORD"
}

# Appends $2 to the nameref array named by $1 when it is a new block device.
record_luks_device() {
  local -n _bucket=$1
  local dev=$2
  local existing
  [[ -n $dev && $dev == /dev/* ]] || return 0
  if [[ -e $dev ]]; then
    dev=$(readlink -f -- "$dev")
  fi
  if [[ ${#_bucket[@]} -gt 0 ]]; then
    for existing in "${_bucket[@]}"; do
      [[ $existing == "$dev" ]] && return 0
    done
  fi
  _bucket+=("$dev")
}

luks_backing_from_status() {
  local name=$1
  sudo -n cryptsetup status "$name" 2>/dev/null | awk 'tolower($1) ~ /^device:$/ { print $2; exit }'
}

# Fills the nameref array named by $1. Root-backing devices first, then any
# other crypto_LUKS device. Runs in the current shell so a failure can abort.
collect_luks_devices() {
  local dest=$1
  local root_src name type fstype scan pass row_backing
  root_src=$(findmnt -nro SOURCE / 2>/dev/null || true)
  root_src=${root_src%%\[*}

  for pass in root all; do
    if [[ $pass == root ]]; then
      [[ -n $root_src ]] || continue
      # The source can be a subvolume path lsblk does not accept. The full
      # scan below is the one that must succeed.
      scan=$(sudo -n lsblk -nr -s -o NAME,TYPE,FSTYPE -- "$root_src" 2>/dev/null || true)
    else
      scan=$(sudo -n lsblk -nr -o NAME,TYPE,FSTYPE) || die "lsblk failed; cannot look for LUKS devices"
    fi
    while read -r name type fstype; do
      [[ -n $name ]] || continue
      if [[ $fstype == crypto_LUKS ]]; then
        if [[ $name == /* ]]; then
          record_luks_device "$dest" "$name"
        else
          record_luks_device "$dest" "/dev/$name"
        fi
      elif [[ $type == crypt ]]; then
        row_backing=$(luks_backing_from_status "$name")
        record_luks_device "$dest" "$row_backing"
      fi
    done <<<"$scan"
  done
}

# Returns 0 when the temporary passphrase still opens the device.
# Exit 2, or cryptsetup's "No key available" message, means it does not.
luks_accepts_temp_passphrase() {
  local dev=$1
  local err rc
  err=$(mktemp)
  set +e
  printf '%s' "$TEMP_PASSWORD" | sudo -n cryptsetup open --test-passphrase "$dev" - 2>"$err"
  rc=$?
  set -e
  if [[ $rc -eq 0 ]]; then
    rm -f "$err"
    return 0
  fi
  if [[ $rc -eq 2 ]] || grep -qi 'no key available' "$err"; then
    rm -f "$err"
    return 1
  fi
  log "cryptsetup failed on $dev: $(tr '\n' ' ' <"$err")"
  rm -f "$err"
  die "could not test the LUKS passphrase on $dev (cryptsetup exit $rc)"
}

root_account_is_locked() {
  local status state err rc
  err=$(mktemp)
  set +e
  status=$(sudo -n passwd -S root 2>"$err")
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    log "passwd -S root failed: $(tr '\n' ' ' <"$err")"
    rm -f "$err"
    die "could not read whether root is locked"
  fi
  rm -f "$err"
  state=$(awk '{ print $2 }' <<<"$status")
  [[ $state == L || $state == LK ]]
}

require_credential_tools() {
  command -v cryptsetup >/dev/null 2>&1 || die "cryptsetup is required to test the temporary disk passphrase"
  command -v findmnt >/dev/null 2>&1 || die "findmnt is required to find the LUKS device backing /"
  command -v lsblk >/dev/null 2>&1 || die "lsblk is required to find LUKS devices"
  command -v awk >/dev/null 2>&1 || die "awk is required to read account status"
  command -v passwd >/dev/null 2>&1 || die "passwd is required to rotate the temporary password"
}

step_rotate_credentials() {
  local user_temp=0
  local dev
  local -a luks_devs=()
  local -a temp_devs=()
  local -a other_devs=()

  require_credential_tools
  ensure_sudo

  if user_password_is_temporary; then
    user_temp=1
  fi

  collect_luks_devices luks_devs
  if [[ ${#luks_devs[@]} -gt 0 ]]; then
    for dev in "${luks_devs[@]}"; do
      if luks_accepts_temp_passphrase "$dev"; then
        temp_devs+=("$dev")
      else
        other_devs+=("$dev")
      fi
    done
  fi

  # Before any other step output, so a still-default install is obvious.
  if [[ $user_temp -eq 1 || ${#temp_devs[@]} -gt 0 ]]; then
    print_temp_credential_warning
  fi

  step "Rotate temporary credentials"

  if [[ $user_temp -eq 1 ]]; then
    log "The login password for $LOGIN_USER is still the temporary default."
    log "passwd prompts for the current password, then the new password twice."
    log "Current password: $TEMP_PASSWORD"
    log "passwd does not change the disk passphrase."
    if [[ $DRY_RUN -eq 1 ]]; then
      log "dry-run: would run passwd for $LOGIN_USER"
      changed "change the $LOGIN_USER login password"
    else
      if [[ $(id -un) != "$LOGIN_USER" ]]; then
        die "run ./post-install-omarchy-generic.sh as $LOGIN_USER to change the temporary login password"
      fi
      if [[ ! -r /dev/tty ]]; then
        die "changing the $LOGIN_USER password needs a terminal"
      fi
      passwd </dev/tty
      if user_password_is_temporary; then
        die "the $LOGIN_USER password is still the temporary default"
      fi
      changed "changed the $LOGIN_USER login password"
    fi
  else
    log "The $LOGIN_USER password is not the temporary default."
  fi

  if [[ ${#luks_devs[@]} -eq 0 ]]; then
    log "WARNING: no LUKS device was found. The disk passphrase was not checked and was not changed."
    log "passwd does not change a disk passphrase. If this system is encrypted, run: sudo cryptsetup luksChangeKey <device>"
  elif [[ ${#temp_devs[@]} -eq 0 ]]; then
    log "No LUKS device still uses the temporary passphrase."
  elif [[ ${#other_devs[@]} -gt 0 ]]; then
    for dev in "${other_devs[@]}"; do
      log "LUKS passphrase on $dev is not the temporary default."
    done
  fi

  if [[ ${#temp_devs[@]} -gt 1 ]]; then
    log "More than one LUKS device still uses the temporary passphrase."
    log "The prompt repeats for each device. Each one still expects ${TEMP_PASSWORD} until that device is changed."
  fi

  if [[ ${#temp_devs[@]} -gt 0 ]]; then
    for dev in "${temp_devs[@]}"; do
      log "The disk passphrase on $dev is still the temporary default."
      log "sudo cryptsetup luksChangeKey prompts for the current passphrase, then the new one twice."
      log "Current passphrase: $TEMP_PASSWORD"
      log "passwd does not change this passphrase. There is no recovery if the new one is lost."
      if [[ $DRY_RUN -eq 1 ]]; then
        log "dry-run: would run sudo cryptsetup luksChangeKey $dev"
        changed "change the LUKS passphrase on $dev"
      else
        if [[ ! -r /dev/tty ]]; then
          die "changing the LUKS passphrase on $dev needs a terminal"
        fi
        # cryptsetup reads the passphrase from stdin. Point that at the
        # terminal so an earlier pipe cannot answer the prompt.
        # shellcheck disable=SC2024
        sudo -n cryptsetup luksChangeKey "$dev" </dev/tty
        if luks_accepts_temp_passphrase "$dev"; then
          die "the LUKS passphrase on $dev is still the temporary default"
        fi
        changed "changed the LUKS passphrase on $dev"
      fi
    done
  fi

  if root_account_is_locked; then
    log "root account is already locked"
  else
    log "locking the root account"
    run sudo -n passwd -l root
    changed "locked the root account"
  fi
}

# --- steps -------------------------------------------------------------------

step_update() {
  step "System update"
  # bin/omarchy-update: -y skips the start confirmation and sets
  # OMARCHY_UPDATE_UNATTENDED. It does not reboot by itself; a needed reboot
  # is printed as "Run omarchy-system reboot when ready."
  log "omarchy update -y"
  run omarchy update -y
  changed "ran omarchy update -y"
}

step_agents_nostarters() {
  step "Agents panel without starter tiles"
  local upstream dest repo_script
  upstream=/usr/share/omarchy/shell/plugins/agents
  dest="$HOME/.local/bin/omarchy-agents-nostarters"
  repo_script=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/bin/omarchy-agents-nostarters

  # The panel ships inside the omarchy package. The script exits if this
  # directory is missing, so skip before that on a machine that does not
  # have it.
  if [[ ! -d $upstream ]]; then
    log "Skipping: Agents plugin not found at $upstream"
    return 0
  fi
  [[ -f $repo_script ]] || die "missing $repo_script"

  if [[ -f $dest && -x $dest ]] && cmp -s "$repo_script" "$dest"; then
    log "omarchy-agents-nostarters already installed at $dest"
  elif [[ $DRY_RUN -eq 1 ]]; then
    log "would install $repo_script to $dest"
    changed "install $dest"
  else
    mkdir -p -- "$(dirname "$dest")"
    install -m 755 "$repo_script" "$dest"
    changed "installed $dest"
  fi

  # Rebuilds ~/.config/omarchy/plugins/local.agents from the package copy
  # and points the bar at local.agents. Repeating this is safe: once the
  # bar id is local.agents, shell.json is left alone. Running it after
  # omarchy update picks up upstream Agents panel changes.
  # The script moves the patched tree into plugins/. That directory appears
  # when a user plugin is installed; this step runs before those plugins.
  # A layout the helper does not recognize exits before it replaces
  # local.agents or edits shell.json. That is cosmetic, so log it and continue.
  if [[ $DRY_RUN -eq 0 ]]; then
    mkdir -p -- "$HOME/.config/omarchy/plugins"
  fi
  log "running omarchy-agents-nostarters"
  if [[ $DRY_RUN -eq 1 ]]; then
    run "$dest"
  elif ! "$dest"; then
    log "WARNING: Agents panel patch skipped: upstream layout changed"
    return 0
  fi
  changed "Agents panel without the Make something cool starter tiles"
}

ensure_multilib() {
  local tmp
  # Quattro ships [multilib] enabled in default/pacman/pacman-stable.conf.
  # Older installs sometimes left the section commented, which makes steam
  # and lib32-* uninstallable (omarchy issue 1790).
  if grep -Eq '^[[:space:]]*\[multilib\][[:space:]]*$' /etc/pacman.conf; then
    log "[multilib] already enabled"
    return 0
  fi
  if ! grep -Eq '^[[:space:]]*#[[:space:]]*\[multilib\][[:space:]]*$' /etc/pacman.conf; then
    die "[multilib] is missing from /etc/pacman.conf. Omarchy's pacman template enables it; this script will not invent a repository block."
  fi
  log "enabling the commented [multilib] section"
  if [[ $DRY_RUN -eq 1 ]]; then
    changed "enable [multilib] in /etc/pacman.conf and pacman -Sy"
    return 0
  fi
  tmp=$(mktemp)
  awk '
    BEGIN { state = 0 }
    state == 0 && /^[[:space:]]*#[[:space:]]*\[multilib\][[:space:]]*$/ {
      print "[multilib]"
      state = 1
      next
    }
    state == 1 && /^[[:space:]]*#[[:space:]]*Include[[:space:]]*=/ {
      sub(/^[[:space:]]*#[[:space:]]*/, "")
      print
      state = 2
      next
    }
    { print }
  ' /etc/pacman.conf >"$tmp"
  if ! grep -Eq '^\[multilib\]$' "$tmp"; then
    rm -f "$tmp"
    die "failed to uncomment [multilib]"
  fi
  if [[ ! -f /etc/pacman.conf.bak.omarchy-playbook ]]; then
    sudo cp -a /etc/pacman.conf /etc/pacman.conf.bak.omarchy-playbook
  fi
  sudo install -m 644 "$tmp" /etc/pacman.conf
  rm -f "$tmp"
  sudo pacman -Sy --noconfirm
  changed "enabled [multilib]"
}

hint_anki_deck() {
  local root apkg
  local -a decks=()
  # Print the deck path. Do not exec anki: a post-install re-run should stay
  # on the terminal, and --dry-run must not open a window either.
  root=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
  shopt -s nullglob
  decks=("$root"/flashcards/*.apkg)
  shopt -u nullglob
  if [[ ${#decks[@]} -eq 0 ]]; then
    log "Anki deck: File -> Import, then flashcards/*.apkg. Anki is not launched."
    return 0
  fi
  log "Anki deck: File -> Import. Anki is not launched."
  for apkg in "${decks[@]}"; do
    log "  $apkg"
  done
}

# PACKAGE_SELECT=0 is the historical step: every action except vlc.
# A named filter still walks the actions in the order below.
package_wanted() {
  local name=$1
  local item
  if [[ ${PACKAGE_SELECT:-0} -eq 0 ]]; then
    if [[ $name == vlc ]]; then
      return 1
    fi
    return 0
  fi
  for item in "${PACKAGE_FILTER[@]}"; do
    if [[ $item == "$name" ]]; then
      return 0
    fi
  done
  return 1
}

step_packages() {
  step "Packages"
  if [[ ${PACKAGE_SELECT:-0} -eq 1 && ${#PACKAGE_FILTER[@]} -eq 0 ]]; then
    log "No package actions selected."
    return 0
  fi
  if package_wanted geeqie; then
    pkg_add geeqie
  fi
  # anki is in Arch extra (official repo), same install path as geeqie:
  # omarchy pkg add -> pacman -S --needed --noconfirm. Skip when pacman -Q
  # already sees it. The hint below is a log line, not a launch.
  if package_wanted anki; then
    pkg_add anki
    hint_anki_deck
  fi
  # flea is the GUI file manager from the Omarchy package repository
  # (github.com/thisisgm/flea). Same install path as anki: omarchy pkg add,
  # skipped when pacman -Q flea already succeeds. flea --default makes it
  # the default file manager, file chooser, and Super+Shift+F app. run
  # prints that command on --dry-run. A live run calls it only when flea
  # is on PATH, including when the package was already installed.
  if package_wanted flea; then
    pkg_add flea
    if command -v flea >/dev/null 2>&1; then
      run flea --default
      changed "flea --default"
    else
      log "flea is not on PATH. Skipping flea --default."
    fi
  fi
  # Remote desktop. remmina is the GTK client for connecting to Windows
  # over RDP. freerdp is FreeRDP (xfreerdp) and the optional RDP plugin
  # Remmina needs. Both are in Arch extra. Same install path as anki:
  # omarchy pkg add -> pacman -S --needed --noconfirm. Skip when
  # pacman -Q already sees the package. --dry-run prints the command
  # and does not install.
  if package_wanted remmina; then
    pkg_add remmina
  fi
  if package_wanted freerdp; then
    pkg_add freerdp
  fi
  # Ladybird is pre-alpha (https://ladybird.org). ladybird-bin is in the
  # Omarchy package repository (pkgs.omarchy.org), not Arch extra and not
  # the AUR. Same install path as flea: omarchy pkg add, skipped when
  # pacman -Q ladybird-bin already succeeds. A failure logs a warning and
  # the playbook continues. This does not set the default browser.
  if package_wanted ladybird-bin; then
    pkg_add_optional ladybird-bin
  fi
  if package_wanted multilib; then
    ensure_multilib
  fi

  # Steam: bin/omarchy-install-gaming-steam installs lib32 drivers first
  # (bin/omarchy-install-gaming-gpu-lib32, which is what pulls multilib
  # packages for the detected GPUs) then `omarchy pkg add steam`. That
  # command also launches the Steam GUI. This step uses the same package
  # commands and skips the launch so a re-run stays quiet.
  if package_wanted steam; then
    if pkg_installed steam; then
      log "steam already installed"
    else
      log "installing lib32 GPU drivers, then steam"
      run omarchy install gaming gpu-lib32
      run omarchy pkg add steam
      changed "installed steam"
    fi
  fi

  # obsidian ships with Omarchy (Arch extra). Drop it when pacman still
  # sees it. --dry-run prints `omarchy pkg drop obsidian` and does not
  # remove the package.
  if package_wanted obsidian; then
    pkg_drop "${PACKAGES_DROP[@]}"
  fi

  # vlc is optional. Uncomment the next line to install it on a --yes run.
  # The terminal menu offers it with Skip highlighted. --packages vlc installs it.
  if [[ ${PACKAGE_SELECT:-0} -eq 0 ]]; then
    # pkg_add vlc
    log "vlc left uninstalled (optional; uncomment pkg_add vlc in step_packages)"
  elif package_wanted vlc; then
    pkg_add vlc
  fi
}

step_mpv() {
  step "mpv hardware decoding"
  # Player-side hardware decoding. Both device playbooks set hwdec=vaapi.
  # This line does not select a GPU driver, a monitor, or a scale.
  if [[ -f $MPV_CONF ]] && grep -Eq '^[[:space:]]*hwdec=vaapi[[:space:]]*(#.*)?$' "$MPV_CONF"; then
    log "hwdec=vaapi already set in $MPV_CONF"
    return 0
  fi
  ensure_line "$MPV_CONF" "hwdec=vaapi"
}

step_default_apps() {
  step "Default apps for Sony RAW"
  local desktop mime current
  desktop="/usr/share/applications/$GEEQIE_DESKTOP"
  if [[ ! -f $desktop ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      log "would set Sony RAW defaults to $GEEQIE_DESKTOP after geeqie is installed"
      changed "xdg-mime default $GEEQIE_DESKTOP for Sony RAW types"
      return 0
    fi
    die "missing $desktop. geeqie did not install the expected desktop file."
  fi
  for mime in image/x-sony-arw image/x-sony-sr2 image/x-sony-srf; do
    current=$(xdg-mime query default "$mime" || true)
    if [[ $current == "$GEEQIE_DESKTOP" ]]; then
      log "$mime already opens with $GEEQIE_DESKTOP"
      continue
    fi
    run xdg-mime default "$GEEQIE_DESKTOP" "$mime"
    changed "default for $mime is $GEEQIE_DESKTOP"
  done
}

plugin_installed() {
  [[ -f $HOME/.config/omarchy/plugins/$1/manifest.json ]]
}

plugin_enabled() {
  local id=$1
  local json
  # bin/omarchy-plugin-list --json. For a bar widget, "enabled" means it is
  # in the bar (shell/shell.qml listPlugins).
  if ! json=$(omarchy plugin list --json 2>/dev/null); then
    return 1
  fi
  jq -e --arg id "$id" 'any(.[]; .id == $id and .enabled == true)' <<<"$json" >/dev/null
}

ensure_plugin() {
  local id=$1
  local url=$2
  local section=$3
  if ! plugin_installed "$id"; then
    # bin/omarchy-plugin-add: without --yes a non-interactive shell refuses.
    # --enable is available, but --yes skips the bar-section prompt, so enable
    # is a separate call that passes the section.
    run omarchy plugin add "$url" --yes
    if [[ $DRY_RUN -eq 0 ]]; then
      plugin_installed "$id" || die "plugin $id was not installed from $url"
    fi
    changed "added plugin $id"
  else
    log "$id already installed"
  fi
  if plugin_enabled "$id"; then
    log "$id already enabled"
    return 0
  fi
  # setEnabled inserts a bar entry only when the widget is not already on the
  # bar (shell/services/PluginRegistry.qml), so a repeated enable does not
  # duplicate it. Checking first keeps the log quiet.
  run omarchy plugin enable "$id" --section "$section"
  changed "enabled plugin $id in section $section"
}

step_matrix_screensaver() {
  local bin settings_dir tmp
  bin="$HOME/.config/omarchy/plugins/$MATRIX_ID/bin/matrix-screens"
  if [[ -f $MATRIX_SETTINGS ]] && jq -e '.screensaver == true' "$MATRIX_SETTINGS" >/dev/null 2>&1; then
    log "Matrix Screens screensaver already on"
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "would turn the Matrix Screens screensaver on"
    changed "Matrix Screens screensaver on"
    return 0
  fi
  # The plugin CLI edits settings.json over IPC when the shell is up
  # (WhiskeyTangoFussell/omarchy-matrix-screens bin/matrix-screens).
  # The same file is the source of truth when the shell is not running.
  if [[ -x $bin ]] && "$bin" screensaver on; then
    changed "Matrix Screens screensaver on"
    return 0
  fi
  settings_dir=$(dirname "$MATRIX_SETTINGS")
  mkdir -p "$settings_dir"
  tmp=$(mktemp)
  if [[ -f $MATRIX_SETTINGS ]]; then
    jq -e 'type == "object"' "$MATRIX_SETTINGS" >/dev/null || die "$MATRIX_SETTINGS is not a JSON object"
    jq '.screensaver = true' "$MATRIX_SETTINGS" >"$tmp"
  else
    printf '%s\n' '{"screensaver":true}' >"$tmp"
  fi
  mv -f "$tmp" "$MATRIX_SETTINGS"
  changed "set screensaver true in $MATRIX_SETTINGS"
}

# ~/.config/omarchy/shell.json is the bar layout (bin/omarchy-shell-config).
# That path does not follow XDG_CONFIG_HOME. An entry is an object with id,
# or a bare id string (bin/omarchy-bar cmd_get).
bar_widget_in_section() {
  local id=$1
  local section=$2
  local json="$HOME/.config/omarchy/shell.json"
  [[ -f "$json" ]] || return 1
  jq -e --arg id "$id" --arg section "$section" '
    any(.bar.layout[$section][]?;
      (if type == "object" then (.id // "") else tostring end) == $id)
  ' "$json" >/dev/null 2>&1
}

ensure_bar_section() {
  local id=$1
  local section=$2
  if bar_widget_in_section "$id" "$section"; then
    log "$id already in section $section"
    return 0
  fi
  # bin/omarchy-bar move. plugin enable does not relocate a widget that is
  # already on the bar (shell/services/PluginRegistry.qml setEnabled).
  run omarchy bar move "$id" --section "$section"
  changed "moved $id to section $section"
}

# One plugin from step_plugins. The menu calls this per item. step_plugins
# calls all three, in this order, so a --yes run is unchanged.
run_plugin() {
  local name=$1
  case $name in
    matrix)
      ensure_plugin "$MATRIX_ID" "$MATRIX_URL" "$MATRIX_SECTION"
      ensure_bar_section "$MATRIX_ID" "$MATRIX_SECTION"
      step_matrix_screensaver
      ;;
    pulse)
      ensure_plugin "$PULSE_ID" "$PULSE_URL" "$PULSE_SECTION"
      ;;
    plugin-manager)
      ensure_plugin "$PLUGIN_MANAGER_ID" "$PLUGIN_MANAGER_URL" "$PLUGIN_MANAGER_SECTION"
      ;;
    *)
      die "unknown plugin: $name"
      ;;
  esac
}

step_plugins() {
  step "Omarchy plugins"
  run_plugin matrix
  run_plugin pulse
  run_plugin plugin-manager
}

step_rawmakase() {
  step "RAWmakase"
  local api tag asset_name asset_url sums_url work count installed installed_ver pacman_status
  # README also documents `omarchy pkg add rawmakase-bin` for Omarchy.
  # This step follows the requested GitHub release .pkg.tar.zst path.
  # If the Omarchy -bin package is already installed, leave it: the two
  # packages would conflict.
  if pkg_installed rawmakase-bin; then
    log "rawmakase-bin is already installed via Omarchy. Leaving it in place."
    return 0
  fi
  if [[ $(uname -m) != "x86_64" ]]; then
    die "this step installs the x86_64 .pkg.tar.zst. This machine is $(uname -m)."
  fi
  require_cmd curl
  require_cmd jq
  require_cmd sha256sum
  api=$(curl -fsSL "https://api.github.com/repos/pch/rawmakase/releases/latest")
  tag=$(jq -r '.tag_name' <<<"$api")
  [[ $tag == v* ]] || die "unexpected RAWmakase release tag: $tag"
  asset_name=$(jq -r '.assets[].name | select(endswith("-x86_64.pkg.tar.zst"))' <<<"$api")
  count=$(printf '%s\n' "$asset_name" | grep -c . || true)
  [[ $count -eq 1 ]] || die "expected one x86_64 package in $tag, found ${count:-0}"
  asset_url=$(jq -r --arg name "$asset_name" '.assets[] | select(.name == $name) | .browser_download_url' <<<"$api")
  sums_url=$(jq -r '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url' <<<"$api")
  [[ -n $asset_url && $asset_url != null ]] || die "release $tag has no package URL"
  [[ -n $sums_url && $sums_url != null ]] || die "release $tag has no SHA256SUMS"
  if pkg_installed rawmakase; then
    installed=$(pacman -Q rawmakase)
    installed_ver=${installed#* }
    installed_ver=${installed_ver%-*}
    if [[ $installed_ver == "${tag#v}" ]]; then
      log "rawmakase $installed_ver already matches $tag"
      return 0
    fi
    log "installed rawmakase is $installed_ver; latest release is $tag"
  fi
  log "release $tag: $asset_name"
  if [[ $DRY_RUN -eq 1 ]]; then
    log "would verify SHA256SUMS and sudo pacman -U $asset_name"
    changed "install RAWmakase $tag from the GitHub release"
    return 0
  fi
  work=$(mktemp -d)
  if ! curl -fsSL --output "$work/$asset_name" "$asset_url" ||
    ! curl -fsSL --output "$work/SHA256SUMS" "$sums_url"; then
    rm -rf -- "$work"
    die "failed to download $tag"
  fi
  if ! grep -F -- "$asset_name" "$work/SHA256SUMS" >/dev/null; then
    rm -rf -- "$work"
    die "SHA256SUMS does not list $asset_name"
  fi
  if ! (
    cd "$work"
    sha256sum --ignore-missing -c SHA256SUMS
  ); then
    rm -rf -- "$work"
    die "SHA256SUMS did not match $asset_name"
  fi
  pacman_status=0
  sudo pacman -U --noconfirm -- "$work/$asset_name" || pacman_status=$?
  rm -rf -- "$work"
  [[ $pacman_status -eq 0 ]] || die "pacman -U failed for $asset_name"
  changed "installed RAWmakase $tag with pacman -U after SHA256SUMS"
}

step_bindings() {
  step "Hyprland keybindings"
  # config/hypr/bindings.lua is the Quattro user file, loaded after the defaults.
  # o.bind adds a key. o.rebind (default/hypr/helpers.lua) unbinds first, which
  # is required for SUPER+SHIFT+A (ChatGPT) and SUPER+SHIFT+ALT+A (Grok web app).
  # fullscreen 1 is Hyprland's maximize mode. This file is Lua, not bind= lines.
  local dir wrote
  local -a grok=()
  local -a managed=()
  grok=("$GROK_WEB_LINE")
  if command -v grok-bot >/dev/null 2>&1; then
    grok=("$GROK_BOT_COMMENT" "$GROK_BOT_LINE" "$GROK_WEB_LINE")
  elif [[ -f $BINDINGS ]] && grep -qxF -- "$GROK_BOT_LINE" "$BINDINGS"; then
    log "grok-bot is not on PATH. Leaving the existing Grok Bot rebind in $BINDINGS."
  else
    log "grok-bot is not on PATH. Skipping the SUPER + SHIFT + ALT + A rebind."
  fi
  managed=("$BIND_LINE" "$GROK_BOT_COMMENT" "$GROK_BOT_LINE" "$GROK_WEB_LINE")

  if bindings_satisfied "$BIND_LINE" "${grok[@]}"; then
    if has_duplicate_managed_lines "$BINDINGS" "${managed[@]}"; then
      if [[ $DRY_RUN -eq 1 ]]; then
        log "would back up $BINDINGS and remove duplicate binding lines"
      else
        backup_file "$BINDINGS"
        dedupe_managed_lines "$BINDINGS" "${managed[@]}"
        changed "removed duplicate bindings in $BINDINGS"
      fi
      HYPR_RELOAD=1
      maybe_reload_hyprland
      return 0
    fi
    log "bindings already present in $BINDINGS"
    return 0
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ -f $BINDINGS ]]; then
      log "would back up $BINDINGS"
    else
      log "would create $BINDINGS"
    fi
    log_missing_bindings "$BIND_LINE"
    log_missing_bindings "${grok[@]}"
    changed "Hyprland bindings in $BINDINGS"
    HYPR_RELOAD=1
    maybe_reload_hyprland
    return 0
  fi

  dir=$(dirname "$BINDINGS")
  mkdir -p -- "$dir"
  wrote=0
  if [[ -f $BINDINGS ]]; then
    backup_file "$BINDINGS"
    if dedupe_managed_lines "$BINDINGS" "${managed[@]}"; then
      changed "removed duplicate bindings in $BINDINGS"
      wrote=1
    fi
  else
    printf '%s\n' "-- Personal bindings. Loaded after Omarchy defaults." >"$BINDINGS"
    wrote=1
  fi
  if append_new_lines "$BINDINGS" "$BIND_LINE"; then
    changed "added SUPER + ALT + F in $BINDINGS"
    wrote=1
  fi
  if append_new_lines "$BINDINGS" "${grok[@]}"; then
    changed "added Grok bindings in $BINDINGS"
    wrote=1
  fi
  if [[ $wrote -eq 1 ]]; then
    HYPR_RELOAD=1
  fi
  maybe_reload_hyprland
}

bindings_satisfied() {
  local line
  [[ -f $BINDINGS ]] || return 1
  for line in "$@"; do
    grep -qxF -- "$line" "$BINDINGS" || return 1
  done
}

log_missing_bindings() {
  local line
  for line in "$@"; do
    if [[ -f $BINDINGS ]] && grep -qxF -- "$line" "$BINDINGS"; then
      continue
    fi
    log "would append to $BINDINGS: $line"
  done
}

backup_file() {
  local file=$1
  local bak stamp
  [[ -f $file ]] || return 0
  stamp=$(date +%Y%m%d-%H%M%S)
  bak="${file}.bak.${stamp}"
  if [[ -e $bak ]]; then
    bak="${bak}.$$"
  fi
  cp -a -- "$file" "$bak"
  log "backed up $file to $bak"
}

has_duplicate_managed_lines() {
  local file=$1
  shift
  local line want managed
  local -A seen=()
  [[ -f $file ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    managed=0
    for want in "$@"; do
      if [[ $line == "$want" ]]; then
        managed=1
        break
      fi
    done
    if [[ $managed -eq 1 ]]; then
      if [[ -n ${seen[$line]+x} ]]; then
        return 0
      fi
      seen[$line]=1
    fi
  done <"$file"
  return 1
}

dedupe_managed_lines() {
  local file=$1
  shift
  local tmp line want managed changed
  local -A seen=()
  changed=0
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n $line ]]; do
    managed=0
    for want in "$@"; do
      if [[ $line == "$want" ]]; then
        managed=1
        break
      fi
    done
    if [[ $managed -eq 1 ]]; then
      if [[ -n ${seen[$line]+x} ]]; then
        changed=1
        continue
      fi
      seen[$line]=1
    fi
    printf '%s\n' "$line" >>"$tmp"
  done <"$file"
  if [[ $changed -eq 1 ]]; then
    mv -f -- "$tmp" "$file"
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

append_new_lines() {
  local file=$1
  shift
  local line
  local -a missing=()
  for line in "$@"; do
    if [[ -f $file ]] && grep -qxF -- "$line" "$file"; then
      log "already present in $file: $line"
      continue
    fi
    missing+=("$line")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    return 1
  fi
  {
    printf '\n'
    printf '%s\n' "${missing[@]}"
  } >>"$file"
  return 0
}

hyprland_is_running() {
  if [[ -n ${HYPRLAND_INSTANCE_SIGNATURE:-} ]]; then
    return 0
  fi
  if command -v pgrep >/dev/null 2>&1 && pgrep -x Hyprland >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

maybe_reload_hyprland() {
  if [[ $HYPR_RELOAD -eq 0 ]]; then
    return 0
  fi
  if ! hyprland_is_running; then
    log "Hyprland is not running. Bindings apply on the next login."
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "dry-run: would run hyprctl reload"
    return 0
  fi
  if ! command -v hyprctl >/dev/null 2>&1; then
    log "hyprctl is not on PATH. Bindings apply on the next login."
    return 0
  fi
  if hyprctl reload; then
    HYPR_RELOADED=1
    changed "reloaded Hyprland"
  else
    log "WARNING: hyprctl reload failed. $BINDINGS was still updated."
  fi
}

reboot_reason() {
  local marker running dir kernel seen match
  marker="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/reboot-required"
  if [[ -f $marker ]]; then
    printf '%s\n' "Omarchy recorded $marker"
    return 0
  fi
  # Same idea as bin/omarchy-update-restart: a kernel package whose modules
  # are not the running kernel means the update wants a reboot.
  running=$(uname -r)
  seen=0
  match=0
  for dir in /usr/lib/modules/*; do
    [[ -f $dir/modules.builtin ]] || continue
    pacman -Qo "$dir/modules.builtin" >/dev/null 2>&1 || continue
    seen=1
    kernel=$(basename "$dir")
    if [[ $kernel == "$running" ]]; then
      match=1
      break
    fi
  done
  if [[ $seen -eq 1 && $match -eq 0 ]]; then
    printf '%s\n' "running kernel $running has no matching installed module tree"
    return 0
  fi
  return 1
}

# omarchy-tailscale-receive (Omarchy 4.6) runs `tailscale file get` as the
# login user. On failure it sleeps 10 seconds and retries. Taildrop answers
# "Access denied: file access denied" until that user is the operator.
# Tailscale's hint is `sudo tailscale set --operator=$USER`. In a root
# shell, $USER is root. LOGIN_USER is this playbook's account, and it is
# expanded before sudo so the operator is not root.
step_tailscale_operator() {
  local later state json prefs operator rc
  step "Tailscale operator"

  case $LOGIN_USER in
    "" | root | -*)
      die "refusing to set the Tailscale operator to '${LOGIN_USER:-}'"
      ;;
  esac

  printf -v later 'sudo tailscale set --operator=%q' "$LOGIN_USER"

  if ! command -v tailscale >/dev/null 2>&1; then
    log "tailscale is not on PATH. Skipping. When Tailscale is installed and the node is logged in, run: $later"
    return 0
  fi

  # status --json exits 0 even when the node is logged out. BackendState is
  # what says whether tailscaled is up and the node is logged in. Running and
  # Starting are the states tailscale itself treats as up. sudo -n is tried
  # first so a user who is not the operator yet can still read status.
  state=""
  json=""
  set +e
  json=$(sudo -n tailscale status --json 2>/dev/null)
  rc=$?
  if [[ $rc -ne 0 || -z $json ]]; then
    json=$(tailscale status --json 2>/dev/null)
    rc=$?
  fi
  set -e
  if [[ $rc -eq 0 && -n $json ]]; then
    state=$(jq -r '.BackendState // empty' <<<"$json" 2>/dev/null || true)
  fi
  unset json

  case $state in
    Running | Starting) ;;
    "")
      if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet tailscaled; then
        log "tailscaled is running, but the login state could not be read. Skipping. When the node is logged in, run: $later"
      else
        log "Tailscale is not up. Skipping. When tailscaled is running and the node is logged in, run: $later"
      fi
      return 0
      ;;
    *)
      log "Tailscale is not up (BackendState is ${state}). Skipping. When the node is logged in, run: $later"
      return 0
      ;;
  esac

  # `tailscale get operator` prints only the username. Older builds do not
  # have it. `tailscale debug prefs` is the fallback. That JSON includes the
  # node private key, so only OperatorUser is kept and the document is not
  # logged. A failed read still sets the operator: setting it again is harmless.
  operator=""
  set +e
  operator=$(sudo -n tailscale get operator 2>/dev/null)
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    operator=""
    prefs=""
    set +e
    prefs=$(sudo -n tailscale debug prefs 2>/dev/null)
    rc=$?
    set -e
    if [[ $rc -eq 0 && -n $prefs ]]; then
      operator=$(jq -r '.OperatorUser // empty' <<<"$prefs" 2>/dev/null || true)
      rc=0
    fi
    unset prefs
  fi

  if [[ $rc -eq 0 && $operator == "$LOGIN_USER" ]]; then
    log "Tailscale operator is already ${LOGIN_USER}"
    return 0
  fi

  if [[ $rc -ne 0 ]]; then
    log "Could not read the current Tailscale operator. Setting it to ${LOGIN_USER}."
  elif [[ -n $operator ]]; then
    log "Tailscale operator is ${operator}. Setting it to ${LOGIN_USER}."
  else
    log "Tailscale operator is unset. Setting it to ${LOGIN_USER}."
  fi

  run sudo tailscale set --operator="$LOGIN_USER"
  changed "set Tailscale operator to ${LOGIN_USER}"
}

step_summary() {
  local reason item
  step "Summary"
  if [[ ${#CHANGES[@]} -eq 0 ]]; then
    log "No changes."
  else
    log "Changes:"
    for item in "${CHANGES[@]}"; do
      log "  - $item"
    done
  fi
  if [[ $HYPR_RELOAD -eq 1 ]]; then
    if [[ $HYPR_RELOADED -eq 1 ]]; then
      log "Hyprland reload: hyprctl reload ran. A reboot is not required for bindings.lua."
    elif [[ $DRY_RUN -eq 1 ]]; then
      log "Hyprland reload: dry-run did not reload. A reboot is not required for bindings.lua."
    else
      log "Hyprland reload: bindings.lua changed. Hyprland was not reloaded. A reboot is not required for that file."
    fi
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "Reboot: not evaluated. omarchy update -y reports one when a real run needs it."
    return 0
  fi
  if reason=$(reboot_reason); then
    log "Reboot: yes. $reason"
    log "When you are ready: omarchy-system reboot"
  else
    log "Reboot: no marker and the running kernel matches an installed module tree."
  fi
}

step_is_security() {
  case $1 in
    step_rotate_credentials | step_remove_claude) return 0 ;;
    *) return 1 ;;
  esac
}

is_known_step() {
  local name=$1
  local item
  for item in "${STEP_ORDER[@]}"; do
    [[ $item == "$name" ]] && return 0
  done
  return 1
}

is_known_package() {
  local name=$1
  local item
  for item in "${PACKAGE_ORDER[@]}"; do
    [[ $item == "$name" ]] && return 0
  done
  return 1
}

step_chosen() {
  [[ -n ${STEP_SELECTED[$1]+x} ]]
}

trim_ws() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s\n' "$s"
}

parse_csv() {
  local raw=$1
  local flag=$2
  local -n _dest=$3
  local part trimmed
  local -a parts=()
  if [[ -z ${raw//[[:space:]]/} ]]; then
    die "--$flag needs a comma-separated list"
  fi
  IFS=',' read -r -a parts <<<"$raw"
  _dest=()
  for part in "${parts[@]}"; do
    trimmed=$(trim_ws "$part")
    if [[ -z $trimmed ]]; then
      die "--$flag contains an empty name"
    fi
    _dest+=("$trimmed")
  done
}

select_named_steps() {
  local name
  local -A seen=()
  STEP_SELECTED=()
  for name in "$@"; do
    if ! is_known_step "$name"; then
      die "unknown step: $name. Known steps: ${STEP_ORDER[*]}"
    fi
    if [[ -n ${seen[$name]+x} ]]; then
      die "duplicate step: $name"
    fi
    seen[$name]=1
  done
  for name in "${STEP_ORDER[@]}"; do
    if [[ -n ${seen[$name]+x} ]]; then
      STEP_SELECTED[$name]=1
    fi
  done
}

# True when the filter is exactly the historical package step, vlc excluded.
package_filter_is_default() {
  local name
  local -A seen=()
  local expected=0
  for name in "${PACKAGE_FILTER[@]}"; do
    if [[ -n ${seen[$name]+x} || $name == vlc ]]; then
      return 1
    fi
    seen[$name]=1
  done
  for name in "${PACKAGE_ORDER[@]}"; do
    [[ $name == vlc ]] && continue
    expected=$((expected + 1))
    [[ -n ${seen[$name]+x} ]] || return 1
  done
  [[ ${#PACKAGE_FILTER[@]} -eq $expected ]]
}

apply_package_filter() {
  if package_filter_is_default; then
    PACKAGE_SELECT=0
    PACKAGE_FILTER=()
    return 0
  fi
  PACKAGE_SELECT=1
}

select_named_packages() {
  local name
  local -A seen=()
  PACKAGE_FILTER=()
  for name in "$@"; do
    if ! is_known_package "$name"; then
      die "unknown package action: $name. Known actions: ${PACKAGE_ORDER[*]}"
    fi
    if [[ -n ${seen[$name]+x} ]]; then
      die "duplicate package action: $name"
    fi
    seen[$name]=1
    PACKAGE_FILTER+=("$name")
  done
  apply_package_filter
}

# Login password or any LUKS passphrase still equal to the public default.
# Uses the same checks as step_rotate_credentials and does not change them.
temporary_credentials_still_active() {
  local dev
  local -a luks_devs=()
  require_credential_tools
  ensure_sudo
  if user_password_is_temporary; then
    return 0
  fi
  collect_luks_devices luks_devs
  for dev in "${luks_devs[@]}"; do
    if luks_accepts_temp_passphrase "$dev"; then
      return 0
    fi
  done
  return 1
}

require_gum() {
  if ! command -v gum >/dev/null 2>&1; then
    die "gum is required to ask about each item. Omarchy ships gum; install it and run this again. This script does not install gum."
  fi
}

# Yes, No, or Skip. $1 is the header. $2 is the row the cursor starts on.
# Enter submits that row. Yes runs the item. No and Skip both leave that
# item and the caller continues. Esc cancels the run. A pipe cannot answer
# this: gum reads the terminal.
ask_security_choice() {
  local header=$1
  local highlight=$2
  local chosen rc
  case $highlight in
    Yes | No | Skip) ;;
    *) die "internal error: security highlight must be Yes, No, or Skip" ;;
  esac
  if [[ ! -r /dev/tty ]]; then
    die "this security question needs a terminal. Refusing to continue."
  fi
  if ! command -v gum >/dev/null 2>&1; then
    die "gum is required to ask this security question. Omarchy ships gum; install it and run this again. This script does not install gum."
  fi
  set +e
  chosen=$(
    gum choose --height 3 --header "$header" --selected "$highlight" \
      Yes No Skip </dev/tty
  )
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    if [[ ${MENU_DID_RUN:-0} -eq 1 ]]; then
      die "cancelled. Later items were not run."
    fi
    die "cancelled. No items ran."
  fi
  chosen=${chosen%$'\r'}
  case $chosen in
    Yes | No | Skip) SECURITY_ANSWER=$chosen ;;
    *) die "unexpected security choice: ${chosen:-empty}" ;;
  esac
}

describe_claude_removal() {
  local -a code_paths=() desktop_paths=()
  local path mise_config
  mise_config=$(claude_mise_config)
  claude_code_paths code_paths
  claude_desktop_paths desktop_paths
  log "Claude removal will:"
  log "  - disable the claude tool in $mise_config (that file is kept)"
  log "  - when mise is on PATH and a claude tool is installed: stop claude, then mise uninstall --all claude, then mise reshim"
  for path in "${code_paths[@]}"; do
    log "  - remove $path"
  done
  log "  - remove the claude-desktop package when it is installed"
  for path in "${desktop_paths[@]}"; do
    log "  - remove $path"
  done
}

# Skip starts highlighted, so Enter does not remove Claude.
confirm_claude_removal() {
  describe_claude_removal
  if [[ $DRY_RUN -eq 1 ]]; then
    log "dry-run: Yes still does not remove anything."
  fi
  log "Yes removes Claude. No and Skip leave it and continue. Esc cancels."
  log "Skip is highlighted. Claude is removed only when you choose Yes."
  ask_security_choice $'Remove Claude Code and Claude desktop?\nYes removes it. No and Skip leave it and continue. Esc cancels.' Skip
}

# Yes keeps the step. No and Skip drop it and continue.
# A --yes run never calls this.
gate_claude_removal() {
  step_chosen step_remove_claude || return 0
  confirm_claude_removal
  case $SECURITY_ANSWER in
    Yes) ;;
    No | Skip)
      unset 'STEP_SELECTED[step_remove_claude]'
      log "Skipped Claude removal."
      ;;
  esac
}

have_terminal() {
  # The /dev/tty node stays mode 0666 when this process has no controlling
  # terminal, so -r is not enough. Opening it fails in that case.
  ( : <>/dev/tty ) 2>/dev/null
}

# --packages limits which package rows the menu offers. With no flag, every
# package is offered, and vlc starts on Skip.
menu_offers_package() {
  local name=$1
  if [[ ${PACKAGES_SET:-0} -eq 0 ]]; then
    return 0
  fi
  if [[ $PACKAGE_SELECT -eq 0 ]]; then
    [[ $name != vlc ]]
    return
  fi
  package_wanted "$name"
}

item_highlight() {
  local kind=$1
  local name=$2
  if [[ $kind == step && $name == step_remove_claude ]]; then
    printf '%s\n' Skip
    return
  fi
  if [[ $kind == package && $name == vlc && ${PACKAGES_SET:-0} -eq 0 ]]; then
    printf '%s\n' Skip
    return
  fi
  printf '%s\n' Yes
}

plugin_blurb() {
  case $1 in
    matrix) printf '%s\n' "Matrix Screens in the tray, with the screensaver on." ;;
    pulse) printf '%s\n' "Pulse on the left of the bar." ;;
    plugin-manager) printf '%s\n' "Omarchy Plugin Manager on the right of the bar." ;;
    *) printf '%s\n' "$1" ;;
  esac
}

item_title() {
  local kind=$1
  local name=$2
  case $kind in
    step) printf '%s\n' "$name - $(step_blurb "$name")" ;;
    package) printf '%s\n' "$name - $(package_blurb "$name")" ;;
    plugin) printf '%s\n' "$name - $(plugin_blurb "$name")" ;;
    *) die "unknown menu kind: $kind" ;;
  esac
}

note_item_state() {
  local kind=$1
  local name=$2
  local id
  case $kind in
    package)
      if ! command -v pacman >/dev/null 2>&1; then
        log "$name: pacman is not on PATH. Choosing Yes still runs the package check."
        return
      fi
      if [[ $name == obsidian ]]; then
        if pkg_installed obsidian; then
          log "obsidian is installed. Choosing Yes removes it."
        else
          log "obsidian is not installed. Choosing Yes still checks."
        fi
        return
      fi
      if pkg_installed "$name"; then
        log "$name is already installed. Choosing Yes still runs the install check."
      else
        log "$name is not installed."
      fi
      ;;
    plugin)
      case $name in
        matrix) id=$MATRIX_ID ;;
        pulse) id=$PULSE_ID ;;
        plugin-manager) id=$PLUGIN_MANAGER_ID ;;
        *) id=$name ;;
      esac
      if plugin_installed "$id"; then
        log "$name is already installed. Choosing Yes still checks it."
      else
        log "$name is not installed."
      fi
      ;;
    step)
      log "$name checks current state before it changes anything."
      ;;
  esac
}

menu_item_needs_toolchain() {
  local kind=$1
  local name=$2
  case $kind in
    package | plugin) return 0 ;;
    step)
      case $name in
        step_update | step_rawmakase) return 0 ;;
      esac
      ;;
  esac
  return 1
}

selection_nonempty() {
  local name
  for name in "${STEP_ORDER[@]}"; do
    step_chosen "$name" && return 0
  done
  return 1
}

# A --steps run requires these only when a selected step calls them.
selection_needs_toolchain() {
  local name
  for name in step_update step_packages step_plugins step_rawmakase; do
    step_chosen "$name" && return 0
  done
  return 1
}

require_playbook_toolchain() {
  require_cmd omarchy
  require_cmd pacman
  require_cmd jq
  [[ -f /etc/pacman.conf ]] || die "/etc/pacman.conf is missing"
}

run_selected_steps() {
  local name
  local opened=0
  if ! selection_nonempty; then
    die "no steps selected. Nothing ran."
  fi
  # Same slot as a --yes run: credentials first, then the tool check, then
  # the rest. Unselected steps are skipped. Nothing here reorders the rest.
  if step_chosen step_rotate_credentials; then
    step_rotate_credentials
  fi
  for name in "${STEP_ORDER[@]}"; do
    [[ $name == step_rotate_credentials ]] && continue
    step_chosen "$name" || continue
    if [[ $opened -eq 0 ]]; then
      if selection_needs_toolchain; then
        require_playbook_toolchain
      fi
      opened=1
    fi
    "$name"
  done
}

ensure_toolchain_once() {
  [[ $TOOLCHAIN_READY -eq 1 ]] && return 0
  require_playbook_toolchain
  TOOLCHAIN_READY=1
}

run_one_package() {
  local name=$1
  local saved_select=$PACKAGE_SELECT
  local -a saved_filter=()
  if [[ ${#PACKAGE_FILTER[@]} -gt 0 ]]; then
    saved_filter=("${PACKAGE_FILTER[@]}")
  fi
  PACKAGE_SELECT=1
  PACKAGE_FILTER=("$name")
  step_packages
  PACKAGE_SELECT=$saved_select
  PACKAGE_FILTER=()
  if [[ ${#saved_filter[@]} -gt 0 ]]; then
    PACKAGE_FILTER=("${saved_filter[@]}")
  fi
}

run_menu_item() {
  local kind=$1
  local name=$2
  if menu_item_needs_toolchain "$kind" "$name"; then
    ensure_toolchain_once
  fi
  case $kind in
    step) "$name" ;;
    package) run_one_package "$name" ;;
    plugin)
      case $name in
        matrix) step "Matrix Screens" ;;
        pulse) step "Pulse" ;;
        plugin-manager) step "Omarchy Plugin Manager" ;;
      esac
      run_plugin "$name"
      ;;
    *) die "unknown menu kind: $kind" ;;
  esac
}

# One question per item, in script order. Packages and plugins are separate
# rows. Yes runs the item now. No and Skip leave it and continue. Esc stops
# before later items. Credential rotation is the first row.
run_item_menu() {
  local spec kind name title highlight header
  local -a specs=()
  require_gum
  if ! have_terminal; then
    die "a terminal is required to ask about each item. Re-run with --yes for the full unattended run."
  fi
  log "Each item asks Yes, No, or Skip."
  log "Yes does that item. No and Skip leave it and continue. Esc cancels."
  log "Checking whether the temporary password is still the login password or a LUKS passphrase."
  if temporary_credentials_still_active; then
    TEMP_CREDENTIALS_ACTIVE=1
    log "The temporary password is still active. Credential rotation is first. Yes is highlighted."
  else
    TEMP_CREDENTIALS_ACTIVE=0
    log "The temporary password is not the login password or a LUKS passphrase."
    log "Credential rotation is still first. It checks again and locks root when needed."
  fi

  specs+=(step:step_rotate_credentials)
  specs+=(step:step_update)
  specs+=(step:step_agents_nostarters)
  for name in "${PACKAGE_ORDER[@]}"; do
    if menu_offers_package "$name"; then
      specs+=("package:$name")
    fi
  done
  specs+=(step:step_remove_claude)
  specs+=(step:step_mpv)
  specs+=(step:step_default_apps)
  specs+=(plugin:matrix)
  specs+=(plugin:pulse)
  specs+=(plugin:plugin-manager)
  specs+=(step:step_rawmakase)
  specs+=(step:step_bindings)
  specs+=(step:step_tailscale_operator)
  specs+=(step:step_summary)

  for spec in "${specs[@]}"; do
    kind=${spec%%:*}
    name=${spec#*:}
    note_item_state "$kind" "$name"
    title=$(item_title "$kind" "$name")
    highlight=$(item_highlight "$kind" "$name")
    header="${title}"$'\n'"Yes does this item. No and Skip leave it and continue. Esc cancels."
    if [[ $kind == step && $name == step_rotate_credentials && $TEMP_CREDENTIALS_ACTIVE -eq 1 ]]; then
      header+=$'\n'"The temporary password is still active. Yes rotates it."
    fi
    if [[ $kind == step && $name == step_remove_claude ]]; then
      describe_claude_removal
      if [[ $DRY_RUN -eq 1 ]]; then
        log "dry-run: Yes still does not remove anything."
      fi
      header+=$'\n'"Skip is highlighted. Claude is removed only when you choose Yes."
    fi
    ask_security_choice "$header" "$highlight"
    case $SECURITY_ANSWER in
      Yes)
        run_menu_item "$kind" "$name"
        MENU_DID_RUN=1
        ;;
      No | Skip)
        log "Left out $name."
        if [[ $kind == step && $name == step_rotate_credentials && $TEMP_CREDENTIALS_ACTIVE -eq 1 ]]; then
          log "Credential rotation was not chosen. The temporary password stays in place."
        fi
        ;;
    esac
  done
  log "Menu finished."
}

parse_args() {
  local steps_raw="" packages_raw=""
  local steps_set=0 packages_set=0
  local -a step_names=() package_names=()
  while [[ $# -gt 0 ]]; do
    case $1 in
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --yes | --non-interactive)
        UNATTENDED=1
        shift
        ;;
      --interactive)
        INTERACTIVE=1
        shift
        ;;
      --steps)
        [[ $steps_set -eq 0 ]] || die "--steps was given twice"
        [[ $# -ge 2 ]] || die "--steps needs a comma-separated list of step names"
        steps_raw=$2
        steps_set=1
        shift 2
        ;;
      --steps=*)
        [[ $steps_set -eq 0 ]] || die "--steps was given twice"
        steps_raw=${1#--steps=}
        steps_set=1
        shift
        ;;
      --packages)
        [[ $packages_set -eq 0 ]] || die "--packages was given twice"
        [[ $# -ge 2 ]] || die "--packages needs a comma-separated list of package actions"
        packages_raw=$2
        packages_set=1
        shift 2
        ;;
      --packages=*)
        [[ $packages_set -eq 0 ]] || die "--packages was given twice"
        packages_raw=${1#--packages=}
        packages_set=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        die "unknown argument: $1"
        ;;
    esac
  done

  if [[ $packages_set -eq 1 ]]; then
    PACKAGES_SET=1
  fi
  if [[ $UNATTENDED -eq 1 && $INTERACTIVE -eq 1 ]]; then
    die "--yes and --interactive cannot be used together"
  fi
  if [[ $UNATTENDED -eq 1 && $steps_set -eq 1 ]]; then
    die "--yes and --steps cannot be used together"
  fi
  if [[ $INTERACTIVE -eq 1 && $steps_set -eq 1 ]]; then
    die "--interactive and --steps cannot be used together"
  fi
  if [[ $steps_set -eq 1 ]]; then
    RUN_MODE=steps
    parse_csv "$steps_raw" steps step_names
    select_named_steps "${step_names[@]}"
  elif [[ $UNATTENDED -eq 1 ]]; then
    RUN_MODE=full
  elif have_terminal; then
    RUN_MODE=menu
  elif [[ $INTERACTIVE -eq 1 ]]; then
    die "--interactive needs a terminal. Re-run with --yes for the full unattended run."
  elif [[ $DRY_RUN -eq 1 ]]; then
    RUN_MODE=full
  else
    die "a terminal is required to ask about each item. Re-run with --yes for the full unattended run, or with --dry-run to print that run."
  fi
  if [[ $packages_set -eq 1 ]]; then
    parse_csv "$packages_raw" packages package_names
    if [[ $RUN_MODE == steps ]] && ! step_chosen step_packages; then
      die "--packages needs step_packages in --steps"
    fi
    select_named_packages "${package_names[@]}"
  fi
}

main() {
  parse_args "$@"

  if [[ ${EUID} -eq 0 ]]; then
    die "Refusing to run as root. Run as the Omarchy user; sudo is used where needed."
  fi

  require_cmd sudo

  mkdir -p "$STATE_DIR"
  log ""
  log "==> post-install-omarchy-generic $(date -Is) dry_run=$DRY_RUN"

  if [[ $RUN_MODE == full ]]; then
    # Credential rotation is first. A machine still using the public default
    # must not wait on package commands before the password and passphrase change.
    step_rotate_credentials

    require_cmd omarchy
    require_cmd pacman
    require_cmd jq
    [[ -f /etc/pacman.conf ]] || die "/etc/pacman.conf is missing"

    step_update
    step_agents_nostarters
    step_packages
    step_remove_claude
    step_mpv
    step_default_apps
    step_plugins
    step_rawmakase
    step_bindings
    step_tailscale_operator
    step_summary
    return
  fi

  log "mode=$RUN_MODE"
  if [[ $RUN_MODE == menu ]]; then
    run_item_menu
    return
  fi
  gate_claude_removal
  if ! selection_nonempty; then
    die "no steps selected. Nothing ran."
  fi
  run_selected_steps
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
