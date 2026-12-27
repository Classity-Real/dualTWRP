# Custom Recovery Tree
Build your own custom recovery for Redmi Pad SE (aka xun).

![XUN](https://fdn2.gsmarena.com/vv/pics/xiaomi/xiaomi-pad-se-10.jpg)

# Features
- [X] Internal Storage (Decryption works)
- [X] External Storage (OTG and MicroSD)
- [X] ADB and MTP
- [X] Touchscreen
- [X] Vibration (does not have)
- [X] Backup and Restore
- [X] Dual Boot Partition Manager (Advanced -> Dual Boot, see below)

# Dual Boot Partition Manager
Shrinks the Android `userdata` partition and carves a single `Linux`
GPT partition out of the reclaimed space, formatted ext4. No ESP or
Windows partitions are created, and no other partition is touched.

- Backend script: `recovery/root/sbin/dualboot_partman.sh`
- GUI pages: `recovery/root/twres/dualboot.xml`
- Full explanation, build requirements and the two-line upstream theme
  wiring that's still needed outside this repo: `recovery/dualboot/README.md`

**This erases Android userdata.** The GUI requires an explicit
confirmation before applying, and backs up the GPT first, but there is
no way to recover the erased userdata afterwards.

# Notes
Tell me

```
#
# Copyright (C) 2023 The Android Open Source Project
# Copyright (C) 2023 SebaUbuntu's TWRP device tree generator
#
# SPDX-License-Identifier: Apache-2.0
#
```
