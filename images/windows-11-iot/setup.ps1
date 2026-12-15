# First-logon setup for the windows-11-iot ch image (scripts/images/build-windows-11-iot.sh).
# Follows cdalar/onctl TESTING-ch-windows.md §3b-§3e, then runs sysprep (powers the VM off).
$ErrorActionPreference = 'Continue'
$log = 'C:\onctl-setup.log'
function Log($m) {
  $line = "$(Get-Date -Format o) ONCTL $m"
  Add-Content $log $line
  try { $p = New-Object System.IO.Ports.SerialPort 'COM1', 115200; $p.Open(); $p.WriteLine($line); $p.Close() } catch {}
}

Log 'setup start'
$cfg = Split-Path -Parent $MyInvocation.MyCommand.Path
$virtio = (Get-PSDrive -PSProvider FileSystem | Where-Object { Test-Path "$($_.Root)NetKVM" } | Select-Object -First 1).Root
Log "config=$cfg virtio=$virtio"
Log "edition: $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID) build $([Environment]::OSVersion.Version)"
Log "tpm present: $((Get-CimInstance -Namespace root/cimv2/Security/MicrosoftTpm -ClassName Win32_Tpm -ErrorAction SilentlyContinue) -ne $null)"

# §3b: virtio drivers, w11 folder only. The dummy virtio-blk and virtio-net
# devices QEMU attaches make PnP bind them live (§3d's live-PnP route).
foreach ($d in 'viostor', 'vioscsi', 'NetKVM') {
  $out = pnputil /add-driver "$virtio$d\w11\amd64\*.inf" /install 2>&1 | Out-String
  Log "pnputil $d : $($out -replace '\s+', ' ')"
}
Start-Sleep 10
Get-PnpDevice | Where-Object { $_.InstanceId -match 'VEN_1AF4' } | ForEach-Object { Log "pnp $($_.InstanceId) $($_.Status) $($_.Service)" }

# §3d belt and braces: boot-start viostor + CriticalDeviceDatabase entries.
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\viostor' -Name Start -Value 0
foreach ($id in 'pci#ven_1af4&dev_1042', 'pci#ven_1af4&dev_1042&subsys_10421af4&rev_01', 'pci#ven_1af4&dev_1001') {
  $k = "HKLM:\SYSTEM\CurrentControlSet\Control\CriticalDeviceDatabase\$id"
  New-Item -Path $k -Force | Out-Null
  Set-ItemProperty $k -Name ClassGUID -Value '{4D36E97B-E325-11CE-BFC1-08002BE10318}'
  Set-ItemProperty $k -Name Service -Value 'viostor'
}
Log "viostor Start=$((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\viostor').Start)"

# OpenSSH server, a Feature on Demand fetched from Windows Update (the
# build VM has internet through QEMU's user network).
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) { Log 'SYSPREP-FAILED: OpenSSH Server did not install'; exit 1 }
Set-Service sshd -StartupType Automatic
Start-Service sshd
# §3e.2: the rule must cover the Public profile too.
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH SSH Server (sshd)' -Protocol TCP -LocalPort 22 -Direction Inbound -Action Allow -Profile Any | Out-Null
}
Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Any
Log "sshd: $((Get-Service sshd).Status), rule profile: $((Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP').Profile)"

