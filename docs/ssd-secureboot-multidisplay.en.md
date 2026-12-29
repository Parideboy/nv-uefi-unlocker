# SSD-partition install, Secure Boot (shim 16) and multiple displays

This fork adds three things on top of upstream nv-uefi-unlocker:

1. `tools/windows/install-ssd-partition.ps1` puts the unlocker on its own FAT32 partition of an internal SSD, with a firmware boot entry. No USB stick needed.
2. The loader works when it is started by **shim 16.x** with Secure Boot on. The installer sets up the shim chain and requests the MOK enrollment of the loader's image hash.
3. The native-GOP rebuild handles **several monitors on the target card**. The console goes to a lit output, is mirrored to the other lit outputs, and the GOP reorder no longer refuses when a second monitor on the same card reports EDID.

Status: built and host-tested (`cargo efi`, `cargo efi-tx`, `cargo xt`, and a mock harness for the installer). **No boot on real hardware has been run with these changes yet.** Read the first `loader.log` with the checks under "After the first boot".

## 1. Install on an SSD partition

### Prepare the layout

Build the loader from this fork. A release `BOOTX64.EFI` from upstream lacks the shim fix below. Then build the layout as usual:

```powershell
rustup target add x86_64-unknown-uefi
cargo efi-tx
cargo build --release -p assets
cargo build --release --manifest-path tools/pe-sbat/Cargo.toml   # needed for Secure Boot
.\release\make-usbroot.ps1 -AssetsExe target\release\assets.exe `
    -BootEfi target\x86_64-unknown-uefi\release\loader.efi -Out ..\nvuu-build\usbroot -NoInstallPrompt
```

`cargo efi` (the read-only build, which never unlocks) writes the **same** `loader.efi` path as `cargo efi-tx`. Don't run it between `cargo efi-tx` and the maker. The installer refuses a read-only loader (`-AllowReadOnly` overrides, for diagnostics only), and `plan` prints which build the layout carries.

### Plan, then install (elevated)

```powershell
.\tools\windows\install-ssd-partition.ps1 plan -UsbRoot ..\nvuu-build\usbroot      # read-only, no admin needed
.\tools\windows\install-ssd-partition.ps1 install -UsbRoot ..\nvuu-build\usbroot   # elevated PowerShell
```

`plan` lists every NTFS volume it considered and why each one is or is not usable, then prints exactly what `install` would do. `install` does these steps:

- It picks the best volume: an NTFS volume on a GPT SSD that is not on USB and has no BitLocker protection. Data volumes come before the Windows volume, then the one with the most free space wins. `-ShrinkDrive F` forces a volume. `-DiskNumber N` uses unallocated space on disk N instead of shrinking. `-AllowHdd` allows hard disks.
- It shrinks that volume by `-SizeMiB` (default 512) + 4 MiB and creates a GPT basic-data FAT32 partition labelled `NVUNLOCK` right after it, 1 MiB aligned, with no drive letter (`NoDefaultDriveLetter`). The `ad102` layout is about 18 MB, so 512 MiB leaves room for logs and multi-family builds.
- It copies the layout, dismounts the volume and re-reads every file against its source hash.
- It creates the firmware entry `nv-uefi-unlocker` with `bcdedit /copy {bootmgr}`, plus `device partition=\Device\HarddiskVolumeN` and `path \EFI\BOOT\BOOTX64.EFI`. Windows mirrors it into an NVRAM `Boot####`. The entry is added **last** in the boot order, so nothing changes at the next boot unless you ask for it.
- If any step fails, everything done so far is rolled back: the entry is deleted, the partition removed and the volume extended back.

The script keeps its state under `HKLM\SOFTWARE\nv-uefi-unlocker\SsdInstall`.

### Starting it

