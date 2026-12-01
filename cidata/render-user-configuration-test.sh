#!/usr/bin/env bash
# Selection and JSON checks for cidata/render-user-configuration.sh.
# Uses a fake lsblk/findmnt so it does not read or write a real disk.

set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
renderer=$script_dir/render-user-configuration.sh
template=$script_dir/user_configuration.json
ORIG_PATH=$PATH
template_hash=$(sha256sum "$template")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fake_bin=$work/bin
meta=$work/meta
mkdir -p "$fake_bin" "$meta/PKNAME" "$meta/TYPE"

cat >"$fake_bin/lsblk" <<'EOF'
#!/bin/bash
set -euo pipefail
if [[ ${1:-} == "-J" ]]; then
  [[ ${2:-} == "-b" && ${3:-} == "-d" && ${4:-} == "-o" ]] || {
    printf 'unexpected lsblk json args: %s\n' "$*" >&2
    exit 1
  }
  cat "$LSBLK_FIXTURE"
  exit 0
fi
if [[ ${1:-} == "-dno" ]]; then
  field=$2
  dev=${3:-}
  key=${dev//\//_}
  file=$LSBLK_META/$field/$key
  if [[ -f $file ]]; then
    cat "$file"
  fi
  exit 0
fi
printf 'unexpected lsblk: %s\n' "$*" >&2
exit 1
EOF

cat >"$fake_bin/findmnt" <<'EOF'
#!/bin/bash
set -euo pipefail
if [[ ${1:-} == "-no" && ${2:-} == "SOURCE" && ${3:-} == "/run/archiso/bootmnt" ]]; then
  if [[ -z ${FINDMNT_SOURCE:-} ]]; then
    exit 1
  fi
  printf '%s\n' "$FINDMNT_SOURCE"
  exit 0
fi
printf 'unexpected findmnt: %s\n' "$*" >&2
exit 1
EOF
chmod +x "$fake_bin/lsblk" "$fake_bin/findmnt"

fixture=$work/disks.json
stdout_file=$work/stdout
stderr_file=$work/stderr
out=$work/out.json

disk_obj() {
  local name=$1 size=$2 logsec=$3 tran=$4 rm=$5 ro=$6 model=$7
  jq -n \
    --arg name "$name" \
    --arg path "/dev/$name" \
    --argjson size "$size" \
    --argjson logsec "$logsec" \
    --arg tran "$tran" \
    --argjson rm "$rm" \
    --argjson ro "$ro" \
    --arg model "$model" \
    '{
      name: $name,
      path: $path,
      kname: $name,
      type: "disk",
      size: $size,
      "log-sec": $logsec,
      tran: (if $tran == "" then null else $tran end),
      rm: ($rm == 1),
      ro: ($ro == 1),
      model: (if $model == "" then null else $model end)
    }'
}

write_fixture() {
  local obj
  : >"$work/rows.jsonl"
  for obj in "$@"; do
    printf '%s\n' "$obj" >>"$work/rows.jsonl"
  done
  jq -s '{blockdevices: .}' "$work/rows.jsonl" >"$fixture"
}

layout_of() {
  python3 - "$1" "$2" <<'PY'
import sys
disk = int(sys.argv[1])
sector = int(sys.argv[2])
mib = 1024 * 1024
gib = mib * 1024
disk_mib = disk // mib * mib
esp_start = mib
esp_size = 2 * gib
root_start = esp_size + esp_start
root_size = disk_mib - root_start - mib
if root_size <= 0:
    sys.exit("layout not positive")
if any(v % sector or v % mib for v in (esp_start, esp_size, root_start, root_size)):
    sys.exit("layout misaligned")
print(f"{esp_start} {esp_size} {root_start} {root_size}")
PY
}

