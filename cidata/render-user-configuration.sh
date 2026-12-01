#!/usr/bin/env bash
# Fill disk_config in an Omarchy cidata user_configuration.json for one machine.
#
# The Quattro ISO's omarchy-cidata-load copies this JSON into /root and skips
# the configurator, so the file has to name a real disk before the ISO boots.
# Archinstall looks the device up by kernel path (get_device). A /dev/disk/by-id
# symlink is not in that table, and the install can fill the live ISO instead
# (omacom/omarchy-iso#262). Partition lengths are bytes. A root size of 0 is
# not "the rest of the disk": archinstall aligns on 1 MiB and rejects a layout
# that runs into the backup GPT header. This script uses the same byte math as
# configs/airootfs/root/configurator on omarchy-iso quattro, and it writes the
# disk's logical sector size (lsblk LOG-SEC), which parted uses when it turns
# those bytes into sectors.
#
# The encryption password, obj_id values, and every field outside the device
# path and partition start/size are copied through. disk_encryption.partitions
# keeps pointing at the btrfs partition obj_id.
#
# One eligible disk is selected. Two or more is a refusal unless TARGET_DISK
# is set or, on a terminal, you type one of the listed paths. Eligible disks
# are whole disks that are not removable, not USB, not read-only, and not the
# live ISO mounted at /run/archiso/bootmnt.

set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

input=""
output=""
noninteractive=0