| Command | Effect |
| --- | --- |
| `once` | The next boot starts the unlocker once (firmware `BootNext`), then the boot order is back to normal. |
| `enable` | The entry goes first in the boot order: every boot starts the unlocker. |
| `disable` | The entry goes back to last (it stays in the firmware boot menu). |
| `status` | Shows the boot entry and its position, the partition, the MOK state and the result lines of the last `loader.log`. |
| `update -UsbRoot ...` | Copies a newer layout onto the partition. It also removes stale assets and the maker's five menu-managed config files, so an old arm cannot outlive the rebuild. Logs and markers you placed by hand are kept. |
| `uninstall` | Removes the entry and the partition, extends the volume back and clears a pending MOK request. |

The loader keeps its own safety gate. Unless the layout was built armed (`make-usbroot -AutoRun`), each start waits 30 s for Space/Enter. Any other key, or the timeout, continues to Windows with zero GPU writes. With `enable` and an unarmed layout, every boot pauses for those 30 s. That is intended: confirm the first runs by hand before arming.

Upstream's constitution (§1.4) keeps the tool off the resident boot order. This fork follows it by default: `install` only appends the entry, and only `enable` makes it resident.

## 2. Secure Boot

With Secure Boot on (`-SecureBoot auto` follows the firmware), the partition holds:

| File | What |
| --- | --- |
| `\EFI\BOOT\BOOTX64.EFI` | Debian shim 16.1, unmodified, signed by Microsoft Corporation UEFI CA 2011 (`tools/windows/shim/`, SHA-256 pinned in the script) |
| `\EFI\BOOT\mmx64.efi` | MokManager (signed by Debian) |
| `\EFI\BOOT\grubx64.efi` | the loader with a `.sbat` section appended by `pe-sbat` |

The installer checks that `db` contains the Microsoft third-party CA, which shim needs. It then computes the loader's image hash (`pe-sbat hash`, shim's `generate_hash` rules) and writes a `MokNew`/`MokAuth` request with a random 6-digit password. At the next start of the entry, shim shows **Shim UEFI key management**. Press a key within 10 s, then choose Enroll MOK → Continue → Yes, type the password, Reboot. MokManager's reboot follows the normal boot order, so run `once` again (or use `enable`). No key is generated, and PK/KEK/db/dbx are never changed.

Every rebuild of the loader changes its hash. `update` and `secureboot` request the new enrollment. A hash already in `MokListRT` is not requested again.

BitLocker: with shim in the chain, the Secure Boot measurements (PCR 7) differ from a Microsoft-only boot, so Windows may ask for the recovery key. The script refuses to install while BitLocker protects the system volume, unless you pass `-AllowBitLocker`.

### Why the loader needed a change for shim 16

shim 16 replaces `gBS->LoadImage`/`StartImage` with its own loader for as long as the second stage runs (only in secure mode, and only for shims with a vendor certificate, which means every distribution shim). Its `StartImage` handles EFI *applications* only. When the entry point returns, it uninstalls the image and frees its pages (shim 16.1 `loader-proto.c`, `shim_start_image`: "We only support EFI applications, so we can unload and free the image unconditionally").

The loader's default native-GOP rebuild loads the card's option-ROM GOP **driver** with `LoadImage` + `StartImage`. Under shim 16 that driver's code is freed right after its entry point installs its Driver Binding, so the next `Supported`/`Start` call runs freed memory. shim 15.x passed `StartImage` through to the firmware, which is why upstream's Route B reports, all on shim ≤ 15.8, never hit this.

The fix is in `loader/src/gop_native.rs`. `shim_loader_hooked()` compares `gBS->LoadImage`/`StartImage` with the pointers in shim's `SHIM_IMAGE_LOADER` protocol. When they match, the rebuild does not load a new copy. It re-binds the driver the firmware already loaded from the same option ROM at POST. That driver is still resident, because `DisconnectController` stops a driver but never unloads it. It is identified by its `LoadedImageDevicePath` (the GPU's PCI path + a RelativeOffsetRange node), with the loaded image's `DeviceHandle` as fallback. Exactly one match is required. It is then started with the same explicit `Supported`/`Start` call (never `ConnectController`). Any failure falls back to the existing policy: the console is left to bootmgfw. The log line is `NATIVE-GOP: shim image loader owns LoadImage/StartImage ...`. The `\tx-native-gop.txt` module pin is ignored in this mode.

