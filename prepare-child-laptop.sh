#!/usr/bin/env bash
# Prepare an Omarchy laptop for a child.
# Idempotent: each step checks the current state and skips work that is done.
# Asks before every change. --dry-run prints the plan, prompts for nothing,
# and does not change the system.
#
# Requires root. A normal user is told that, and the script runs itself again
# with sudo. The root password is set with passwd, which does not echo it.
# This script never reads the password and never stores it.
#
# Out of scope, and not done here: BIOS settings, Secure Boot, a bootloader
# password, and installing software. Removing agent apps and agent plugins
# is in scope. Other installed software is left as it is.
#
# Omarchy sources this follows:
#   bin/omarchy-dns writes /etc/NetworkManager/conf.d/20-omarchy-dns.conf,
#   per-connection ipv4.dns and ipv6.dns, and /etc/systemd/resolved.conf.
#   install/config/firewall.sh sets UFW to deny incoming and allow outgoing.
#   manual/36-networking.md: NetworkManager, the panel, nmtui, omarchy network wifi.
#   bin/omarchy-network-wifi and shell/plugins/panels/network/Panel.qml call nmcli.
#   install/hardware/network.sh disables iwd and systemd-networkd.
#   NetworkManager allows uid 0 without consulting polkit.
# Uncomplicated Firewall:
#   https://wiki.archlinux.org/title/Uncomplicated_Firewall
# Cloudflare for Families (malware, phishing, and adult content):
#   1.1.1.3  1.0.0.3  2606:4700:4700::1113  2606:4700:4700::1003
#   https://developers.cloudflare.com/1.1.1.1/setup/#1.1.1.1-for-families

set -euo pipefail

DRY_RUN=0
CHILD_USER=""
CHANGES=()
UNDOS=()

HOSTS_FILE=/etc/hosts
HOSTS_BEGIN='# omarchy-child-laptop begin'
HOSTS_END='# omarchy-child-laptop end'
# The published list David named. It is the unified adware+malware file plus
# the fakenews, gambling, porn, and social extensions.
HOSTS_URL='https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/fakenews-gambling-porn-social/hosts'
HOSTS_TITLE='# Title: StevenBlack/hosts with the fakenews, gambling, porn and social extensions'
# Set from the download's SHA256 before the file is merged. A later run that
# downloads the same bytes sees this line and does not rewrite /etc/hosts.
HOSTS_STAMP=''
# Family filter. 1.1.1.1 is Cloudflare's unfiltered resolver and is not used.
FAMILY_IPV4='1.1.1.3 1.0.0.3'
FAMILY_IPV6='2606:4700:4700::1113 2606:4700:4700::1003'
NM_DNS_CONF=/etc/NetworkManager/conf.d/20-omarchy-dns.conf
RESOLVED_DROPIN=/etc/systemd/resolved.conf.d/omarchy-child-dns.conf
RESOLV_CONF=/etc/resolv.conf
# 00- sorts first among local polkit rules. 72- runs after systemd's
# 70-uaccess.rules and before 73-seat-late.rules, which grants the tag.
WIFI_POLKIT_RULE=/etc/polkit-1/rules.d/00-omarchy-child-wifi.rules
WIFI_UDEV_RULE=/etc/udev/rules.d/72-omarchy-child-rfkill.rules
WIFI_IWD_POLICY=/etc/dbus-1/system.d/omarchy-child-iwd.conf

# Outgoing allows. DHCP and DNS, plus the ports omarchy update and pacman use.
# 443/tcp is always included. 80/tcp is added in the firewall step only when an
# uncommented pacman Server line is http://. See the comment above step_firewall.
# shellcheck disable=SC2034
UFW_OUT_RULES=(
  '67/udp|udp|67|omarchy-child-dhcp'
  '68/udp|udp|68|omarchy-child-dhcp'
  '53/udp|udp|53|omarchy-child-dns'
  '53/tcp|tcp|53|omarchy-child-dns'
  '546/udp|udp|546|omarchy-child-dhcpv6'
  '547/udp|udp|547|omarchy-child-dhcpv6'
  '443/tcp|tcp|443|omarchy-child-https'
)

STATE_DIR="${XDG_STATE_HOME:-${HOME:-/root}/.local/state}/omarchy-playbook"
LOG_FILE="$STATE_DIR/prepare-child-laptop.log"

ROOT_CONFIRM='ROOT LOGIN WORKS'

usage() {
  cat <<EOF
Usage: ./prepare-child-laptop.sh [--dry-run]

  --dry-run    Print what a real run would ask and what it would change.
               Prompt for nothing. Change nothing.

Prepares an Omarchy laptop for a child. It asks before each change.
Run it as root, or as a user who can sudo: it will say so and re-run
with sudo. The firewall denies outgoing traffic except DHCP, DNS, and
the HTTP and HTTPS ports pacman and omarchy update need. Other ports,
including chat and sync, stay closed. Browsers use the same web ports,
so the hosts list and the family DNS are what still limit sites.

The account is whichever you pick. It is not assumed.

Steps:
  1. Set a root password with passwd (the password is not stored).
  2. Remove that account from sudo, after you have logged in as root
     on a text console. Refuses if that would remove the last admin path.
  3. Remove coding-agent CLIs, AI desktop apps, local model runtimes,
     and agent plugins for that account. One no skips only this step.
  4. Install the StevenBlack hosts list at
     https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/fakenews-gambling-porn-social/hosts
     Localhost and hostname lines in /etc/hosts are kept.
  5. Set Cloudflare for Families as the DNS resolver, in the place this
     machine actually gets DNS from.
  6. UFW: default outgoing deny. Allow DHCP, DNS, HTTPS, and HTTP when
     a pacman mirror uses it. Leave loopback. Keyserver, git, and SSH
     ports stay closed.
  7. Wi-Fi: that account cannot connect, switch, or disconnect. An
     existing connection stays up. Only root can connect or disconnect.
     Manual Ethernet changes from that account are blocked too, because
     NetworkManager uses one permission for both. A cable still connects.

Does not change BIOS settings, Secure Boot, or the bootloader, and does
not install packages. The agent step removes agent packages that are
already installed. It does not remove other software. Post-install locks
root. Do not run post-install again after this script has removed sudo:
that locks root and leaves no admin path.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '%s\n' "$*"
  if [[ $DRY_RUN -eq 0 && -n ${LOG_FILE:-} && -d ${STATE_DIR:-} ]]; then
    printf '%s\n' "$*" >>"$LOG_FILE"
  fi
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

note_undo() {
  UNDOS+=("$*")
}

have_cmd() {
  command -v "$1" >/dev/null 2>&1
}

need_tty() {
  [[ -r /dev/tty ]] || die "a terminal is required so this script can ask before it changes anything"
}

ask_yes_no() {
  local prompt=$1
  local answer
  need_tty
  while true; do
    printf '%s [y/n] ' "$prompt" >/dev/tty
    if ! IFS= read -r answer </dev/tty; then
      die "could not read an answer"
    fi
    case ${answer,,} in
      y | yes)
        log "Answered yes: $prompt"
        return 0
        ;;
      n | no)
        log "Answered no: $prompt"
        return 1
        ;;
    esac
    printf 'Answer y or n.\n' >/dev/tty
  done
}

# Backup path is stored in LAST_BACKUP. Logging stays on stdout, so this is
# not called inside a command substitution.
LAST_BACKUP=""
backup_file() {
  local file=$1
  local bak stamp
  LAST_BACKUP=""
  [[ -e $file ]] || return 0
  stamp=$(date +%Y%m%d-%H%M%S)
  bak="${file}.bak.${stamp}"
  if [[ -e $bak ]]; then
    bak="${bak}.$$"
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "would back up $file to $bak"
    LAST_BACKUP=$bak
    return 0
  fi
  cp -a -- "$file" "$bak"
  log "backed up $file to $bak"
  LAST_BACKUP=$bak
}

valid_user_name() {
  local name=$1
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_-]*\$?$ ]]
}

list_passwd() {
  if have_cmd getent; then
    getent passwd
  elif [[ -r /etc/passwd ]]; then
    cat /etc/passwd
  fi
}

# Human accounts are uid 1000 through 65533. nobody is 65534.
collect_human_users() {
  local name _uid rest
  HUMAN_USERS=()
  while IFS=: read -r name _ _uid rest; do
    [[ -n $name ]] || continue
    [[ $_uid =~ ^[0-9]+$ ]] || continue
    if (( _uid >= 1000 && _uid < 65534 )); then
      HUMAN_USERS+=("$name")
    fi
  done < <(list_passwd || true)
}

user_exists() {
  local name=$1
  local found="" line
  while IFS=: read -r line; do
    [[ ${line%%:*} == "$name" ]] && found=1
  done < <(list_passwd || true)
  [[ -n $found ]]
}

primary_group() {
  local name=$1
  if have_cmd id && id -gn "$name" >/dev/null 2>&1; then
    id -gn "$name"
    return 0
  fi
  # Third field of the group entry whose gid matches passwd.
  local gid
  gid=$(list_passwd | awk -F: -v u="$name" '$1 == u { print $4; exit }')
  [[ -n $gid ]] || return 1
  if have_cmd getent; then
    getent group "$gid" | awk -F: 'NR == 1 { print $1; exit }'
  else
    awk -F: -v g="$gid" '$3 == g { print $1; exit }' /etc/group
  fi
}

user_in_group() {
  local name=$1 group=$2
  local groups
  if ! have_cmd id; then
    return 1
  fi
  # %#gid in sudoers is a numeric group, not a name.
  if [[ $group =~ ^[0-9]+$ ]]; then
    groups=$(id -G "$name" 2>/dev/null || true)
  else
    groups=$(id -nG "$name" 2>/dev/null || true)
  fi
  [[ " $groups " == *" $group "* ]]
}

root_passwd_state() {
  local status
  if ! have_cmd passwd; then
    printf 'unknown\n'
    return 0
  fi
  if ! status=$(passwd -S root 2>/dev/null); then
    printf 'unknown\n'
    return 0
  fi
  awk 'NF >= 2 { print $2; exit }' <<<"$status"
}

unit_active() {
  local unit=$1
  have_cmd systemctl || return 1
  systemctl is-active --quiet "$unit" 2>/dev/null
}

# --- sudoers -----------------------------------------------------------------
# The editor is Python so a comma-separated grant can lose one user without
# the rest of the line being commented out. visudo -c runs before the result
# is kept. Includes outside /etc/sudoers and /etc/sudoers.d are not edited.

sudoers_tool() {
  local mode=$1 etcdir=$2 user=$3 dest=$4 comment_all=${5:-0}
  have_cmd python3 || return 127
  python3 - "$mode" "$etcdir" "$user" "$dest" "$comment_all" <<'PY'
import os
import re
import sys

mode, etcdir, user, dest, comment_all = sys.argv[1:6]
comment_all = comment_all == "1"
etcdir = os.path.abspath(etcdir)
mark = "# omarchy-child-laptop: removed"

if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*\$?", user):
    print("refusing an unexpected account name", file=sys.stderr)
    raise SystemExit(1)


def allowed(path):
    path = os.path.abspath(path)
    sudoers = os.path.join(etcdir, "sudoers")
    dropin = os.path.join(etcdir, "sudoers.d") + os.sep
    return path == sudoers or path.startswith(dropin)


def sudo_reads(path):
    base = os.path.basename(path)
    if base.startswith(".") or base.endswith("~") or "." in base:
        return False
    return True


def strip_inline_comment(line):
    quote = None
    i = 0
    while i < len(line):
        c = line[i]
        if quote:
            if c == quote:
                quote = None
            i += 1
            continue
        if c in "\"'":
            quote = c
            i += 1
            continue
        if c == "#" and not line[i:].startswith("#include"):
            return line[:i].rstrip()
        i += 1
    return line.rstrip()


def join_continuations(text):
    physical = text.split("\n")
    logical = []
    buf = ""
    quoting = None
    for raw in physical:
        line = raw
        if line.endswith("\r"):
            line = line[:-1]
        buf += line
        # A trailing backslash continues the line. Ignore one inside quotes.
        quote = quoting
        for c in line:
            if quote:
                if c == quote:
                    quote = None
                continue
            if c in "\"'":
                quote = c
        quoting = quote
        if quote is None and len(line) >= 1 and line.endswith("\\") and not line.endswith("\\\\"):
            buf = buf[:-1]
            continue
        logical.append(buf)
        buf = ""
    if buf:
        logical.append(buf)
    return logical


def split_eq(line):
    quote = None
    for i, c in enumerate(line):
        if quote:
            if c == quote:
                quote = None
            continue
        if c in "\"'":
            quote = c
            continue
        if c == "=":
            return line[:i], line[i:]
    return None, None


USER_HOST = re.compile(r"^(\S+(?:\s*,\s*\S+)*)\s+(\S+(?:\s*,\s*\S+)*)$")
ALIAS = re.compile(
    r"^(User_Alias|Runas_Alias|Host_Alias|Cmnd_Alias)\s+(\S+)\s*=\s*(.*)$",
    re.IGNORECASE,
)
DEFAULTS = re.compile(r"^Defaults(?:[@!:]\S*)?(?:\s+|$)", re.IGNORECASE)
# sudo 1.9 accepts @include and @includedir. Older files use #include.
INCLUDE = re.compile(r"^[@#]include(dir)?\s+(\S+)\s*$")


def csv_tokens(text):
    return [part.strip() for part in text.split(",") if part.strip()]


def is_negated(token):
    return token.startswith("!")


def mentions_user(text):
    return re.search(r"(?<![A-Za-z0-9_])" + re.escape(user) + r"(?![A-Za-z0-9_])", text) is not None


class FileDoc:
    def __init__(self, path, text):
        self.path = path
        self.original = text
        self.lines = join_continuations(text)
        self.output = list(self.lines)
        self.editable = True


def read_file(path):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()


docs = {}
problems = []
queue = []
sudoers_path = os.path.join(etcdir, "sudoers")
if os.path.isfile(sudoers_path) and allowed(sudoers_path):
    queue.append(sudoers_path)
else:
    problems.append("missing\t" + sudoers_path)

seen = set()
while queue:
    path = os.path.abspath(queue.pop(0))
    if path in seen:
        continue
    seen.add(path)
    if not os.path.isfile(path):
        problems.append("missing\t" + path)
        continue
    if os.path.basename(path) != "sudoers" and not sudo_reads(path):
        continue
    real = os.path.realpath(path)
    # A symlink that leaves /etc/sudoers or /etc/sudoers.d is read, so a grant
    # there is visible, and it is not edited.
    can_edit = allowed(path) and allowed(real)
    try:
        text = read_file(path)
    except OSError as exc:
        problems.append("unreadable\t" + path + "\t" + str(exc))
        continue
    doc = FileDoc(path, text)
    doc.editable = can_edit
    docs[path] = doc
    for line in doc.lines:
        body = strip_inline_comment(line).strip()
        match = INCLUDE.match(body)
        if not match:
            continue
        target = match.group(2).strip("\"'")
        if not os.path.isabs(target):
            target = os.path.join(os.path.dirname(path), target)
        if match.group(1):
            if os.path.isdir(target):
                for name in sorted(os.listdir(target)):
                    child = os.path.join(target, name)
                    if os.path.isfile(child) and sudo_reads(child):
                        queue.append(child)
            continue
        queue.append(target)


def classify(line):
    body = strip_inline_comment(line).strip()
    if not body or body.startswith("#"):
        return ("blank",)
    inc = INCLUDE.match(body)
    if inc:
        return ("include",)
    if DEFAULTS.match(body):
        return ("defaults",)
    alias = ALIAS.match(body)
    if alias:
        kind, name, members = alias.group(1), alias.group(2), alias.group(3)
        return ("alias", kind, name, csv_tokens(members))
    left, right = split_eq(body)
    if left is None:
        return ("other", body)
    match = USER_HOST.match(left.strip())
    if not match:
        return ("other", body)
    users = csv_tokens(match.group(1))
    hosts = csv_tokens(match.group(2))
    return ("spec", users, hosts, right, left.strip(), body)


# Alias name -> member tokens, from User_Alias only.
alias_members = {}
for doc in docs.values():
    for line in doc.lines:
        kind = classify(line)
        if kind[0] == "alias" and kind[1].lower() == "user_alias":
            alias_members.setdefault(kind[2], [])
            alias_members[kind[2]].extend(kind[3])


def alias_contains_user(name, stack=None):
    if stack is None:
        stack = set()
    if name in stack:
        return False
    stack.add(name)
    for token in alias_members.get(name, []):
        if is_negated(token):
            continue
        if token == user:
            return True
        if token in alias_members and alias_contains_user(token, stack):
            return True
    return False


report = []
for problem in problems:
    report.append(problem)

for path in sorted(docs):
    doc = docs[path]
    for index, line in enumerate(doc.lines, start=1):
        kind = classify(line)
        if kind[0] == "alias" and kind[1].lower() == "user_alias":
            if user in kind[3]:
                report.append(f"alias\t{path}\t{index}\t{kind[2]}\t{line.strip()}")
                if not doc.editable:
                    report.append(f"outside-grant\t{path}\t{index}\t{line.strip()}")
        elif kind[0] == "spec":
            users = kind[1]
            for token in users:
                if is_negated(token):
                    continue
                if token == "ALL":
                    report.append(f"all-users\t{path}\t{index}\t{line.strip()}")
                elif token.startswith("%"):
                    group = token[1:]
                    if group.startswith(":") or group.startswith("#"):
                        group = group[1:]
                    report.append(f"group\t{group}\t{path}\t{index}")
                elif token in alias_members:
                    if alias_contains_user(token):
                        report.append(f"grant\t{path}\t{index}\t{line.strip()}")
                        if not doc.editable:
                            report.append(f"outside-grant\t{path}\t{index}\t{line.strip()}")
                    for member in alias_members.get(token, []):
                        if not is_negated(member) and member != "ALL" and not member.startswith("%"):
                            report.append(f"principal\t{member}")
                else:
                    report.append(f"principal\t{token}")
                    if token == user:
                        report.append(f"grant\t{path}\t{index}\t{line.strip()}")
                        if not doc.editable:
                            report.append(f"outside-grant\t{path}\t{index}\t{line.strip()}")
        elif kind[0] == "other" and mentions_user(kind[1]):
            report.append(f"unparsed\t{path}\t{index}\t{line.strip()}")
        elif kind[0] == "defaults" and mentions_user(strip_inline_comment(line)):
            report.append(f"defaults\t{path}\t{index}\t{line.strip()}")

unparsed = [
    item
    for item in report
    if item.startswith(("unparsed\t", "outside-grant\t", "unreadable\t", "missing\t"))
]

if mode == "report":
    os.makedirs(os.path.dirname(os.path.abspath(dest)) or ".", exist_ok=True)
    with open(dest, "w", encoding="utf-8") as fh:
        for item in report:
            fh.write(item + "\n")
    raise SystemExit(2 if unparsed else 0)

if unparsed:
    with open(os.path.join(dest, "manifest"), "w", encoding="utf-8") as fh:
        for item in report:
            fh.write(item + "\n")
    raise SystemExit(2)

# Which aliases become empty once the account is removed, so specs that
# mention only that alias can be retired with it.
retired = set()
for name, members in alias_members.items():
    kept = [token for token in members if token != user]
    if user in members and not kept:
        retired.add(name)


def rebuild_spec(users, hosts, right):
    if not users:
        return None
    left = ", ".join(users) + " " + ", ".join(hosts)
    if right.startswith("="):
        return left + right
    return left + " " + right


changed_paths = []
for path in sorted(docs):
    doc = docs[path]
    if not doc.editable:
        continue
    new_lines = []
    changed = False
    for line in doc.lines:
        kind = classify(line)
        if kind[0] == "alias" and kind[1].lower() == "user_alias" and user in kind[3]:
            kept = [token for token in kind[3] if token != user]
            if not kept:
                new_lines.append(f"{mark} {user}: {line.strip()}")
            else:
                new_lines.append(f"{kind[1]} {kind[2]} = " + ", ".join(kept))
            changed = True
            continue
        if kind[0] == "spec":
            users = []
            touched = False
            for token in kind[1]:
                drop = False
                if token == user:
                    drop = True
                elif token in retired:
                    drop = True
                elif comment_all and token == "ALL":
                    drop = True
                if drop:
                    touched = True
                    continue
                users.append(token)
            if touched:
                rebuilt = rebuild_spec(users, kind[2], kind[3].strip())
                if rebuilt is None:
                    new_lines.append(f"{mark} {user}: {line.strip()}")
                else:
                    new_lines.append(rebuilt)
                changed = True
                continue
        new_lines.append(line)
    if not changed:
        continue
    text = "\n".join(new_lines)
    if doc.original.endswith("\n") or text != "":
        if not text.endswith("\n"):
            text += "\n"
    for directive in ("#includedir", "@includedir"):
        if directive in doc.original and directive not in text:
            print(f"refusing to drop {directive} from {path}", file=sys.stderr)
            raise SystemExit(1)
    if text.strip() == "":
        print(f"refusing to empty {path}", file=sys.stderr)
        raise SystemExit(1)
    rel = os.path.relpath(path, etcdir)
    target = os.path.join(dest, "files", rel)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with open(target, "w", encoding="utf-8") as fh:
        fh.write(text)
    changed_paths.append(rel)

manifest = os.path.join(dest, "manifest")
os.makedirs(dest, exist_ok=True)
with open(manifest, "w", encoding="utf-8") as fh:
    for item in report:
        fh.write(item + "\n")
    for rel in changed_paths:
        fh.write("wrote\t" + rel + "\n")
raise SystemExit(0)
PY
}