usage() {
  cat <<EOF
Usage: cidata/render-user-configuration.sh [-i template.json] [-o out.json]
       TARGET_DISK=/dev/disk/by-id/... cidata/render-user-configuration.sh -o out.json

Fill the disk path, logical sector size, and partition byte sizes in an
Omarchy cidata user_configuration.json. The script writes JSON. It does not
partition a disk. The rendered file sets wipe to true on the chosen disk,
which the installer applies.

  -i, --input FILE   Template. Default: user_configuration.json beside this script.
  -o, --output FILE  Write the rendered config here. Default: stdout.
  --non-interactive  Do not prompt when more than one disk is eligible.
                     Stdin that is not a terminal already skips the prompt.
  -h, --help         Show this help.

TARGET_DISK          Whole disk to wipe. A kernel path (/dev/nvme0n1, /dev/sda,
                     /dev/vda, /dev/mmcblk0) or a /dev/disk/by-id/ link.
                     The output stores the kernel path.

Eligible disks are whole disks that are not removable, not USB, not
read-only, and not the live ISO at /run/archiso/bootmnt. One eligible disk
is selected. More than one is listed and refused until TARGET_DISK is set
or, on a terminal, you type one of the listed paths. A USB or removable
disk is used only when TARGET_DISK names it. The live install medium is
refused even when named.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

human_bytes() {
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec-i --suffix=B "$1"
  else
    printf '%sB' "$1"
  fi
}

trim_ws() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# Walk a partition or disk back to its whole-disk kernel path.
disk_of() {
  local device=$1 parent dtype
  [[ -n $device ]] || return 1
  if [[ -e $device || -L $device ]]; then
    device=$(readlink -f -- "$device")
  fi
  while true; do
    parent=$(lsblk -dno PKNAME "$device" 2>/dev/null | head -n 1 || true)
    parent=${parent//[[:space:]]/}
    [[ -n $parent ]] || break
    device=/dev/$parent
  done
  dtype=$(lsblk -dno TYPE "$device" 2>/dev/null | head -n 1 || true)
  dtype=${dtype//[[:space:]]/}
  if [[ $dtype == disk ]]; then
    printf '%s\n' "$device"
    return 0
  fi
  return 1
}

install_media_disk() {
  local boot_source found
  boot_source=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
  boot_source=$(trim_ws "$boot_source")
  [[ -n $boot_source ]] || return 1
  if found=$(disk_of "$boot_source"); then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

valid_sector() {
  local s=$1
  [[ $s =~ ^[0-9]+$ ]] || return 1
  # Logical sector sizes parted accepts here: 512e is 512, 4K-native is 4096.
  ((s >= 512 && s <= 4096 && (s & (s - 1)) == 0))
}

describe_row() {
  local path=$1 size=$2 model=$3 tran=$4 human
  human=$(human_bytes "$size")
  printf '  %-18s %10s  %-8s %s\n' "$path" "$human" "${tran:-}" "$model" >&2
}

while [[ $# -gt 0 ]]; do
  case $1 in
    -i | --input)
      [[ $# -ge 2 ]] || die "$1 needs a file"
      input=$2
      shift 2
      ;;
    -o | --output)
      [[ $# -ge 2 ]] || die "$1 needs a file"
      output=$2
      shift 2
      ;;
    --non-interactive)
      noninteractive=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (see --help)"
      ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required"
command -v lsblk >/dev/null 2>&1 || die "lsblk is required"
command -v diff >/dev/null 2>&1 || die "diff is required"

if [[ -z $input ]]; then
  input=$script_dir/user_configuration.json
fi
[[ -f $input ]] || die "template not found: $input"

jq -e . >/dev/null <"$input" || die "template is not valid JSON: $input"

mod_count=$(jq '.disk_config.device_modifications | length' "$input")
[[ $mod_count == 1 ]] || die "template must contain exactly one device_modifications entry (found $mod_count)"

root_id=$(jq -r '.disk_config.disk_encryption.partitions[0] // empty' "$input")
[[ -n $root_id && $root_id != null ]] || die "disk_encryption.partitions is empty"

root_parts=$(jq -r --arg id "$root_id" '[.disk_config.device_modifications[].partitions[] | select(.obj_id == $id)] | length' "$input")
[[ $root_parts == 1 ]] || die "encryption partition $root_id does not match exactly one partition"

esp_parts=$(jq -r '[.disk_config.device_modifications[].partitions[] | select(.mountpoint == "/boot")] | length' "$input")
[[ $esp_parts == 1 ]] || die "template must contain exactly one /boot partition"

password=$(jq -r '.disk_config.disk_encryption.encryption_password // empty' "$input")
[[ -n $password ]] || die "template is missing disk_encryption.encryption_password"

list_filter='
  [ .blockdevices[]?
    | select(.type == "disk")
    | select((.size | tonumber) > 0)
    | select(.path != null and .path != "")
    | select(."log-sec" != null)
  ]
  | sort_by([-(.size | tonumber), .path])
  | .[]
  | [
      .path,
      (.size | tonumber | tostring),
      (."log-sec" | tonumber | tostring),
      ((.model // "") | gsub("(^\\s+|\\s+$)"; "")),
      (.tran // ""),
      (if (.rm == true or .rm == 1 or .rm == "1") then "1" else "0" end),
      (if (.ro == true or .ro == 1 or .ro == "1") then "1" else "0" end)
    ]
  | join("\u001f")
'

lsblk_json=$(lsblk -J -b -d -o NAME,PATH,KNAME,TYPE,SIZE,RM,RO,TRAN,MODEL,LOG-SEC)
jq -e . >/dev/null <<<"$lsblk_json" || die "lsblk did not return JSON"

all_rows=()
mapfile -t all_rows < <(jq -r "$list_filter" <<<"$lsblk_json")

install_media=""
if found_media=$(install_media_disk); then
  install_media=$(readlink -f -- "$found_media")
fi

all_disks=()
candidates=()
for row in "${all_rows[@]}"; do
  [[ -n $row ]] || continue
  IFS=$'\x1f' read -r path size sector model tran rm ro <<<"$row"
  [[ $path =~ ^/dev/ && $size =~ ^[0-9]+$ && $sector =~ ^[0-9]+$ ]] || die "lsblk returned an unreadable disk row: $path"
  canon=$(readlink -f -- "$path")
  # lsblk PATH is the kernel node. Keep that string for the JSON.
  all_disks+=("$row")
  if [[ -n $install_media && $canon == "$install_media" ]]; then
    continue
  fi
  name=${path##*/}
  case $name in
    zram* | ram* | loop* | fd*)
      continue
      ;;
  esac
  tran_lc=$(printf '%s' "$tran" | tr '[:upper:]' '[:lower:]')
  if [[ $rm == 1 || $ro == 1 || $tran_lc == "usb" ]]; then
    continue
  fi
  candidates+=("$row")
done

lookup_row() {
  local want=$1 row path canon
  want=$(readlink -f -- "$want")
  for row in "${all_disks[@]}"; do
    path=${row%%$'\x1f'*}
    canon=$(readlink -f -- "$path")
    if [[ $path == "$want" || $canon == "$want" ]]; then
      printf '%s\n' "$row"
      return 0
    fi
  done
  return 1
}

explain_not_a_disk() {
  local dev=$1 typ
  typ=$(lsblk -dno TYPE "$dev" 2>/dev/null | head -n 1 || true)
  typ=$(trim_ws "$typ")
  if [[ $typ == part ]]; then
    die "TARGET_DISK $dev is a partition. Pass the whole disk."
  fi
  if [[ -n $typ && $typ != disk ]]; then
    die "TARGET_DISK $dev has type $typ. Pass a whole disk."
  fi
  die "TARGET_DISK $dev is not a whole disk lsblk lists."
}

choose_override() {
  local raw=$1 resolved row path
  [[ $raw == /* ]] || die "TARGET_DISK must be an absolute path, for example /dev/sda or /dev/disk/by-id/..."
  [[ -e $raw || -L $raw ]] || die "TARGET_DISK does not exist: $raw"
  resolved=$(readlink -f -- "$raw")
  if ! row=$(lookup_row "$resolved"); then
    explain_not_a_disk "$resolved"
  fi
  IFS=$'\x1f' read -r path size sector model tran rm ro <<<"$row"
  name=${path##*/}
  case $name in
    zram* | ram* | loop* | fd*)
      die "TARGET_DISK $path is not an install disk."
      ;;
  esac
  if [[ -n $install_media && $(readlink -f -- "$path") == "$install_media" ]]; then
    die "TARGET_DISK $path is the live install medium. Refusing to render a wipe of it."
  fi
  if [[ $ro == 1 ]]; then
    die "TARGET_DISK $path is read-only."
  fi
  valid_sector "$sector" || die "logical sector size $sector for $path is not a power of two from 512 to 4096"
  tran_lc=$(printf '%s' "$tran" | tr '[:upper:]' '[:lower:]')
  if [[ $rm == 1 || $tran_lc == "usb" ]]; then
    printf 'warning: %s is removable or USB. Using it because TARGET_DISK named it. The rendered config wipes this disk.\n' "$path" >&2
  fi
  chosen_row=$row
}

print_candidates() {
  local row path size sector model tran rm ro
  printf 'More than one install disk is visible. Refusing to choose one.\n' >&2
  printf 'The rendered config wipes the disk it names.\n' >&2
  for row in "${candidates[@]}"; do
    IFS=$'\x1f' read -r path size sector model tran rm ro <<<"$row"
    describe_row "$path" "$size" "$model" "$tran"
  done
}

choose_candidate_path() {
  local typed=$1 row path canon resolved
  typed=$(trim_ws "$typed")
  [[ -n $typed ]] || return 1
  if [[ -e $typed || -L $typed ]]; then
    resolved=$(readlink -f -- "$typed")
  else
    resolved=$typed
  fi
  for row in "${candidates[@]}"; do
    path=${row%%$'\x1f'*}
    canon=$(readlink -f -- "$path")
    if [[ $typed == "$path" || $resolved == "$path" || $resolved == "$canon" ]]; then
      chosen_row=$row
      return 0
    fi
  done
  return 1
}

chosen_row=""
if [[ -n ${TARGET_DISK:-} ]]; then
  choose_override "$TARGET_DISK"
elif ((${#candidates[@]} == 0)); then
  die "no install disk found (non-removable, non-USB, not the live ISO). Set TARGET_DISK to the whole disk to wipe."
elif ((${#candidates[@]} == 1)); then
  chosen_row=${candidates[0]}
else
  print_candidates
  if [[ $noninteractive == 0 && -t 0 ]]; then
    printf 'Type the device path to wipe, or press Enter to abort:\n' >&2
    IFS= read -r answer || answer=""
    if ! choose_candidate_path "$answer"; then
      die "no listed disk was selected. Set TARGET_DISK and re-run."
    fi
  else
    die "set TARGET_DISK to one of the disks above and re-run. This script does not pick a disk when more than one is eligible."
  fi
fi

IFS=$'\x1f' read -r path size sector model tran rm ro <<<"$chosen_row"
valid_sector "$sector" || die "logical sector size $sector for $path is not a power of two from 512 to 4096"
[[ $path == /dev/* && $path != /dev/disk/* ]] || die "refusing to write a non-kernel device path: $path"

# Same byte layout as the Quattro configurator: 1 MiB GPT start, 2 GiB ESP,
# root is the remainder after a 1 MiB backup-GPT reserve. Integer division
# floors the disk size to a whole MiB (the configurator comment says "nearest").
mib=$((1024 * 1024))
gib=$((mib * 1024))
disk_size_in_mib=$((size / mib * mib))
gpt_backup_reserve=$mib
esp_start=$mib
esp_size=$((2 * gib))
root_start=$((esp_size + esp_start))
root_size=$((disk_size_in_mib - root_start - gpt_backup_reserve))
if ((root_size <= 0)); then
  die "disk $path ($(human_bytes "$size")) is too small for a 1 MiB GPT header, a 2 GiB ESP, and a root partition with a 1 MiB backup GPT reserve"
fi
if ((esp_start % sector != 0 || esp_size % sector != 0 || root_start % sector != 0 || root_size % sector != 0)); then
  die "layout is not a multiple of the logical sector size $sector"
fi
if ((esp_start % mib != 0 || esp_size % mib != 0 || root_start % mib != 0 || root_size % mib != 0)); then
  die "layout is not 1 MiB aligned"
fi

# shellcheck disable=SC2016 # jq program, not shell
render_filter='
  .disk_config.device_modifications |= map(
    .device = $device
    | .partitions |= map(
        .start.sector_size.value = $sector
        | .size.sector_size.value = $sector
        | if .obj_id == $root_id then
            .start.value = $root_start
            | .size.value = $root_size
          elif .mountpoint == "/boot" then
            .start.value = $esp_start
            | .size.value = $esp_size
          else
            error("partition is neither the encrypted root nor /boot")
          end
      )
  )
'

rendered=$(jq --indent 4 \
  --arg device "$path" \
  --arg root_id "$root_id" \
  --argjson sector "$sector" \
  --argjson esp_start "$esp_start" \
  --argjson esp_size "$esp_size" \
  --argjson root_start "$root_start" \
  --argjson root_size "$root_size" \
  "$render_filter" \
  "$input")

jq -e \
  --arg device "$path" \
  --arg root_id "$root_id" \
  --arg password "$password" \
  --argjson sector "$sector" \
  --argjson esp_start "$esp_start" \
  --argjson esp_size "$esp_size" \
  --argjson root_start "$root_start" \
  --argjson root_size "$root_size" \
  '
    (.disk_config.device_modifications | length) == 1
    and .disk_config.device_modifications[0].device == $device
    and .disk_config.disk_encryption.encryption_password == $password
    and (.disk_config.disk_encryption.partitions == [$root_id])
    and ([.disk_config.device_modifications[0].partitions[] | select(.obj_id == $root_id) | .size.value] == [$root_size])
    and ([.disk_config.device_modifications[0].partitions[] | select(.obj_id == $root_id) | .start.value] == [$root_start])
    and ([.disk_config.device_modifications[0].partitions[] | select(.mountpoint == "/boot") | .size.value] == [$esp_size])
    and ([.disk_config.device_modifications[0].partitions[] | select(.mountpoint == "/boot") | .start.value] == [$esp_start])
    and (([.disk_config.device_modifications[0].partitions[].start.sector_size.value] | unique) == [$sector])
    and (([.disk_config.device_modifications[0].partitions[].size.sector_size.value] | unique) == [$sector])
  ' <<<"$rendered" >/dev/null || die "rendered JSON failed geometry checks"

strip_filter='
  del(.disk_config.device_modifications[].device)
  | del(.disk_config.device_modifications[].partitions[].start)
  | del(.disk_config.device_modifications[].partitions[].size)
'
left=$(mktemp)
right=$(mktemp)
cleanup_cmp() {
  rm -f "$left" "$right"
}
trap cleanup_cmp EXIT
jq -S "$strip_filter" "$input" >"$left"
jq -S "$strip_filter" <<<"$rendered" >"$right"
if ! diff -q "$left" "$right" >/dev/null; then
  diff -u "$left" "$right" >&2 || true
  die "rendered config changed a field other than the device path and partition start/size"
fi
rm -f "$left" "$right"
left=""
right=""
trap - EXIT

printf 'Disk %s (%s, sector %s, %s). The rendered config wipes this disk.\n' \
  "$path" "$(human_bytes "$size")" "$sector" "${model:-${tran:-disk}}" >&2
printf 'ESP start %s size %s; root start %s size %s (obj_id %s).\n' \
  "$esp_start" "$esp_size" "$root_start" "$root_size" "$root_id" >&2

if [[ -z $output || $output == - ]]; then
  printf '%s\n' "$rendered"
else
  dest_dir=$(dirname -- "$output")
  mkdir -p -- "$dest_dir"
  tmp=$(mktemp "$dest_dir/.user_configuration.XXXXXX")
  cleanup_out() {
    [[ -n ${tmp:-} && -f $tmp ]] && rm -f "$tmp"
  }
  trap cleanup_out EXIT
  printf '%s\n' "$rendered" >"$tmp"
  mv -f -- "$tmp" "$output"
  tmp=""
  trap - EXIT
  printf 'Wrote %s\n' "$output" >&2
fi