assert_preserved() {
  local file=$1
  jq -e '
    .hostname == "omarchy"
    and .timezone == "America/Los_Angeles"
    and .version == "3.0.9"
    and .disk_config.disk_encryption.encryption_password == "2ChangeMe!"
    and .disk_config.disk_encryption.encryption_type == "luks"
    and .disk_config.disk_encryption.iter_time == 2000
    and .disk_config.disk_encryption.partitions == ["8c2c2b92-1070-455d-b76a-56263bab24aa"]
    and .disk_config.device_modifications[0].wipe == true
    and ([.disk_config.device_modifications[0].partitions[].obj_id] | sort)
      == ["8c2c2b92-1070-455d-b76a-56263bab24aa", "ea21d3f2-82bb-49cc-ab5d-6f81ae94e18d"]
    and ([.disk_config.device_modifications[0].partitions[] | select(.fs_type == "btrfs") | .btrfs[].name] | sort)
      == ["@", "@home", "@log", "@pkg"]
    and ([.disk_config.device_modifications[0].partitions[] | select(.fs_type == "btrfs") | .mount_options]
      == [["compress=zstd"]])
    and .kernels == ["linux-omarchy"]
    and .packages == ["base-devel", "git", "omarchy-keyring", "omarchy-settings", "omarchy"]
  ' "$file" >/dev/null
}

assert_layout() {
  local file=$1 device=$2 disk_size=$3 sector=$4
  local expected esp_start esp_size root_start root_size
  expected=$(layout_of "$disk_size" "$sector")
  read -r esp_start esp_size root_start root_size <<<"$expected"
  jq -e \
    --arg device "$device" \
    --argjson sector "$sector" \
    --argjson esp_start "$esp_start" \
    --argjson esp_size "$esp_size" \
    --argjson root_start "$root_start" \
    --argjson root_size "$root_size" \
    '
      .disk_config.device_modifications[0].device == $device
      and (.disk_config.device_modifications[0].device | contains("by-id") | not)
      and (.disk_config.device_modifications[0].device | contains("by-path") | not)
      and ([.disk_config.device_modifications[0].partitions[] | select(.mountpoint == "/boot") | .start.value] == [$esp_start])
      and ([.disk_config.device_modifications[0].partitions[] | select(.mountpoint == "/boot") | .size.value] == [$esp_size])
      and ([.disk_config.device_modifications[0].partitions[] | select(.obj_id == "8c2c2b92-1070-455d-b76a-56263bab24aa") | .start.value] == [$root_start])
      and ([.disk_config.device_modifications[0].partitions[] | select(.obj_id == "8c2c2b92-1070-455d-b76a-56263bab24aa") | .size.value] == [$root_size])
      and (([.disk_config.device_modifications[0].partitions[].start.sector_size.value] | unique) == [$sector])
      and (([.disk_config.device_modifications[0].partitions[].size.sector_size.value] | unique) == [$sector])
      and (([.disk_config.device_modifications[0].partitions[].size.value] | min) > 0)
    ' "$file" >/dev/null
  assert_preserved "$file"
  jq -e . "$file" >/dev/null
}

run_render() {
  local rc=0
  rm -f "$out" "$stdout_file" "$stderr_file"
  set +e
  PATH="$fake_bin:$ORIG_PATH" \
    LSBLK_FIXTURE="$fixture" \
    LSBLK_META="$meta" \
    FINDMNT_SOURCE="${FINDMNT_SOURCE:-}" \
    TARGET_DISK="${TARGET_DISK:-}" \
    "$renderer" --non-interactive -i "$template" -o "$out" \
    >"$stdout_file" 2>"$stderr_file"
  rc=$?
  set -e
  return "$rc"
}

gib=$((1024 * 1024 * 1024))

reset_case() {
  FINDMNT_SOURCE=""
  TARGET_DISK=""
  rm -rf "$meta"
  mkdir -p "$meta/PKNAME" "$meta/TYPE"
  rm -f "$out"
}

expect_fail() {
  local name=$1 needle=$2
  if run_render; then
    printf 'FAIL %s: expected a refusal\n' "$name" >&2
    cat "$stderr_file" >&2
    exit 1
  fi
  [[ ! -e $out ]] || {
    printf 'FAIL %s: wrote %s after a refusal\n' "$name" "$out" >&2
    exit 1
  }
  grep -q -- "$needle" "$stderr_file" || {
    printf 'FAIL %s: stderr missing %q\n' "$name" "$needle" >&2
    cat "$stderr_file" >&2
    exit 1
  }
  [[ ! -s $stdout_file ]] || {
    printf 'FAIL %s: stdout was not empty\n' "$name" >&2
    exit 1
  }
  printf 'ok  %s\n' "$name"
}

