#!/sbin/sh
#
# Copyright (C) 2026 The dualTWRP Project
#
# SPDX-License-Identifier: Apache-2.0
#
# dualboot_partman.sh - Dual Boot Partition Manager backend for xun (Redmi Pad SE)
#
# Shrinks the Android "userdata" GPT partition (found by GPT *name*, not
# number) and carves a single new GPT partition named exactly "Linux" out
# of the space the user gives up, formatted ext4 with label "Linux".
# Userdata is recreated as F2FS with the existing make_f2fs binary.
#
# No ESP / Windows partitions are created. No partition other than
# userdata (shrunk) and Linux (created) is ever touched. recovery.fstab
# is never written to by this script.
#
# This script is the backend invoked by the "Advanced -> Dual Boot" GUI
# page (recovery/root/twres/dualboot.xml). It is also safe to run by
# hand from an ADB shell in recovery for debugging.
#
# Modes (first argument):
#   detect                       -> print device/capacity/partition facts
#                                    as "key=value" lines (consumed by the
#                                    GUI via `twrp set`)
#   status                       -> exit 0 and print "linux=yes|no"
#   preview <linux_mb>           -> print a before/after text table, do
#                                    nothing destructive
#   validate <linux_mb>          -> run every safety check and exit
#                                    non-zero with a reason if anything
#                                    is wrong; no changes made
#   apply <linux_mb> --confirm I_UNDERSTAND_DATA_LOSS
#                                 -> do the real work
#
# All sizes are given in whole MiB.

set -u

PROG="dualboot_partman"
LOG="/tmp/${PROG}.log"
BACKUP_DIR_PRIMARY="/sdcard"
BACKUP_DIR_FALLBACK="/tmp"
MIN_USERDATA_MB=8192      # never shrink Android userdata below this
MIN_LINUX_MB=1024         # smallest Linux partition we will create
LINUX_PART_NAME="Linux"
LINUX_PART_LABEL="Linux"
LINUX_TYPECODE="8300"     # GPT "Linux filesystem" type GUID shorthand (sgdisk)
USERDATA_NAME="userdata"

log() { echo "[$PROG] $*" | tee -a "$LOG" >&2; }
die() { log "ERROR: $*"; echo "ERROR: $*"; exit 1; }

need_tool() {
    command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found on this recovery build"
}

# ---------------------------------------------------------------------------
# Disk / partition discovery
# ---------------------------------------------------------------------------

# Resolve the raw eMMC disk node (not a partition), e.g. /dev/block/mmcblk0
find_emmc_disk() {
    local cand resolved
    for cand in /dev/block/bootdevice /dev/block/mmcblk0; do
        [ -e "$cand" ] || continue
        resolved=$(readlink -f "$cand" 2>/dev/null) || continue
        # strip a trailing partition suffix if bootdevice pointed at a partition
        resolved=$(echo "$resolved" | sed -E 's/p?[0-9]+$//')
        [ -b "$resolved" ] && { echo "$resolved"; return 0; }
    done
    return 1
}

# Given a disk node and a partition number, print the partition's device node,
# handling both "mmcblk0p12" and "sda12" style naming.
part_node() {
    local disk="$1" num="$2"
    case "$disk" in
        *mmcblk*|*nvme*) echo "${disk}p${num}" ;;
        *) echo "${disk}${num}" ;;
    esac
}

disk_capacity_bytes() {
    blockdev --getsize64 "$1" 2>/dev/null
}

disk_sector_size() {
    blockdev --getss "$1" 2>/dev/null || echo 512
}

# Print "num name start_sector end_sector" for every GPT entry on $1
list_gpt_parts() {
    sgdisk --print "$1" 2>/dev/null | awk '
        found==1 && NF>=7 { print $1, $NF, $2, $3 }
        /^Number/ { found=1 }
    '
}

find_part_by_name() {
    # $1 = disk, $2 = name (case-insensitive exact match on GPT name field)
    list_gpt_parts "$1" | awk -v n="$2" 'BEGIN{IGNORECASE=1} tolower($2)==tolower(n) {print; exit}'
}

human_mb() {
    # bytes -> whole MiB
    awk -v b="$1" 'BEGIN{printf "%d", b/1048576}'
}

