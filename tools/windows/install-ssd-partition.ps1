<#
.SYNOPSIS
  Install an nv-uefi-unlocker layout on its own FAT32 partition of an internal
  SSD, with a firmware boot entry, so the unlocker starts without a USB stick.
  Works with Secure Boot on (Microsoft-signed shim + MOK hash enrollment).

.DESCRIPTION
  Input is a layout built by release\make-usbroot.ps1 (its -Out folder,
  default .\usbroot): EFI\BOOT\BOOTX64.EFI plus the flat asset files.

  Actions (default: plan):
    plan        Read-only. Show what 'install' would do on this machine.
    install     Shrink an NTFS volume on an SSD (or use unallocated space with
                -DiskNumber), create a FAT32 partition without a drive letter,
                copy the layout, verify every file, add a firmware boot entry.
                The entry is added at the END of the firmware boot order; it
                does not run until you pick it (one-time boot menu), run
                'once', or run 'enable'.
    update      Copy a newer layout onto the installed partition.
    status      Show the partition, boot entry, Secure Boot/MOK state and the
                result lines of the last loader.log.
    once        Start the unlocker on the next boot only (firmware BootNext).
    enable      Put the entry first in the firmware boot order (every boot).
    disable     Move the entry back to the end of the boot order.
    secureboot  Switch the installed layout to the shim chain and (re)request
                the MOK enrollment of the unlocker's image hash.
    uninstall   Remove the boot entry and the partition, give the space back
                to the volume it came from, clear a pending MOK request.

  With Secure Boot on the partition holds:
    \EFI\BOOT\BOOTX64.EFI   Debian shim 16.1 (signed by Microsoft UEFI CA 2011)
    \EFI\BOOT\mmx64.efi     MokManager (signed by Debian)
    \EFI\BOOT\grubx64.efi   the unlocker, with a .sbat section added
  shim starts grubx64.efi once its image hash is in the MOK list. The script
  asks for that through a MokNew/MokAuth request; on the next start of the
  entry shim shows a blue 'Shim UEFI key management' screen: press a key
  within 10 seconds, Enroll MOK, Continue, Yes, type the 6-digit password
  the script printed, Reboot. No key is created; PK/KEK/db/dbx are untouched.
  Every rebuild of the loader changes its hash and needs a new enrollment
  ('update' and 'secureboot' request it).

  The unlocker itself keeps its normal safety gate: unless the layout was
  built armed (make-usbroot -AutoRun), every start waits 30 seconds for
  Space/Enter and otherwise continues to Windows without touching the GPU.

  Needs an elevated PowerShell for everything except 'plan' and -DryRun.

.EXAMPLE
  .\install-ssd-partition.ps1 plan -UsbRoot ..\..\..\nvuu-build\usbroot
.EXAMPLE
  .\install-ssd-partition.ps1 install -UsbRoot D:\nvuu\usbroot -ShrinkDrive F
.EXAMPLE
  .\install-ssd-partition.ps1 once
.EXAMPLE
  .\install-ssd-partition.ps1 uninstall