expect_ok() {
  local name=$1 device=$2 disk_size=$3 sector=$4
  if ! run_render; then
    printf 'FAIL %s: render failed\n' "$name" >&2
    cat "$stderr_file" >&2
    exit 1
  fi
  [[ ! -s $stdout_file ]] || {
    printf 'FAIL %s: logs leaked to stdout\n' "$name" >&2
    exit 1
  }
  grep -q 'wipes this disk' "$stderr_file" || {
    printf 'FAIL %s: missing wipe notice\n' "$name" >&2
    exit 1
  }
  assert_layout "$out" "$device" "$disk_size" "$sector"
  printf 'ok  %s\n' "$name"
}

# Template is not itself a wipe of a named disk.
jq -e '
  .disk_config.device_modifications[0].device == null
  and ([.disk_config.device_modifications[0].partitions[]
        | select(.obj_id == "8c2c2b92-1070-455d-b76a-56263bab24aa")
        | .size.value] == [0])
  and .disk_config.disk_encryption.encryption_password == "2ChangeMe!"
' "$template" >/dev/null
printf 'ok  template has no device and keeps the encryption password\n'

reset_case
write_fixture "$(disk_obj sda $((100 * gib)) 512 sata 0 0 "VBOX HARDDISK")"
expect_ok "single SATA disk" /dev/sda $((100 * gib)) 512

reset_case
write_fixture "$(disk_obj vda $((80 * gib)) 512 virtio 0 0 "")"
expect_ok "single virtio disk" /dev/vda $((80 * gib)) 512

reset_case
write_fixture "$(disk_obj mmcblk0 $((64 * gib)) 512 mmc 0 0 "eMMC")"
expect_ok "single eMMC disk" /dev/mmcblk0 $((64 * gib)) 512

reset_case
write_fixture "$(disk_obj nvme0n1 $((64 * gib)) 4096 nvme 0 0 "4K NVMe")"
expect_ok "4K-native NVMe" /dev/nvme0n1 $((64 * gib)) 4096

reset_case
write_fixture "$(disk_obj sda $((100 * gib + 4095)) 512 sata 0 0 "unaligned")"
expect_ok "size floored to 1 MiB" /dev/sda $((100 * gib + 4095)) 512

reset_case
write_fixture "$(disk_obj sda $((2 * gib)) 512 sata 0 0 "tiny")"
expect_fail "disk smaller than the ESP layout" "too small"

reset_case
write_fixture \
  "$(disk_obj nvme0n1 $((100 * gib)) 512 nvme 0 0 "OS")" \
  "$(disk_obj nvme1n1 $((1800 * gib)) 512 nvme 0 0 "Data")"
expect_fail "two NVMe disks are not auto-selected" "does not pick"

reset_case
printf '/dev/nvme0n1\n' | PATH="$fake_bin:$ORIG_PATH" \
  LSBLK_FIXTURE="$fixture" \
  LSBLK_META="$meta" \
  FINDMNT_SOURCE="" \
  TARGET_DISK="" \
  "$renderer" -i "$template" -o "$out" \
  >"$stdout_file" 2>"$stderr_file" && {
  printf 'FAIL piped answer selected a disk without a terminal\n' >&2
  exit 1
}
[[ ! -e $out ]] || {
  printf 'FAIL piped answer wrote a config\n' >&2
  exit 1
}
grep -q 'does not pick' "$stderr_file"
printf 'ok  a piped disk name is not a confirmation\n'

reset_case
ln -s /dev/nvme0n1 "$work/nvme0-link"
TARGET_DISK=$work/nvme0-link
expect_ok "TARGET_DISK names the smaller NVMe" /dev/nvme0n1 $((100 * gib)) 512
jq -e '.disk_config.device_modifications[0].device == "/dev/nvme0n1"' "$out" >/dev/null

reset_case
by_id=$work/dev/disk/by-id
mkdir -p "$by_id"
ln -s /dev/nvme1n1 "$by_id/nvme-data"
TARGET_DISK=$by_id/nvme-data
expect_ok "by-id override resolves to the kernel path" /dev/nvme1n1 $((1800 * gib)) 512
jq -e '.disk_config.device_modifications[0].device == "/dev/nvme1n1"' "$out" >/dev/null