report_has() {
  local file=$1 prefix=$2
  [[ -f $file ]] || return 1
  awk -F '\t' -v p="$prefix" '$1 == p { found = 1 } END { exit found ? 0 : 1 }' "$file"
}

# --- accounts ----------------------------------------------------------------

step_pick_user() {
  step "Child account"
  collect_human_users
  if [[ ${#HUMAN_USERS[@]} -eq 0 ]]; then
    log "No regular account (uid 1000-65533) was found."
    if [[ $DRY_RUN -eq 0 ]]; then
      die "There is no account to prepare. Nothing was changed."
    fi
    return 0
  fi
  local name groups
  log "Regular accounts on this machine:"
  for name in "${HUMAN_USERS[@]}"; do
    groups=""
    if have_cmd id; then
      groups=$(id -nG "$name" 2>/dev/null || true)
    fi
    log "  $name${groups:+  groups: $groups}"
  done
  if [[ $DRY_RUN -eq 1 ]]; then
    log "A real run asks which of these is the child. It does not assume."
    return 0
  fi
  local answer=""
  need_tty
  while true; do
    printf 'Which account is the child? Type the name: ' >/dev/tty
    if ! IFS= read -r answer </dev/tty; then
      die "could not read the account name"
    fi
    if ! valid_user_name "$answer" || ! user_exists "$answer"; then
      printf 'That is not one of the accounts listed above.\n' >/dev/tty
      continue
    fi
    if [[ $answer == root ]]; then
      printf 'root is the admin account, not the child.\n' >/dev/tty
      continue
    fi
    local found=0 name
    for name in "${HUMAN_USERS[@]}"; do
      [[ $name == "$answer" ]] && found=1
    done
    if [[ $found -eq 0 ]]; then
      printf 'That account is not a regular login (uid 1000-65533).\n' >/dev/tty
      continue
    fi
    if ask_yes_no "Use $answer as the child account?"; then
      CHILD_USER=$answer
      log "Child account: $CHILD_USER"
      if [[ -n ${SUDO_USER:-} && $SUDO_USER == "$CHILD_USER" ]]; then
        log "This script was started by $SUDO_USER. After sudo is removed, that login cannot run sudo. Root is the admin path."
      fi
      return 0
    fi
  done
}

step_root_password() {
  step "Root password"
  local state
  state=$(root_passwd_state)
  log "The root account is how you administer the laptop after the child loses sudo."
  log "passwd -S root reports: ${state}."
  log "P means root has a usable password. L or LK means locked. NP means no password."
  log "Post-install locks root with: passwd -l root"
  log "This step runs passwd root, which asks twice and does not echo. The password is not written to the log or to a file."
  log "Do not run post-install again after sudo is removed. That locks root and leaves no admin path."
  if [[ $state == unknown ]]; then
    log "The root password status could not be read."
    if [[ $DRY_RUN -eq 1 ]]; then
      log "A real run needs passwd so it can set a root password."
      return 0
    fi
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ $state == P ]]; then
      log "Would ask whether to replace the existing root password."
    else
      log "Would ask to set a root password with passwd root."
    fi
    changed "set a root password with passwd root"
    note_undo "Root password: passwd -l root locks the account again (that is what post-install does). passwd root replaces the password. The password itself is not stored anywhere by this script."
    return 0
  fi
  if ! have_cmd passwd; then
    die "passwd is not available, so a root password cannot be set"
  fi
  local prompt="Set a root password now?"
  if [[ $state == P ]]; then
    prompt="Root already has a usable password. Replace it?"
  fi
  if ! ask_yes_no "$prompt"; then
    log "Root password left unchanged."
    if [[ $state != P ]]; then
      log "Root still has no usable password. The sudo step will refuse to remove sudo."
    fi
    return 0
  fi
  need_tty
  log "passwd root will prompt for the new password twice. It is not stored."
  if ! passwd root </dev/tty; then
    die "passwd root did not set a password. No sudo change was made."
  fi
  state=$(root_passwd_state)
  if [[ $state != P ]]; then
    die "root still has no usable password (passwd -S reports ${state}). No sudo change was made."
  fi
  changed "set a root password (not stored)"
  note_undo "Root password: passwd -l root locks root again. passwd root sets a different password. This script did not keep a copy."
  log "Root now has a usable password. Test it on a text console before sudo is removed."
}

# Remaining admins after the planned removal. Root's own sudoers line is not
# an admin path: root needs a usable password, which is checked separately.
other_admins_remain() {
  local report=$1 drop_all=$2
  local kind a
  local -A groups=()
  local -A principals=()
  local name group
  [[ -f $report ]] || return 1
  while IFS=$'\t' read -r kind a _rest || [[ -n ${kind:-} ]]; do
    [[ -n $kind ]] || continue
    case $kind in
      group) groups[$a]=1 ;;
      principal) principals[$a]=1 ;;
    esac
  done <"$report"
  if [[ $drop_all -eq 0 ]] && report_has "$report" all-users; then
    # ALL grants every account. Another human login would still have sudo
    # if that line is left in place.
    for name in "${HUMAN_USERS[@]}"; do
      [[ -n $CHILD_USER && $name == "$CHILD_USER" ]] && continue
      return 0
    done
  fi
  for name in "${!principals[@]}"; do
    [[ $name == root || $name == ALL ]] && continue
    [[ -n $CHILD_USER && $name == "$CHILD_USER" ]] && continue
    if user_exists "$name"; then
      return 0
    fi
  done
  if [[ -z $CHILD_USER ]]; then
    return 1
  fi
  for group in "${!groups[@]}"; do
    for name in "${HUMAN_USERS[@]}"; do
      [[ $name == "$CHILD_USER" ]] && continue
      if user_in_group "$name" "$group"; then
        return 0
      fi
    done
  done
  return 1
}

child_has_sudo() {
  local report=$1
  local group
  report_has "$report" grant && return 0
  report_has "$report" alias && return 0
  report_has "$report" all-users && return 0
  if report_has "$report" group && [[ -n $CHILD_USER ]]; then
    while IFS=$'\t' read -r kind group _rest; do
      [[ $kind == group ]] || continue
      if user_in_group "$CHILD_USER" "$group"; then
        return 0
      fi
    done <"$report"
  fi
  if [[ -n $CHILD_USER ]] && user_in_group "$CHILD_USER" wheel; then
    return 0
  fi
  return 1
}

