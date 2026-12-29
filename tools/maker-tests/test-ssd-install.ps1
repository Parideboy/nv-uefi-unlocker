<#
Mock harness for tools/windows/install-ssd-partition.ps1: runs every action
against a fake disk/volume/BCD/firmware-variable model, so the elevated
paths are exercised without admin rights or a real disk.

  powershell -NoProfile -ExecutionPolicy Bypass -File tools\maker-tests\test-ssd-install.ps1 -UsbRoot <make-usbroot output>

Nothing outside a temp folder and HKCU:\Software\nvuu-ssd-test is written.
#>
param([Parameter(Mandatory = $true)][string]$UsbRoot)
$ErrorActionPreference = 'Stop'
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$src = Join-Path $repo 'tools\windows\install-ssd-partition.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) ('nvuu-ssd-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $work)
$testReg = 'HKCU:\Software\nvuu-ssd-test'

# A copy of the script with only two seams changed: the state key and the admin check.
$text = Get-Content -LiteralPath $src -Raw
$text = $text.Replace("`$RegPath = 'HKLM:\SOFTWARE\nv-uefi-unlocker\SsdInstall'", "`$RegPath = '$testReg'")
$text = [regex]::Replace($text, 'function Test-Admin \{[^\n]*\n[^\n]*\n\}', 'function Test-Admin { $true }')
$text = $text.Replace("`$ScriptDir = `$PSScriptRoot", "`$ScriptDir = '$(Join-Path $repo 'tools\windows')'")
if ($text -notmatch [regex]::Escape($testReg) -or $text -notmatch 'function Test-Admin \{ \$true \}') { throw 'seam replacement failed' }
$script = Join-Path $work 'install-ssd-partition.ps1'
[IO.File]::WriteAllText($script, $text)