reset_case
write_fixture "$(disk_obj sdb $((32 * gib)) 512 usb 1 0 "stick")"
expect_fail "USB-only machine has no candidate" "no install disk"

reset_case
write_fixture \
  "$(disk_obj sda $((100 * gib)) 512 sata 0 0 "internal")" \
  "$(disk_obj sdb $((32 * gib)) 512 usb 1 0 "stick")"
expect_ok "USB stick is ignored when an internal disk exists" /dev/sda $((100 * gib)) 512

reset_case
ln -s /dev/sdb "$work/sdb-link"
TARGET_DISK=$work/sdb-link
expect_ok "TARGET_DISK may name a USB disk" /dev/sdb $((32 * gib)) 512
grep -q 'removable or USB' "$stderr_file"

reset_case
write_fixture \
  "$(disk_obj sda $((100 * gib)) 512 sata 0 0 "internal")" \
  "$(disk_obj sdb $((80 * gib)) 512 sata 0 0 "installer")"
printf 'sdb\n' >"$meta/PKNAME/_dev_sdb1"
printf 'disk\n' >"$meta/TYPE/_dev_sdb"
FINDMNT_SOURCE=/dev/sdb1
expect_ok "live ISO disk is excluded" /dev/sda $((100 * gib)) 512

reset_case
write_fixture \
  "$(disk_obj sda $((100 * gib)) 512 sata 0 0 "one")" \
  "$(disk_obj sdb $((80 * gib)) 512 sata 0 0 "installer")" \
  "$(disk_obj sdc $((120 * gib)) 512 sata 0 0 "two")"
printf 'sdb\n' >"$meta/PKNAME/_dev_sdb1"
printf 'disk\n' >"$meta/TYPE/_dev_sdb"
FINDMNT_SOURCE=/dev/sdb1
expect_fail "ISO exclusion still leaves two disks ambiguous" "does not pick"

reset_case
write_fixture "$(disk_obj sda $((100 * gib)) 512 sata 0 0 "internal")"
ln -s /dev/sda1 "$work/sda1-link"
printf 'part\n' >"$meta/TYPE/_dev_sda1"
TARGET_DISK=$work/sda1-link
expect_fail "partition override is refused" "partition"

reset_case
TARGET_DISK=/dev/disk/by-id/does-not-exist
expect_fail "missing TARGET_DISK is refused" "does not exist"

reset_case
write_fixture "$(disk_obj zram0 $((8 * gib)) 512 "" 0 0 "zram")"
expect_fail "zram is not a candidate" "no install disk"

reset_case
write_fixture "$(disk_obj sda $((100 * gib)) 512 sata 0 1 "ro")"
expect_fail "read-only disk is not a candidate" "no install disk"

# A terminal confirmation has to name the disk. The smaller disk is not implied.
reset_case
write_fixture \
  "$(disk_obj nvme0n1 $((100 * gib)) 512 nvme 0 0 "OS")" \
  "$(disk_obj nvme1n1 $((1800 * gib)) 512 nvme 0 0 "Data")"
pty_out=$work/pty-out.json
rm -f "$pty_out"
python3 - "$renderer" "$template" "$pty_out" "$fake_bin" "$ORIG_PATH" "$fixture" "$meta" <<'PY'
import os, pty, select, sys

renderer, template, out, fake_bin, orig_path, fixture, meta = sys.argv[1:]
env = os.environ.copy()
env["PATH"] = fake_bin + os.pathsep + orig_path
env["LSBLK_FIXTURE"] = fixture
env["LSBLK_META"] = meta
env.pop("TARGET_DISK", None)
env["FINDMNT_SOURCE"] = ""

pid, fd = pty.fork()
if pid == 0:
    os.execvpe(
        renderer,
        [renderer, "-i", template, "-o", out],
        env,
    )
    os._exit(127)

buf = b""
deadline_reads = 0
while b"Type the device path" not in buf:
    ready, _, _ = select.select([fd], [], [], 5)
    if not ready:
        sys.stderr.write(buf.decode("utf-8", "replace"))
        sys.exit("timed out waiting for the disk prompt")
    chunk = os.read(fd, 4096)
    if not chunk:
        sys.stderr.write(buf.decode("utf-8", "replace"))
        sys.exit("prompt closed before a disk was requested")
    buf += chunk
    deadline_reads += 1
    if deadline_reads > 50:
        sys.exit("prompt never arrived")