# ---------------------------------------------------------------------------
# detect: everything the GUI needs, as key=value lines
# ---------------------------------------------------------------------------
cmd_detect() {
    need_tool sgdisk
    need_tool blockdev
    local disk cap_bytes cap_gb ss ud_line ud_num ud_start ud_end ud_bytes ud_mb
    local lx_line lx_present disk_end_sector

    disk=$(find_emmc_disk) || die "could not detect eMMC disk device"
    cap_bytes=$(disk_capacity_bytes "$disk") || die "could not read capacity of $disk"
    ss=$(disk_sector_size "$disk")
    cap_gb=$(awk -v b="$cap_bytes" 'BEGIN{printf "%.0f", b/1000/1000/1000}')

    ud_line=$(find_part_by_name "$disk" "$USERDATA_NAME") || true
    [ -n "$ud_line" ] || die "could not locate a GPT partition named '$USERDATA_NAME' on $disk"
    ud_num=$(echo "$ud_line" | awk '{print $1}')
    ud_start=$(echo "$ud_line" | awk '{print $3}')
    ud_end=$(echo "$ud_line" | awk '{print $4}')
    ud_bytes=$(awk -v s="$ud_start" -v e="$ud_end" -v ss="$ss" 'BEGIN{printf "%d", (e-s+1)*ss}')
    ud_mb=$(human_mb "$ud_bytes")

    lx_line=$(find_part_by_name "$disk" "$LINUX_PART_NAME") || true
    lx_present="no"
    [ -n "$lx_line" ] && lx_present="yes"

    disk_end_sector=$(sgdisk --print "$disk" 2>/dev/null | awk '/last usable sector is/{print $(NF)}')

    echo "disk=$disk"
    echo "disk_capacity_gb=$cap_gb"
    echo "sector_size=$ss"
    echo "userdata_num=$ud_num"
    echo "userdata_start_sector=$ud_start"
    echo "userdata_end_sector=$ud_end"
    echo "userdata_current_mb=$ud_mb"
    echo "disk_end_sector=$disk_end_sector"
    echo "linux_exists=$lx_present"
    # Space available to split between (shrunk) userdata + new Linux partition
    local avail_mb
    avail_mb=$(awk -v s="$ud_start" -v e="$ud_end" -v ss="$ss" 'BEGIN{printf "%d", (e-s+1)*ss/1048576}')
    echo "available_mb=$avail_mb"
    echo "max_linux_mb=$((avail_mb - MIN_USERDATA_MB))"
    echo "min_linux_mb=$MIN_LINUX_MB"
}

cmd_status() {
    need_tool sgdisk
    local disk lx_line
    disk=$(find_emmc_disk) || die "could not detect eMMC disk device"
    lx_line=$(find_part_by_name "$disk" "$LINUX_PART_NAME") || true
    if [ -n "$lx_line" ]; then
        echo "linux=yes"
    else
        echo "linux=no"
    fi
}

# ---------------------------------------------------------------------------
# Shared math + validation, used by preview / validate / apply
# ---------------------------------------------------------------------------
compute_plan() {
    # sets: DISK SS UD_NUM UD_START UD_END DISK_END LX_EXISTS
    #       NEW_UD_END LINUX_START LINUX_END LINUX_MB NEW_UD_MB
    local linux_mb="$1"
    need_tool sgdisk
    need_tool blockdev
    need_tool awk

    DISK=$(find_emmc_disk) || die "could not detect eMMC disk device"
    SS=$(disk_sector_size "$DISK")
    [ "$SS" = "512" ] || log "warning: unexpected sector size $SS (expected 512)"

    local ud_line
    ud_line=$(find_part_by_name "$DISK" "$USERDATA_NAME") || true
    [ -n "$ud_line" ] || die "no GPT partition named '$USERDATA_NAME' found"
    UD_NUM=$(echo "$ud_line" | awk '{print $1}')
    UD_START=$(echo "$ud_line" | awk '{print $3}')
    UD_END=$(echo "$ud_line" | awk '{print $4}')

    local lx_line
    lx_line=$(find_part_by_name "$DISK" "$LINUX_PART_NAME") || true
    LX_EXISTS="no"
    [ -n "$lx_line" ] && LX_EXISTS="yes"

    # Validation: userdata must be the last real partition (nothing else may
    # start beyond its end sector) - we refuse to touch a layout we don't
    # fully understand.
    local other_after
    other_after=$(list_gpt_parts "$DISK" | awk -v n="$UD_NUM" -v e="$UD_END" '$1!=n && $3>e {print; exit}')
    [ -z "$other_after" ] || die "a partition exists after '$USERDATA_NAME' ($other_after); refusing to repartition an unexpected layout"

    [ "$linux_mb" -ge "$MIN_LINUX_MB" ] 2>/dev/null || die "requested Linux size ${linux_mb}MB is below the minimum of ${MIN_LINUX_MB}MB"

    local avail_mb new_ud_mb
    avail_mb=$(awk -v s="$UD_START" -v e="$UD_END" -v ss="$SS" 'BEGIN{printf "%d", (e-s+1)*ss/1048576}')
    new_ud_mb=$((avail_mb - linux_mb))
    [ "$new_ud_mb" -ge "$MIN_USERDATA_MB" ] || die "that Linux size would leave only ${new_ud_mb}MB for Android userdata (minimum is ${MIN_USERDATA_MB}MB)"

    LINUX_MB="$linux_mb"
    NEW_UD_MB="$new_ud_mb"

    local new_ud_sectors linux_sectors
    new_ud_sectors=$(awk -v mb="$new_ud_mb" -v ss="$SS" 'BEGIN{printf "%d", mb*1048576/ss}')
    linux_sectors=$(awk -v mb="$linux_mb" -v ss="$SS" 'BEGIN{printf "%d", mb*1048576/ss}')

    NEW_UD_END=$((UD_START + new_ud_sectors - 1))
    LINUX_START=$((NEW_UD_END + 1))
    LINUX_END=$((LINUX_START + linux_sectors - 1))
    [ "$LINUX_END" -le "$UD_END" ] || die "internal size computation overflowed the available space"
}