#>
param(
    [Parameter(Position = 0)]
    [ValidateSet('plan', 'install', 'update', 'status', 'once', 'enable', 'disable', 'secureboot', 'uninstall')]
    [string]$Action = 'plan',
    # Layout folder built by make-usbroot.ps1 (-Out). Needed by plan/install/update/secureboot.
    [string]$UsbRoot = '',
    # NTFS volume (drive letter) to shrink. Default: the best SSD candidate.
    [string]$ShrinkDrive = '',
    # Use unallocated space on this disk instead of shrinking a volume.
    [int]$DiskNumber = -1,
    [ValidateRange(64, 4096)]
    [int]$SizeMiB = 512,
    [ValidatePattern('^[A-Z0-9_-]{1,11}$')]
    [string]$Label = 'NVUNLOCK',
    # auto = follow the firmware's current Secure Boot state.
    [ValidateSet('auto', 'on', 'off')]
    [string]$SecureBoot = 'auto',
    [string]$ShimDir = '',
    [string]$PeSbatPath = '',
    [string]$EntryName = 'nv-uefi-unlocker',
    # install/update: also set BootNext so the next boot starts the entry once.
    [switch]$BootNext,
    # Allow a hard disk (default: SSDs only).
    [switch]$AllowHdd,
    # Allow installing while BitLocker protects the system volume (the shim
    # chain changes the Secure Boot measurements: expect a recovery prompt).
    [switch]$AllowBitLocker,
    # Accept a read-only loader build (cargo efi): it diagnoses and chains to Windows but never unlocks.
    [switch]$AllowReadOnly,
    [switch]$DryRun,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2.0

$ScriptDir = $PSScriptRoot
$RegPath = 'HKLM:\SOFTWARE\nv-uefi-unlocker\SsdInstall'
$ShimLockGuid = '{605dab50-e046-4300-abb6-3dd810dd8b23}'
$CertSha256Guid = [Guid]'c1c41626-504c-4092-aca9-41f936934328'
$BootRel = 'EFI\BOOT\BOOTX64.EFI'
$GrubRel = 'EFI\BOOT\grubx64.efi'
$MmRel = 'EFI\BOOT\mmx64.efi'
# Debian 13 shim-signed 1.51~1+deb13u1+16.1-2~deb13u1 / shim-helpers-amd64-signed 1+16.1+2~deb13u1
$ShimPins = @(
    @{ Name = 'shimx64.efi'; Size = 1036152; Sha256 = 'e103c5d02657879f141b086ed703584d28bb9e2721b423333be085ee1b4d397b' },
    @{ Name = 'mmx64.efi'; Size = 873904; Sha256 = '30ea13138310f0819c1d875fcf3a6cdce8a1607cfd7578053a2df894a41630ae' }
)
# Space taken from the shrunk volume beyond the partition itself: absorbs the
# 1 MiB alignment of the new partition's offset.
$SlackBytes = 4MB

function Say([string]$Text) { Write-Host $Text }
function Warn([string]$Text) { Write-Host ('WARNING: ' + $Text) -ForegroundColor Yellow }
function Fail([string]$Text) { throw $Text }
function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Need-Admin { if (-not (Test-Admin)) { Fail "'$Action' needs an elevated PowerShell (Run as administrator)." } }
function Sha256([string]$Path) {
    # .NET instead of Get-FileHash: Windows PowerShell started from PowerShell 7 inherits a module path
    # under which Get-FileHash (a script function of Microsoft.PowerShell.Utility) does not load.
    $fs = [IO.File]::OpenRead($Path)
    try { return ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose() }
}
function Get-State {
    if (-not (Test-Path -LiteralPath $RegPath)) { return $null }
    return Get-ItemProperty -LiteralPath $RegPath
}
function Get-StateValue($State, [string]$Name) {
    if (-not $State) { return $null }
    $p = $State.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}
function Set-State([hashtable]$Values) {
    if (-not (Test-Path -LiteralPath $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
    foreach ($k in $Values.Keys) {
        if ($null -ne $Values[$k]) { Set-ItemProperty -LiteralPath $RegPath -Name $k -Value ([string]$Values[$k]) }
    }
}
function Confirm-Step([string]$Question) {
    if ($Yes) { return }
    $a = Read-Host "$Question Type YES to continue"
    if ($a -cne 'YES') { Fail 'cancelled - nothing changed' }
}

# ---------------------------------------------------------------- bcdedit
function Invoke-Bcd([string[]]$BcdArgs) {
    $out = & bcdedit.exe @BcdArgs 2>&1
    if ($LASTEXITCODE -ne 0) { Fail ("bcdedit {0} failed (exit {1}): {2}" -f ($BcdArgs -join ' '), $LASTEXITCODE, ($out | Out-String).Trim()) }
    return $out
}
function Get-DisplayOrder {
    # Element names are not localized in bcdedit output; only GUIDs are parsed.
    $order = @(); $capture = $false
    foreach ($line in (& bcdedit.exe /enum '{fwbootmgr}' 2>$null)) {
        if ($line -match '^\s*displayorder\s+(\{[^}]+\})\s*$') { $order += $Matches[1].ToLowerInvariant(); $capture = $true; continue }
        if ($capture -and $line -match '^\s+(\{[^}]+\})\s*$') { $order += $Matches[1].ToLowerInvariant(); continue }
        $capture = $false
    }
    return , $order
}
function Get-BootSequence {
    # {fwbootmgr} bootsequence = the firmware BootNext entry ('once'); GUIDs only, element names are not localized.
    $seq = @(); $capture = $false
    foreach ($line in (& bcdedit.exe /enum '{fwbootmgr}' 2>$null)) {
        if ($line -match '^\s*bootsequence\s+(\{[^}]+\})\s*$') { $seq += $Matches[1].ToLowerInvariant(); $capture = $true; continue }
        if ($capture -and $line -match '^\s+(\{[^}]+\})\s*$') { $seq += $Matches[1].ToLowerInvariant(); continue }
        $capture = $false
    }
    return , $seq
}
function Test-EntryExists([string]$Guid) {
    # "bcdedit /enum {guid}" exits 0 for a missing id on some builds: search the full listing.
    return (((& bcdedit.exe /enum all 2>$null) | Out-String).ToLowerInvariant()).Contains($Guid.ToLowerInvariant())
}
function Get-NtVolumeName([string]$VolumePath) {
    # \\?\Volume{guid}\ -> \Device\HarddiskVolumeN (what bcdedit accepts for a volume without a letter)
    if (-not ('NvuuDos' -as [type])) {
        Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
public static class NvuuDos {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern uint QueryDosDevice(string name, StringBuilder target, uint max);
}
'@
    }
    $name = ($VolumePath -replace '^\\\\\?\\', '').TrimEnd('\')
    $sb = New-Object System.Text.StringBuilder 1024
    if ([NvuuDos]::QueryDosDevice($name, $sb, 1024) -eq 0) { return $null }
    $nt = $sb.ToString().Split([char]0)[0]
    if ($nt -match '^\\Device\\HarddiskVolume\d+$') { return $nt }
    return $null
}

# ---------------------------------------------------------------- firmware variables (MOK)
function Initialize-Firmware {
    if ('NvuuFw' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System; using System.ComponentModel; using System.Runtime.InteropServices;
public static class NvuuFw {
    [StructLayout(LayoutKind.Sequential, Pack = 4)] struct Priv { public uint Count; public long Luid; public uint Attr; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValueW(string system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref Priv state, uint length, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern uint GetFirmwareEnvironmentVariableExW(string name, string guid, byte[] buffer, uint size, out uint attributes);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool SetFirmwareEnvironmentVariableExW(string name, string guid, byte[] value, uint size, uint attributes);
    static void Enable() {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out token)) throw new Win32Exception();
        try {
            Priv p = new Priv(); p.Count = 1; p.Attr = 2;
            if (!LookupPrivilegeValueW(null, "SeSystemEnvironmentPrivilege", out p.Luid)) throw new Win32Exception();
            if (!AdjustTokenPrivileges(token, false, ref p, 0, IntPtr.Zero, IntPtr.Zero) || Marshal.GetLastWin32Error() != 0) throw new Win32Exception();
        } finally { CloseHandle(token); }
    }
    public static byte[] Get(string name, string guid) {
        Enable(); byte[] b = new byte[1 << 20]; uint attributes;
        uint n = GetFirmwareEnvironmentVariableExW(name, guid, b, (uint)b.Length, out attributes);
        if (n == 0) { int e = Marshal.GetLastWin32Error(); if (e == 203) return null; throw new Win32Exception(e); }
        Array.Resize(ref b, (int)n); return b;
    }
    public static void Set(string name, string guid, byte[] value) {
        Enable();
        if (!SetFirmwareEnvironmentVariableExW(name, guid, value, (uint)value.Length, 7) && (value.Length > 0 || Marshal.GetLastWin32Error() != 203)) throw new Win32Exception();
    }
}
'@
}
function Test-MokEnrolled([string]$Hex) {
    # MokListRT: shim's runtime copy of the MOK list (EFI_SIGNATURE_LISTs). A SHA-256 entry = 16-byte owner + 32-byte hash.
    Initialize-Firmware
    $d = [NvuuFw]::Get('MokListRT', $ShimLockGuid)
    $p = 0
    while ($d -and $p + 28 -le $d.Length) {
        $size = [BitConverter]::ToUInt32($d, $p + 16); $head = [BitConverter]::ToUInt32($d, $p + 20); $each = [BitConverter]::ToUInt32($d, $p + 24)
        if ($size -lt 28 -or $p + $size -gt $d.Length) { break }
        $type = New-Object Guid (, [byte[]]$d[$p..($p + 15)])
        if ($type -eq $CertSha256Guid -and $each -eq 48) {
            for ($q = $p + 28 + $head; $q + 48 -le $p + $size; $q += 48) {
                if (([BitConverter]::ToString($d, $q + 16, 32) -replace '-', '') -eq $Hex.ToUpperInvariant()) { return $true }
            }
        }
        $p += $size
    }
    return $false
}
function Clear-MokRequest {
    try {
        Initialize-Firmware
        [NvuuFw]::Set('MokNew', $ShimLockGuid, [byte[]]@())
        [NvuuFw]::Set('MokAuth', $ShimLockGuid, [byte[]]@())
    } catch { Warn "could not clear the pending MOK request: $($_.Exception.Message)" }
    Set-State @{ MokPassword = '' }
}
function Request-MokEnroll([string]$Hex) {
    $known = $false
    try { $known = Test-MokEnrolled $Hex } catch { Warn "could not read the MOK list ($($_.Exception.Message)); requesting enrollment anyway" }
    if ($known) {
        Say "Secure Boot: image hash $Hex is already in the MOK list - no enrollment needed."
        if (-not $DryRun) { Set-State @{ MokPassword = '' } }
        return
    }
    if ($DryRun) { Say "dry run: would request MOK enrollment of image hash $Hex"; return }
    $hash = New-Object byte[] 32
    for ($i = 0; $i -lt 32; $i++) { $hash[$i] = [Convert]::ToByte($Hex.Substring(2 * $i, 2), 16) }
    # One EFI_SIGNATURE_LIST: type, list size 28 + 48, header size 0, entry size 48; entry = owner GUID + hash (mokutil's form).
    [byte[]]$list = $CertSha256Guid.ToByteArray() + [BitConverter]::GetBytes([uint32]76) + [BitConverter]::GetBytes([uint32]0) +
        [BitConverter]::GetBytes([uint32]48) + ([Guid]$ShimLockGuid).ToByteArray() + $hash
    # Digits only: MokManager reads the password through the firmware's US keyboard map.
    $pw = '{0:D6}' -f (Get-Random -Minimum 0 -Maximum 1000000)
    # MokAuth = SHA-256(MokNew || password as UTF-16LE), the form MokManager accepts from mokutil.
    [byte[]]$auth = [Security.Cryptography.SHA256]::Create().ComputeHash([byte[]]($list + [Text.Encoding]::Unicode.GetBytes($pw)))
    Initialize-Firmware
    [NvuuFw]::Set('MokNew', $ShimLockGuid, $list)
    [NvuuFw]::Set('MokAuth', $ShimLockGuid, $auth)
    Set-State @{ MokPassword = $pw; MokHash = $Hex }
    Say ''
    Say "MOK enrollment requested for image hash $Hex"
    Say "  On the next start of the '$EntryName' entry a blue 'Shim UEFI key management' screen appears."
    Say "  Press a key within 10 seconds, choose Enroll MOK -> Continue -> Yes, type the password $pw, then Reboot."
    Say "  MokManager's reboot returns to the normal boot order: run '.\install-ssd-partition.ps1 once' again afterwards"
    Say "  (or keep the entry first with 'enable'). Missed the screen? Run 'secureboot' to request it again."
    Say ''
}

# ---------------------------------------------------------------- Secure Boot state
function Get-SecureBootOn {
    try { return [bool](Confirm-SecureBootUEFI) } catch { }
    try { return ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction Stop).UEFISecureBootEnabled -eq 1) } catch { }
    return $false
}
function Test-ThirdPartyCaInDb {
    # shim is signed by "Microsoft Corporation UEFI CA 2011"; without it in db the firmware refuses shim.
    try {
        $db = (Get-SecureBootUEFI -Name db -ErrorAction Stop).Bytes
        $text = [Text.Encoding]::ASCII.GetString($db)
        return $text.Contains('Microsoft Corporation UEFI CA 2011')
    } catch { return $null }
}
function Resolve-UseShim {
    switch ($SecureBoot) {
        'on' { return $true }
        'off' { return $false }
        default { return (Get-SecureBootOn) }
    }
}
function Resolve-ShimDir {
    $c = @()
    if ($ShimDir) { $c += $ShimDir }
    $c += (Join-Path $ScriptDir 'shim')
    foreach ($d in $c) {
        if ((Test-Path -LiteralPath (Join-Path $d 'shimx64.efi')) -and (Test-Path -LiteralPath (Join-Path $d 'mmx64.efi'))) { return (Resolve-Path -LiteralPath $d).Path }
    }
    Fail "shim files not found (looked in: $($c -join ', ')). Pass -ShimDir."
}
function Test-ShimFiles([string]$Dir) {
    foreach ($pin in $ShimPins) {
        $f = Join-Path $Dir $pin.Name
        $len = (Get-Item -LiteralPath $f).Length
        $h = Sha256 $f
        if ($len -ne $pin.Size -or $h -ne $pin.Sha256) { Fail "$($pin.Name) does not match the pinned Debian shim 16.1 ($len bytes, sha256 $h)" }
    }
}
function Resolve-PeSbat {
    $c = @()
    if ($PeSbatPath) { $c += $PeSbatPath }
    $c += (Join-Path $ScriptDir 'pe-sbat.exe')
    $c += (Join-Path $ScriptDir '..\pe-sbat\target\release\pe-sbat.exe')
    foreach ($p in $c) { if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path } }
    $cmd = Get-Command pe-sbat.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    Fail "pe-sbat.exe not found. Build it: cargo build --release --manifest-path tools/pe-sbat/Cargo.toml (or pass -PeSbatPath)."
}
function Invoke-PeSbat([string]$Exe, [string[]]$PeArgs) {
    $out = & $Exe @PeArgs 2>&1
    if ($LASTEXITCODE -ne 0) { Fail ("pe-sbat {0} failed (exit {1}): {2}" -f ($PeArgs -join ' '), $LASTEXITCODE, ($out | Out-String).Trim()) }
    return ($out | Out-String)
}
function Get-SbatVersion {
    $toml = Join-Path $ScriptDir '..\..\Cargo.toml'
    if (Test-Path -LiteralPath $toml) {
        $m = Select-String -LiteralPath $toml -Pattern '^\s*version\s*=\s*"([^"]+)"' | Select-Object -First 1
        if ($m) { return $m.Matches[0].Groups[1].Value }
    }
    return 'unknown'
}
# Build grubx64.efi (loader + .sbat) in $Staging; returns @{ Path; ImageHash }.
function New-ShimSecondStage([string]$Loader, [string]$Staging) {
    $pe = Resolve-PeSbat
    $info = (Invoke-PeSbat $pe @('info', $Loader, '--json')) | ConvertFrom-Json
    if ($info.signed) { Fail "the loader $Loader is already signed; pass the unsigned build" }
    $grub = Join-Path $Staging 'grubx64.efi'
    if ($info.has_sbat) {
        Copy-Item -LiteralPath $Loader -Destination $grub -Force
    } else {
        $csv = Join-Path $Staging 'sbat.csv'
        $text = "sbat,1,SBAT Version,sbat,1,https://github.com/rhboot/shim/blob/main/SBAT.md`n" +
            "nvuefi,1,nv-uefi-unlocker,nv-uefi-unlocker,$(Get-SbatVersion),https://github.com/physicsdolphin/nv-uefi-unlocker`n"
        [IO.File]::WriteAllText($csv, $text, (New-Object Text.ASCIIEncoding))
        [void](Invoke-PeSbat $pe @('add-sbat', '--input', $Loader, '--output', $grub, '--sbat', $csv))
        [void](Invoke-PeSbat $pe @('verify', '--input', $Loader, '--output', $grub, '--sbat', $csv))
    }
    $h = (Invoke-PeSbat $pe @('hash', $grub, '--json')) | ConvertFrom-Json
    if ($h.image_sha256 -notmatch '^[0-9a-f]{64}$') { Fail 'pe-sbat returned no image hash' }
    return @{ Path = $grub; ImageHash = $h.image_sha256 }
}

# ---------------------------------------------------------------- layout
function Get-Layout([string]$Root) {
    if (-not $Root) { Fail "-UsbRoot is required for '$Action' (the folder make-usbroot.ps1 wrote, default .\usbroot)" }
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { Fail "-UsbRoot '$Root' is not a folder" }
    $Root = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\')
    $boot = Join-Path $Root $BootRel
    if (-not (Test-Path -LiteralPath $boot)) { Fail "$Root has no $BootRel - not a make-usbroot layout" }
    $manifest = Join-Path $Root 'nvuu-stick.json'
    if (-not (Test-Path -LiteralPath $manifest)) { Fail "$Root has no nvuu-stick.json - not a make-usbroot layout" }
    if (Test-Path -LiteralPath (Join-Path $Root 'EFI\Microsoft')) { Fail "$Root contains EFI\Microsoft - refusing to copy a Windows boot folder" }
    $m = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    if ($m.project -ne 'nv-uefi-unlocker') { Fail "$manifest is not an nv-uefi-unlocker manifest" }
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File | ForEach-Object {
            [pscustomobject]@{ Src = $_.FullName; Rel = $_.FullName.Substring($Root.Length + 1); Size = $_.Length }
        })
    $total = ($files | Measure-Object -Property Size -Sum).Sum
    $tx = Test-TxLoader $boot
    if (-not $tx) {
        $msg = "$boot is a READ-ONLY loader build (cargo efi): it never unlocks the card. Build the transaction loader with 'cargo efi-tx' (and do not run 'cargo efi' afterwards - both write target\x86_64-unknown-uefi\release\loader.efi), regenerate the layout, then retry."
        if ($AllowReadOnly) { Warn ($msg + ' Continuing because of -AllowReadOnly.') } else { Fail ($msg + ' (-AllowReadOnly installs it anyway, for diagnostics only.)') }
    }
    return [pscustomobject]@{ Root = $Root; Families = [string]$m.families; Files = $files; Bytes = [int64]$total; Loader = $boot; Tx = $tx }
}
function Test-TxLoader([string]$Path) {
    # The transaction code (feature "tx") carries the selector-result log line; the read-only build has none.
    $text = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($Path))
    return $text.Contains('SELECTOR RESULT: SS0=')
}
# The file set that lands on the partition: the layout, with the shim chain swapped in when $UseShim.
function Get-InstallSet($Layout, [bool]$UseShim, [string]$Staging) {
    $set = New-Object System.Collections.ArrayList
    foreach ($f in $Layout.Files) {
        if ($UseShim -and $f.Rel -ieq $BootRel) { continue }
        [void]$set.Add([pscustomobject]@{ Src = $f.Src; Rel = $f.Rel })
    }
    $hash = $null
    if ($UseShim) {
        $dir = Resolve-ShimDir
        Test-ShimFiles $dir
        $second = New-ShimSecondStage $Layout.Loader $Staging
        $hash = $second.ImageHash
        [void]$set.Add([pscustomobject]@{ Src = (Join-Path $dir 'shimx64.efi'); Rel = $BootRel })
        [void]$set.Add([pscustomobject]@{ Src = (Join-Path $dir 'mmx64.efi'); Rel = $MmRel })
        [void]$set.Add([pscustomobject]@{ Src = $second.Path; Rel = $GrubRel })
    }
    foreach ($e in $set) { $e | Add-Member -NotePropertyName Sha -NotePropertyValue (Sha256 $e.Src) }
    return [pscustomobject]@{ Files = $set; ImageHash = $hash }
}
# A path on the partition: \\?\Volume{guid}\ + relative path (the partition has no drive letter).
function Get-VolumeFile([string]$VolumePath, [string]$Rel) { return $VolumePath.TrimEnd('\') + '\' + $Rel.TrimStart('\') }
function Put-File([string]$Source, [string]$VolumePath, [string]$Rel) {
    # .NET on purpose: New-Item/Copy-Item reject \\?\Volume{guid}\ paths. A file at the volume root
    # needs no folder - and CreateDirectory('\\?\Volume{guid}') without the trailing backslash fails
    # with "syntax is incorrect" - so only a sub-folder is created, and with a trailing backslash.
    $i = $Rel.LastIndexOf('\')
    if ($i -gt 0) { [void][IO.Directory]::CreateDirectory((Get-VolumeFile $VolumePath $Rel.Substring(0, $i)) + '\') }
    [IO.File]::Copy($Source, (Get-VolumeFile $VolumePath $Rel), $true)
}
function Sync-Volume([string]$VolumePath) {
    # Dismount so the next boot reads what was really written (and no stale cache survives Fast Startup).
    & fsutil.exe volume dismount ($VolumePath.TrimEnd('\')) | Out-Null
    Start-Sleep -Seconds 2
}
function Copy-InstallSet($Set, [string]$VolumePath, [switch]$Prune) {
    foreach ($f in $Set.Files) { Put-File $f.Src $VolumePath $f.Rel }
    if ($Prune) {
        # update: drop files of the previous layout that the new one does not carry - assets,
        # boot files, the manifest, and the maker's five menu-managed config files (so a stale
        # arm cannot outlive a rebuild that no longer sets it). Logs, ACPI dumps and any other
        # marker placed by hand are kept and listed.
        $keep = @{}
        foreach ($f in $Set.Files) { $keep[$f.Rel.ToLowerInvariant()] = $true }
        $menu = @('tx.ini', 'i_know_what_i_am_doing.txt', 'tx-quiet.txt', 'tx-ultrafast.txt', 'chain-target.txt')
        foreach ($old in @(Get-ChildItem -LiteralPath $VolumePath -Recurse -File -ErrorAction SilentlyContinue)) {
            $rel = $old.FullName.Substring($VolumePath.TrimEnd('\').Length + 1)
            $low = $rel.ToLowerInvariant()
            if ($keep.ContainsKey($low)) { continue }
            if ($low -like 'system volume information\*') { continue }
            if ($low -like '*.bin' -or $low -like 'efi\boot\*' -or $low -eq 'nvuu-stick.json' -or $low -eq 'gsp-gate.txt' -or $menu -contains $low) {
                [IO.File]::Delete($old.FullName); Say "  removed old $rel"
            } else { Say "  kept $rel" }
        }
    }
    Sync-Volume $VolumePath
    foreach ($f in $Set.Files) {
        $dst = Get-VolumeFile $VolumePath $f.Rel
        if (-not (Test-Path -LiteralPath $dst)) { Fail "$($f.Rel) is missing on the partition after copy" }
        if ((Sha256 $dst) -ne $f.Sha) { Fail "$($f.Rel) on the partition does not match its source (re-read after dismount)" }
    }
    Say "  all $(@($Set.Files).Count) files verified on the partition (re-read after dismount)"
}

# ---------------------------------------------------------------- disks
function Get-BitLockerOn([string]$Letter) {
    try { $v = Get-BitLockerVolume -MountPoint ($Letter + ':') -ErrorAction Stop; return ([string]$v.ProtectionStatus -eq 'On') } catch { }
    try {
        $sh = New-Object -ComObject Shell.Application
        $p = $sh.NameSpace($Letter + ':').Self.ExtendedProperty('System.Volume.BitLockerProtection')
        return ($p -eq 1 -or $p -eq 3 -or $p -eq 5)
    } catch { }
    return $false
}
function Get-DiskMedia([int]$Number) {
    $pd = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { [string]$_.DeviceId -eq [string]$Number } | Select-Object -First 1
    if ($pd) { return [string]$pd.MediaType }
    return 'Unknown'
}
function Get-ShrinkCandidates {
    $sysLetter = $env:SystemDrive.TrimEnd(':')
    $out = @()
    foreach ($v in @(Get-Volume | Where-Object { $_.DriveType -eq 'Fixed' -and $_.FileSystem -eq 'NTFS' -and $_.DriveLetter })) {
        $letter = [string]$v.DriveLetter
        if ($ShrinkDrive -and $letter -ne $ShrinkDrive.TrimEnd(':').ToUpperInvariant()) { continue }
        $why = @()
        $p = Get-Partition -DriveLetter $letter -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        $d = Get-Disk -Number $p.DiskNumber
        $media = Get-DiskMedia $p.DiskNumber
        if ($d.PartitionStyle -ne 'GPT') { $why += 'not a GPT disk' }
        if ([string]$d.BusType -eq 'USB') { $why += 'USB disk' }
        if ($media -ne 'SSD' -and -not $AllowHdd) { $why += "media type $media (SSDs only; -AllowHdd overrides)" }
        if (Get-BitLockerOn $letter) { $why += 'BitLocker protected' }
        if ($v.SizeRemaining -lt ($SizeMiB * 1MB + 1GB)) { $why += 'less than SizeMiB + 1 GB free' }
        $out += [pscustomobject]@{
            Letter = $letter; DiskNumber = $p.DiskNumber; Disk = $d.FriendlyName; Media = $media
            IsSystem = ($letter -eq $sysLetter); FreeGB = [math]::Round($v.SizeRemaining / 1GB, 1)
            Usable = ($why.Count -eq 0); Why = ($why -join '; ')
        }
    }
    # preference: data volumes before the Windows volume, then most free space
    return @($out | Sort-Object @{ Expression = { if ($_.Usable) { 0 } else { 1 } } }, @{ Expression = { if ($_.IsSystem) { 1 } else { 0 } } }, @{ Expression = 'FreeGB'; Descending = $true })
}
function Remove-AutoLetter($Partition) {
    $q = Get-Partition -DiskNumber $Partition.DiskNumber -PartitionNumber $Partition.PartitionNumber -ErrorAction SilentlyContinue
    if ($q -and $q.DriveLetter) {
        Remove-PartitionAccessPath -DiskNumber $q.DiskNumber -PartitionNumber $q.PartitionNumber -AccessPath ([string]$q.DriveLetter + ':\') -ErrorAction SilentlyContinue
    }
}
function Get-ShrinkBlocker([string]$Letter, [datetime]$Since) {
    # Get-PartitionSupportedSize runs a shrink analysis that logs Defrag event 259 with the last
    # unmovable file (Properties: [0] "(X:)", [1] volume path, [2] file). Read the fields, not the
    # localized message text.
    try {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Microsoft-Windows-Defrag'; Id = 259; StartTime = $Since } -MaxEvents 20 -ErrorAction Stop
        foreach ($e in $ev) {
            if ($e.Properties.Count -ge 3 -and [string]$e.Properties[0].Value -eq ('(' + $Letter + ':)')) {
                return ([string]$e.Properties[2].Value -replace '::\$DATA$', '')
            }
        }
    } catch { }
    return $null
}
function Get-ShrinkAdvice([string]$Letter, [string]$File) {
    if (-not $File) { return "Free space at the end of ${Letter}: is pinned by an unmovable file. Run 'defrag ${Letter}: /X' (consolidate free space) and retry, or pick another drive with -ShrinkDrive." }
    $f = $File.ToLowerInvariant()
    if ($f -eq '\pagefile.sys') {
        return "${Letter}:\pagefile.sys (the page file) sits at the end of the volume and cannot move while in use. Either pick another drive with -ShrinkDrive, or: System Properties > Advanced > Performance Settings > Advanced > Virtual memory > Change, select ${Letter}:, 'No paging file', Set, OK, restart, run install again, then put the page file back the same way (it is re-created wherever there is room)."
    }
    if ($f -eq '\hiberfil.sys') { return "${Letter}:\hiberfil.sys (hibernation) pins the end of the volume. 'powercfg /h off' (elevated) removes it; 'powercfg /h on' restores it after the install." }
    if ($f -like '\system volume information*') { return "System Restore / shadow-copy data pins the end of ${Letter}:. Turn System Protection off for ${Letter}: (or delete its restore points) and retry, or pick another drive with -ShrinkDrive." }
    if ($f -like '\$extend\$usnjrnl*') { return "The NTFS change journal pins the end of ${Letter}:. 'defrag ${Letter}: /X' may move enough; otherwise pick another drive with -ShrinkDrive." }
    return "The last unmovable file on ${Letter}: is $File. Move or delete it, run 'defrag ${Letter}: /X', or pick another drive with -ShrinkDrive."
}
# Can $Pick give up the partition + slack? @{ Ok; Known; Text }. Needs elevation (CIM access).
function Test-ShrinkRoom($Pick) {
    $since = (Get-Date).AddSeconds(-5)
    try {
        $p = Get-Partition -DriveLetter $Pick.Letter -ErrorAction Stop
        $sup = Get-PartitionSupportedSize -DriveLetter $Pick.Letter -ErrorAction Stop
    } catch { return @{ Ok = $true; Known = $false; Text = 'not checked here (needs an elevated PowerShell; install checks it before asking)' } }
    $need = [int64]$SizeMiB * 1MB + $SlackBytes
    $room = $p.Size - $sup.SizeMin
    if ($room -ge $need) { return @{ Ok = $true; Known = $true; Text = ('{0}: can shrink by up to {1:N1} GB' -f $Pick.Letter, ($room / 1GB)) } }
    $blocker = Get-ShrinkBlocker $Pick.Letter $since
    $msg = ('{0}: can shrink by only {1:N0} MiB (needs {2:N0} MiB; Windows reports a minimum size of {3:N1} GB). {4}' -f $Pick.Letter, ([math]::Max(0, $room) / 1MB), ($need / 1MB), ($sup.SizeMin / 1GB), (Get-ShrinkAdvice $Pick.Letter $blocker))
    return @{ Ok = $false; Known = $true; Text = $msg }
}
function Get-InstalledVolume($State) {
    $guid = Get-StateValue $State 'PartitionGuid'
    if (-not $guid) { return $null }
    $p = Get-Partition | Where-Object { $_.Guid -eq $guid } | Select-Object -First 1
    if (-not $p) { return $null }
    $v = Get-Volume -Partition $p -ErrorAction SilentlyContinue
    if (-not $v -or -not $v.Path) { return $null }
    return [pscustomobject]@{ Partition = $p; Volume = $v; Path = $v.Path }
}

# ---------------------------------------------------------------- plan / install
function Show-Plan($Layout, [bool]$UseShim, $Pick) {
    Say ("Layout     : {0} ({1} files, {2:N1} MB, families {3}, loader {4})" -f $Layout.Root, @($Layout.Files).Count, ($Layout.Bytes / 1MB), $Layout.Families, $(if ($Layout.Tx) { 'transaction build' } else { 'READ-ONLY build' }))
    $sbNow = Get-SecureBootOn
    Say ("Secure Boot: firmware {0}; chain {1}" -f $(if ($sbNow) { 'ON' } else { 'off' }), $(if ($UseShim) { 'shim 16.1 -> MokManager / grubx64.efi (MOK hash enrollment)' } else { 'direct (BOOTX64.EFI = unlocker)' }))
    if ($UseShim) {
        $ca = Test-ThirdPartyCaInDb
        if ($ca -eq $false) { Warn 'db does not contain Microsoft Corporation UEFI CA 2011: the firmware will refuse shim. Enable "Microsoft 3rd-party UEFI CA" (or "Other OS") in the firmware setup.' }
        elseif ($null -eq $ca) { Say '             (db not readable without elevation - checked again at install)' }
    }
    if ($DiskNumber -ge 0) {
        $d = Get-Disk -Number $DiskNumber
        Say ("Target     : unallocated space on disk {0} ({1}, {2}), largest free extent {3:N0} MiB" -f $DiskNumber, $d.FriendlyName, (Get-DiskMedia $DiskNumber), ($d.LargestFreeExtent / 1MB))
    } elseif ($Pick) {
        Say ("Target     : shrink {0}: by {1} MiB on disk {2} ({3}, {4}{5}), {6} GB free" -f $Pick.Letter, ($SizeMiB + $SlackBytes / 1MB), $Pick.DiskNumber, $Pick.Disk, $Pick.Media, $(if ($Pick.IsSystem) { ', Windows volume' } else { '' }), $Pick.FreeGB)
    }
    Say ("Partition  : {0} MiB FAT32 '{1}', GPT basic data, no drive letter" -f $SizeMiB, $Label)
    Say ("Boot entry : '{0}' -> \{1}, added LAST to the firmware boot order{2}" -f $EntryName, $BootRel, $(if ($BootNext) { ', BootNext set for the next boot' } else { '' }))
    $sys = $env:SystemDrive.TrimEnd(':')
    if (Get-BitLockerOn $sys) {
        if ($UseShim) { Warn "BitLocker protects ${sys}: - booting through shim changes the Secure Boot (PCR 7) measurements; Windows may ask for the recovery key. Have it at hand (-AllowBitLocker to proceed)." }
    }
}
function Invoke-Install {
    $state = Get-State
    if ((Get-StateValue $state 'EntryGuid') -and $Action -eq 'install') { Fail "already installed (entry $(Get-StateValue $state 'EntryGuid')). Use 'update', or 'uninstall' first." }
    $layout = Get-Layout $UsbRoot
    if ($layout.Bytes + 16MB -gt [int64]$SizeMiB * 1MB) { Fail ("the layout ({0:N1} MB) does not fit a {1} MiB partition; raise -SizeMiB" -f ($layout.Bytes / 1MB), $SizeMiB) }
    $useShim = Resolve-UseShim
    $pick = $null
    if ($DiskNumber -lt 0) {
        $cands = Get-ShrinkCandidates
        if ($Action -eq 'plan') {
            Say 'Volumes considered (best first):'
            foreach ($c in $cands) { Say ("  {0}: disk {1} {2} [{3}] {4} GB free{5} - {6}" -f $c.Letter, $c.DiskNumber, $c.Disk, $c.Media, $c.FreeGB, $(if ($c.IsSystem) { ' (Windows)' } else { '' }), $(if ($c.Usable) { 'usable' } else { $c.Why })) }
        }
        $pick = $cands | Where-Object { $_.Usable } | Select-Object -First 1
        if (-not $pick) { Fail 'no usable NTFS volume to shrink (see the reasons above; -ShrinkDrive, -AllowHdd or -DiskNumber)' }
    } else {
        $d = Get-Disk -Number $DiskNumber
        if ($d.PartitionStyle -ne 'GPT') { Fail "disk $DiskNumber is not GPT" }
        if ([string]$d.BusType -eq 'USB') { Fail "disk $DiskNumber is a USB disk" }
        if ((Get-DiskMedia $DiskNumber) -ne 'SSD' -and -not $AllowHdd) { Fail "disk $DiskNumber is not an SSD (-AllowHdd overrides)" }
        if ($d.LargestFreeExtent -lt [int64]$SizeMiB * 1MB) { Fail ("disk {0} has no {1} MiB of unallocated space (largest extent {2:N0} MiB)" -f $DiskNumber, $SizeMiB, ($d.LargestFreeExtent / 1MB)) }
    }
    Show-Plan $layout $useShim $pick
    if ($pick) {
        $room = Test-ShrinkRoom $pick
        if ($room.Ok) { Say ("Shrink room: " + $room.Text) }
        elseif ($Action -eq 'plan' -or $DryRun) { Warn $room.Text }
        else { Fail ($room.Text + ' Nothing was changed.') }
    }
    $sys = $env:SystemDrive.TrimEnd(':')
    if ($useShim -and (Get-BitLockerOn $sys) -and -not $AllowBitLocker -and $Action -ne 'plan') { Fail "BitLocker protects ${sys}: - pass -AllowBitLocker once you have the recovery key" }
    if ($Action -eq 'plan' -or $DryRun) {
        if ($useShim) {
            $tmp = Join-Path ([IO.Path]::GetTempPath()) ('nvuu-plan-' + [guid]::NewGuid().ToString('N'))
            [void](New-Item -ItemType Directory -Path $tmp)
            try { $set = Get-InstallSet $layout $true $tmp; Say "Unlocker image hash for MOK: $($set.ImageHash)" } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
        Say ''
        Say 'Plan only - nothing changed. Run "install" from an elevated PowerShell to apply it.'
        return
    }
    Need-Admin
    if ($useShim) {
        $ca = Test-ThirdPartyCaInDb
        if ($ca -eq $false) { Fail 'db lacks Microsoft Corporation UEFI CA 2011 - the firmware would refuse shim. Allow the Microsoft 3rd-party UEFI CA in the firmware setup first.' }
    }
    Confirm-Step 'This shrinks/partitions a disk and adds a firmware boot entry.'

    $staging = Join-Path ([IO.Path]::GetTempPath()) ('nvuu-install-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $staging)
    $rb = @{}
    $np = $null
    try {
        $set = Get-InstallSet $layout $useShim $staging
        $bytes = [int64]$SizeMiB * 1MB
        if ($pick) {
            $p = Get-Partition -DriveLetter $pick.Letter
            $sup = Get-PartitionSupportedSize -DriveLetter $pick.Letter
            $newSize = $p.Size - $bytes - $SlackBytes
            if ($newSize -lt $sup.SizeMin) { Fail ("$($pick.Letter): cannot shrink by $($SizeMiB + $SlackBytes / 1MB) MiB (Windows reports a minimum size of $([math]::Round($sup.SizeMin / 1GB, 1)) GB). " + (Get-ShrinkAdvice $pick.Letter (Get-ShrinkBlocker $pick.Letter (Get-Date).AddMinutes(-2)))) }
            $next = Get-Partition -DiskNumber $p.DiskNumber | Where-Object { $_.Offset -gt $p.Offset } | Sort-Object Offset | Select-Object -First 1
            Say "Shrinking $($pick.Letter): ..."
            Resize-Partition -DriveLetter $pick.Letter -Size $newSize
            $rb.ShrunkGuid = (Get-Partition -DriveLetter $pick.Letter).Guid
            $rb.ShrunkOriginalSize = $p.Size
            $p2 = Get-Partition -DriveLetter $pick.Letter
            $gap = [int64]([math]::Ceiling(($p2.Offset + $p2.Size) / 1MB) * 1MB)
            if ($next -and ($next.Offset - $gap) -lt $bytes) { Fail 'the freed space is smaller than the partition' }
            $np = New-Partition -DiskNumber $p.DiskNumber -Offset $gap -Size $bytes
        } else {
            $np = New-Partition -DiskNumber $DiskNumber -Size $bytes
        }
        if (-not $np) { Fail 'could not create the partition' }
        $rb.PartitionGuid = $np.Guid
        Set-Partition -DiskNumber $np.DiskNumber -PartitionNumber $np.PartitionNumber -NoDefaultDriveLetter $true
        Remove-AutoLetter $np
        Format-Volume -Partition $np -FileSystem FAT32 -NewFileSystemLabel $Label -Force -Confirm:$false | Out-Null
        Remove-AutoLetter $np
        Say "Created partition $($np.PartitionNumber) on disk $($np.DiskNumber) (FAT32 '$Label', no drive letter)"
        $vol = $null
        for ($i = 0; $i -lt 20 -and -not ($vol -and $vol.Path); $i++) {
            $vol = Get-Volume -Partition (Get-Partition -DiskNumber $np.DiskNumber -PartitionNumber $np.PartitionNumber) -ErrorAction SilentlyContinue
            if (-not ($vol -and $vol.Path)) { Start-Sleep -Milliseconds 500 }
        }
        if (-not ($vol -and $vol.Path)) { Fail 'the new partition did not come up as a volume' }
        if ($vol.FileSystem -ne 'FAT32') { Fail "the new partition is $($vol.FileSystem), not FAT32" }
        Say 'Copying the layout ...'
        Copy-InstallSet $set $vol.Path
        $nt = Get-NtVolumeName $vol.Path
        if (-not $nt) { Fail 'could not resolve the partition NT device name for bcdedit' }
        $out = Invoke-Bcd @('/copy', '{bootmgr}', '/d', $EntryName)
        $m = [regex]::Match(($out | Out-String), '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}')
        if (-not $m.Success) { Fail 'bcdedit /copy {bootmgr} returned no identifier' }
        $guid = $m.Value.ToLowerInvariant()
        $rb.EntryGuid = $guid
        [void](Invoke-Bcd @('/set', $guid, 'device', ('partition=' + $nt)))
        [void](Invoke-Bcd @('/set', $guid, 'path', ('\' + $BootRel)))
        [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'displayorder', $guid, '/addlast'))
        if ($BootNext) { [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'bootsequence', $guid)) }
        Set-State @{
            EntryGuid = $guid; PartitionGuid = $np.Guid; DiskNumber = $np.DiskNumber; PartitionNumber = $np.PartitionNumber
            ShrunkGuid = $rb['ShrunkGuid']; ShrunkOriginalSize = $rb['ShrunkOriginalSize']; Shim = $(if ($useShim) { '1' } else { '0' })
            Layout = $layout.Root; Families = $layout.Families; InstalledAt = (Get-Date).ToString('s'); ImageHash = $set.ImageHash
        }
        Say "Boot entry $guid created ('$EntryName', last in the firmware boot order)"
        if ($useShim) { Request-MokEnroll $set.ImageHash }
    } catch {
        Warn "install failed: $($_.Exception.Message) - rolling back"
        Invoke-Rollback $rb
        throw
    } finally {
        if ($np) { try { Remove-AutoLetter $np } catch { } }
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    Say ''
    Say 'Installed. Next:'
    if ($BootNext) { Say '  Restart: the next boot starts the unlocker once.' } else { Say "  '.\install-ssd-partition.ps1 once' then restart, or pick '$EntryName' in the firmware boot menu." }
    Say '  The unlocker waits 30 s for Space/Enter (any other key or the timeout continues to Windows without touching the GPU).'
    Say "  After Windows starts, '.\install-ssd-partition.ps1 status' shows the loader.log result."
}
function Invoke-Rollback([hashtable]$Rb) {
    # Index syntax on purpose: under StrictMode a missing key read as $Rb.Key throws.
    try {
        if ($Rb['EntryGuid']) { Remove-Entry $Rb['EntryGuid'] }
        if ($Rb['PartitionGuid']) {
            $p = Get-Partition | Where-Object { $_.Guid -eq $Rb['PartitionGuid'] } | Select-Object -First 1
            if ($p) { Remove-Partition -DiskNumber $p.DiskNumber -PartitionNumber $p.PartitionNumber -Confirm:$false }
        }
        if ($Rb['ShrunkGuid']) { Restore-ShrunkVolume $Rb['ShrunkGuid'] }
        if (Test-Path -LiteralPath $RegPath) { Remove-Item -LiteralPath $RegPath -Recurse -Force }
        Say 'rollback finished'
    } catch { Warn "rollback incomplete: $($_.Exception.Message). Check Disk Management and 'bcdedit /enum firmware'." }
}
function Restore-ShrunkVolume([string]$Guid) {
    $sp = Get-Partition | Where-Object { $_.Guid -eq $Guid } | Select-Object -First 1
    if (-not $sp) { Warn "the shrunk volume $Guid was not found - extend it by hand in Disk Management"; return }
    $max = (Get-PartitionSupportedSize -DiskNumber $sp.DiskNumber -PartitionNumber $sp.PartitionNumber).SizeMax
    if ($max -gt $sp.Size) { Resize-Partition -DiskNumber $sp.DiskNumber -PartitionNumber $sp.PartitionNumber -Size $max; Say "extended partition $($sp.PartitionNumber) on disk $($sp.DiskNumber) back to $([math]::Round($max / 1GB, 2)) GB" }
}
function Remove-Entry([string]$Guid) {
    if ((Get-DisplayOrder) -contains $Guid) { & bcdedit.exe /set '{fwbootmgr}' displayorder $Guid /remove | Out-Null }
    & bcdedit.exe /delete $Guid | Out-Null
    if (Test-EntryExists $Guid) { Fail "could not delete the boot entry $Guid" }
    Say "boot entry $Guid removed"
}

# ---------------------------------------------------------------- other actions
function Need-Installed {
    $s = Get-State
    if (-not (Get-StateValue $s 'EntryGuid')) { Fail "not installed (no state under $RegPath)" }
    return $s
}
function Invoke-Update {
    Need-Admin
    $s = Need-Installed
    $iv = Get-InstalledVolume $s
    if (-not $iv) { Fail 'the installed partition was not found' }
    $layout = Get-Layout $UsbRoot
    if ($layout.Bytes + 16MB -gt $iv.Partition.Size) { Fail 'the new layout does not fit the installed partition' }
    $useShim = if ($SecureBoot -eq 'auto') { (Get-StateValue $s 'Shim') -eq '1' -or (Get-SecureBootOn) } else { Resolve-UseShim }
    $staging = Join-Path ([IO.Path]::GetTempPath()) ('nvuu-update-' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $staging)
    try {
        $set = Get-InstallSet $layout $useShim $staging
        if ($DryRun) { Say "dry run: would copy $(@($set.Files).Count) files to $($iv.Path) (shim chain: $useShim)"; return }
        Say "Copying the layout to $($iv.Path) ..."
        Copy-InstallSet $set $iv.Path -Prune
        Set-State @{ Shim = $(if ($useShim) { '1' } else { '0' }); Layout = $layout.Root; Families = $layout.Families; UpdatedAt = (Get-Date).ToString('s'); ImageHash = $set.ImageHash }
        if ($useShim) { Request-MokEnroll $set.ImageHash }
        if ($BootNext) { [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'bootsequence', (Get-StateValue $s 'EntryGuid'))); Say 'BootNext set.' }
    } finally { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    Say 'Updated.'
}
function Invoke-SecureBootAction {
    Need-Admin
    $s = Need-Installed
    $iv = Get-InstalledVolume $s
    if (-not $iv) { Fail 'the installed partition was not found' }
    if ((Get-StateValue $s 'Shim') -ne '1') {
        if (-not $UsbRoot) { Fail "switching an existing install to the shim chain needs -UsbRoot (the unsigned loader is taken from its $BootRel)" }
        $script:SecureBoot = 'on'
        Invoke-Update
        return
    }
    $grub = Get-VolumeFile $iv.Path $GrubRel
    if (-not (Test-Path -LiteralPath $grub)) { Fail "$GrubRel is missing on the partition - run 'update -UsbRoot ...'" }
    $pe = Resolve-PeSbat
    $h = ((Invoke-PeSbat $pe @('hash', $grub, '--json')) | ConvertFrom-Json).image_sha256
    Request-MokEnroll $h
}
function Invoke-Order([string]$What) {
    Need-Admin
    $s = Need-Installed
    $g = ([string](Get-StateValue $s 'EntryGuid')).ToLowerInvariant()
    if (-not (Test-EntryExists $g)) { Fail "the boot entry $g no longer exists (firmware or Windows removed it); run 'uninstall' then 'install'" }
    if ($DryRun) { Say "dry run: would $What $g"; return }
    switch ($What) {
        'once' { [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'bootsequence', $g)); Say 'The next boot starts the unlocker once (BootNext).' }
        'enable' {
            if ((Get-DisplayOrder) -contains $g) { [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'displayorder', $g, '/remove')) }
            [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'displayorder', $g, '/addfirst'))
            Say 'The unlocker entry is now FIRST in the firmware boot order: every boot starts it.' }
        'disable' {
            if ((Get-DisplayOrder) -contains $g) { [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'displayorder', $g, '/remove')) }
            [void](Invoke-Bcd @('/set', '{fwbootmgr}', 'displayorder', $g, '/addlast'))
            Say 'The unlocker entry is now LAST in the firmware boot order (still in the boot menu).'
        }
    }
    $order = Get-DisplayOrder
    $pos = [array]::IndexOf($order, $g)
    Say ("Firmware boot order position: {0} of {1}" -f ($pos + 1), $order.Count)
}
function Invoke-Status {
    $s = Get-State
    if (-not (Get-StateValue $s 'EntryGuid')) { Say "not installed (no state under $RegPath)"; return }
    $g = ([string](Get-StateValue $s 'EntryGuid')).ToLowerInvariant()
    Say "Boot entry : $g ('$EntryName')"
    if (Test-Admin) {
        if (Test-EntryExists $g) {
            $order = Get-DisplayOrder
            $pos = [array]::IndexOf($order, $g)
            Say ("             firmware boot order position {0} of {1}{2}" -f ($pos + 1), $order.Count, $(if ($pos -eq 0) { ' (runs every boot)' } elseif ($pos -lt 0) { ' (not in the order - one-time menu/BootNext only)' } else { '' }))
            Say ("             next boot only (BootNext/'once'): {0}" -f $(if ((Get-BootSequence) -contains $g) { 'ARMED - the next restart starts the unlocker' } else { 'not armed' }))
        } else { Warn "the boot entry $g no longer exists" }
    } else { Say '             (run elevated to read the firmware boot order)' }
    Say ("Partition  : disk {0} partition {1}, shim chain {2}, installed {3}" -f (Get-StateValue $s 'DiskNumber'), (Get-StateValue $s 'PartitionNumber'), $(if ((Get-StateValue $s 'Shim') -eq '1') { 'yes' } else { 'no' }), (Get-StateValue $s 'InstalledAt'))
    $hash = Get-StateValue $s 'ImageHash'
    if ((Get-StateValue $s 'Shim') -eq '1' -and $hash) {
        $enrolled = $null
        if (Test-Admin) { try { $enrolled = Test-MokEnrolled $hash } catch { } }
        $pw = Get-StateValue $s 'MokPassword'
        Say ("MOK        : image hash {0} {1}" -f $hash, $(if ($enrolled -eq $true) { 'ENROLLED' } elseif ($enrolled -eq $false) { 'not enrolled yet' } else { '(run elevated to check)' }))
        if ($pw -and $enrolled -ne $true) { Say "             pending request password: $pw" }
    }
    $iv = Get-InstalledVolume $s
    if (-not $iv) { Warn 'the installed partition was not found (or is not readable without elevation)'; return }
    $log = Get-VolumeFile $iv.Path 'loader.log'
    if (Test-Path -LiteralPath $log) {
        $item = Get-Item -LiteralPath $log
        Say ("loader.log : {0:N0} bytes, written {1}" -f $item.Length, $item.LastWriteTime)
        $lines = Get-Content -LiteralPath $log -ErrorAction SilentlyContinue
        $hits = @($lines | Where-Object {
                $_ -match 'CONFIRM:|SELECTOR RESULT|POST-FLR: verified|HANDOFF-OUT:|\bFINAL:|VERDICT|STOP|NATIVE-GOP: (complete|shim|resident|target owns|mirror|verified)|GOP-REORDER|CHAIN-BOUNDARY'
            })
        foreach ($l in ($hits | Select-Object -Last 25)) { Say "  $l" }
    } else { Say 'loader.log : none yet (the unlocker has not run from this partition)' }
}
function Invoke-Uninstall {
    Need-Admin
    $s = Need-Installed
    $g = Get-StateValue $s 'EntryGuid'
    Say "Removing boot entry $g, the partition and the state; giving the space back."
    if ($DryRun) { Say 'dry run: nothing changed'; return }
    Confirm-Step 'This deletes the unlocker partition and its boot entry.'
    if (Test-EntryExists $g) { Remove-Entry $g } else { Say "boot entry $g already gone" }
    $pg = Get-StateValue $s 'PartitionGuid'
    if ($pg) {
        $p = Get-Partition | Where-Object { $_.Guid -eq $pg } | Select-Object -First 1
        if ($p) {
            $v = Get-Volume -Partition $p -ErrorAction SilentlyContinue
            if ($v -and $v.FileSystemLabel -ne $Label -and -not $Yes) { Fail "partition $pg is labelled '$($v.FileSystemLabel)', not '$Label' - refusing to delete it (pass -Label or -Yes)" }
            Remove-Partition -DiskNumber $p.DiskNumber -PartitionNumber $p.PartitionNumber -Confirm:$false
            Say "partition $($p.PartitionNumber) on disk $($p.DiskNumber) removed"
        } else { Say 'partition already gone' }
    }
    $sg = Get-StateValue $s 'ShrunkGuid'
    if ($sg) { Restore-ShrunkVolume $sg }
    if ((Get-StateValue $s 'Shim') -eq '1' -and (Get-StateValue $s 'MokPassword')) { Clear-MokRequest }
    Remove-Item -LiteralPath $RegPath -Recurse -Force
    Say 'Uninstalled. An enrolled MOK hash stays in the MOK list (harmless; remove it with mokutil --delete from Linux if wanted).'
}

switch ($Action) {
    'plan' { Invoke-Install }
    'install' { Invoke-Install }
    'update' { Invoke-Update }
    'status' { Invoke-Status }
    'once' { Invoke-Order 'once' }
    'enable' { Invoke-Order 'enable' }
    'disable' { Invoke-Order 'disable' }
    'secureboot' { Invoke-SecureBootAction }
    'uninstall' { Invoke-Uninstall }
}
