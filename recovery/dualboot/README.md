# Dual Boot Partition Manager

Built-in TWRP/OrangeFox feature for `xun` (Redmi Pad SE) that shrinks the
Android `userdata` GPT partition and creates a single new `Linux` GPT
partition from the reclaimed space, formatted ext4. It does **not**
create an ESP or a Windows partition, and does not touch any partition
other than `userdata` (shrunk) and `Linux` (created).

## What's in this repo

| Path | Purpose |
|---|---|
| `recovery/root/sbin/dualboot_partman.sh` | The actual partitioning engine. Detects the eMMC disk and its capacity, finds `userdata` by GPT *name*, computes the new layout, previews it, validates it, backs up the GPT, repartitions, and formats both partitions. Safe to run by hand over `adb shell` for debugging (`dualboot_partman.sh detect`, `... preview <mb>`, `... validate <mb>`). |
| `recovery/root/twres/dualboot.xml` | The GUI page set (warning -> detect/size -> preview -> confirm -> apply), using the stock TWRP/OrangeFox GUI XML schema (`console`, `keyboard`, `button`, `run_program`). |

Both paths live under `recovery/root/`, which this device tree already
uses as a direct ramdisk overlay (see `init.recovery.qcom.rc` and the
other existing files there) - no new build-system plumbing is required
to ship these two files into the recovery image.

## What still has to happen outside this repo

This repository is a **device tree** (`BoardConfig.mk`, `recovery.fstab`,
prebuilt blobs). It does not contain the OrangeFox/TWRP GUI engine or the
stock skin (`ui.xml`, `advanced.xml`, …) that this device's
`TW_THEME := landscape_hdpi` build pulls in from `vendor/orangefox` /
`bootable/recovery`. Those repositories aren't attached to this session,
so the final "one button in the Advanced menu" wiring has to be applied
there, by hand, as two one-line changes:

1. Wherever the theme's included page-sets are declared (commonly
   `ui.xml`):
   ```xml
   <xml name="dualboot" source="dualboot"/>
   ```
2. In the Advanced page's button list (commonly `advanced.xml`), add a
   button that opens the entry page:
   ```xml
   <object type="button">
     <condition var1="tw_busy" var2="0"/>
     <image resource="advanced"/>
     <text>Dual Boot</text>
     <actions>
       <action function="page">dualboot_warning</action>
     </actions>
   </object>
   ```

Everything else (detection, size selection, preview, validation, GPT
backup, the actual repartition/format, duplicate-partition detection,
and the GPT-reread/reboot-recovery fallback) is implemented in the two
files listed above and needs no further build-system changes.

## Design decisions / requirements mapping

- **eMMC + capacity detection**: `find_emmc_disk()` resolves
  `/dev/block/bootdevice` (falls back to `/dev/block/mmcblk0`) to the raw
  disk node, then `blockdev --getsize64` gives the real capacity so both
  the 128GB and 256GB variants are handled the same way, with no
  hardcoded size table.
- **`userdata` found by GPT name, not partition number**:
  `find_part_by_name()` parses `sgdisk --print` and matches on the GPT
  partition *name* field. The partition number (`UD_NUM`) is only used
  afterwards, to address the partition sgdisk already identified by
  name - it is never assumed or hardcoded.
- **User-chosen Linux size, remainder to userdata**: the GUI's keyboard
  page writes `tw_dualboot_linux_mb`; `compute_plan()` subtracts that
  from the space currently occupied by `userdata` and gives the rest
  back to the recreated `userdata` partition.
- **F2FS userdata, via the existing `make_f2fs`**: `cmd_apply` calls
  `make_f2fs -f -l userdata <node>` - the same binary stock
  TWRP/OrangeFox already ships for its "Change File System" / "Repair or
  Change File System" features. No new F2FS tool is added.
- **One Linux GPT partition, named exactly `Linux`, ext4, label
  `Linux`**: `sgdisk --new=0:... --change-name=0:Linux --typecode=0:8300`
  followed by `mkfs.ext4 -L Linux` (or `mke2fs -t ext4 -L Linux` if
  `mkfs.ext4` isn't on `PATH`) - reusing whichever ext4 tool the build
  already bundles, no new e2fsprogs binaries are added.
- **No ESP / Windows partitions**: never created; not even as an option.
- **Other partitions / `recovery.fstab` untouched**: `compute_plan()`
  refuses to run if any GPT entry starts after `userdata`'s end sector
  (an "unexpected layout" abort), and the script never writes to
  `recovery.fstab` - `userdata`'s fs type (f2fs) and mount path are
  unchanged, and `Linux` deliberately gets no fstab entry since Android
  has no reason to mount it.
- **Preview, GPT backup, validation, explicit confirmation**:
  `cmd_preview` / `cmd_validate` run read-only; `cmd_apply` backs up the
  GPT with `sgdisk --backup=` to `/sdcard` (falling back to `/tmp`)
  before any destructive command, and refuses to proceed without both
  the GUI's confirmation pages *and* a literal
  `--confirm I_UNDERSTAND_DATA_LOSS` argument.
- **Duplicate `Linux` partition detection**: `compute_plan()` sets
  `LX_EXISTS`; `cmd_apply` refuses to continue unless
  `--replace-existing` is explicitly passed (the GUI does not expose
  this by default, by design).
- **Reboot recovery if the kernel can't reread the GPT**:
  `reread_gpt_or_reboot()` tries `partprobe` then
  `blockdev --rereadpt`, confirms the new `userdata` node exists, and
  falls back to `reboot recovery` only if the kernel's partition table
  view is still stale.
- **Reuse existing tools**: only `sgdisk`, `blockdev`, `make_f2fs`, and
  `mkfs.ext4`/`mke2fs` are used, all of which a GPT/F2FS/ext4-capable
  OrangeFox/TWRP build already bundles for its own partition-resize and
  file-system-repair features; no duplicate e2fsck/mkfs utilities are
  added by this change.

## Build requirements

- A board that already builds with `TARGET_USERIMAGES_USE_F2FS := true`
  and `TARGET_USERIMAGES_USE_EXT4 := true` (already set for `xun` in
  `BoardConfig.mk`), and an OrangeFox/TWRP build that bundles `sgdisk`,
  `make_f2fs`, and `mkfs.ext4`/`mke2fs` in the recovery ramdisk, as is
  the case for any build that already exposes partition-resize or
  "Change File System" features in Advanced/Wipe.
- If `sgdisk` is not already part of this build, add it once to
  `TARGET_RECOVERY_DEVICE_MODULES` in `device.mk` - do **not** add new
  `make_f2fs`/`e2fsprogs` packages, the build already ships those.
- The two one-line theme changes described above, applied in
  `vendor/orangefox` or `bootable/recovery` (whichever owns
  `landscape_hdpi` for this build), not in this repository.

## Known limitations

- This script re-creates `userdata` as a fresh F2FS filesystem; it does
  not attempt to replicate Android's file-based-encryption (FBE)
  metadata footer by itself. After applying, a normal "Wipe -> Format
  Data" from TWRP/OrangeFox should still be run once before first boot,
  exactly as after any other manual repartition of `userdata`.
- There is no automated test harness for this in the repository (no
  Android build environment or physical device is available in this
  session); the script has been checked for shell syntax
  (`sh -n`) and the GUI XML for well-formedness, but neither has been
  exercised against a real recovery build or device.