os.write(fd, b"/dev/nvme0n1\n")
while True:
    ready, _, _ = select.select([fd], [], [], 5)
    if not ready:
        break
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk

_, status = os.waitpid(pid, 0)
rc = os.waitstatus_to_exitcode(status)
if rc != 0:
    sys.stderr.buffer.write(buf)
    sys.exit(f"renderer exited {rc}")
PY
assert_layout "$pty_out" /dev/nvme0n1 $((100 * gib)) 512
printf 'ok  terminal prompt wipes the disk that was typed\n'

# Live lsblk: several internal disks must not produce a file, and a by-id
# override must be stored as the kernel path. This does not partition anything.
if command -v lsblk >/dev/null 2>&1; then
  eligible=$(lsblk -J -b -d -o NAME,TYPE,SIZE,RM,RO,TRAN | jq '
    [.blockdevices[]?
      | select(.type == "disk")
      | select((.size | tonumber) > 0)
      | select((.name | test("^(zram|ram|loop|fd)") | not))
      | select(.rm != true and .rm != 1)
      | select(.ro != true and .ro != 1)
      | select((.tran // "" | ascii_downcase) != "usb")
    ] | length
  ')
  live_out=$work/live.json
  rm -f "$live_out"
  set +e
  env -u TARGET_DISK PATH="$ORIG_PATH" "$renderer" --non-interactive -i "$template" -o "$live_out" \
    >"$stdout_file" 2>"$stderr_file"
  live_rc=$?
  set -e
  if ((eligible > 1)); then
    [[ $live_rc -ne 0 && ! -e $live_out ]] || {
      printf 'FAIL live lsblk auto-selected among %s disks\n' "$eligible" >&2
      cat "$stderr_file" >&2
      exit 1
    }
    grep -q 'does not pick' "$stderr_file"
    printf 'ok  live lsblk refuses %s eligible disks\n' "$eligible"
  elif ((eligible == 1)); then
    [[ $live_rc -eq 0 && -s $live_out ]] || {
      printf 'FAIL live lsblk did not render the only eligible disk\n' >&2
      cat "$stderr_file" >&2
      exit 1
    }
    assert_preserved "$live_out"
    printf 'ok  live lsblk renders the only eligible disk\n'
  else
    [[ $live_rc -ne 0 && ! -e $live_out ]] || {
      printf 'FAIL live lsblk wrote a disk when none were eligible\n' >&2
      exit 1
    }
    printf 'ok  live lsblk found no eligible disk\n'
  fi

  by_id_link=""
  if [[ -d /dev/disk/by-id ]]; then
    for link in /dev/disk/by-id/*; do
      [[ -L $link ]] || continue
      resolved=$(readlink -f -- "$link")
      typ=$(PATH="$ORIG_PATH" lsblk -dno TYPE "$resolved" 2>/dev/null | head -n 1 || true)
      typ=${typ//[[:space:]]/}
      [[ $typ == disk ]] || continue
      by_id_link=$link
      break
    done
  fi
  if [[ -n $by_id_link ]]; then
    resolved=$(readlink -f -- "$by_id_link")
    sector=$(PATH="$ORIG_PATH" lsblk -dno LOG-SEC "$resolved" | head -n 1)
    sector=${sector//[[:space:]]/}
    disk_size=$(PATH="$ORIG_PATH" lsblk -bdno SIZE "$resolved" | head -n 1)
    disk_size=${disk_size//[[:space:]]/}
    rm -f "$live_out"
    if ! env TARGET_DISK="$by_id_link" PATH="$ORIG_PATH" \
      "$renderer" --non-interactive -i "$template" -o "$live_out" \
      >"$stdout_file" 2>"$stderr_file"; then
      printf 'FAIL live by-id render\n' >&2
      cat "$stderr_file" >&2
      exit 1
    fi
    assert_layout "$live_out" "$resolved" "$disk_size" "$sector"
    printf 'ok  live by-id %s renders %s\n' "$by_id_link" "$resolved"
  fi
fi

now_hash=$(sha256sum "$template")
[[ $now_hash == "$template_hash" ]] || {
  printf 'FAIL template file was modified\n' >&2
  exit 1
}
printf 'ok  template file was not modified\n'