# ---------------------------------------------------------------------------
# preview: human-readable before/after, no changes
# ---------------------------------------------------------------------------
cmd_preview() {
    local linux_mb="$1"
    compute_plan "$linux_mb"

    cat <<EOF
Disk:                 $DISK
Sector size:           ${SS} bytes
Existing 'Linux' part: $LX_EXISTS

--- BEFORE ---
userdata (#$UD_NUM)    sectors $UD_START - $UD_END   ($(awk -v s="$UD_START" -v e="$UD_END" -v ss="$SS" 'BEGIN{printf "%d", (e-s+1)*ss/1048576}') MB, f2fs)

--- AFTER ---
userdata (#$UD_NUM)    sectors $UD_START - $NEW_UD_END   (${NEW_UD_MB} MB, f2fs, re-created)
Linux (new)            sectors $LINUX_START - $LINUX_END   (${LINUX_MB} MB, ext4, label "Linux")

No ESP or Windows partitions will be created.
No other partition on $DISK will be modified.
EOF
    if [ "$LX_EXISTS" = "yes" ]; then
        echo
        echo "NOTE: a partition named 'Linux' already exists. 'apply' will refuse"
        echo "to run unless it is removed first (pass --replace-existing)."
    fi
}

cmd_validate() {
    local linux_mb="$1"
    compute_plan "$linux_mb"
    need_tool make_f2fs
    { command -v mkfs.ext4 >/dev/null 2>&1 || command -v mke2fs >/dev/null 2>&1; } \
        || die "no ext4 formatting tool (mkfs.ext4/mke2fs) found on this recovery build"
    need_tool sgdisk
    need_tool blockdev
    mountpoint -q /data 2>/dev/null && log "note: /data is currently mounted, apply will unmount it first"
    echo "OK: plan is valid (userdata -> ${NEW_UD_MB}MB, Linux -> ${LINUX_MB}MB)"
}

# ---------------------------------------------------------------------------
# apply: the destructive path
# ---------------------------------------------------------------------------
reread_gpt_or_reboot() {
    local disk="$1"
    partprobe "$disk" 2>/dev/null
    blockdev --rereadpt "$disk" 2>/dev/null
    sync
    sleep 1
    if sgdisk --print "$disk" >/dev/null 2>&1 && [ -b "$(part_node "$disk" "$UD_NUM")" ]; then
        return 0
    fi
    log "kernel did not pick up the updated partition table; rebooting into recovery to force a re-scan"
    sync
    reboot recovery
    # unreachable, but just in case reboot is slow:
    sleep 30
    exit 0
}

cmd_apply() {
    local linux_mb="$1"; shift
    local confirm_token="" replace_existing="no"
    while [ $# -gt 0 ]; do
        case "$1" in
            --confirm) confirm_token="$2"; shift 2 ;;
            --replace-existing) replace_existing="yes"; shift ;;
            *) shift ;;
        esac
    done
    [ "$confirm_token" = "I_UNDERSTAND_DATA_LOSS" ] || \
        die "explicit confirmation missing: re-run with --confirm I_UNDERSTAND_DATA_LOSS (Android userdata WILL be erased)"

    compute_plan "$linux_mb"

    if [ "$LX_EXISTS" = "yes" ] && [ "$replace_existing" != "yes" ]; then
        die "a 'Linux' partition already exists; refusing to create a duplicate (pass --replace-existing to remove and recreate it)"
    fi

    need_tool sgdisk
    need_tool blockdev
    need_tool make_f2fs
    { command -v mkfs.ext4 >/dev/null 2>&1 || command -v mke2fs >/dev/null 2>&1; } \
        || die "no ext4 formatting tool (mkfs.ext4/mke2fs) found on this recovery build"

    log "=== Dual Boot Partition Manager: APPLY starting ==="
    log "disk=$DISK userdata #$UD_NUM: $UD_START-$UD_END -> $UD_START-$NEW_UD_END (${NEW_UD_MB}MB)"
    log "Linux: $LINUX_START-$LINUX_END (${LINUX_MB}MB)"

    # --- GPT backup, required before any destructive op ---
    local backup_dir="$BACKUP_DIR_PRIMARY"
    mountpoint -q "$backup_dir" 2>/dev/null || [ -d "$backup_dir" ] || backup_dir="$BACKUP_DIR_FALLBACK"
    local backup_file="${backup_dir}/dualboot_gpt_backup_$(date +%Y%m%d_%H%M%S).bin"
    sgdisk --backup="$backup_file" "$DISK" || die "GPT backup failed, aborting before touching the disk"
    log "GPT backed up to $backup_file"

    # --- unmount userdata if mounted ---
    umount /data 2>/dev/null
    umount /userdata 2>/dev/null

    # --- remove an existing Linux partition first if asked to ---
    if [ "$LX_EXISTS" = "yes" ] && [ "$replace_existing" = "yes" ]; then
        local lx_num
        lx_num=$(find_part_by_name "$DISK" "$LINUX_PART_NAME" | awk '{print $1}')
        log "removing existing Linux partition #$lx_num before recreating it"
        sgdisk --delete="$lx_num" "$DISK" || die "failed to delete existing Linux partition"
    fi

    # --- original userdata type code, so the recreated partition keeps it ---
    local ud_typecode
    ud_typecode=$(sgdisk --info="$UD_NUM" "$DISK" 2>/dev/null | awk -F': ' '/^Partition GUID code/{print $2}' | awk '{print $1}')
    [ -n "$ud_typecode" ] || ud_typecode="8300"

    # --- delete and recreate userdata, smaller, same start sector + number ---
    sgdisk --delete="$UD_NUM" "$DISK" || die "failed to delete old userdata partition"
    sgdisk --new="${UD_NUM}:${UD_START}:${NEW_UD_END}" \
           --typecode="${UD_NUM}:${ud_typecode}" \
           --change-name="${UD_NUM}:${USERDATA_NAME}" \
           "$DISK" || die "failed to recreate userdata partition"

    # --- create the Linux partition in the freed tail space ---
    sgdisk --new="0:${LINUX_START}:${LINUX_END}" \
           --typecode="0:${LINUX_TYPECODE}" \
           --change-name="0:${LINUX_PART_NAME}" \
           "$DISK" || die "failed to create Linux partition"

    sgdisk --verify "$DISK" || log "warning: sgdisk --verify reported an issue, continuing with caution"

    reread_gpt_or_reboot "$DISK"

    local ud_node lx_node lx_num
    ud_node=$(part_node "$DISK" "$UD_NUM")
    lx_num=$(find_part_by_name "$DISK" "$LINUX_PART_NAME" | awk '{print $1}')
    [ -n "$lx_num" ] || die "could not find the newly created Linux partition after repartitioning"
    lx_node=$(part_node "$DISK" "$lx_num")
    [ -b "$ud_node" ] || die "new userdata device node $ud_node is missing"
    [ -b "$lx_node" ] || die "new Linux device node $lx_node is missing"

    log "formatting userdata ($ud_node) as F2FS"
    make_f2fs -f -l "$USERDATA_NAME" "$ud_node" || die "make_f2fs failed on $ud_node"

    log "formatting Linux ($lx_node) as ext4, label $LINUX_PART_LABEL"
    if command -v mkfs.ext4 >/dev/null 2>&1; then
        mkfs.ext4 -F -L "$LINUX_PART_LABEL" "$lx_node" || die "mkfs.ext4 failed on $lx_node"
    else
        mke2fs -F -t ext4 -L "$LINUX_PART_LABEL" "$lx_node" || die "mke2fs failed on $lx_node"
    fi

    sync
    log "=== Dual Boot Partition Manager: APPLY complete ==="
    echo "DONE"
    echo "userdata_mb=$NEW_UD_MB"
    echo "linux_mb=$LINUX_MB"
    echo "gpt_backup=$backup_file"
}

# ---------------------------------------------------------------------------
main() {
    local mode="${1:-}"
    [ -n "$mode" ] || die "usage: $0 {detect|status|preview|validate|apply} ..."
    shift || true
    case "$mode" in
        detect)   cmd_detect ;;
        status)   cmd_status ;;
        preview)  [ $# -ge 1 ] || die "preview needs a Linux size in MB"; cmd_preview "$1" ;;
        validate) [ $# -ge 1 ] || die "validate needs a Linux size in MB"; cmd_validate "$1" ;;
        apply)    [ $# -ge 1 ] || die "apply needs a Linux size in MB"; local mb="$1"; shift; cmd_apply "$mb" "$@" ;;
        *) die "unknown mode '$mode'" ;;
    esac
}

main "$@"