# §3c: cloudbase-init, config drive metadata.
Start-Process msiexec -Wait -ArgumentList "/i `"$cfg\CloudbaseInitSetup_Stable_x64.msi`" /qn /norestart RUNSERVICEASLOCALSYSTEM=1 LOGGINGSERIALPORTNAME=COM1"
$cb = 'C:\Program Files\Cloudbase Solutions\Cloudbase-Init'
$conf = "$cb\conf"
Add-Content "$conf\cloudbase-init.conf" 'metadata_services=cloudbaseinit.metadata.services.configdrive.ConfigDriveService'
Add-Content "$conf\cloudbase-init-unattend.conf" 'metadata_services=cloudbaseinit.metadata.services.configdrive.ConfigDriveService'
# The installer leaves the service on its own .\cloudbase-init account in
# spite of RUNSERVICEASLOCALSYSTEM=1, and on a generalized Windows 11 that
# account can't log on (error 1069), so no box ever got its SSH key.
sc.exe config cloudbase-init obj= LocalSystem | Out-Null
# Left on Automatic, the service runs during the box's first-boot setup and
# races it: Windows' own setup then renames the box to DESKTOP-... and isn't
# done with the Administrator account yet. SetupComplete.cmd runs once,
# after setup has finished, so the service starts there instead.
Set-Service cloudbase-init -StartupType Manual
New-Item -ItemType Directory -Force C:\Windows\Setup\Scripts | Out-Null
"sc.exe config cloudbase-init start= auto`r`nnet start cloudbase-init`r`n" | Set-Content -Encoding ascii -NoNewline C:\Windows\Setup\Scripts\SetupComplete.cmd
$svc = Get-CimInstance Win32_Service -Filter "Name='cloudbase-init'"
Log "cloudbase-init installed: $(Test-Path "$conf\Unattend.xml"), runs as $($svc.StartName), start $($svc.StartMode), SetupComplete: $(Test-Path C:\Windows\Setup\Scripts\SetupComplete.cmd)"

# Remote Desktop: Cloud Hypervisor has no display, so this is a box's only
# screen. Every profile, as with sshd: a box's network is Public.
Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' | Set-NetFirewallRule -Enabled True -Profile Any
Log "rdp: $((Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' | Where-Object Enabled -eq True).Count) firewall rules on"

# §3e.1: copy the freshly written per-user key to administrators_authorized_keys.
New-Item -ItemType Directory -Force "$cb\LocalScripts" | Out-Null
@'
$src = Get-ChildItem "C:\Users\*\.ssh\authorized_keys" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($src) {
    $dest = "C:\ProgramData\ssh\administrators_authorized_keys"
    Copy-Item $src.FullName $dest -Force
    icacls $dest /inheritance:r /grant Administrators:F /grant SYSTEM:F | Out-Null
}
'@ | Set-Content "$cb\LocalScripts\admin-authorized-keys.ps1"

# Boxes log in as the built-in Administrator, as on windows-server-2025, so
# cloudbase-init puts the box's SSH key there instead of on a new "Admin".
foreach ($f in 'cloudbase-init.conf', 'cloudbase-init-unattend.conf') {
  (Get-Content "$conf\$f") -replace '^username=.*$', 'username=Administrator' | Set-Content "$conf\$f"
}
# The hostname is set by the main service (started after setup, see
# SetupComplete.cmd below), not in the specialize stage: there Windows hands
# out its own DESKTOP-... name after cloudbase-init's, allow_reboot=false
# keeps the rename from sticking, and the main service then skips the plugin
# as done. The main service reboots once to apply the name.
(Get-Content "$conf\cloudbase-init-unattend.conf") -replace 'cloudbaseinit\.plugins\.common\.sethostname\.SetHostNamePlugin,', '' |
  Set-Content "$conf\cloudbase-init-unattend.conf"

# The answer file sysprep hands to the box's first boot. cloudbase-init's
# own one is written for Windows Server; Windows 11 needs three more things
# or a box sits at an OOBE page nobody can see (Cloud Hypervisor has no
# display) and cloudbase-init can't load a user profile, so no SSH key:
#   - every OOBE page hidden,
#   - an Administrator password (OOBE asks for an account otherwise),
#   - the Administrator account turned back on: generalize disables it on
#     client Windows (Server keeps it), and a disabled account makes sshd
#     drop the connection before it even checks the key.
# It already sets PnpSysprep/PersistAllDeviceInstalls (keeps the virtio
# device installs across generalize); adding that again makes sysprep
# reject the file (0x8022001b, component specified twice).
$pw = (Get-Content "$cfg\admin-password" -Raw).Trim()
[xml]$u = Get-Content "$conf\Unattend.xml"
$ns = New-Object System.Xml.XmlNamespaceManager $u.NameTable
$ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
function Add-El($parent, $name, $text) {
  $e = $u.CreateElement($name, 'urn:schemas-microsoft-com:unattend')
  if ($null -ne $text) { $e.InnerText = $text }
  $parent.AppendChild($e) | Out-Null
  $e
}
$shell = $u.SelectSingleNode("//u:settings[@pass='oobeSystem']/u:component[@name='Microsoft-Windows-Shell-Setup']", $ns)
$oobe = $shell.SelectSingleNode('u:OOBE', $ns)
foreach ($k in 'HideLocalAccountScreen', 'HideOnlineAccountScreens', 'HideOEMRegistrationScreen', 'HideWirelessSetupInOOBE') {
  if (-not $oobe.SelectSingleNode("u:$k", $ns)) { Add-El $oobe $k 'true' | Out-Null }
}
$pwEl = Add-El (Add-El $shell 'UserAccounts') 'AdministratorPassword'
Add-El $pwEl 'Value' $pw | Out-Null
Add-El $pwEl 'PlainText' 'true' | Out-Null
$run = $u.SelectSingleNode("//u:settings[@pass='specialize']//u:RunSynchronous", $ns)
foreach ($o in $run.SelectNodes('u:RunSynchronousCommand/u:Order', $ns)) { $o.InnerText = [string]([int]$o.InnerText + 1) }
$cmd = $u.CreateElement('RunSynchronousCommand', 'urn:schemas-microsoft-com:unattend')
$cmd.SetAttribute('action', 'http://schemas.microsoft.com/WMIConfig/2002/State', 'add') | Out-Null
Add-El $cmd 'Order' '1' | Out-Null
Add-El $cmd 'Path' 'net user Administrator /active:yes' | Out-Null
$run.PrependChild($cmd) | Out-Null
# A path without spaces: sysprep can't parse a quoted /unattend: path
# handed over by Start-Process ("Malformed command line").
$u.Save('C:\Windows\Temp\cloudbase-unattend.xml')
Log "box unattend: $(@('HideLocalAccountScreen', 'active:yes', '<AdministratorPassword>' | Where-Object { Select-String -Path C:\Windows\Temp\cloudbase-unattend.xml -SimpleMatch $_ -Quiet }).Count) of 3 additions, unattend plugins: $((Select-String -Path "$conf\cloudbase-init-unattend.conf" -Pattern '^plugins=').Line)"

# §4: boot diagnostics and SAC on COM1, since Cloud Hypervisor has no VGA.
bcdedit /ems '{current}' on | Out-Null
bcdedit /emssettings EMSPORT:1 EMSBAUDRATE:115200 | Out-Null
bcdedit /set '{current}' bootstatuspolicy ignoreallfailures | Out-Null
powercfg /hibernate off
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0

# The build's autologon must not carry into every box made from the image.
$wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-ItemProperty $wl -Name AutoAdminLogon -Value '0'
Remove-ItemProperty $wl -Name DefaultPassword, AutoLogonCount -ErrorAction SilentlyContinue

Log 'SETUP-DONE, running sysprep'
# Sysprep shuts the VM down when it succeeds; when it fails it exits and
# the VM stays up, so report why (build-windows-11-iot.sh also checks
# ImageState offline). The sleep covers a successful sysprep exiting just
# before its own shutdown.
$sp = Start-Process "$env:WINDIR\System32\Sysprep\sysprep.exe" -Wait -PassThru -ArgumentList '/generalize /oobe /shutdown /quiet /unattend:C:\Windows\Temp\cloudbase-unattend.xml'
Start-Sleep 300
Log "SYSPREP-FAILED exit=$($sp.ExitCode)"
Get-Content 'C:\Windows\System32\Sysprep\Panther\setupact.log' -ErrorAction SilentlyContinue | Select-String -Pattern 'Error|Warning' | Select-Object -Last 10 | ForEach-Object { Log "setupact: $_" }