# ------------------------------------------------------------ fake world
$global:VolDir = Join-Path $work 'vol'
$volDir = $global:VolDir
# The fake partition is reached exactly like the real one: through its \\?\Volume{guid}\ path
# (here: the temp folder's volume + its path below the volume root).
$tmpRoot = [IO.Path]::GetPathRoot($work)
$global:VolRoot = (Get-Volume -DriveLetter $tmpRoot.Substring(0, 1)).Path
$global:VolGuidPath = $global:VolRoot + $volDir.Substring($tmpRoot.Length) + '\'
if ($global:VolRoot -notmatch '^\\\\\?\\Volume\{') { throw "no volume GUID path for $tmpRoot" }
$global:W = @{
    Disks = @{ 5 = @{ Number = 5; FriendlyName = 'FAKE NVMe'; PartitionStyle = 'GPT'; BusType = 'NVMe'; Size = 200GB; LargestFreeExtent = 0 } }
    Parts = New-Object System.Collections.ArrayList
    Bcd = [ordered]@{}
    Order = New-Object System.Collections.ArrayList
    BootNext = $null
    FailCopy = $false
    SizeMin = 10GB
}
[void]$W.Parts.Add([pscustomobject]@{ DiskNumber = 5; PartitionNumber = 1; Offset = 1MB; Size = 100GB; DriveLetter = 'F'; Guid = '{11111111-1111-1111-1111-111111111111}'; FS = 'NTFS'; Label = 'DATA'; Path = '\\?\Volume{f}\' })
[void]$W.Order.Add('{9dea862c-5cdd-4e70-acc1-f32b344d4795}')

function global:Get-Disk { [CmdletBinding(SupportsShouldProcess = $true)] param([int]$Number) [pscustomobject]$W.Disks[$Number] }
function global:Get-PhysicalDisk { [CmdletBinding(SupportsShouldProcess = $true)] param() [pscustomobject]@{ DeviceId = '5'; MediaType = 'SSD' } }
function global:Get-Partition { [CmdletBinding(SupportsShouldProcess = $true)] 
    param([string]$DriveLetter, [int]$DiskNumber = -1, [int]$PartitionNumber = -1)
    $r = @($W.Parts)
    if ($DriveLetter) { $r = @($r | Where-Object { $_.DriveLetter -eq $DriveLetter }) }
    if ($DiskNumber -ge 0) { $r = @($r | Where-Object { $_.DiskNumber -eq $DiskNumber }) }
    if ($PartitionNumber -ge 0) { $r = @($r | Where-Object { $_.PartitionNumber -eq $PartitionNumber }) }
    $r
}
function global:Get-Volume { [CmdletBinding(SupportsShouldProcess = $true)] 
    param([string]$DriveLetter, $Partition)
    $mk = { param($p) [pscustomobject]@{ DriveLetter = $(if ($p.DriveLetter) { [char]$p.DriveLetter } else { $null }); FileSystem = $p.FS; FileSystemLabel = $p.Label; DriveType = 'Fixed'; Size = $p.Size; SizeRemaining = 50GB; Path = $p.Path } }
    if ($Partition) { $p = $W.Parts | Where-Object { $_.Guid -eq $Partition.Guid } | Select-Object -First 1; if ($p -and $p.FS) { & $mk $p }; return }
    foreach ($p in $W.Parts) { if ($p.FS) { & $mk $p } }
}
function global:Get-PartitionSupportedSize { [CmdletBinding(SupportsShouldProcess = $true)] param([string]$DriveLetter, [int]$DiskNumber, [int]$PartitionNumber) [pscustomobject]@{ SizeMin = $W.SizeMin; SizeMax = 100GB } }
function global:Resize-Partition { [CmdletBinding(SupportsShouldProcess = $true)] 
    param([string]$DriveLetter, [int]$DiskNumber = -1, [int]$PartitionNumber = -1, [int64]$Size)
    $p = if ($DriveLetter) { $W.Parts | Where-Object { $_.DriveLetter -eq $DriveLetter } } else { $W.Parts | Where-Object { $_.DiskNumber -eq $DiskNumber -and $_.PartitionNumber -eq $PartitionNumber } }
    $p.Size = $Size
}
function global:New-Partition { [CmdletBinding(SupportsShouldProcess = $true)] 
    param([int]$DiskNumber, [int64]$Offset = -1, [int64]$Size)
    $n = [int](($W.Parts | Measure-Object -Property PartitionNumber -Maximum).Maximum) + 1
    $p = [pscustomobject]@{ DiskNumber = $DiskNumber; PartitionNumber = $n; Offset = $Offset; Size = $Size; DriveLetter = 'Z'; Guid = ('{{22222222-2222-2222-2222-{0:D12}}}' -f $n); FS = $null; Label = ''; Path = $global:VolGuidPath }
    [void]$W.Parts.Add($p); $p
}
function global:Set-Partition { [CmdletBinding(SupportsShouldProcess = $true)] param([int]$DiskNumber, [int]$PartitionNumber, [bool]$NoDefaultDriveLetter) }
function global:Remove-PartitionAccessPath { [CmdletBinding(SupportsShouldProcess = $true)] param([int]$DiskNumber, [int]$PartitionNumber, [string]$AccessPath) ($W.Parts | Where-Object { $_.PartitionNumber -eq $PartitionNumber }).DriveLetter = $null }
function global:Format-Volume { [CmdletBinding(SupportsShouldProcess = $true)] param($Partition, [string]$FileSystem, [string]$NewFileSystemLabel, [switch]$Force) $p = $W.Parts | Where-Object { $_.Guid -eq $Partition.Guid }; $p.FS = $FileSystem; $p.Label = $NewFileSystemLabel; [void](New-Item -ItemType Directory -Path $global:VolDir -Force) }
function global:Remove-Partition { [CmdletBinding(SupportsShouldProcess = $true)] param([int]$DiskNumber, [int]$PartitionNumber) $p = $W.Parts | Where-Object { $_.PartitionNumber -eq $PartitionNumber }; $W.Parts.Remove($p); Remove-Item -LiteralPath $global:VolDir -Recurse -Force -ErrorAction SilentlyContinue }
function global:Get-BitLockerVolume { [CmdletBinding(SupportsShouldProcess = $true)] param([string]$MountPoint) [pscustomobject]@{ ProtectionStatus = 'Off' } }
function global:Confirm-SecureBootUEFI { $true }
function global:Get-WinEvent {
    [CmdletBinding()] param($FilterHashtable, [int]$MaxEvents)
    $mk = { param($v) [pscustomobject]@{ Value = $v } }
    [pscustomobject]@{ TimeCreated = (Get-Date); Properties = @((& $mk '(F:)'), (& $mk '\\?\Volume{f}'), (& $mk '\pagefile.sys::$DATA'), (& $mk '0x1'), (& $mk '0x2')) }
}
function global:Get-SecureBootUEFI { [CmdletBinding(SupportsShouldProcess = $true)] param([string]$Name) [pscustomobject]@{ Bytes = [Text.Encoding]::ASCII.GetBytes('....Microsoft Corporation UEFI CA 2011....') } }
function global:fsutil.exe { $global:LASTEXITCODE = 0 }
function global:bcdedit.exe {
    $a = @($args)
    $global:LASTEXITCODE = 0
    switch ($a[0]) {
        '/copy' { if ($W.FailCopy) { $global:LASTEXITCODE = 1; 'copy refused'; return }; $g = '{33333333-3333-3333-3333-333333333333}'; $W.Bcd[$g] = @{ description = $a[3] }; "The entry was successfully copied to $g." }
        '/set' {
            if ($a[1] -eq '{fwbootmgr}') {
                $g = $a[3]
                switch ($a[2]) {
                    'displayorder' { switch ($a[4]) { '/addlast' { [void]$W.Order.Add($g) } '/addfirst' { $W.Order.Insert(0, $g) } '/remove' { $W.Order.Remove($g) } } }
                    'bootsequence' { $W.BootNext = $g }
                }
            } else { $W.Bcd[$a[1]][$a[2]] = $a[3] }
        }
        '/delete' { $W.Bcd.Remove($a[1]) }
        '/enum' {
            if ($a[1] -eq '{fwbootmgr}') {
                'Firmware Boot Manager'; '-------------------'; 'identifier              {fwbootmgr}'
                for ($i = 0; $i -lt $W.Order.Count; $i++) { if ($i -eq 0) { 'displayorder            ' + $W.Order[$i] } else { '                        ' + $W.Order[$i] } }
                if ($W.BootNext) { 'bootsequence            ' + $W.BootNext }
                'timeout                 0'
            } else { foreach ($k in $W.Bcd.Keys) { "identifier              $k" } }
        }
    }
}
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Text;
public static class NvuuFw {
    public static Dictionary<string, byte[]> Vars = new Dictionary<string, byte[]>();
    public static byte[] Get(string name, string guid) { byte[] v; return Vars.TryGetValue(name, out v) ? v : null; }
    public static void Set(string name, string guid, byte[] value) { if (value.Length == 0) Vars.Remove(name); else Vars[name] = value; }
}
public static class NvuuDos {
    public static uint QueryDosDevice(string name, StringBuilder target, uint max) { target.Append("\\Device\\HarddiskVolume42"); return 1; }
}
'@

$fails = 0
function Check([bool]$Cond, [string]$What) { if ($Cond) { Write-Host "  ok   $What" } else { Write-Host "  FAIL $What" -ForegroundColor Red; $script:fails++ } }
function Run([scriptblock]$Call) {
    Write-Host ("--- " + $Call.ToString().Trim())
    try { & $Call | Out-Host; return $true } catch { Write-Host "  threw: $($_.Exception.Message)"; return $false }
}
function Sha([string]$p) { if (-not (Test-Path -LiteralPath $p)) { return '' }; $fs = [IO.File]::OpenRead($p); try { ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($fs)) -replace '-', '').ToLowerInvariant() } finally { $fs.Dispose() } }
$shimSha = 'e103c5d02657879f141b086ed703584d28bb9e2721b423333be085ee1b4d397b'