install_sudoers_result() {
  local dest=$1
  local rel src file mode dir tmp pair bak
  local -a installed=()
  local -a backups=()
  while IFS=$'\t' read -r kind rel || [[ -n ${kind:-} ]]; do
    [[ $kind == wrote ]] || continue
    src="$dest/files/$rel"
    file="/etc/$rel"
    [[ -f $src && -f $file ]] || die "sudoers result is missing for $file. Nothing was installed."
    backup_file "$file"
    [[ -n $LAST_BACKUP && -f $LAST_BACKUP ]] || die "could not back up $file. It was not changed."
    backups+=("$file|$LAST_BACKUP")
    mode=$(stat -c %a -- "$file")
    dir=$(dirname -- "$file")
    tmp="$dir/.omarchy-child-new.$$"
    cp -a -- "$src" "$tmp"
    chmod "$mode" -- "$tmp"
    chown --reference="$file" -- "$tmp"
    mv -f -- "$tmp" "$file"
    installed+=("$file")
  done <"$dest/manifest"
  if [[ ${#installed[@]} -eq 0 ]]; then
    return 0
  fi
  if ! have_cmd visudo || ! visudo -c; then
    log "visudo -c failed. Restoring the sudoers files from the backups just written."
    for pair in "${backups[@]}"; do
      file=${pair%%|*}
      bak=${pair#*|}
      cp -a -- "$bak" "$file"
      log "restored $file from $bak"
    done
    if have_cmd visudo && ! visudo -c; then
      die "visudo -c still fails after the restore. The .bak copies listed above are the originals."
    fi
    die "sudoers was restored because visudo -c rejected the edit. The wheel group was not changed."
  fi
  for file in "${installed[@]}"; do
    changed "updated $file"
  done
  for pair in "${backups[@]}"; do
    file=${pair%%|*}
    bak=${pair#*|}
    note_undo "Sudoers: restore $file from $bak"
  done
  log "visudo -c accepted the sudoers files."
}

step_sudo() {
  step "Remove sudo from the child account"
  log "Omarchy grants sudo through the wheel group (%wheel in sudoers) and through files in /etc/sudoers.d."
  log "Those drop-in files are mostly %wheel NOPASSWD rules for specific Omarchy commands, not per-user grants."
  log "This step removes the child from wheel and from any direct user grant in /etc/sudoers and /etc/sudoers.d."
  log "It does not edit a %group rule that other accounts still use."
  if [[ $DRY_RUN -eq 1 && -z $CHILD_USER ]]; then
    if [[ ${#HUMAN_USERS[@]} -eq 0 ]]; then
      log "No child account to remove from sudo."
      return 0
    fi
    local name
    for name in "${HUMAN_USERS[@]}"; do
      log "Would inspect sudo for $name (wheel: $(user_in_group "$name" wheel && printf yes || printf no))."
    done
  fi
  if [[ -z $CHILD_USER ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      log "A real run removes sudo only for the account you pick, and only after a root login on a text console."
      log "It refuses when root has no usable password and no other account can sudo."
      changed "remove the chosen account from wheel and from direct sudoers grants"
      note_undo "Sudo: gpasswd -a ACCOUNT wheel puts the account back in wheel. Restore /etc/sudoers and /etc/sudoers.d from the .bak copies this step writes."
      return 0
    fi
    log "No child account was selected. Sudo was not changed."
    return 0
  fi
  if ! have_cmd python3; then
    log "python3 is not available, so sudoers cannot be read safely."
    if [[ $DRY_RUN -eq 1 ]]; then
      return 0
    fi
    die "python3 is required to edit sudoers without removing another account's grant"
  fi
  local work report rc
  work=$(mktemp -d)
  report="$work/report"
  set +e
  sudoers_tool report /etc "$CHILD_USER" "$report" 0
  rc=$?
  set -e
  if [[ $rc -eq 127 ]]; then
    rm -rf -- "$work"
    if [[ $DRY_RUN -eq 1 ]]; then
      log "python3 could not read sudoers. A real run stops rather than guess."
      return 0
    fi
    die "python3 failed while reading sudoers"
  fi
  if [[ -f $report ]]; then
    log "Sudoers report for $CHILD_USER:"
    local line
    while IFS= read -r line || [[ -n $line ]]; do
      log "  $line"
    done <"$report"
  fi
  if [[ $rc -eq 2 ]]; then
    log "A sudoers line mentions $CHILD_USER and was not understood, a file that sudo would read could not be read, or a grant lives outside /etc/sudoers and /etc/sudoers.d."
    log "Sudo was not changed. Fix that line and run this script again."
    rm -rf -- "$work"
    if [[ $DRY_RUN -eq 0 ]]; then
      die "refusing to remove sudo while a sudoers grant could not be read"
    fi
    return 0
  fi
  if [[ $rc -ne 0 ]]; then
    rm -rf -- "$work"
    die "could not read sudoers (exit $rc)"
  fi

  local in_wheel=0
  if user_in_group "$CHILD_USER" wheel; then
    in_wheel=1
    log "$CHILD_USER is in the wheel group."
  else
    log "$CHILD_USER is not in the wheel group."
  fi

  local -a extra_groups=()
  local kind group seen_group
  while IFS=$'\t' read -r kind group _rest || [[ -n ${kind:-} ]]; do
    [[ $kind == group ]] || continue
    [[ $group == wheel ]] && continue
    seen_group=0
    local existing
    if [[ ${#extra_groups[@]} -gt 0 ]]; then
      for existing in "${extra_groups[@]}"; do
        [[ $existing == "$group" ]] && seen_group=1
      done
    fi
    [[ $seen_group -eq 1 ]] && continue
    if user_in_group "$CHILD_USER" "$group"; then
      extra_groups+=("$group")
    fi
  done <"$report"

  local has_direct=0
  if report_has "$report" grant || report_has "$report" alias; then
    has_direct=1
  fi
  local has_all=0
  if report_has "$report" all-users; then
    has_all=1
    log "A sudoers rule grants ALL. That includes $CHILD_USER and every other account."
  fi

  if [[ $in_wheel -eq 0 && $has_direct -eq 0 && $has_all -eq 0 && ${#extra_groups[@]} -eq 0 ]]; then
    log "$CHILD_USER already has no wheel membership and no direct sudoers grant."
    rm -rf -- "$work"
    return 0
  fi

  if ! child_has_sudo "$report" && [[ $in_wheel -eq 0 ]]; then
    log "$CHILD_USER already cannot use sudo through wheel or a direct grant."
    rm -rf -- "$work"
    return 0
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    log "Would ask you to log in as root on a text console (Ctrl+Alt+F3) and type: $ROOT_CONFIRM"
    log "Would remove $CHILD_USER from wheel if present, and drop direct grants in sudoers."
    if [[ ${#extra_groups[@]} -gt 0 ]]; then
      log "Would also remove $CHILD_USER from: ${extra_groups[*]}"
    fi
    if [[ $has_all -eq 1 ]]; then
      log "Would ask separately before commenting an ALL rule, because that rule covers every account."
    fi
    local state
    state=$(root_passwd_state)
    if [[ $state != P ]] && ! other_admins_remain "$report" 0; then
      log "Would refuse: root has no usable password and no other account can sudo. That is the last admin path."
    fi
    changed "remove sudo from $CHILD_USER"
    note_undo "Sudo: gpasswd -a $CHILD_USER wheel. Restore any /etc/sudoers or /etc/sudoers.d file from the .bak copy written beside it."
    rm -rf -- "$work"
    return 0
  fi

  local drop_all=0
  if [[ $has_all -eq 1 ]]; then
    log "Commenting an ALL rule takes that sudo grant away from every account, not only $CHILD_USER."
    if ask_yes_no "Comment out sudoers rules that grant ALL?"; then
      drop_all=1
    else
      log "ALL rules will be left in place. $CHILD_USER can still sudo through them."
    fi
  fi

  log "Planned: remove wheel membership, remove direct sudoers grants for $CHILD_USER."
  if [[ ${#extra_groups[@]} -gt 0 ]]; then
    log "Also remove $CHILD_USER from these sudo groups: ${extra_groups[*]}"
  fi
  if ! ask_yes_no "Remove sudo from $CHILD_USER now?"; then
    log "Sudo was left unchanged."
    rm -rf -- "$work"
    return 0
  fi

  local state
  state=$(root_passwd_state)
  local another_admin=0
  if other_admins_remain "$report" "$drop_all"; then
    another_admin=1
  fi
  if [[ $state != P && $another_admin -eq 0 ]]; then
    rm -rf -- "$work"
    die "Refusing to remove sudo from $CHILD_USER. Root has no usable password and no other account can sudo. That would remove the last admin path."
  fi
  if [[ $state != P ]]; then
    log "Root has no usable password, so a root login cannot be the recovery path yet."
    log "Other accounts can still sudo. Set a root password, test it, and run this script again. Sudo was not changed."
    rm -rf -- "$work"
    return 0
  fi

  log "Confirm root can log in before $CHILD_USER loses sudo."
  log "Switch to a text console with Ctrl+Alt+F3, log in as root, then return with Ctrl+Alt+F1 or Ctrl+Alt+F2."
  log "SSH does not count. The test is a local console, because that still works if the network is wrong."
  log "Type $ROOT_CONFIRM if that login worked. Anything else leaves sudo in place."
  need_tty
  local typed=""
  printf 'Confirmation: ' >/dev/tty
  if ! IFS= read -r typed </dev/tty; then
    typed=""
  fi
  if [[ $typed != "$ROOT_CONFIRM" ]]; then
    log "The confirmation did not match. Sudo was not changed."
    rm -rf -- "$work"
    return 0
  fi
  unset typed
  log "Root login confirmation matched."

  state=$(root_passwd_state)
  if [[ $state != P && $another_admin -eq 0 ]]; then
    rm -rf -- "$work"
    die "Refusing to remove sudo from $CHILD_USER. Root no longer has a usable password, and no other account can sudo."
  fi
  if [[ $state != P ]]; then
    log "Root no longer has a usable password. Sudo was not changed."
    rm -rf -- "$work"
    return 0
  fi

  local out rc
  out="$work/out"
  mkdir -p -- "$out"
  set +e
  sudoers_tool apply /etc "$CHILD_USER" "$out" "$drop_all"
  rc=$?
  set -e
  if [[ $rc -ne 0 ]]; then
    log "sudoers was not edited (editor exit $rc)."
    rm -rf -- "$work"
    die "sudoers was left unchanged because the edit could not be prepared"
  fi
  if [[ -f $out/manifest ]] && grep -q $'^wrote\t' "$out/manifest"; then
    if ! have_cmd visudo; then
      rm -rf -- "$work"
      die "visudo is required before sudoers can be changed. Nothing was edited."
    fi
    install_sudoers_result "$out"
  else
    log "No direct sudoers line had to change."
  fi

  if [[ $in_wheel -eq 1 ]]; then
    if ! have_cmd gpasswd; then
      rm -rf -- "$work"
      die "gpasswd is required to remove $CHILD_USER from wheel. sudoers edits, if any, are listed above."
    fi
    gpasswd -d "$CHILD_USER" wheel
    changed "removed $CHILD_USER from wheel"
    note_undo "Wheel: gpasswd -a $CHILD_USER wheel"
  fi
  local extra primary
  primary=$(primary_group "$CHILD_USER" || true)
  if [[ ${#extra_groups[@]} -gt 0 ]]; then
    for extra in "${extra_groups[@]}"; do
      if [[ -n $primary && $extra == "$primary" ]]; then
        log "WARNING: $extra is the primary group of $CHILD_USER and still grants sudo. It was not removed."
        continue
      fi
      gpasswd -d "$CHILD_USER" "$extra"
      changed "removed $CHILD_USER from group $extra"
      note_undo "Group: gpasswd -a $CHILD_USER $extra"
    done
  fi

  if have_cmd sudo; then
    local listed
    set +e
    listed=$(sudo -n -l -U "$CHILD_USER" 2>&1)
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
      log "WARNING: $CHILD_USER can still run sudo:"
      log "$listed"
      log "Wheel was still removed when the account was in it. A remaining ALL rule or group grant is why sudo works."
    else
      log "$CHILD_USER is not allowed to run sudo."
      changed "removed sudo from $CHILD_USER"
    fi
  fi
  rm -rf -- "$work"
}

# --- hosts -------------------------------------------------------------------
# StevenBlack's published file starts with its own header and localhost lines.
# Those are kept inside the marker. The machine's own localhost, hostname, and
# other non-block lines stay above the marker so a hostname such as
# 127.0.1.1 is not discarded.

collect_local_names() {
  local short='' fqdn='' from_file='' item
  LOCAL_NAMES=(
    localhost localhost.localdomain local broadcasthost
    ip6-localhost ip6-loopback ip6-localnet ip6-mcastprefix
    ip6-allnodes ip6-allrouters ip6-allhosts
  )
  if have_cmd hostname; then
    short=$(hostname -s 2>/dev/null || true)
    fqdn=$(hostname -f 2>/dev/null || true)
  fi
  if [[ -r /etc/hostname ]]; then
    from_file=$(awk 'NF { print; exit }' /etc/hostname | tr -d '[:space:]')
  fi
  for item in "$short" "$fqdn" "$from_file"; do
    [[ -n $item && $item != localhost ]] || continue
    LOCAL_NAMES+=("$item")
    if [[ $item != *.* ]]; then
      LOCAL_NAMES+=("${item}.localdomain" "${item}.local")
    fi
  done
}

hosts_name_is_local() {
  local name=$1
  local known
  [[ ${#LOCAL_NAMES[@]} -gt 0 ]] || return 1
  for known in "${LOCAL_NAMES[@]}"; do
    [[ $name == "$known" ]] && return 0
  done
  return 1
}

# A third-party block is dropped from the preserved section because the
# StevenBlack list replaces it. Localhost, the hostname, and LAN addresses stay.
hosts_line_is_third_party() {
  local line=$1
  local -a fields=()
  local addr name i
  [[ $line =~ ^[[:space:]]*$ ]] && return 1
  [[ $line =~ ^[[:space:]]*# ]] && return 1
  read -r -a fields <<<"$line"
  [[ ${#fields[@]} -ge 2 ]] || return 1
  addr=${fields[0]}
  if [[ $addr == 127.0.1.1 ]]; then
    return 1
  fi
  if [[ $addr != 0.0.0.0 && $addr != 127.0.0.1 && $addr != ::1 ]]; then
    return 1
  fi
  for ((i = 1; i < ${#fields[@]}; i++)); do
    name=${fields[$i]}
    if hosts_name_is_local "$name"; then
      continue
    fi
    # A short name on the loopback address is a hostname alias, not a block.
    # Block names in this list contain a dot.
    if [[ $addr != 0.0.0.0 && $name != *.* && $name != *:* ]]; then
      continue
    fi
    return 0
  done
  return 1
}

# Writes the merged hosts file to dest. current may be missing.
merge_hosts_file() {
  local current=$1
  local steven=$2
  local dest=$3
  local tmp line in_block=0 begin_count=0 end_count=0
  local -a kept=()
  [[ -f $steven ]] || return 1
  collect_local_names
  if [[ -f $current ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line == "$HOSTS_BEGIN" ]]; then
        begin_count=$((begin_count + 1))
        in_block=1
        continue
      fi
      if [[ $line == "$HOSTS_END" ]]; then
        end_count=$((end_count + 1))
        in_block=0
        continue
      fi
      [[ $in_block -eq 1 ]] && continue
      if hosts_line_is_third_party "$line"; then
        continue
      fi
      kept+=("$line")
    done <"$current"
  fi
  if [[ $begin_count -ne $end_count ]]; then
    log "$current has an unmatched hosts marker. It was not changed."
    return 1
  fi
  tmp=$(mktemp)
  {
    if [[ ${#kept[@]} -gt 0 ]]; then
      printf '%s\n' "${kept[@]}"
    fi
    printf '%s\n' "$HOSTS_BEGIN" "$HOSTS_STAMP"
    cat -- "$steven"
    if [[ -s $steven ]] && [[ $(tail -c 1 -- "$steven") != $'\n' ]]; then
      printf '\n'
    fi
    printf '%s\n' "$HOSTS_END"
  } >"$tmp"
  if [[ -f $current ]]; then
    chmod --reference="$current" "$tmp"
    chown --reference="$current" "$tmp" 2>/dev/null || true
  else
    chmod 644 "$tmp"
  fi
  mv -f -- "$tmp" "$dest"
}

# Rejects an error page or a different StevenBlack variant. The master URL
# changes over time, so the check is the file's own title, not a frozen hash.
stevenblack_download_ok() {
  local file=$1
  local bytes
  [[ -s $file ]] || return 1
  bytes=$(wc -c <"$file" | tr -d '[:space:]')
  [[ $bytes =~ ^[0-9]+$ && $bytes -gt 100000 ]] || return 1
  grep -qxF -- "$HOSTS_TITLE" "$file" || return 1
  grep -q -- '^0\.0\.0\.0 ' "$file" || return 1
}

fetch_stevenblack_hosts() {
  local dest=$1
  if ! have_cmd curl; then
    log "curl is not available, so the hosts list was not downloaded. $HOSTS_FILE was not changed."
    return 1
  fi
  if ! have_cmd sha256sum; then
    log "sha256sum is not available, so the download cannot be recorded. $HOSTS_FILE was not changed."
    return 1
  fi
  log "Fetching $HOSTS_URL"
  if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 2 --retry-delay 1 --max-time 60 --output "$dest" "$HOSTS_URL"; then
    log "The download failed. $HOSTS_FILE was not changed."
    rm -f -- "$dest"
    return 1
  fi
  if ! stevenblack_download_ok "$dest"; then
    log "The download is not the StevenBlack fakenews-gambling-porn-social list. $HOSTS_FILE was not changed."
    rm -f -- "$dest"
    return 1
  fi
  HOSTS_FETCH_SHA256=$(sha256sum -- "$dest" | awk 'NR == 1 { print $1; exit }')
  if [[ ! $HOSTS_FETCH_SHA256 =~ ^[0-9a-f]{64}$ ]]; then
    log "Could not read a SHA256 for the download. $HOSTS_FILE was not changed."
    rm -f -- "$dest"
    return 1
  fi
  HOSTS_STAMP="# omarchy-child-laptop stevenblack ${HOSTS_FETCH_SHA256}"
  log "Download SHA256 is ${HOSTS_FETCH_SHA256}"
}

# --- Wi-Fi -------------------------------------------------------------------
# Omarchy (branch quattro) uses NetworkManager. The panel, nmtui, and
# bin/omarchy-network-wifi all call nmcli. iwd is disabled by
# install/hardware/network.sh. impala is not shipped.
# NetworkManager allows uid 0 without consulting polkit, and it does not tell
# polkit whether the device is Wi-Fi or Ethernet. Connect and disconnect are
# both org.freedesktop.NetworkManager.network-control.
# systemd's 70-uaccess.rules tags /dev/rfkill, and 73-seat-late.rules grants
# the logged-in account write access. rfkill block wifi drops the radio
# without asking NetworkManager. The udev rule is named 72- so it removes
# that tag before the grant.

file_has_text() {
  local file=$1 expected=$2
  local current
  [[ -f $file ]] || return 1
  current=$(cat -- "$file")
  [[ $current == "$expected" ]]
}

write_priv_file() {
  local dest=$1 mode=$2
  local dir tmp
  dir=$(dirname -- "$dest")
  install -d -m 0755 -- "$dir"
  tmp=$(mktemp "$dir/.omarchy-child.XXXXXX")
  if ! cat >"$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod "$mode" -- "$tmp"
  if have_cmd chown; then
    chown root:root -- "$tmp"
  fi
  if ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

wifi_polkit_text() {
  local user=$1
  cat <<EOF
// prepare-child-laptop.sh
// ${user} cannot connect, switch, or disconnect Wi-Fi.
// NetworkManager allows uid 0 without consulting polkit, so root still can.
// This returns NO, so the desktop prompt cannot ask for the root password.
// network-control is also what a manual Ethernet change uses. NetworkManager
// does not say which kind of device it is. An already-up connection is untouched.
// Undo: delete this file. polkit reads the directory on its own.
polkit.addRule(function(action, subject) {
    if (!subject || subject.user !== "${user}") {
        return;
    }
    var id = action.id;
    if (id === "org.freedesktop.NetworkManager.network-control" ||
        id === "org.freedesktop.NetworkManager.enable-disable-wifi" ||
        id === "org.freedesktop.NetworkManager.enable-disable-network" ||
        id === "org.freedesktop.NetworkManager.settings.modify.own" ||
        id === "org.freedesktop.NetworkManager.settings.modify.system" ||
        id === "org.freedesktop.NetworkManager.wifi.share.open" ||
        id === "org.freedesktop.NetworkManager.wifi.share.protected" ||
        id === "org.freedesktop.NetworkManager.checkpoint-rollback") {
        return polkit.Result.NO;
    }
});
EOF
}

wifi_udev_text() {
  cat <<'EOF'
# prepare-child-laptop.sh
# systemd tags /dev/rfkill with uaccess, and 73-seat-late.rules grants it to
# the logged-in account. rfkill block wifi drops the radio without NetworkManager.
# This file is named 72- so the tag is gone before that grant. The node is root-only.
# Bluetooth power uses the same node.
# Undo: delete this file, then:
#   udevadm control --reload && udevadm trigger --sysname-match=rfkill
# Log in again if the account can still open /dev/rfkill.
ACTION!="remove", KERNEL=="rfkill", SUBSYSTEM=="misc", MODE="0600", GROUP="root", TAG-="uaccess"
EOF
}

wifi_iwd_text() {
  local user=$1
  cat <<EOF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <!-- prepare-child-laptop.sh
       Denies ${user} the iwd bus name. A user rule overrides the wheel and
       netdev allows shipped with iwd. Root is not denied. iwd is not stopped.
       Undo: delete this file and run systemctl reload dbus -->
  <policy user="${user}">
    <deny send_destination="net.connman.iwd"/>
  </policy>
</busconfig>
EOF
}

wifi_sudo_note() {
  local listed
  if ! have_cmd sudo; then
    return 0
  fi
  listed=$(sudo -n -l -U "$CHILD_USER" 2>&1 || true)
  if [[ $listed == *"not allowed"* || $listed == *"may not run sudo"* ]]; then
    log "$CHILD_USER cannot run sudo, so sudo nmcli is not a way around this."
    return 0
  fi
  if [[ $listed == *"may run"* ]]; then
    log "WARNING: $CHILD_USER can still run sudo. sudo is root, and NetworkManager allows root to connect and disconnect Wi-Fi. The sudo step removes that path."
  fi
}

wifi_warn_control_sockets() {
  local sock mode group other gdigit
  for sock in /run/wpa_supplicant/* /var/run/wpa_supplicant/*; do
    [[ -S $sock ]] || continue
    mode=$(stat -c %a -- "$sock" 2>/dev/null || true)
    group=$(stat -c %G -- "$sock" 2>/dev/null || true)
    other=${mode: -1}
    if [[ $other == 2 || $other == 3 || $other == 6 || $other == 7 ]]; then
      log "WARNING: $sock is writable by every account. wpa_cli could disconnect Wi-Fi without NetworkManager. This step leaves the socket alone."
      continue
    fi
    gdigit=${mode: -2:1}
    if [[ -n $group && ( $gdigit == 2 || $gdigit == 3 || $gdigit == 6 || $gdigit == 7 ) ]] && user_in_group "$CHILD_USER" "$group"; then
      log "WARNING: $CHILD_USER is in group $group and $sock is group-writable. wpa_cli could bypass NetworkManager. This step leaves the socket alone."
    fi
  done
}

wifi_warn_later_rfkill_rules() {
  local rule base seen first
  seen=" "
  for rule in /usr/lib/udev/rules.d/* /lib/udev/rules.d/* /etc/udev/rules.d/*; do
    [[ -f $rule ]] || continue
    base=$(basename -- "$rule")
    [[ $base == 72-omarchy-child-rfkill.rules ]] && continue
    [[ $seen == *" $base "* ]] && continue
    seen+=" $base "
    grep -q rfkill "$rule" || continue
    grep -q uaccess "$rule" || continue
    first=$(printf '%s\n%s\n' "$base" "72-omarchy-child-rfkill.rules" | LC_ALL=C sort | awk 'NR == 1 { print; exit }')
    if [[ $first == 72-omarchy-child-rfkill.rules ]]; then
      log "WARNING: $rule mentions rfkill and uaccess and is ordered after $WIFI_UDEV_RULE. A logged-in account may still be able to block the radio."
    fi
  done
}

wifi_reload_udev() {
  if ! have_cmd udevadm; then
    log "WARNING: udevadm is not available. $WIFI_UDEV_RULE applies when udev next loads rules."
    return 0
  fi
  if ! udevadm control --reload; then
    log "WARNING: udevadm control --reload failed. $WIFI_UDEV_RULE is on disk."
    return 0
  fi
  if ! udevadm trigger --sysname-match=rfkill; then
    log "WARNING: udevadm trigger failed. Log in again, or run: udevadm trigger --sysname-match=rfkill"
  fi
}

wifi_reload_dbus() {
  if ! have_cmd systemctl; then
    log "WARNING: systemctl is not available. $WIFI_IWD_POLICY applies when dbus next starts."
    return 0
  fi
  if ! systemctl reload dbus; then
    log "WARNING: systemctl reload dbus failed. $WIFI_IWD_POLICY applies when dbus next starts. The bus was not restarted."
  fi
}

step_wifi() {
  step "Wi-Fi (root only)"
  log "Omarchy uses NetworkManager. The network panel (Super+Ctrl+N), nmtui, and omarchy network wifi call nmcli."
  log "install/hardware/network.sh disables iwd. impala is not part of Omarchy. iwctl talks to iwd."
  log "An active session may connect and disconnect. Root (uid 0) is allowed without polkit, and this step does not change that."
  log "The polkit rule returns no for the child, so the desktop prompt cannot ask for the root password. su and a root login still work."
  log "Scanning stays allowed. Connecting, switching, disconnecting, turning the Wi-Fi radio off, and turning all networking off do not."
  log "A Wi-Fi connection that is already up is left up. This step does not change the radio or any saved network. NetworkManager can still autoconnect a saved network by itself."
  log "Connect and disconnect are one NetworkManager permission for every device. The child also cannot connect or disconnect Ethernet by hand. Plugging in a cable still works, because NetworkManager does that as root. An Ethernet link that is already up stays up."
  log "rfkill block wifi drops the radio without NetworkManager. systemd gives /dev/rfkill to the logged-in account. This step makes that node root-only. The Bluetooth power switch uses the same node, so that switch stops working for the child. Root can still use it."
  log "There is no separate airplane-mode control in the Omarchy panel. The panel's Wi-Fi switch is nmcli radio wifi off. nmcli networking off and rfkill are the other ways to drop the link."

  if [[ $DRY_RUN -eq 1 && -z $CHILD_USER ]]; then
    log "A real run writes these files for the account you pick:"
    log "  $WIFI_POLKIT_RULE"
    log "  $WIFI_UDEV_RULE"
    log "  $WIFI_IWD_POLICY"
    log "It removes that account from the rfkill and netdev groups when it is a member."
    log "It does not turn the radio off, disconnect, or edit a saved network."
    changed "block the chosen account from connecting or disconnecting Wi-Fi"
    note_undo "Wi-Fi: delete $WIFI_POLKIT_RULE. polkit reads that directory on its own."
    note_undo "Wi-Fi radio: delete $WIFI_UDEV_RULE, then run: udevadm control --reload && udevadm trigger --sysname-match=rfkill. Log in again if /dev/rfkill still grants the account."
    note_undo "Wi-Fi iwd: delete $WIFI_IWD_POLICY, then run: systemctl reload dbus"
    note_undo "Wi-Fi groups: gpasswd -a ACCOUNT rfkill, and gpasswd -a ACCOUNT netdev, if this step removed either membership."
    return 0
  fi
  if [[ -z $CHILD_USER ]]; then
    log "No child account was selected. Wi-Fi was not changed."
    return 0
  fi
  if ! valid_user_name "$CHILD_USER" || [[ $CHILD_USER == root ]]; then
    die "refusing to write a Wi-Fi rule for this account name"
  fi

  if nm_active; then
    log "NetworkManager is active."
  else
    log "NetworkManager is not active. Omarchy uses it for Wi-Fi. The rule is still written for this account."
  fi
  if unit_active iwd.service; then
    log "iwd is active. It is not stopped, so a link it holds stays up. This account is denied its bus name."
  else
    log "iwd is not active. Omarchy disables iwd.service. iwctl has no running daemon to command. The bus rule still covers a later start."
  fi
  wifi_sudo_note
  wifi_warn_control_sockets
  wifi_warn_later_rfkill_rules

  local polkit_text udev_text iwd_text
  local need_polkit=0 need_udev=0 need_iwd=0 need_rfkill=0 need_netdev=0
  polkit_text=$(wifi_polkit_text "$CHILD_USER")
  udev_text=$(wifi_udev_text)
  iwd_text=$(wifi_iwd_text "$CHILD_USER")
  file_has_text "$WIFI_POLKIT_RULE" "$polkit_text" || need_polkit=1
  file_has_text "$WIFI_UDEV_RULE" "$udev_text" || need_udev=1
  file_has_text "$WIFI_IWD_POLICY" "$iwd_text" || need_iwd=1
  if user_in_group "$CHILD_USER" rfkill; then
    need_rfkill=1
    log "$CHILD_USER is in the rfkill group."
  fi
  if user_in_group "$CHILD_USER" netdev; then
    need_netdev=1
    log "$CHILD_USER is in the netdev group. iwd allows that group. The bus rule denies the account by name anyway."
  fi

  if [[ $need_polkit -eq 0 && $need_udev -eq 0 && $need_iwd -eq 0 && $need_rfkill -eq 0 && $need_netdev -eq 0 ]]; then
    log "Wi-Fi connect and disconnect are already limited to root for $CHILD_USER."
    return 0
  fi

  [[ $need_polkit -eq 1 ]] && log "Would write $WIFI_POLKIT_RULE"
  [[ $need_udev -eq 1 ]] && log "Would write $WIFI_UDEV_RULE and reload udev for rfkill."
  [[ $need_iwd -eq 1 ]] && log "Would write $WIFI_IWD_POLICY and reload dbus configuration."
  [[ $need_rfkill -eq 1 ]] && log "Would remove $CHILD_USER from the rfkill group."
  [[ $need_netdev -eq 1 ]] && log "Would remove $CHILD_USER from the netdev group."

  if [[ $DRY_RUN -eq 1 ]]; then
    changed "block $CHILD_USER from connecting or disconnecting Wi-Fi"
    note_undo "Wi-Fi: delete $WIFI_POLKIT_RULE. polkit reads that directory on its own."
    note_undo "Wi-Fi radio: delete $WIFI_UDEV_RULE, then run: udevadm control --reload && udevadm trigger --sysname-match=rfkill. Log in again if /dev/rfkill still grants the account."
    note_undo "Wi-Fi iwd: delete $WIFI_IWD_POLICY, then run: systemctl reload dbus"
    if [[ $need_rfkill -eq 1 ]]; then
      note_undo "Wi-Fi: gpasswd -a $CHILD_USER rfkill"
    fi
    if [[ $need_netdev -eq 1 ]]; then
      note_undo "Wi-Fi: gpasswd -a $CHILD_USER netdev"
    fi
    return 0
  fi

  if ! ask_yes_no "Block $CHILD_USER from connecting to or disconnecting Wi-Fi?"; then
    log "Wi-Fi control left unchanged."
    return 0
  fi

  if [[ $need_polkit -eq 1 ]]; then
    if [[ -e $WIFI_POLKIT_RULE ]]; then
      backup_file "$WIFI_POLKIT_RULE"
      note_undo "Wi-Fi: restore $WIFI_POLKIT_RULE from $LAST_BACKUP"
    else
      note_undo "Wi-Fi: delete $WIFI_POLKIT_RULE. polkit reads that directory on its own."
    fi
    if ! printf '%s\n' "$polkit_text" | write_priv_file "$WIFI_POLKIT_RULE" 644; then
      die "could not write $WIFI_POLKIT_RULE"
    fi
    changed "wrote $WIFI_POLKIT_RULE"
  fi

  if [[ $need_udev -eq 1 ]]; then
    if [[ -e $WIFI_UDEV_RULE ]]; then
      backup_file "$WIFI_UDEV_RULE"
      note_undo "Wi-Fi radio: restore $WIFI_UDEV_RULE from $LAST_BACKUP, then run: udevadm control --reload && udevadm trigger --sysname-match=rfkill"
    else
      note_undo "Wi-Fi radio: delete $WIFI_UDEV_RULE, then run: udevadm control --reload && udevadm trigger --sysname-match=rfkill. Log in again if /dev/rfkill still grants the account."
    fi
    if ! printf '%s\n' "$udev_text" | write_priv_file "$WIFI_UDEV_RULE" 644; then
      die "could not write $WIFI_UDEV_RULE"
    fi
    wifi_reload_udev
    changed "wrote $WIFI_UDEV_RULE"
  fi

  if [[ $need_iwd -eq 1 ]]; then
    if [[ -e $WIFI_IWD_POLICY ]]; then
      backup_file "$WIFI_IWD_POLICY"
      note_undo "Wi-Fi iwd: restore $WIFI_IWD_POLICY from $LAST_BACKUP, then run: systemctl reload dbus"
    else
      note_undo "Wi-Fi iwd: delete $WIFI_IWD_POLICY, then run: systemctl reload dbus"
    fi
    if ! printf '%s\n' "$iwd_text" | write_priv_file "$WIFI_IWD_POLICY" 644; then
      die "could not write $WIFI_IWD_POLICY"
    fi
    wifi_reload_dbus
    changed "wrote $WIFI_IWD_POLICY"
  fi

  if [[ $need_rfkill -eq 1 ]]; then
    if ! have_cmd gpasswd; then
      log "WARNING: gpasswd is not available, so $CHILD_USER stays in rfkill. The udev rule still makes /dev/rfkill root-only."
    elif gpasswd -d "$CHILD_USER" rfkill; then
      changed "removed $CHILD_USER from group rfkill"
      note_undo "Wi-Fi: gpasswd -a $CHILD_USER rfkill"
    else
      log "WARNING: could not remove $CHILD_USER from rfkill. The udev rule still makes /dev/rfkill root-only."
    fi
  fi

  if [[ $need_netdev -eq 1 ]]; then
    if ! have_cmd gpasswd; then
      log "WARNING: gpasswd is not available, so $CHILD_USER stays in netdev. The iwd bus rule still denies this account by name."
    elif gpasswd -d "$CHILD_USER" netdev; then
      changed "removed $CHILD_USER from group netdev"
      note_undo "Wi-Fi: gpasswd -a $CHILD_USER netdev"
    else
      log "WARNING: could not remove $CHILD_USER from netdev. The iwd bus rule still denies this account by name."
    fi
  fi

  log "Root can still connect and disconnect, with nmcli or omarchy network wifi run as root."
  log "This step did not disconnect Wi-Fi or Ethernet."
}

step_hosts() {
  step "Hosts file"
  log "/etc/hosts is the local name table. The resolver uses it before DNS."
  log "This step installs one StevenBlack hosts file:"
  log "  $HOSTS_URL"
  log "That file is the unified adware and malware list plus the fakenews, gambling, porn, and social extensions."
  log "It is downloaded over HTTPS from that URL. The script keeps the file only when its first lines identify that variant and it contains 0.0.0.0 block lines."
  log "The SHA256 of the download is written into $HOSTS_FILE. A later run that downloads the same bytes does not rewrite the file."
  log "A failed download, or a file that is not this list, leaves $HOSTS_FILE unchanged."
  log "StevenBlack's file has its own header and localhost lines. Those stay inside the marker block. Lines already in $HOSTS_FILE for localhost, the hostname, and other non-block addresses stay above the marker."
  log "Names are pointed at 0.0.0.0, which does not block an IPv6 lookup or an address typed into a browser."
  log "The firewall allows outgoing HTTPS, so this download still works after that step. If the download fails, the hosts file is left as it is and the script continues."
  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ -f $HOSTS_FILE ]] && grep -q -- '^# omarchy-child-laptop stevenblack ' "$HOSTS_FILE"; then
      log "$HOSTS_FILE already has a StevenBlack list from this script."
      log "Would download the URL and rewrite the list only when its SHA256 differs."
    else
      log "Would ask before downloading, checking the file, backing up $HOSTS_FILE, and merging."
    fi
    changed "install $HOSTS_URL"
    note_undo "Hosts: restore $HOSTS_FILE from the .bak copy written beside it, or delete the lines between the omarchy-child-laptop markers. Localhost and hostname lines above the marker stay."
    return 0
  fi
  if ! ask_yes_no "Install this StevenBlack hosts list into $HOSTS_FILE?"; then
    log "Hosts file left unchanged."
    return 0
  fi
  local downloaded
  downloaded=$(mktemp)
  if ! fetch_stevenblack_hosts "$downloaded"; then
    rm -f -- "$downloaded"
    CHANGES+=("hosts file unchanged: the download failed or was not the StevenBlack list")
    note_undo "Hosts: nothing was written. Run the script again when HTTPS to raw.githubusercontent.com works. The child firewall allows that port."
    return 0
  fi
  if [[ -f $HOSTS_FILE ]] && grep -qxF -- "$HOSTS_STAMP" "$HOSTS_FILE"; then
    log "This exact download is already in $HOSTS_FILE. It was not rewritten."
    rm -f -- "$downloaded"
    return 0
  fi
  if [[ -e $HOSTS_FILE ]]; then
    backup_file "$HOSTS_FILE"
    note_undo "Hosts: restore $HOSTS_FILE from $LAST_BACKUP"
  fi
  if ! merge_hosts_file "$HOSTS_FILE" "$downloaded" "$HOSTS_FILE"; then
    rm -f -- "$downloaded"
    log "Hosts file was not replaced."
    CHANGES+=("hosts file unchanged: the existing file has an unmatched marker")
    return 0
  fi
  rm -f -- "$downloaded"
  note_undo "Hosts: delete the lines between the omarchy-child-laptop markers to drop the StevenBlack list. Localhost and hostname lines above the marker were kept."
  changed "installed $HOSTS_URL (SHA256 ${HOSTS_FETCH_SHA256})"
}

# --- DNS ---------------------------------------------------------------------

normalize_servers() {
  printf '%s\n' "$1" | tr '[:upper:],' '[:lower:] ' | tr -s ' ' | awk '{$1=$1; print}'
}

servers_match() {
  local have want
  have=$(normalize_servers "$1" | tr ' ' '\n' | awk 'NF' | sort | tr '\n' ' ')
  want=$(normalize_servers "$2" | tr ' ' '\n' | awk 'NF' | sort | tr '\n' ' ')
  [[ $have == "$want" ]]
}

family_resolved_text() {
  cat <<EOF
# prepare-child-laptop.sh
# Cloudflare for Families: malware, phishing, and adult content.
# DNS over TLS is off. It uses port 853, and the firewall step allows port 53 only.
# FallbackDNS is the same pair so a fallback does not use the unfiltered compiled-in list.
[Resolve]
DNS=${FAMILY_IPV4} ${FAMILY_IPV6}
FallbackDNS=${FAMILY_IPV4} ${FAMILY_IPV6}
DNSOverTLS=no
EOF
}

family_nm_text() {
  local servers
  servers=$(printf '%s %s\n' "$FAMILY_IPV4" "$FAMILY_IPV6" | tr ' ' ',')
  cat <<EOF
# prepare-child-laptop.sh — Cloudflare for Families (malware, phishing, adult content).
# omarchy dns replaces this file with unfiltered 1.1.1.1. Re-run prepare-child-laptop.sh after that.
[global-dns]

[global-dns-domain-*]
servers=${servers}
EOF
}

nm_active() { unit_active NetworkManager.service; }
resolved_active() { unit_active systemd-resolved.service; }
networkd_active() { unit_active systemd-networkd.service; }

resolv_symlink_target() {
  if [[ -L $RESOLV_CONF ]]; then
    readlink -f -- "$RESOLV_CONF" 2>/dev/null || readlink -- "$RESOLV_CONF"
  fi
}

nm_link_type() {
  case $1 in
    802-11-wireless | 802-3-ethernet) return 0 ;;
    *) return 1 ;;
  esac
}

nm_connections() {
  have_cmd nmcli || return 0
  nmcli -t -f UUID,TYPE connection show 2>/dev/null || true
}

connection_dns_matches() {
  local uuid=$1
  local ipv4 ipv6 ignore4 ignore6
  ipv4=$(nmcli -g ipv4.dns connection show "$uuid" 2>/dev/null || true)
  ipv6=$(nmcli -g ipv6.dns connection show "$uuid" 2>/dev/null || true)
  ignore4=$(nmcli -g ipv4.ignore-auto-dns connection show "$uuid" 2>/dev/null || true)
  ignore6=$(nmcli -g ipv6.ignore-auto-dns connection show "$uuid" 2>/dev/null || true)
  servers_match "$ipv4" "$FAMILY_IPV4" || return 1
  servers_match "$ipv6" "$FAMILY_IPV6" || return 1
  [[ $ignore4 == yes && $ignore6 == yes ]]
}

nm_global_matches() {
  [[ -f $NM_DNS_CONF ]] || return 1
  local have
  have=$(awk -F= '
    /^[[:space:]]*\[global-dns-domain-\*\]/ { section = 1; next }
    /^[[:space:]]*\[/ { section = 0 }
    section && /^[[:space:]]*servers[[:space:]]*=/ {
      value = $0
      sub(/^[^=]*=/, "", value)
      print value
      exit
    }
  ' "$NM_DNS_CONF")
  servers_match "$have" "$FAMILY_IPV4 $FAMILY_IPV6"
}

resolved_dropin_matches() {
  [[ -f $RESOLVED_DROPIN ]] || return 1
  local current expected
  current=$(cat -- "$RESOLVED_DROPIN")
  expected=$(family_resolved_text)
  [[ $current == "$expected" ]]
}

step_dns() {
  step "DNS (Cloudflare for Families)"
  log "Cloudflare for Families blocks malware, phishing, and adult content."
  log "IPv4: $FAMILY_IPV4"
  log "IPv6: $FAMILY_IPV6"
  log "These are not 1.1.1.1. That address is Cloudflare's unfiltered resolver."
  log "Omarchy's omarchy-dns writes three places together: $NM_DNS_CONF, each Wi-Fi and Ethernet connection, and /etc/systemd/resolved.conf."
  log "A later 'omarchy dns Cloudflare' puts 1.1.1.1 back. Run this script again if that happens."
  log "DNS over TLS is left off. It uses port 853, which the firewall does not allow. Lookups use port 53, which it does allow."
  log "The family filter only matters for lookups that an application is allowed to make. With web ports denied, browsers still cannot connect. The resolvers are set anyway so the filter is already there if those ports are opened later."

  local nm=0 resolved=0 networkd=0
  nm_active && nm=1
  resolved_active && resolved=1
  networkd_active && networkd=1
  local target=""
  target=$(resolv_symlink_target || true)
  log "NetworkManager: $([[ $nm -eq 1 ]] && printf active || printf 'not active')"
  log "systemd-resolved: $([[ $resolved -eq 1 ]] && printf active || printf 'not active')"
  log "systemd-networkd: $([[ $networkd -eq 1 ]] && printf active || printf 'not active')"
  if [[ -L $RESOLV_CONF ]]; then
    log "$RESOLV_CONF is a symlink to ${target:-unknown}. It is not replaced."
  elif [[ -f $RESOLV_CONF ]]; then
    log "$RESOLV_CONF is a regular file."
  else
    log "$RESOLV_CONF is absent."
  fi

  local need_nm=0 need_resolved=0 need_resolv=0
  if [[ $nm -eq 1 ]]; then
    if ! nm_global_matches; then
      need_nm=1
    fi
    if have_cmd nmcli; then
      local uuid ctype
      while IFS=: read -r uuid ctype; do
        [[ -n $uuid ]] || continue
        nm_link_type "$ctype" || continue
        if ! connection_dns_matches "$uuid"; then
          need_nm=1
        fi
      done < <(nm_connections)
    else
      log "nmcli is not on PATH, so per-connection DNS cannot be read."
      need_nm=1
    fi
  fi
  if [[ $resolved -eq 1 || $target == *systemd/resolve* ]]; then
    if ! resolved_dropin_matches; then
      need_resolved=1
    fi
  fi
  if [[ $nm -eq 0 && $resolved -eq 0 && $networkd -eq 0 && -f $RESOLV_CONF && ! -L $RESOLV_CONF ]]; then
    need_resolv=1
    if resolv_conf_matches; then
      need_resolv=0
    fi
  fi

  local need_networkd=0 networkd_profiles=0 netfile
  if [[ $networkd -eq 1 && $nm -eq 0 ]]; then
    for netfile in /etc/systemd/network/*.network; do
      [[ -f $netfile ]] || continue
      networkd_profiles=$((networkd_profiles + 1))
      if ! networkd_profile_matches "$netfile"; then
        need_networkd=1
      fi
    done
  fi

  local managed=0
  if [[ $nm -eq 1 || $resolved -eq 1 || $networkd -eq 1 || $target == *systemd/resolve* ]]; then
    managed=1
  fi
  if [[ $nm -eq 0 && $resolved -eq 0 && $networkd -eq 0 && -f $RESOLV_CONF && ! -L $RESOLV_CONF ]]; then
    managed=1
  fi

  if [[ $networkd -eq 1 && $nm -eq 0 && $networkd_profiles -eq 0 && $resolved -eq 0 && $target != *systemd/resolve* ]]; then
    log "systemd-networkd is active, but /etc/systemd/network has no profile and systemd-resolved is not in use."
    log "Profiles under /usr/lib/systemd/network belong to a package and were not edited. DNS was not changed."
    return 0
  fi

  if [[ $managed -eq 0 ]]; then
    log "No DNS manager was detected."
    if [[ -L $RESOLV_CONF ]]; then
      log "$RESOLV_CONF is a symlink to ${target:-unknown} and was not replaced."
    elif [[ ! -e $RESOLV_CONF ]]; then
      log "$RESOLV_CONF does not exist, so there is no static resolver file to edit."
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
      log "On Omarchy this step writes NetworkManager and the systemd-resolved drop-in $RESOLVED_DROPIN."
      changed "set Cloudflare for Families in the active DNS manager"
      note_undo "DNS: restore the .bak copies, or run 'omarchy dns DHCP' to use the network's resolvers again. 'omarchy dns Cloudflare' selects unfiltered 1.1.1.1, not the family filter."
    else
      log "DNS was not changed."
    fi
    return 0
  fi

  if [[ $need_nm -eq 0 && $need_resolved -eq 0 && $need_resolv -eq 0 && $need_networkd -eq 0 ]]; then
    log "Cloudflare for Families is already configured in the active DNS manager."
    return 0
  fi
  if [[ $need_networkd -eq 1 ]]; then
    log "systemd-networkd is active and NetworkManager is not. Profiles in /etc/systemd/network would be edited, and package files under /usr/lib/systemd/network would be left alone."
  fi
  if [[ $networkd -eq 1 && $nm -eq 1 ]]; then
    log "Both NetworkManager and systemd-networkd are active. NetworkManager is the one Omarchy configures. networkd profiles are left alone."
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    [[ $need_nm -eq 1 ]] && log "Would back up and write $NM_DNS_CONF and set Wi-Fi and Ethernet connections to the family resolvers, ignoring DHCP DNS."
    [[ $need_resolved -eq 1 ]] && log "Would back up and write $RESOLVED_DROPIN."
    [[ $need_resolv -eq 1 ]] && log "Would back up $RESOLV_CONF and set its nameserver lines."
    if [[ $need_networkd -eq 1 ]]; then
      log "Would set DNS= and UseDNS=no in /etc/systemd/network/*.network."
    fi
    changed "set Cloudflare for Families DNS"
    note_undo "DNS: restore the .bak copies of the NetworkManager file, the resolved drop-in, and any connection profile. Or run 'omarchy dns DHCP'. 'omarchy dns Cloudflare' is unfiltered 1.1.1.1, not the family filter."
    return 0
  fi

  log "What would change:"
  [[ $need_nm -eq 1 ]] && log "  NetworkManager global DNS and Wi-Fi/Ethernet connections"
  [[ $need_resolved -eq 1 ]] && log "  $RESOLVED_DROPIN"
  [[ $need_resolv -eq 1 ]] && log "  nameserver lines in $RESOLV_CONF"
  [[ $need_networkd -eq 1 ]] && log "  /etc/systemd/network/*.network"
  if ! ask_yes_no "Set Cloudflare for Families as the DNS resolver?"; then
    log "DNS left unchanged."
    return 0
  fi

  if [[ $need_nm -eq 1 ]]; then
    if ! have_cmd nmcli; then
      die "NetworkManager is active but nmcli is not available. DNS was not changed."
    fi
    if [[ -f $NM_DNS_CONF ]]; then
      backup_file "$NM_DNS_CONF"
      note_undo "DNS: restore $NM_DNS_CONF from $LAST_BACKUP"
    fi
    install -d -m 0755 -- "$(dirname -- "$NM_DNS_CONF")"
    family_nm_text >"$NM_DNS_CONF"
    chmod 644 -- "$NM_DNS_CONF"
    changed "wrote family resolvers to $NM_DNS_CONF"
    local uuid ctype filename
    while IFS=: read -r uuid ctype; do
      [[ -n $uuid ]] || continue
      nm_link_type "$ctype" || continue
      if connection_dns_matches "$uuid"; then
        log "connection $uuid already uses the family resolvers"
        continue
      fi
      filename=$(nmcli -g connection.filename connection show "$uuid" 2>/dev/null || true)
      if [[ -n $filename && -f $filename ]]; then
        backup_file "$filename"
        note_undo "DNS: restore $filename from $LAST_BACKUP"
      fi
      nmcli connection modify "$uuid" \
        ipv4.ignore-auto-dns yes \
        ipv4.dns "$FAMILY_IPV4" \
        ipv6.ignore-auto-dns yes \
        ipv6.dns "$FAMILY_IPV6"
      changed "set family DNS on NetworkManager connection $uuid"
    done < <(nm_connections)
  fi

  if [[ $need_resolved -eq 1 ]]; then
    if [[ -f $RESOLVED_DROPIN ]]; then
      backup_file "$RESOLVED_DROPIN"
      note_undo "DNS: restore $RESOLVED_DROPIN from $LAST_BACKUP"
    fi
    install -d -m 0755 -- "$(dirname -- "$RESOLVED_DROPIN")"
    family_resolved_text >"$RESOLVED_DROPIN"
    chmod 644 -- "$RESOLVED_DROPIN"
    changed "wrote $RESOLVED_DROPIN"
  fi

  if [[ $need_networkd -eq 1 ]]; then
    apply_networkd_dns
  fi

  if [[ $need_resolv -eq 1 ]]; then
    backup_file "$RESOLV_CONF"
    note_undo "DNS: restore $RESOLV_CONF from $LAST_BACKUP"
    write_resolv_conf
    changed "set family nameservers in $RESOLV_CONF"
  fi

  if [[ $nm -eq 1 ]] && have_cmd nmcli; then
    if ! nmcli general reload conf; then
      log "WARNING: nmcli general reload conf failed. The DNS files were still written."
    fi
    reapply_nm_devices
    if ! nmcli general reload dns-full; then
      log "WARNING: nmcli general reload dns-full failed. Reconnect the network if lookups still use the old resolvers."
    fi
  fi
  if [[ $resolved -eq 1 || $need_resolved -eq 1 ]] && have_cmd systemctl; then
    if ! systemctl reload systemd-resolved.service 2>/dev/null; then
      if ! systemctl restart systemd-resolved.service; then
        log "WARNING: systemd-resolved did not reload. The drop-in is in place for the next start."
      fi
    fi
  fi
  note_undo "DNS: 'omarchy dns DHCP' returns to the network's resolvers. 'omarchy dns Cloudflare' selects unfiltered 1.1.1.1. Re-run this script to put the family resolvers back."
}

reapply_nm_devices() {
  local device dtype state
  while IFS=: read -r device dtype state; do
    [[ -n $device && $state == connected ]] || continue
    case $dtype in
      wifi | ethernet)
        if ! nmcli device reapply "$device"; then
          log "WARNING: could not reapply $device. The saved DNS is used on the next connection."
        fi
        ;;
    esac
  done < <(nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null || true)
}

resolv_conf_matches() {
  [[ -f $RESOLV_CONF && ! -L $RESOLV_CONF ]] || return 1
  local have
  have=$(awk '/^[[:space:]]*nameserver[[:space:]]+/ { print $2 }' "$RESOLV_CONF" | tr '\n' ' ')
  servers_match "$have" "$FAMILY_IPV4 $FAMILY_IPV6"
}

write_resolv_conf() {
  local tmp line
  tmp=$(mktemp)
  if [[ -f $RESOLV_CONF ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*nameserver[[:space:]] ]] && continue
      printf '%s\n' "$line" >>"$tmp"
    done <"$RESOLV_CONF"
  fi
  local server
  for server in $FAMILY_IPV4 $FAMILY_IPV6; do
    printf 'nameserver %s\n' "$server" >>"$tmp"
  done
  if [[ -f $RESOLV_CONF ]]; then
    chmod --reference="$RESOLV_CONF" "$tmp"
    chown --reference="$RESOLV_CONF" "$tmp" 2>/dev/null || true
  else
    chmod 644 "$tmp"
  fi
  mv -f -- "$tmp" "$RESOLV_CONF"
}

apply_networkd_dns() {
  local file found=0
  shopt -s nullglob
  local -a files=(/etc/systemd/network/*.network)
  shopt -u nullglob
  if [[ ${#files[@]} -eq 0 ]]; then
    log "No profiles in /etc/systemd/network. Package profiles under /usr/lib/systemd/network were not edited."
    log "The resolved drop-in is the persistent DNS setting this script wrote for that case."
    return 0
  fi
  for file in "${files[@]}"; do
    found=1
    if networkd_profile_matches "$file"; then
      log "$file already sets the family resolvers and UseDNS=no"
      continue
    fi
    backup_file "$file"
    note_undo "DNS: restore $file from $LAST_BACKUP"
    rewrite_networkd_profile "$file"
    changed "set family DNS in $file"
  done
  if [[ $found -eq 1 ]] && have_cmd networkctl; then
    if ! networkctl reload; then
      log "WARNING: networkctl reload failed. The profile files were still written."
    fi
  fi
}

networkd_profile_matches() {
  local file=$1
  local have
  have=$(awk -F= '
    /^[[:space:]]*DNS[[:space:]]*=/ {
      value = $0
      sub(/^[^=]*=/, "", value)
      printf "%s ", value
    }
  ' "$file")
  servers_match "$have" "$FAMILY_IPV4 $FAMILY_IPV6" || return 1
  awk '
    /^[[:space:]]*\[/ {
      section = tolower($0)
      gsub(/[[:space:]]/, "", section)
    }
    section == "[dhcpv4]" && tolower($0) ~ /^[[:space:]]*usedns[[:space:]]*=[[:space:]]*no[[:space:]]*$/ {
      dhcp4 = 1
    }
    section == "[ipv6acceptra]" && tolower($0) ~ /^[[:space:]]*usedns[[:space:]]*=[[:space:]]*no[[:space:]]*$/ {
      dhcp6 = 1
    }
    END { exit (dhcp4 && dhcp6) ? 0 : 1 }
  ' "$file"
}

rewrite_networkd_profile() {
  local file=$1
  have_cmd python3 || die "python3 is required to edit $file"
  local tmp
  tmp=$(mktemp)
  python3 - "$file" "$FAMILY_IPV4" "$FAMILY_IPV6" >"$tmp" <<'PY'
import sys

path, ipv4, ipv6 = sys.argv[1:]
servers = (ipv4 + " " + ipv6).split()
text = open(path, encoding="utf-8").read().splitlines()

def section_at(lines):
    current = ""
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]") and "=" not in stripped:
            current = stripped[1:-1]
        yield current

# Drop DNS= lines everywhere and UseDNS= lines in the DHCP sections. Then
# ensure [Network], [DHCPv4], and [IPv6AcceptRA] exist with the family values.
kept = []
for line, section in zip(text, section_at(text)):
    stripped = line.strip()
    if stripped.upper().startswith("DNS=") and section.lower() == "network":
        continue
    if stripped.upper().startswith("USEDNS=") and section.lower() in {"dhcpv4", "ipv6acceptra"}:
        continue
    kept.append(line)

def ensure_section(lines, name, additions):
    header = "[" + name + "]"
    for i, line in enumerate(lines):
        if line.strip().lower() == header.lower():
            insert_at = i + 1
            while insert_at < len(lines) and not (
                lines[insert_at].strip().startswith("[") and lines[insert_at].strip().endswith("]")
            ):
                insert_at += 1
            return lines[:insert_at] + additions + lines[insert_at:]
    block = [header] + additions
    if lines and lines[-1] != "":
        block = [""] + block
    return lines + block

dns_lines = [f"DNS={server}" for server in servers]
kept = ensure_section(kept, "Network", dns_lines)
kept = ensure_section(kept, "DHCPv4", ["UseDNS=no"])
kept = ensure_section(kept, "IPv6AcceptRA", ["UseDNS=no"])
sys.stdout.write("\n".join(kept) + "\n")
PY
  chmod --reference="$file" "$tmp"
  chown --reference="$file" "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$file"
}

# --- firewall ----------------------------------------------------------------

ufw_status_text() {
  have_cmd ufw || return 1
  ufw status verbose 2>/dev/null
}

output_policy() {
  local line
  line=$(ufw_status_text | awk '/^Default:/ { print; exit }')
  if [[ $line == *"deny (outgoing)"* || $line == *"reject (outgoing)"* ]]; then
    printf 'deny\n'
  elif [[ $line == *"allow (outgoing)"* ]]; then
    printf 'allow\n'
  elif [[ -z $line ]]; then
    printf 'unknown\n'
  else
    printf 'other\n'
  fi
}

ufw_ipv6_enabled() {
  local file=/etc/default/ufw
  [[ -f $file ]] || return 1
  grep -Eq '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*"?yes"?[[:space:]]*$' "$file"
}

# want_v6 is 4, 6, or any. Status lines for IPv6 look like "53/udp (v6)".
ufw_rule_present() {
  local portproto=$1
  local want_v6=${2:-any}
  local status
  status=$(ufw_status_text || true)
  [[ -n $status ]] || return 1
  awk -v want="$portproto" -v want_v6="$want_v6" '
    {
      port = $1
      is_v6 = 0
      action = $2
      dir = $3
      if ($2 == "(v6)") {
        is_v6 = 1
        action = $3
        dir = $4
      }
      if (port != want || action != "ALLOW" || dir != "OUT") next
      if (want_v6 == "any" || (want_v6 == "6" && is_v6) || (want_v6 == "4" && !is_v6)) found = 1
    }
    END { exit found ? 0 : 1 }
  ' <<<"$status"
}

rules_file_has() {
  local proto=$1 port=$2 file=$3 chain=$4
  [[ -f $file ]] || return 1
  grep -Eq -- "-A ${chain} -p ${proto} --dport ${port} -j ACCEPT" "$file"
}

out_rule_present() {
  local portproto=$1 proto=$2 port=$3
  local v4=1 v6=1
  if rules_file_has "$proto" "$port" /etc/ufw/user.rules ufw-user-output || ufw_rule_present "$portproto" 4; then
    v4=0
  fi
  if ! ufw_ipv6_enabled; then
    v6=0
  elif rules_file_has "$proto" "$port" /etc/ufw/user6.rules ufw6-user-output || ufw_rule_present "$portproto" 6; then
    v6=0
  fi
  [[ $v4 -eq 0 && $v6 -eq 0 ]]
}

before_allows_output() {
  local file=$1
  [[ -f $file ]] || return 1
  grep -Eq -- '-A ufw6?-before-output -o lo -j ACCEPT' "$file" || return 1
  grep -Eq -- '-A ufw6?-before-output .*RELATED,ESTABLISHED -j ACCEPT' "$file"
}

# Uncommented Server lines in pacman.conf and the Include files it names.
# scheme is "http" or "https" or "ftp", matched only as the URL scheme.
pacman_configs_use_scheme() {
  local scheme=$1
  shift
  local file line
  local -a files=("$@")
  [[ ${#files[@]} -gt 0 ]] || return 1
  for file in "${files[@]}"; do
    [[ -f $file ]] || continue
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ ^[[:space:]]*# ]] && continue
      [[ $line =~ ^[[:space:]]*Server[[:space:]]*=[[:space:]]*"$scheme":// ]] && return 0
    done <"$file"
  done
  return 1
}

pacman_config_files() {
  local line path
  [[ -f /etc/pacman.conf ]] || return 0
  printf '%s\n' /etc/pacman.conf
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*# ]] && continue
    if [[ $line =~ ^[[:space:]]*Include[[:space:]]*=[[:space:]]*([^[:space:]#]+) ]]; then
      path=${BASH_REMATCH[1]}
      printf '%s\n' "$path"
    fi
  done </etc/pacman.conf
}

firewall_preflight() {
  local ok=0
  if ! before_allows_output /etc/ufw/before.rules; then
    log "Refusing to change the outgoing policy. /etc/ufw/before.rules does not accept loopback output and established output."
    log "UFW's stock before.rules does both. This script will not invent those rules."
    ok=1
  else
    log "Loopback output and established output are accepted in /etc/ufw/before.rules. Those lines are left as they are."
  fi
  if ufw_ipv6_enabled; then
    if ! before_allows_output /etc/ufw/before6.rules; then
      log "Refusing to change the outgoing policy. IPV6=yes but /etc/ufw/before6.rules does not accept loopback output and established output."
      ok=1
    else
      log "IPv6 loopback output and established output are accepted in /etc/ufw/before6.rules."
    fi
  else
    log "IPV6 is not enabled in /etc/default/ufw. DHCPv6 rules are still added so a later IPV6=yes has them. before6.rules was not required."
  fi
  return "$ok"
}

# omarchy update (bin/omarchy-update) reaches the network in these ways:
#   pacman -Syu and keyring installs use Server lines. Omarchy's own repos and
#   the shipped mirror lists are HTTPS (pkgs.omarchy.org, stable-mirror,
#   mirror, rc-mirror). core/extra/multilib come from Include files, usually
#   /etc/pacman.d/mirrorlist, which are also HTTPS on a current install.
#   An uncommented http:// Server still needs port 80, so that port is opened
#   only when one is present. ftp:// is not opened; none of the shipped lists
#   use it.
#   omarchy-update-keyring fetches pkgs@omarchy.org with gpg --auto-key-locate
#   wkd, which is HTTPS, then pacman-key --populate from the package on disk.
#   It does not call a public HKP keyserver, so 11371 stays closed.
#   omarchy-update-dev is git pull of the checkout. yay -Sua clones the AUR
#   and mise up downloads tools. Those remotes are HTTPS. git:// (9418) and
#   SSH (22) stay closed. A PKGBUILD that is not http(s) will fail.
#   UFW cannot tell pacman from a browser on 80 or 443. The hosts list and
#   Cloudflare for Families still apply to names. Other ports stay denied.
# Uncomplicated Firewall:
#   https://wiki.archlinux.org/title/Uncomplicated_Firewall
step_firewall() {
  step "Firewall (UFW)"
  local -a rules=("${UFW_OUT_RULES[@]}")
  local -a pacman_files=()
  local pacman_file
  while IFS= read -r pacman_file; do
    [[ -n $pacman_file ]] && pacman_files+=("$pacman_file")
  done < <(pacman_config_files)
  log "Omarchy uses UFW. Its installer sets the default to deny incoming and allow outgoing, then allows LocalSend and Docker DNS in."
  log "This step changes outgoing only: the default becomes deny."
  log "Always allowed out: DHCP (67,68/udp), DNS (53/udp and 53/tcp), DHCPv6 (546,547/udp), and HTTPS (443/tcp)."
  log "HTTPS covers pacman mirrors, pkgs.omarchy.org, git and AUR over HTTPS, mise downloads, and GnuPG web key directory lookups. HKP keyserver port 11371, git port 9418, and SSH port 22 are not opened."
  if [[ ${#pacman_files[@]} -eq 0 ]]; then
    log "No /etc/pacman.conf was found, so no http:// mirror was seen. Outgoing 80/tcp is not added."
  elif pacman_configs_use_scheme http "${pacman_files[@]}"; then
    rules+=('80/tcp|tcp|80|omarchy-child-http')
    log "An uncommented pacman Server uses http://. Outgoing 80/tcp will be allowed for that mirror and for http package sources."
  else
    log "No uncommented pacman Server uses http://. Outgoing 80/tcp is not added."
  fi
  log "Incoming rules are left as Omarchy set them. Loopback is not given a new rule; UFW's before.rules already accepts it, and this step checks that those lines are still there."
  log "Established output stays accepted, so a connection that is already open is not cut."
  log "A browser can also connect on the web ports this step opens. UFW cannot tell it from pacman. The hosts list and the family DNS still apply to names. Ports used by chat and sync stay closed."
  if ! have_cmd ufw; then
    log "ufw is not installed. Omarchy's installer provides it. This script does not install packages. The firewall was not changed."
    return 0
  fi
  local policy
  policy=$(output_policy || true)
  log "Current default outgoing policy: ${policy:-unknown}."
  local spec portproto proto port comment missing=0
  for spec in "${rules[@]}"; do
    IFS='|' read -r portproto proto port comment <<<"$spec"
    if out_rule_present "$portproto" "$proto" "$port"; then
      log "outgoing $portproto is already allowed"
    else
      log "outgoing $portproto would be allowed ($comment)"
      missing=1
    fi
  done
  local active=1
  if ufw status 2>/dev/null | head -n 1 | grep -q 'Status: active'; then
    active=0
    log "ufw is active."
  else
    log "ufw is not active. A real run turns it on and enables it at boot, which is what makes the policy persistent."
  fi
  if [[ $policy == deny && $missing -eq 0 && $active -eq 0 ]]; then
    if firewall_preflight; then
      log "The outgoing policy, the update allows, and the loopback checks are already in place."
      return 0
    fi
    log "The policy is already deny, but the loopback check failed. No rule was changed."
    return 0
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    log "Would check loopback and established output in before.rules before changing the policy."
    log "Would run: ufw allow out for the ports listed above, then ufw default deny outgoing"
    [[ $active -ne 0 ]] && log "Would run: ufw --force enable, and systemctl enable ufw"
    changed "UFW default deny outgoing, allow DHCP, DNS, and package updates"
    note_undo "Firewall: ufw default allow outgoing restores Omarchy's outgoing policy. Remove the omarchy-child rules with ufw status numbered and ufw delete N. Incoming rules were not changed."
    return 0
  fi
  if ! firewall_preflight; then
    log "Firewall was not changed."
    return 0
  fi
  if ! ask_yes_no "Deny outgoing traffic except DHCP, DNS, and the package-update ports listed above?"; then
    log "Firewall left unchanged."
    return 0
  fi
  local file
  for file in /etc/default/ufw /etc/ufw/user.rules /etc/ufw/user6.rules; do
    if [[ -f $file ]]; then
      backup_file "$file"
      note_undo "Firewall file: restore $file from $LAST_BACKUP if a rule edit has to be reverted by hand."
    fi
  done
  for spec in "${rules[@]}"; do
    IFS='|' read -r portproto proto port comment <<<"$spec"
    if out_rule_present "$portproto" "$proto" "$port"; then
      continue
    fi
    ufw allow out "$portproto" comment "$comment"
    changed "allowed outgoing $portproto"
  done
  if [[ $policy != deny ]]; then
    ufw default deny outgoing
    changed "set UFW default outgoing policy to deny (was ${policy})"
  else
    log "default outgoing policy is already deny"
  fi
  if [[ $active -ne 0 ]]; then
    ufw --force enable
    changed "enabled ufw"
  fi
  if have_cmd systemctl; then
    systemctl enable ufw
  fi
  note_undo "Firewall: ufw default allow outgoing restores Omarchy's outgoing policy. Delete the omarchy-child rules, including HTTPS and HTTP, with ufw status numbered and ufw delete N. Incoming rules, including LocalSend and Docker DNS, were not changed."
  log "Outgoing policy is deny except DHCP, DNS, and the package-update ports. omarchy update and pacman can download. A browser can use those same ports."
}

# --- agent apps and plugins --------------------------------------------------
# What a child laptop loses, checked against omacom/omarchy branch quattro and
# https://omarchy.org/manual/ai/ :
#   Coding-agent CLIs. Only pi-coding-agent is in install/omarchy-base.packages.
#   The other names are the packages in bin/omarchy-install-ai-cli.
#   Desktop apps from Install > AI > Desktop, including Herdr Desktop, which is
#   the installer tree under ~/.local/share/herdr-app rather than a package.
#   omarchy-local-ai (base) and any ollama* package.
#   The bar widget omarchy.agents, this repo's patched copy local.agents, and
#   the service omarchy.local-models. First-party plugins stay in the package.
#   A bar widget is turned off by taking it out of bar.layout. A first-party
#   service is turned off by listing it in disabledPlugins.
# herdr itself is the persistent terminal (config/herdr/config.toml mirrors
# tmux; omarchy-launch-terminal-herdr is what Super+Ctrl+Return runs). The
# desktop depends on that command, so the herdr package stays. Herdr Desktop
# does not.
# omarchy update's package step is pacman -Syu (bin/omarchy-update-system-pkgs).
# That upgrades installed packages. It does not put a removed package back.
# Two one-shot migrations still install these if they have not been recorded:
#   migrations/1795318856.sh installs pi-coding-agent
#   migrations/1793563475.sh installs omarchy-local-ai
# Omarchy has no hold that stops an explicit omarchy-pkg-add, so this script
# does not write IgnorePkg. Run it again if a pending migration brings one back.
# migrations/1786273938.sh installs herdr. That package is not removed here.
# omarchy-pkg-drop is pacman -Rns --noconfirm of packages that are installed.
# It does not prompt, does not read $HOME, and does not use the network.
# The omarchy-remove-ai-* scripts are not called: they prompt, they use $HOME
# (which is root's home here), and several of them keep sign-ins.

# Optional CLIs from bin/omarchy-install-ai-cli, plus Pi from the base install.
AGENT_CLI_PACKAGES=(
  pi-coding-agent
  claude-code
  openai-codex
  grok-cli
  opencode
  github-copilot-cli
  crush-bin
  cursor-cli
  antigravity-cli
  muse-code
  oh-my-pi
  openrouter-ori
  kimi-code
  qwen-code
  deepseek-dsh
  minimax-code
  freebuff
  kilocode-cli
  devin-cli
  amp-cli
)

# Install > AI > Desktop. Herdr Desktop has no package.
AGENT_DESKTOP_PACKAGES=(
  amp-desktop-bin
  antigravity
  openai-codex-desktop
  claude-desktop
  grok-bot
  hermes-desktop
  lmstudio-bin
  openclaw
  opencode-desktop
  perplexity
  t3code-bin
  t3code-nightly-bin
)

AGENT_MODEL_PACKAGES=(
  omarchy-local-ai
  ollama
  ollama-cuda
  ollama-rocm
  ollama-vulkan
)

# Command names a user copy in ~/.local/bin would answer to. herdr is not here.
AGENT_LOCAL_BINS=(
  pi claude codex grok opencode copilot crush cursor-agent agy amp
  muse omp ori kimi qwen dsh mcode freebuff kilo devin
  hermes hermes-agent hermes-acp openclaw
  herdr-app herdr-core
  omarchy-agents-nostarters
)

# Homes that belong to one removed app. Relative to the child's home.
# ~/.config/herdr is the terminal's config and is not in this list.
AGENT_REL_PATHS=(
  .claude
  .claude.json
  .codex
  .grok
  .grokbot
  .pi
  .omp
  .copilot
  .qwen
  .cursor
  .kimi-code
  .hermes
  .openclaw
  .openclaw.update-captures
  .ollama
  .lmstudio
  .lmstudio-home-pointer
  .agents
  .t3
  .config/Claude
  .cache/Claude
  .cache/claude-cli-nodejs
  .cache/codex-runtimes
  .cache/Codex
  .config/Codex
  .config/opencode
  .local/share/opencode
  .config/amp
  .local/share/amp
  .cache/amp
  .config/amp-desktop
  .cache/amp-desktop-updater
  .gemini/antigravity
  .gemini/antigravity-cli
  .gemini/config
  .config/Antigravity
  .cache/antigravity-updater
  .config/devin
  .config/kilo
  '.config/Grok Bot'
  .config/Hermes
  '.config/LM Studio'
  .config/LM-Studio
  .local/share/herdr-app
  .config/herdr-app
  .local/share/t3code
  .cache/t3code-updater
  .config/t3code
  .config/t3code-v2
  .config/t3code-flags.conf
  .cache/Perplexity
  .cache/perplexity-rpc-server
  .local/share/perplexity-rpc-server
  .config/Perplexity
  .local/state/perplexity
  .config/perplexity-flags.conf
  .config/omarchy/defaults/agent
  .config/omarchy/agent-local
  .local/state/omarchy/agent-local
  .local/share/omarchy/agent-local
  .local/state/omarchy/agents
  .local/state/omarchy/openclaw-stopped
)

AGENT_BIND_MARK='# prepare-child-laptop.sh: Agent launcher keys do nothing for this account.'
AGENT_BIND_A='o.rebind("SUPER + SHIFT + CTRL + A", "Agent", "true")'
AGENT_BIND_X='o.rebind("SUPER + CTRL + X", "Agents", "true")'

AGENT_PLAN=()
CHILD_HOME=""
CHILD_UID=""
CHILD_GID=""

agent_plan() {
  AGENT_PLAN+=("$1")
}

agent_pkg_installed() {
  have_cmd pacman || return 1
  pacman -Qq "$1" >/dev/null 2>&1
}

agent_child_ids() {
  CHILD_UID=""
  CHILD_GID=""
  have_cmd id || return 1
  CHILD_UID=$(id -u "$CHILD_USER")
  CHILD_GID=$(id -g "$CHILD_USER")
}

agent_home_ok() {
  local home=$1
  [[ -n $home && $home == /* && $home != / && -d $home ]]
}

agent_under_home() {
  local path=$1 home=$2
  [[ -n $path && -n $home && $home != / && $path == "$home"/* && $path != "$home" ]]
}

agent_run_as_child() {
  local -a env_cmd=(env "HOME=$CHILD_HOME" "USER=$CHILD_USER" "LOGNAME=$CHILD_USER")
  if [[ -n $CHILD_UID && -d /run/user/$CHILD_UID ]]; then
    env_cmd+=("XDG_RUNTIME_DIR=/run/user/$CHILD_UID")
  fi
  if have_cmd runuser; then
    runuser -u "$CHILD_USER" -- "${env_cmd[@]}" "$@"
    return
  fi
  if have_cmd su; then
    local quoted
    printf -v quoted '%q ' "$@"
    # shellcheck disable=SC2086
    su -s /bin/bash "$CHILD_USER" -c "$(printf '%q ' "${env_cmd[@]}")$quoted"
    return
  fi
  log "Could not run a command as $CHILD_USER. runuser and su are both missing."
  return 1
}

agent_chown() {
  local path=$1
  [[ -n $CHILD_UID && -n $CHILD_GID ]] || return 0
  [[ -e $path || -L $path ]] || return 0
  chown "$CHILD_UID:$CHILD_GID" -- "$path"
}

agent_desktop_stub() {
  cat <<'EOF'
[Desktop Entry]
Type=Application
Name=Agent
NoDisplay=true
Hidden=true
EOF
}

agent_shell_default() {
  local candidate
  for candidate in \
    /usr/share/omarchy/config/omarchy/shell.json \
    "${OMARCHY_PATH:-/usr/share/omarchy}/config/omarchy/shell.json"
  do
    if [[ -f $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# Prints plugin directory names, one per line, that are AI or agent plugins.
# Matrix Screens, Pulse, and Omarchy Plugin Manager are never printed.
agent_ai_plugin_ids() {
  local plugins=$1
  [[ -d $plugins ]] || return 0
  have_cmd python3 || return 0
  python3 - "$plugins" <<'PY'
import json
import os
import sys

root = sys.argv[1]
keep = {
    "io.github.whiskeytangofussell.matrixscreens",
    "io.github.sanchokusika.pulse",
    "kel.plugin-manager",
}
first_party = {"local.agents", "omarchy.agents", "omarchy.local-models"}
keywords = (
    "agent",
    "claude",
    "codex",
    "copilot",
    "ollama",
    "grok",
    "opencode",
    "openclaw",
    "hermes",
    "antigravity",
    "perplexity",
    "lmstudio",
    "lm-studio",
    "local-model",
    "openai",
    "deepseek",
    "chatgpt",
    "kilocode",
    "minimax",
    "freebuff",
    "openrouter",
    "qwen",
    "kimi",
    "devin",
    "cursor-agent",
    "cursor-cli",
)


def interesting(plugin_id, manifest):
    if plugin_id in keep:
        return False
    if plugin_id in first_party:
        return True
    cloned = ""
    omarchy = manifest.get("omarchy")
    if isinstance(omarchy, dict):
        cloned = omarchy.get("clonedFrom") or ""
    if cloned in first_party:
        return True
    bar = manifest.get("barWidget")
    category = ""
    if isinstance(bar, dict) and isinstance(bar.get("category"), str):
        category = bar["category"]
    if category.lower() == "ai":
        return True
    name = manifest.get("name") if isinstance(manifest.get("name"), str) else ""
    haystack = (plugin_id + " " + name).lower()
    return any(word in haystack for word in keywords)


try:
    names = sorted(os.listdir(root))
except OSError as exc:
    print(f"could not read plugins: {exc}", file=sys.stderr)
    raise SystemExit(0)

for name in names:
    if name.startswith(".") or name in {".", ".."} or "/" in name or ".." in name.split("."):
        continue
    path = os.path.join(root, name)
    if not (os.path.isdir(path) or os.path.islink(path)):
        continue
    if name == "local.agents":
        print(name)
        continue
    manifest_path = os.path.join(path, "manifest.json")
    if not os.path.isfile(manifest_path):
        continue
    try:
        with open(manifest_path, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, json.JSONDecodeError):
        print(f"skipping unreadable manifest: {manifest_path}", file=sys.stderr)
        continue
    plugin_id = manifest.get("id") if isinstance(manifest.get("id"), str) else name
    if plugin_id in keep or name in keep:
        continue
    if interesting(plugin_id, manifest) or interesting(name, manifest):
        print(name)
PY
}

# Prints "change" lines. With apply, writes the file when something changes.
# Extra arguments are user plugin ids to take off the bar.
agent_edit_shell_json() {
  local mode=$1 file=$2
  shift 2
  have_cmd python3 || return 2
  python3 - "$mode" "$file" "$@" <<'PY'
import json
import os
import sys

mode, path = sys.argv[1], sys.argv[2]
extra = [item for item in sys.argv[3:] if item]
bar_ids = {"omarchy.agents", "local.agents", *extra}
disable_id = "omarchy.local-models"

with open(path, encoding="utf-8") as fh:
    try:
        data = json.load(fh)
    except json.JSONDecodeError as exc:
        print(f"shell.json is not JSON ({exc})", file=sys.stderr)
        raise SystemExit(2)

if not isinstance(data, dict):
    print("shell.json is not an object", file=sys.stderr)
    raise SystemExit(2)

changes = []
bar = data.get("bar")
layout = bar.get("layout") if isinstance(bar, dict) else None
if isinstance(layout, dict):
    for section, entries in list(layout.items()):
        if not isinstance(entries, list):
            continue
        kept = []
        for entry in entries:
            entry_id = entry.get("id") if isinstance(entry, dict) else None
            if entry_id in bar_ids:
                changes.append(f"remove {entry_id} from bar.layout.{section}")
                continue
            kept.append(entry)
        layout[section] = kept

dock = data.get("dock")
if isinstance(dock, dict) and isinstance(dock.get("pinned"), list):
    pinned = []
    for item in dock["pinned"]:
        if item == "omarchy-agent":
            changes.append("remove omarchy-agent from dock.pinned")
            continue
        pinned.append(item)
    dock["pinned"] = pinned

plugins = data.get("plugins")
if isinstance(plugins, list):
    kept = []
    for entry in plugins:
        entry_id = entry.get("id") if isinstance(entry, dict) else entry
        if entry_id in bar_ids:
            changes.append(f"remove {entry_id} from plugins")
            continue
        kept.append(entry)
    data["plugins"] = kept

disabled = data.get("disabledPlugins")
if "disabledPlugins" in data and not isinstance(disabled, list):
    print("disabledPlugins is not a list, so omarchy.local-models was not added", file=sys.stderr)
elif isinstance(disabled, list):
    if disable_id not in disabled:
        disabled.append(disable_id)
        changes.append(f"add {disable_id} to disabledPlugins")
else:
    data["disabledPlugins"] = [disable_id]
    changes.append(f"add {disable_id} to disabledPlugins")

for line in changes:
    print(line)

if mode == "apply" and changes:
    tmp = path + ".omarchy-child-new"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
PY
}

# Prints "changed" or "unchanged". Exit 2 when the file cannot be edited safely.
agent_mise_claude() {
  local mode=$1 file=$2
  have_cmd python3 || return 2
  python3 - "$mode" "$file" <<'PY'
import os
import sys

mode, path = sys.argv[1], sys.argv[2]
tool = "claude"

def has_claude(body):
    return f'"{tool}"' in body or f"'{tool}'" in body

if not os.path.exists(path):
    print("create disable_tools")
    if mode == "apply":
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write('[settings]\ndisable_tools = ["claude"]\n')
    raise SystemExit(0)

with open(path, encoding="utf-8") as fh:
    text = fh.read()

if "settings" in text and "disable_tools" not in text:
    for line in text.splitlines():
        stripped = line.split("#", 1)[0].strip()
        if stripped.startswith("settings") and "=" in stripped and "{" in stripped:
            print("inline settings table", file=sys.stderr)
            raise SystemExit(2)

lines = text.splitlines()
section = ""
settings_at = None
tools_at = None
for index, line in enumerate(lines):
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]") and "=" not in stripped:
        section = stripped.strip("[]").strip().lower()
        if section == "settings" and settings_at is None:
            settings_at = index
        continue
    if section == "settings" and stripped.startswith("disable_tools") and "=" in stripped:
        tools_at = index
        break

if tools_at is not None and has_claude(lines[tools_at]):
    print("unchanged")
    raise SystemExit(0)

if tools_at is not None:
    body = lines[tools_at]
    left, right = body.split("=", 1)
    bracket = right.find("[")
    close = right.rfind("]")
    if bracket < 0 or close < bracket:
        print("disable_tools is not a one-line array", file=sys.stderr)
        raise SystemExit(2)
    inside = right[bracket + 1:close].strip()
    if inside:
        inserted = right[:close] + ', "claude"' + right[close:]
    else:
        inserted = right[: bracket + 1] + '"claude"' + right[close:]
    lines[tools_at] = left + "=" + inserted
    print("add claude to disable_tools")
elif settings_at is not None:
    lines.insert(settings_at + 1, 'disable_tools = ["claude"]')
    print("add disable_tools under settings")
else:
    if lines and lines[-1] != "":
        lines.append("")
    lines.extend(["[settings]", 'disable_tools = ["claude"]'])
    print("append disable_tools")

if mode == "apply":
    out = "\n".join(lines)
    if text.endswith("\n") or out:
        if not out.endswith("\n"):
            out += "\n"
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(out)
PY
}

agent_account_homes() {
  local home=$1
  [[ -d $home/.local/state/omarchy/agents/accounts ]] || return 0
  have_cmd python3 || return 0
  python3 - "$home" <<'PY'
import json
import os
import sys

home = os.path.realpath(sys.argv[1])
root = os.path.join(home, ".local/state/omarchy/agents/accounts")
deny = {
    home,
    os.path.join(home, ".config"),
    os.path.join(home, ".local"),
    os.path.join(home, ".ssh"),
    os.path.join(home, ".gnupg"),
    os.path.join(home, "Documents"),
    os.path.join(home, "Desktop"),
    os.path.join(home, "Downloads"),
    os.path.join(home, "Work"),
    os.path.join(home, "Games"),
}

def walk(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "home" and isinstance(value, str) and value.startswith("/"):
                yield value
            else:
                yield from walk(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk(value)

seen = set()
try:
    names = os.listdir(root)
except OSError:
    raise SystemExit(0)
for name in names:
    path = os.path.join(root, name)
    if not os.path.isfile(path) or not name.endswith(".json"):
        continue
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, json.JSONDecodeError):
        continue
    for raw in walk(data):
        try:
            target = os.path.realpath(raw)
        except OSError:
            continue
        if target in seen or target in deny:
            continue
        if not (target == home or target.startswith(home + os.sep)):
            continue
        if target == home or home.startswith(target + os.sep):
            continue
        seen.add(target)
        print(target)
PY
}

agent_lmstudio_target() {
  local home=$1 pointer target lower
  pointer=$home/.lmstudio-home-pointer
  [[ -f $pointer && ! -L $pointer ]] || return 0
  IFS= read -r target <"$pointer" || true
  target=${target%$'\r'}
  [[ $target == /* && -d $target && ! -L $target ]] || return 0
  [[ $target != / && $target != "$home" ]] || return 0
  [[ $home == "$target"/* ]] && return 0
  case $target in
    /bin | /boot | /dev | /etc | /home | /lib | /lib64 | /opt | /proc | /root | /run | /sbin | /sys | /tmp | /usr | /var)
      return 0
      ;;
  esac
  lower=${target,,}
  [[ $lower == *lmstudio* || $lower == *lm-studio* || $lower == *"lm studio"* ]] || return 0
  printf '%s\n' "$target"
}

agent_bindings_missing() {
  local file=$1
  [[ -f $file ]] || return 0
  grep -qxF -- "$AGENT_BIND_A" "$file" && grep -qxF -- "$AGENT_BIND_X" "$file" && return 1
  return 0
}

agent_stub_text() {
  agent_desktop_stub
}

agent_launcher_needs_work() {
  local home=$1 base dest system stub current
  local -a names=()
  shopt -s nullglob
  names=(/usr/share/applications/omarchy-agent.desktop /usr/share/applications/omarchy-agent-*.desktop)
  if [[ -d $home/.local/share/applications ]]; then
    names+=("$home"/.local/share/applications/omarchy-agent.desktop "$home"/.local/share/applications/omarchy-agent-*.desktop "$home"/.local/share/applications/omarchy-models-*.desktop)
  fi
  shopt -u nullglob
  stub=$(agent_stub_text)
  for dest in "${names[@]}"; do
    base=$(basename -- "$dest")
    system=/usr/share/applications/$base
    dest=$home/.local/share/applications/$base
    if [[ -f $system ]]; then
      if [[ ! -f $dest ]] || ! cmp -s <(printf '%s\n' "$stub") "$dest"; then
        return 0
      fi
    elif [[ -e $dest || -L $dest ]]; then
      return 0
    fi
  done
  return 1
}

agent_collect() {
  local home=$1 pkg rel path plugins id bin_name file base
  local -a ids=()
  AGENT_PLAN=()
  for pkg in "${AGENT_CLI_PACKAGES[@]}" "${AGENT_DESKTOP_PACKAGES[@]}" "${AGENT_MODEL_PACKAGES[@]}"; do
    if agent_pkg_installed "$pkg"; then
      agent_plan "package $pkg"
    fi
  done
  if [[ -z $home ]]; then
    return 0
  fi
  for rel in "${AGENT_REL_PATHS[@]}"; do
    path=$home/$rel
    if [[ -e $path || -L $path ]]; then
      agent_plan "file $path"
    fi
  done
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    agent_plan "account home $path"
  done < <(agent_account_homes "$home" || true)
  path=$(agent_lmstudio_target "$home" || true)
  if [[ -n $path ]]; then
    agent_plan "LM Studio models $path"
  fi
  if [[ -d /var/lib/ollama && ! -L /var/lib/ollama ]]; then
    agent_plan "ollama models /var/lib/ollama"
  fi
  for bin_name in "${AGENT_LOCAL_BINS[@]}"; do
    path=$home/.local/bin/$bin_name
    if [[ -e $path || -L $path ]]; then
      agent_plan "command $path"
    fi
  done
  path=$home/.local/bin/t3
  if [[ -L $path ]]; then
    case $(readlink -- "$path" || true) in
      "$home/.t3/bin/t3" | /usr/bin/t3 | /usr/bin/t3-nightly)
        agent_plan "command $path"
        ;;
    esac
  fi
  for bin_name in node npm npx; do
    path=$home/.local/bin/$bin_name
    if [[ -L $path && $(readlink -- "$path" || true) == "$home/.hermes"/* ]]; then
      agent_plan "command $path"
    fi
  done
  plugins=$home/.config/omarchy/plugins
  if [[ -d $plugins ]]; then
    while IFS= read -r id; do
      [[ -n $id ]] || continue
      ids+=("$id")
      agent_plan "plugin $plugins/$id"
    done < <(agent_ai_plugin_ids "$plugins" || true)
  fi
  if [[ -f $home/.config/omarchy/shell.json ]]; then
    if agent_edit_shell_json check "$home/.config/omarchy/shell.json" "${ids[@]}" | grep -q .; then
      agent_plan "shell config $home/.config/omarchy/shell.json"
    fi
  elif agent_shell_default >/dev/null; then
    agent_plan "shell config $home/.config/omarchy/shell.json (copied from the packaged default, then edited)"
  fi
  if agent_bindings_missing "$home/.config/hypr/bindings.lua"; then
    agent_plan "keybindings $home/.config/hypr/bindings.lua"
  fi
  if agent_launcher_needs_work "$home"; then
    agent_plan "Agent launcher desktop entries for $CHILD_USER"
  fi
  file=$home/.config/mise/config.toml
  if [[ ! -f $file ]] || ! grep -q 'disable_tools' "$file" || ! grep -q '"claude"' "$file"; then
    agent_plan "mise disable_tools claude in $file"
  fi
  if have_cmd mise; then
    local tool listing
    for tool in claude pi codex crush copilot opencode grok ori cursor-agent muse oh-my-pi antigravity-cli; do
      listing=$(agent_run_as_child mise ls "$tool" 2>/dev/null || true)
      if [[ -n ${listing//[[:space:]]/} ]]; then
        agent_plan "mise tool $tool"
      fi
    done
  fi
  shopt -s nullglob
  local -a units=()
  units=("$home"/.config/systemd/user/hermes-gateway*.service "$home"/.config/systemd/user/openclaw-gateway.service "$home"/.config/systemd/user/openclaw-node.service "$home"/.config/systemd/user/omarchy-hermes-theme.service "$home"/.config/containers/systemd/omarchy-agent-local-model-*.container "$home"/.config/containers/systemd/omarchy-agent-local.network)
  shopt -u nullglob
  for file in "${units[@]}"; do
    [[ -e $file || -L $file ]] || continue
    agent_plan "unit $file"
  done
}

agent_remove_path() {
  local path=$1 home=$2
  agent_under_home "$path" "$home" || return 1
  [[ -e $path || -L $path ]] || return 0
  rm -rf -- "$path"
}

agent_hide_launchers() {
  local home=$1 base dest system stub wrote=0
  local -a names=()
  local apps=$home/.local/share/applications
  shopt -s nullglob
  names=(/usr/share/applications/omarchy-agent.desktop /usr/share/applications/omarchy-agent-*.desktop)
  if [[ -d $apps ]]; then
    names+=("$apps"/omarchy-agent.desktop "$apps"/omarchy-agent-*.desktop "$apps"/omarchy-models-*.desktop)
  fi
  shopt -u nullglob
  stub=$(agent_stub_text)
  if [[ ${#names[@]} -gt 0 ]]; then
    install -d -o "$CHILD_UID" -g "$CHILD_GID" -m 755 -- "$apps"
  fi
  for dest in "${names[@]}"; do
    base=$(basename -- "$dest")
    [[ $base == omarchy-agent.desktop || $base == omarchy-agent-*.desktop || $base == omarchy-models-*.desktop ]] || continue
    system=/usr/share/applications/$base
    dest=$apps/$base
    if [[ -f $system ]]; then
      if [[ -f $dest ]] && cmp -s <(printf '%s\n' "$stub") "$dest"; then
        continue
      fi
      printf '%s\n' "$stub" >"$dest"
      chmod 644 -- "$dest"
      agent_chown "$dest"
      wrote=1
      changed "hid launcher $base for $CHILD_USER"
    elif [[ -e $dest || -L $dest ]]; then
      rm -f -- "$dest"
      wrote=1
      changed "removed launcher $dest"
    fi
  done
  if [[ -d $apps ]]; then
    local file
    shopt -s nullglob
    for file in "$apps"/*.desktop; do
      [[ -f $file ]] || continue
      if grep -q 'omarchy-launch-terminal-herdr' "$file"; then
        continue
      fi
      if grep -Eq 'herdr-app|herdr-core' "$file"; then
        rm -f -- "$file"
        wrote=1
        changed "removed Herdr Desktop launcher $file"
      fi
    done
    shopt -u nullglob
  fi
  local icon
  shopt -s nullglob
  for icon in "$home"/.local/share/icons/hicolor/scalable/apps/omarchy-models-*.svg; do
    if [[ -L $icon && $(readlink -- "$icon" || true) == *"/current/icons/"* ]]; then
      continue
    fi
    rm -f -- "$icon"
    wrote=1
    changed "removed model icon $icon"
  done
  shopt -u nullglob
  if [[ $wrote -eq 1 ]] && have_cmd update-desktop-database; then
    agent_run_as_child update-desktop-database "$apps" >/dev/null 2>&1 || true
  fi
}

agent_write_bindings() {
  local file=$1 dir
  dir=$(dirname -- "$file")
  if [[ -f $file ]] && ! agent_bindings_missing "$file"; then
    return 0
  fi
  install -d -o "$CHILD_UID" -g "$CHILD_GID" -m 755 -- "$dir"
  if [[ -f $file ]]; then
    backup_file "$file"
    note_undo "Agent keys: restore $file from $LAST_BACKUP"
    if ! grep -qxF -- "$AGENT_BIND_MARK" "$file"; then
      printf '\n%s\n' "$AGENT_BIND_MARK" >>"$file"
    fi
    if ! grep -qxF -- "$AGENT_BIND_A" "$file"; then
      printf '%s\n' "$AGENT_BIND_A" >>"$file"
    fi
    if ! grep -qxF -- "$AGENT_BIND_X" "$file"; then
      printf '%s\n' "$AGENT_BIND_X" >>"$file"
    fi
  else
    printf '%s\n' "$AGENT_BIND_MARK" "$AGENT_BIND_A" "$AGENT_BIND_X" >"$file"
    note_undo "Agent keys: delete $file if it should go back to Omarchy's packaged bindings only."
  fi
  chmod 644 -- "$file"
  agent_chown "$file"
  changed "pointed Agent hotkeys at true in $file"
}

agent_apply_shell() {
  local home=$1 file default
  shift
  local -a ids=("$@")
  file=$home/.config/omarchy/shell.json
  if [[ ! -f $file ]]; then
    default=$(agent_shell_default || true)
    if [[ -z $default ]]; then
      log "No $file and no packaged shell.json. The bar and the dock were not edited."
      return 0
    fi
    install -d -o "$CHILD_UID" -g "$CHILD_GID" -m 755 -- "$(dirname -- "$file")"
    cp -a -- "$default" "$file"
    agent_chown "$file"
    note_undo "Shell: delete $file to use the packaged bar and dock again. It was copied from $default."
    log "Copied $default to $file so the agent entries can be removed without replacing the rest of the bar."
  fi
  local report
  if ! report=$(agent_edit_shell_json check "$file" "${ids[@]}"); then
    log "shell.json was not edited."
    return 0
  fi
  [[ -n $report ]] || return 0
  backup_file "$file"
  note_undo "Shell: restore $file from $LAST_BACKUP"
  if ! agent_edit_shell_json apply "$file" "${ids[@]}" >/dev/null; then
    log "WARNING: shell.json could not be updated. The backup is $LAST_BACKUP."
    return 0
  fi
  agent_chown "$file"
  changed "updated $file (agents bar, local models, Agent dock pin)"
}

agent_drop_packages() {
  local -a present=()
  local pkg
  for pkg in "$@"; do
    if agent_pkg_installed "$pkg"; then
      present+=("$pkg")
    fi
  done
  if [[ ${#present[@]} -eq 0 ]]; then
    return 0
  fi
  if have_cmd omarchy-pkg-drop; then
    if omarchy-pkg-drop "${present[@]}"; then
      for pkg in "${present[@]}"; do
        if agent_pkg_installed "$pkg"; then
          log "WARNING: $pkg is still installed after omarchy-pkg-drop."
        else
          changed "removed package $pkg"
        fi
      done
      note_undo "Packages: pacman -S --needed ${present[*]}"
      return 0
    fi
    log "omarchy-pkg-drop could not remove every package. Trying each installed package on its own."
  fi
  if ! have_cmd pacman; then
    log "pacman is not available. Packages were not removed."
    return 0
  fi
  local -a removed=()
  for pkg in "${present[@]}"; do
    agent_pkg_installed "$pkg" || continue
    if pacman -Rns --noconfirm -- "$pkg"; then
      if agent_pkg_installed "$pkg"; then
        log "WARNING: $pkg is still installed after pacman -Rns."
      else
        changed "removed package $pkg"
        removed+=("$pkg")
      fi
    else
      log "WARNING: pacman could not remove $pkg. It was left installed."
    fi
  done
  if [[ ${#removed[@]} -gt 0 ]]; then
    note_undo "Packages: pacman -S --needed ${removed[*]}"
  fi
}

agent_stop_user_apps() {
  local name
  have_cmd pkill || return 0
  [[ -n $CHILD_UID ]] || return 0
  for name in amp-desktop claude-desktop ChatGPT antigravity grok-bot ollama claude pi codex opencode hermes openclaw; do
    pkill -u "$CHILD_UID" -x "$name" >/dev/null 2>&1 || true
  done
}

agent_apply() {
  local home=$CHILD_HOME
  local rel path id tool listing file report
  local -a plugin_ids=()
  if [[ -n $home && -d $home/.config/omarchy/plugins ]]; then
    while IFS= read -r id; do
      [[ -n $id ]] && plugin_ids+=("$id")
    done < <(agent_ai_plugin_ids "$home/.config/omarchy/plugins" || true)
  fi
  agent_stop_user_apps
  if have_cmd systemctl && systemctl cat ollama.service >/dev/null 2>&1; then
    systemctl disable --now ollama.service >/dev/null 2>&1 || log "WARNING: ollama.service did not stop. Package removal still runs."
  fi
  if [[ -n $home ]]; then
    agent_run_as_child systemctl --user disable --now hermes-gateway.service openclaw-gateway.service openclaw-node.service omarchy-hermes-theme.service >/dev/null 2>&1 || true
  fi
  agent_drop_packages "${AGENT_CLI_PACKAGES[@]}" "${AGENT_DESKTOP_PACKAGES[@]}" "${AGENT_MODEL_PACKAGES[@]}"
  if [[ -z $home ]]; then
    return 0
  fi
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    if agent_remove_path "$path" "$home"; then
      changed "removed $path"
    else
      log "WARNING: refused to remove $path because it is not under $home."
    fi
  done < <(agent_account_homes "$home" || true)
  path=$(agent_lmstudio_target "$home" || true)
  if [[ -n $path ]]; then
    rm -rf -- "$path"
    changed "removed LM Studio models $path"
  fi
  for rel in "${AGENT_REL_PATHS[@]}"; do
    path=$home/$rel
    [[ -e $path || -L $path ]] || continue
    if agent_remove_path "$path" "$home"; then
      changed "removed $path"
    fi
  done
  if [[ -d /var/lib/ollama && ! -L /var/lib/ollama ]]; then
    rm -rf -- /var/lib/ollama
    changed "removed /var/lib/ollama"
  fi
  local bin_name
  for bin_name in "${AGENT_LOCAL_BINS[@]}"; do
    path=$home/.local/bin/$bin_name
    [[ -e $path || -L $path ]] || continue
    rm -f -- "$path"
    changed "removed $path"
  done
  path=$home/.local/bin/t3
  if [[ -L $path ]]; then
    case $(readlink -- "$path" || true) in
      "$home/.t3/bin/t3" | /usr/bin/t3 | /usr/bin/t3-nightly)
        rm -f -- "$path"
        changed "removed $path"
        ;;
    esac
  fi
  for bin_name in node npm npx; do
    path=$home/.local/bin/$bin_name
    if [[ -L $path && $(readlink -- "$path" || true) == "$home/.hermes"/* ]]; then
      rm -f -- "$path"
      changed "removed $path"
    fi
  done
  shopt -s nullglob
  local -a units=()
  units=(
    "$home"/.config/systemd/user/hermes-gateway*.service
    "$home"/.config/systemd/user/hermes-gateway*.service.bak
    "$home"/.config/systemd/user/openclaw-gateway.service
    "$home"/.config/systemd/user/openclaw-node.service
    "$home"/.config/systemd/user/omarchy-hermes-theme.service
    "$home"/.config/containers/systemd/omarchy-agent-local-model-*.container
    "$home"/.config/containers/systemd/omarchy-agent-local.network
  )
  shopt -u nullglob
  for file in "${units[@]}"; do
    [[ -e $file || -L $file ]] || continue
    rm -f -- "$file"
    changed "removed $file"
  done
  for id in "${plugin_ids[@]}"; do
    [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
    [[ $id == *..* ]] && continue
    path=$home/.config/omarchy/plugins/$id
    if agent_remove_path "$path" "$home"; then
      changed "removed plugin $path"
    fi
  done
  agent_apply_shell "$home" "${plugin_ids[@]}"
  agent_write_bindings "$home/.config/hypr/bindings.lua"
  agent_hide_launchers "$home"
  file=$home/.config/mise/config.toml
  if report=$(agent_mise_claude check "$file"); then
    if [[ $report != unchanged ]]; then
      if [[ -f $file ]]; then
        backup_file "$file"
        note_undo "Mise: restore $file from $LAST_BACKUP"
      else
        note_undo "Mise: delete $file if claude should be allowed to install again. Or remove claude from disable_tools."
      fi
      if agent_mise_claude apply "$file" >/dev/null; then
        agent_chown "$file"
        [[ -d $home/.config/mise ]] && agent_chown "$home/.config/mise"
        changed "disabled the claude mise tool in $file"
      else
        log "WARNING: $file was not changed. disable_tools could not be edited safely."
      fi
    fi
  else
    log "WARNING: $file was left unchanged. Its [settings] table is not a form this script edits."
  fi
  if have_cmd mise; then
    for tool in claude pi codex crush copilot opencode grok ori cursor-agent muse oh-my-pi antigravity-cli; do
      listing=$(agent_run_as_child mise ls "$tool" 2>/dev/null || true)
      [[ -n ${listing//[[:space:]]/} ]] || continue
      agent_run_as_child pkill -x "$tool" >/dev/null 2>&1 || true
      if agent_run_as_child mise uninstall --all "$tool"; then
        changed "uninstalled mise tool $tool"
      else
        log "WARNING: mise uninstall --all $tool failed."
      fi
    done
    agent_run_as_child mise reshim >/dev/null 2>&1 || true
  fi
  note_undo "Agent files that were deleted, including sign-ins and history, were not copied. They cannot be restored from this script."
}

step_agents() {
  step "Agent apps and plugins"
  log "This removes coding agents, AI desktop apps, local model runtimes, and agent plugins."
  log "Packages are removed for the whole machine, with pacman -Rns and no download. omarchy-pkg-drop is that command when it is on PATH."
  log "Files, plugins, and the mise claude disable are changed only in the child account's home. Root's home is not used."
  log "Left in place: the herdr package and the herdr command. That is the persistent terminal Omarchy opens, not Herdr Desktop. ~/.config/herdr stays."
  log "Also left in place: Matrix Screens, Pulse, Omarchy Plugin Manager, any other plugin, Podman itself, and everything under /usr/share/omarchy."
  log "omarchy update's pacman -Syu does not reinstall a package that was removed. A migration that has not run yet can still install pi-coding-agent or omarchy-local-ai. Omarchy has no hold that stops that install. Run this script again if one of them comes back."
  if [[ -z $CHILD_USER ]]; then
    log "No child account is selected, so this dry run cannot see that account's files."
  else
    CHILD_HOME=$(getent passwd "$CHILD_USER" 2>/dev/null | awk -F: 'NR == 1 { print $6; exit }')
    if [[ -z $CHILD_HOME && -r /etc/passwd ]]; then
      CHILD_HOME=$(awk -F: -v u="$CHILD_USER" '$1 == u { print $6; exit }' /etc/passwd)
    fi
    if ! agent_home_ok "$CHILD_HOME"; then
      log "$CHILD_USER has no usable home directory (${CHILD_HOME:-unknown}). Files in a home were not changed."
      CHILD_HOME=""
    else
      agent_child_ids || true
      log "Child home: $CHILD_HOME"
    fi
  fi
  if ! have_cmd pacman; then
    log "pacman is not on PATH, so installed packages cannot be listed or removed."
  fi
  agent_collect "${CHILD_HOME:-}"
  if [[ ${#AGENT_PLAN[@]} -eq 0 ]]; then
    log "Agent apps, agent files, and agent plugins are already absent."
    if [[ $DRY_RUN -eq 1 && -z $CHILD_USER ]]; then
      log "A real run checks the account you pick and removes anything from the list above that is there."
      changed "remove agent apps and plugins from the chosen account"
      note_undo "Agents: pacman -S --needed restores a removed package. Restore shell.json, hypr bindings, and the mise config from the .bak copies. Delete Hidden desktop files in the child's applications directory to show Agent again. Deleted sign-ins and history are not kept."
    fi
    return 0
  fi
  log "This would remove:"
  local item
  for item in "${AGENT_PLAN[@]}"; do
    log "  $item"
  done
  if [[ $DRY_RUN -eq 1 ]]; then
    changed "remove agent apps and plugins"
    note_undo "Agents: pacman -S --needed restores a removed package. Restore shell.json, hypr bindings, and the mise config from the .bak copies. Delete Hidden desktop files in the child's applications directory to show Agent again. Deleted sign-ins and history are not kept."
    return 0
  fi
  if ! ask_yes_no "Remove these agent apps and plugins now?"; then
    log "Agent apps and plugins were left in place."
    return 0
  fi
  agent_apply
  note_undo "Agents: a later omarchy update does not put these packages back. A still-pending migration can install pi-coding-agent or omarchy-local-ai. Run this script again if that happens."
}

step_summary() {
  local item
  step "Summary"
  if [[ ${#CHANGES[@]} -eq 0 ]]; then
    log "No changes."
  else
    log "Changes:"
    for item in "${CHANGES[@]}"; do
      log "  - $item"
    done
  fi
  log ""
  log "Undo:"
  if [[ ${#UNDOS[@]} -eq 0 ]]; then
    log "  Nothing to undo."
  else
    local -A seen=()
    for item in "${UNDOS[@]}"; do
      [[ -n ${seen[$item]+x} ]] && continue
      seen[$item]=1
      log "  - $item"
    done
  fi
  log ""
  log "Post-install locks root. Do not run it again after this script has removed sudo."
  log "This script does not change BIOS settings, Secure Boot, or the bootloader, and it does not install packages."
  log "The agent step removes agent packages that are already installed. Other software is left installed."
  if [[ $DRY_RUN -eq 1 ]]; then
    log "Dry run: no system file was changed."
  else
    log "Log: $LOG_FILE"
  fi
}

parse_args() {
  local arg
  for arg in "$@"; do
    case $arg in
      --dry-run) DRY_RUN=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        die "unknown argument: $arg"
        ;;
    esac
  done
}

require_root() {
  [[ $EUID -eq 0 ]] && return 0
  printf '%s\n' "This script changes accounts, agent apps, /etc/hosts, DNS, the firewall, and who can change Wi-Fi. It has to run as root." >&2
  if ! have_cmd sudo; then
    die "sudo is not available. Log in as root on a text console and run the script again."
  fi
  printf '%s\n' "Running it again with sudo." >&2
  exec sudo -- "$0" "$@"
}

main() {
  parse_args "$@"
  require_root "$@"

  if [[ $DRY_RUN -eq 0 ]]; then
    need_tty
    mkdir -p -- "$STATE_DIR"
  fi

  log ""
  log "==> prepare-child-laptop $(date -Is 2>/dev/null || date) dry_run=$DRY_RUN"
  log "The firewall leaves HTTPS open so omarchy update and pacman can download. Other outgoing ports stay closed."
  log "BIOS settings, Secure Boot, bootloader passwords, and package installs are out of scope."
  log "Agent apps and agent plugins are removed. The herdr terminal and other software stay."

  step_pick_user
  step_root_password
  step_sudo
  step_agents
  step_hosts
  step_dns
  step_firewall
  step_wifi
  step_summary
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