Chain-loading Windows under shim 16 needs no change. `bootmgfw.efi` is an application, shim verifies it against `db` (SBAT is optional for images loaded through shim's protocol), and it never returns.

## 3. Several monitors on the target card

The card's GOP driver can create one child handle per connected output. An output it enumerated but did not light can sort **first**. Before this change:

- The console was bound to the first child under the card. That could be a dark output.
- The GOP reorder (issue #228) refused the whole operation whenever any other GOP carried EDID ("ambiguous topology"). A second monitor on the same card always does, so a headless iGPU/BMC head stayed first and boot graphics landed on it.

Now (`loader/src/gop_native.rs`, `loader/src/gop_order.rs`, with the reference copy and tests in `sim/src/gop_order.rs`):

- The post-Start readback collects every GOP child of the target. Each one is "lit" when it has a non-zero mode and a framebuffer behind it (BltOnly counts as lit). The mode is read raw with null checks: uefi-rs dereferences `Mode->Info` unconditionally and panics on BltOnly framebuffer access. The console goes to the first lit child with EDID, else the first lit child, else the first child (the old behavior). A probe that sees children but none lit waits for the next probe (≤ 500 ms extra) before settling. The log line is `NATIVE-GOP: target owns N GOP children (L lit, E with EDID) - console on ...`.
- After the console rebind succeeds, the console is mirrored onto every further lit output of the card with child-level `ConnectController` calls, each preceded by a flushed log line. A failure costs only that mirror. Opt-out: `gop_no_mirror` in `tx.ini` or `\tx-gop-no-mirror.txt`.
- `gop_order::decide` takes a third flag per handle, "sibling output of the console card". Siblings are never demoted (that would tear the console card's own controller), and their EDID no longer counts as a competitor. EDID on a *different* card still refuses as before. When only siblings sort ahead of the console, the result is a no-op.

Single-monitor boots take the same path as before. The only additions are log lines, and a ≤ 500 ms settle if the only child reports no live framebuffer.

## After the first boot

`.\tools\windows\install-ssd-partition.ps1 status` prints the relevant `loader.log` lines. For the changes above, look for:

- Secure Boot: `NATIVE-GOP: shim image loader owns LoadImage/StartImage` followed by `resident option-ROM driver binding`, `binding Start=SUCCESS` and `verified GOP child`. If you see `resident option-ROM Driver Binding ... found 0` instead, the firmware did not expose the ROM driver this way. Display recovery then falls back to bootmgfw, which is the pre-existing fallback.
- Multiple monitors: `target owns 2 GOP children (...)`, `mirror [0] console bound`, and `GOP-REORDER:` without `refused: competitor carries EDID`.
- Unlock: the family verdict lines and `FINAL` as usual (see the [FAQ](faq.en.md#ssdiag)), then `ssdiag` in Windows.

Rollback at any time: pick Windows Boot Manager in the firmware boot menu, run `disable`, or run `uninstall`.

## Tests

- `cargo xt` runs the `sim` decision tests, including sibling cases, and the `txini` `gop_no_mirror` key test.
- `tools/maker-tests/test-ssd-install.ps1 -UsbRoot <layout>` runs every installer action against a fake disk/BCD/NVRAM model. It covers install (shrink, alignment, the shim chain, the MokNew/MokAuth format), refusal of a second install, status, once/enable/disable, update pruning, the secureboot re-request, uninstall, rollback after a failed `bcdedit /copy`, and the Secure Boot off path. It passes on Windows PowerShell 5.1 and PowerShell 7.