try {
    if (Test-Path $testReg) { Remove-Item $testReg -Recurse -Force }

    # 0. Put-File from a real volume root path (\\?\Volume{guid}\ + sub-folders), the shape that failed
    #    with "syntax is incorrect" when the parent was the bare volume path
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
    foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Get-VolumeFile', 'Put-File' }, $true)) { . ([scriptblock]::Create($fn.Extent.Text)) }
    $probeRel = $work.Substring($tmpRoot.Length) + '\probe\EFI\BOOT\x.efi'
    $probeSrc = Join-Path $UsbRoot 'nvuu-stick.json'
    Put-File $probeSrc $global:VolRoot $probeRel
    Check (Test-Path -LiteralPath (Join-Path $work 'probe\EFI\BOOT\x.efi')) 'Put-File creates sub-folders below a \\?\Volume{guid}\ root'
    [void](New-Item -ItemType Directory -Path $volDir -Force)
    Put-File $probeSrc $global:VolGuidPath.TrimEnd('\') 'root.bin'
    Check (Test-Path -LiteralPath (Join-Path $volDir 'root.bin')) 'Put-File copies a root-level file (volume path without trailing backslash)'
    Remove-Item -LiteralPath $volDir -Recurse -Force

    # 1. install with Secure Boot on -> shim chain
    Check (Run { & $script install -UsbRoot $UsbRoot -Yes }) 'install returns'
    $p1 = $W.Parts | Where-Object { $_.PartitionNumber -eq 1 }
    Check ($p1.Size -eq (100GB - 512MB - 4MB)) "F: shrunk by 516 MiB (now $($p1.Size))"
    $np = $W.Parts | Where-Object { $_.PartitionNumber -eq 2 }
    Check ($null -ne $np -and $np.Size -eq 512MB -and $np.FS -eq 'FAT32' -and $np.Label -eq 'NVUNLOCK') 'new 512 MiB FAT32 NVUNLOCK partition'
    Check ($np.Offset % 1MB -eq 0 -and $np.Offset -ge ($p1.Offset + $p1.Size)) 'new partition 1 MiB aligned after the shrunk volume'
    Check ($null -eq $np.DriveLetter) 'auto drive letter removed'
    Check ((Sha (Join-Path $volDir 'EFI\BOOT\BOOTX64.EFI')) -eq $shimSha) 'BOOTX64.EFI is shim 16.1'
    Check (Test-Path (Join-Path $volDir 'EFI\BOOT\grubx64.efi')) 'grubx64.efi present'
    Check (Test-Path (Join-Path $volDir 'EFI\BOOT\mmx64.efi')) 'mmx64.efi present'
    Check (Test-Path (Join-Path $volDir 'v67-ad102-four-plm.bin')) 'assets at the volume root'
    $g = '{33333333-3333-3333-3333-333333333333}'
    Check ($W.Bcd[$g].device -eq 'partition=\Device\HarddiskVolume42' -and $W.Bcd[$g].path -eq '\EFI\BOOT\BOOTX64.EFI') 'boot entry device/path'
    Check ($W.Order[$W.Order.Count - 1] -eq $g -and $W.Order[0] -ne $g) 'entry added LAST'
    Check ($null -eq $W.BootNext) 'no BootNext without -BootNext'
    Check ([NvuuFw]::Vars.ContainsKey('MokNew') -and [NvuuFw]::Vars['MokNew'].Length -eq 76 -and [NvuuFw]::Vars['MokAuth'].Length -eq 32) 'MokNew (76 B) + MokAuth (32 B) written'
    $st = Get-ItemProperty $testReg
    Check ($st.EntryGuid -eq $g -and $st.Shim -eq '1' -and $st.ImageHash -match '^[0-9a-f]{64}$' -and $st.MokPassword -match '^\d{6}$') 'state recorded'
    $pw = $st.MokPassword
    $list = [NvuuFw]::Vars['MokNew']
    $auth = [Security.Cryptography.SHA256]::Create().ComputeHash([byte[]]($list + [Text.Encoding]::Unicode.GetBytes($pw)))
    Check ([BitConverter]::ToString($auth) -eq [BitConverter]::ToString([NvuuFw]::Vars['MokAuth'])) 'MokAuth = SHA-256(MokNew || UTF-16LE password)'
    Check (([BitConverter]::ToString($list, 44, 32) -replace '-', '').ToLowerInvariant() -eq $st.ImageHash) 'MokNew carries the image hash'

    # 2. second install refused
    Check (-not (Run { & $script install -UsbRoot $UsbRoot -Yes })) 'second install refused'

    # 3. status reports the pending request; then pretend MokManager enrolled it (MokListRT = MokNew)
    Check (Run { & $script status }) 'status runs (pending)'
    [NvuuFw]::Vars['MokListRT'] = [NvuuFw]::Vars['MokNew']
    Check (Run { & $script status }) 'status runs (enrolled)'
    [IO.File]::WriteAllLines((Join-Path $volDir 'loader.log'), [string[]]@(
        '[  965ms] INFO : loader: CONFIRM: no armed marker - Space/Enter/30s confirm semantics',
        '[13159ms] INFO : loader::tx: SELECTOR RESULT: SS0=0x88888888 SS1=0x8',
        '[13732ms] INFO : loader::tx: POST-FLR: verified (selectors survive AON)',
        '[18437ms] INFO : loader::pci: HANDOFF-VGA-FINAL bridge Some((0, 0, 1, 1)) cmd=0x0007 bridgectl=0x0010',
        '[18687ms] INFO : loader::tx: FINAL: transaction complete, all DMA released, bridge BME restored',
        '[18728ms] INFO : loader::tx: HANDOFF-OUT: ss0=0x88888888 ss1=0x8 feat_plm=0xffffffff'))
    $W.BootNext = $g
    $out = & { & $script status *>&1 | Out-String }
    Check ($out -match 'SELECTOR RESULT: SS0=0x88888888' -and $out -match 'POST-FLR: verified' -and $out -match 'FINAL: transaction complete' -and $out -match 'HANDOFF-OUT') 'status shows the unlock result lines'
    Check ($out -notmatch 'HANDOFF-VGA-FINAL bridge') 'status hides bridge dump noise'
    Check ($out -match 'BootNext/.once.\): ARMED') 'status shows an armed BootNext'
    $W.BootNext = $null

    # 4. boot order actions
    Check (Run { & $script once }) 'once'; Check ($W.BootNext -eq $g) 'BootNext = entry'
    Check (Run { & $script enable }) 'enable'; Check ($W.Order[0] -eq $g -and @($W.Order | Where-Object { $_ -eq $g }).Count -eq 1) 'entry first, once'
    Check (Run { & $script disable }) 'disable'; Check ($W.Order[$W.Order.Count - 1] -eq $g -and $W.Order[0] -ne $g) 'entry last again'

    # 5. update: stale files go, hand-placed markers stay, enrolled hash is not re-requested
    [IO.File]::WriteAllText((Join-Path $volDir 'i_know_what_i_am_doing.txt'), '0')
    [IO.File]::WriteAllText((Join-Path $volDir 'fwimage_ga102.bin'), 'old')
    [IO.File]::WriteAllText((Join-Path $volDir 'tx-gop-no-mirror.txt'), '')
    [IO.File]::WriteAllText((Join-Path $volDir 'loader.log'), "FINAL status=0`n")
    [NvuuFw]::Vars.Remove('MokNew'); [NvuuFw]::Vars.Remove('MokAuth')
    Check (Run { & $script update -UsbRoot $UsbRoot }) 'update'
    Check (-not (Test-Path (Join-Path $volDir 'i_know_what_i_am_doing.txt'))) 'stale arm removed by update'
    Check (-not (Test-Path (Join-Path $volDir 'fwimage_ga102.bin'))) 'stale asset removed by update'
    Check (Test-Path (Join-Path $volDir 'tx-gop-no-mirror.txt')) 'hand-placed marker kept'
    Check (Test-Path (Join-Path $volDir 'loader.log')) 'loader.log kept'
    Check (-not [NvuuFw]::Vars.ContainsKey('MokNew')) 'enrolled hash not requested again'

    # 6. secureboot re-request after the MOK list is cleared
    [NvuuFw]::Vars.Remove('MokListRT')
    Check (Run { & $script secureboot }) 'secureboot'
    Check ([NvuuFw]::Vars.ContainsKey('MokNew')) 'MOK request re-issued'

    # 7. uninstall
    Check (Run { & $script uninstall -Yes }) 'uninstall'
    Check ($null -eq ($W.Parts | Where-Object { $_.PartitionNumber -eq 2 })) 'partition removed'
    Check ((($W.Parts | Where-Object { $_.PartitionNumber -eq 1 }).Size) -eq 100GB) 'F: extended back'
    Check (-not $W.Bcd.Contains($g) -and -not ($W.Order -contains $g)) 'boot entry deleted'
    Check (-not [NvuuFw]::Vars.ContainsKey('MokNew')) 'pending MOK request cleared'
    Check (-not (Test-Path $testReg)) 'state removed'

    # 8. rollback: bcdedit refuses the copy after the partition exists
    $W.FailCopy = $true
    Check (-not (Run { & $script install -UsbRoot $UsbRoot -Yes })) 'install fails when bcdedit /copy fails'
    Check ($null -eq ($W.Parts | Where-Object { $_.PartitionNumber -eq 2 })) 'rollback removed the partition'
    Check ((($W.Parts | Where-Object { $_.PartitionNumber -eq 1 }).Size) -eq 100GB) 'rollback extended F: back'
    Check (-not (Test-Path $testReg)) 'rollback left no state'
    $W.FailCopy = $false

    # 9. a volume pinned by its page file: refused before the prompt, nothing changed, the blocker named
    $W.SizeMin = 100GB
    # no -Yes: had it reached the YES prompt, the answer would not be YES and it would fail with 'cancelled'
    $out = & { try { & $script install -UsbRoot $UsbRoot *>&1 | Out-String } catch { $_.Exception.Message } }
    Check ($out -match 'pagefile\.sys' -and $out -match 'Nothing was changed') 'pinned volume refused with the page-file advice'
    Check ($out -notmatch 'cancelled') 'refused before the confirmation prompt'
    Check ((($W.Parts | Where-Object { $_.PartitionNumber -eq 1 }).Size) -eq 100GB -and @($W.Parts).Count -eq 1) 'nothing changed on the disk'
    Check (-not (Test-Path $testReg)) 'no state written'
    $out = & { try { & $script plan -UsbRoot $UsbRoot *>&1 | Out-String } catch { $_.Exception.Message } }
    Check ($out -match 'WARNING: F: can shrink by only' -and $out -match 'Plan only') 'plan warns about the pinned volume'
    $W.SizeMin = 10GB

    # 10. a read-only loader build is refused (it would never unlock), -AllowReadOnly overrides
    $roRoot = Join-Path $work 'usbroot-readonly'
    Copy-Item -LiteralPath $UsbRoot -Destination $roRoot -Recurse
    $roEfi = Join-Path $roRoot 'EFI\BOOT\BOOTX64.EFI'
    $bytes = [IO.File]::ReadAllBytes($roEfi); $txt = [Text.Encoding]::ASCII.GetString($bytes)
    $at = $txt.IndexOf('SELECTOR RESULT: SS0=')
    Check ($at -ge 0) 'test layout loader is a transaction build'
    if ($at -ge 0) { $bytes[$at] = [byte][char]'X'; [IO.File]::WriteAllBytes($roEfi, $bytes) }
    $out = & { try { & $script install -UsbRoot $roRoot -Yes *>&1 | Out-String } catch { $_.Exception.Message } }
    Check ($out -match 'READ-ONLY loader build' -and @($W.Parts).Count -eq 1 -and -not (Test-Path $testReg)) 'read-only loader refused, nothing changed'
    $out = & { try { & $script plan -UsbRoot $roRoot -AllowReadOnly *>&1 | Out-String } catch { $_.Exception.Message } }
    Check ($out -match 'Continuing because of -AllowReadOnly' -and $out -match 'loader READ-ONLY build') '-AllowReadOnly overrides with a warning'

    # 11. Secure Boot off -> direct chain
    function global:Confirm-SecureBootUEFI { $false }
    Check (Run { & $script install -UsbRoot $UsbRoot -Yes -BootNext }) 'install (Secure Boot off, -BootNext)'
    Check ((Sha (Join-Path $volDir 'EFI\BOOT\BOOTX64.EFI')) -eq (Sha (Join-Path $UsbRoot 'EFI\BOOT\BOOTX64.EFI'))) 'BOOTX64.EFI is the unlocker itself'
    Check (-not (Test-Path (Join-Path $volDir 'EFI\BOOT\grubx64.efi'))) 'no shim chain files'
    Check ($W.BootNext -eq $g) 'BootNext set by -BootNext'
    Check (Run { & $script uninstall -Yes }) 'uninstall again'
} finally {
    if (Test-Path $testReg) { Remove-Item $testReg -Recurse -Force }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fails) { Write-Host "$fails check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'all checks passed'
exit 0
