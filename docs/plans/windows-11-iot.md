# Windows 11 IoT Enterprise LTSC on ch: what we learned

Status (2026-12-15): **paused, not merged; the recipe works.** A clean
build from this branch, then `onctl create` on Cloud Hypervisor: key-based
SSH as `Administrator`, hostname set to the box's name, RDP port open,
`onctl destroy` cleans up. What's left is the PR and the boxctl side; see
"Where it stands".

## What is on this branch

- `images/windows-11-iot/image.json`: an `external` `ch` rootfs, like
  `windows-server-2025`. The server needs no change: every ch image boots
  from `imagecatalog.HostPath` (`/opt/win-images/<name>.raw`) with
  `--ch-os windows`. boxctl-io/boxctl embeds this module's catalog, so it
  needs a dependency bump after the merge before boxctl lists the image.
- `images/windows-11-iot/autounattend.xml`: unattended Setup for the build
  VM (placeholder `__ADMIN_PASSWORD__`, filled in by the script).
- `images/windows-11-iot/setup.ps1`: first-logon script in the build VM:
  virtio drivers, OpenSSH, cloudbase-init, RDP, then sysprep.
- `scripts/images/build-windows-11-iot.sh`: run as root on a ch host; about
  20-30 minutes; ends with `/opt/win-images/windows-11-iot.raw`.
- `docs/reference.md` and a `planMatrix` test case: CI never builds or
  publishes it.

## Why a recipe and not a published image

Windows can't be redistributed, and the repository and images.boxctl.io are
public. Each ch host builds its own image from Microsoft's own ISO.

## Licensing and edition

- Edition: Windows 11 IoT Enterprise LTSC 2024. It is the only Windows 11
  edition Cloud Hypervisor lists as tested upstream, and the only one where
  Microsoft makes TPM 2.0 and Secure Boot optional. Cloud Hypervisor can't
  give Windows 11 a working TPM, so other editions need Setup's unsupported
  LabConfig bypass. Confirmed: Setup ran with no TPM and no bypass
  (`tpm present: False`, edition `IoTEnterpriseSEval`, build 26100).
- The evaluation ISO is a direct download with no registration
  (`go.microsoft.com/fwlink/?linkid=2270353`, about 5 GB, x64). It lasts
  90 days; after that Windows shuts itself down every hour. An evaluation
  can't be turned into a licensed install with a key.
- A licence is sold per device by Microsoft's IoT distributors (Avnet,
  Arrow, Advantech, Mouser), priced by CPU tier. aimax (Ryzen AI Max+ 395)
  is High-End: Mouser lists about EUR 209, Dell about USD 190. The terms
  are for fixed-purpose devices; ask a distributor how they apply to VMs
  before buying. For many VMs, Windows 11 Enterprise plus the TPM bypass may
  fit better.

## Pitfalls, in the order we hit them

Windows Server 2025 (TESTING-ch-windows.md in cdalar/onctl) needed none of
items 3-6; they are what is different about client Windows.

1. **cloudbase-init's Unattend.xml already sets
   `PnpSysprep/PersistAllDeviceInstalls`.** Adding it again makes sysprep
   reject the file (`0x8022001b`, "component specified more than once") and
   leave an error window up; the VM never powers off.
2. **Sysprep can't parse a quoted `/unattend:` path from `Start-Process`**
   ("Malformed command line", "no dash or slash present"). The path under
   `C:\Program Files` has spaces, so the script saves the answer file to
   `C:\Windows\Temp\cloudbase-unattend.xml` and passes it unquoted.
3. **Windows 11 stops at an OOBE page nobody can see.** cloudbase-init's
   answer file is written for Server; on Windows 11 the box sits in OOBE
   (a `defaultuser0` profile is the sign) and cloudbase-init fails with
   "Cannot load user profile: the device is not ready". Fix: hide every OOBE
   page and set an `AdministratorPassword` in the oobeSystem pass.
4. **Generalize disables the built-in Administrator on client Windows**
   (Server keeps it). A disabled account makes Windows OpenSSH drop the
   connection right after `SSH2_MSG_SERVICE_ACCEPT`: the client sees
   "Connection reset", not "Permission denied". Fix: `net user
   Administrator /active:yes` as the first specialize command.
5. **The cloudbase-init service runs as `.\cloudbase-init` in spite of
   `RUNSERVICEASLOCALSYSTEM=1`**, and that account can't log on after
   generalize (`net start`: system error 1069), so no box got its SSH key.
   Fix: `sc config cloudbase-init obj= LocalSystem`. Verified: after this,
   `onctl ssh` logged in with the box's key.
6. **The service races Windows' own first-boot setup.** Left on Automatic it
   starts during specialize: it set the hostname and rebooted, then Windows
   finished setup and gave the box a random `DESKTOP-...` name. With the
   plugin marked done, nothing set it again. Same race behind an earlier
   "user name or password is incorrect". Fix (in the final run): the
   service is Manual in the image and `C:\Windows\Setup\Scripts\
   SetupComplete.cmd` (runs once, after setup) sets it to Automatic and
   starts it; `SetHostNamePlugin` is removed from the specialize-stage
   `cloudbase-init-unattend.conf`, so the main service, which may reboot,
   sets the name. Verified in the final run: `hostname` was `win11-final`
   from the first SSH answer, about 7 minutes after `create`.

Smaller ones:

- The ISO prompts "press any key to boot from CD": the script sends space
  over the QEMU monitor for 20 s. Later boots find the disk first
  (`bootindex`).
- Install on SATA/AHCI, so Setup needs no storage driver. A dummy
  `virtio-blk-pci,disable-legacy=on` disk and `virtio-net-pci,disable-legacy=on`
  NIC (modern IDs 1af4:1042/1041, the ones Cloud Hypervisor uses) make
  `pnputil /install` bind viostor and NetKVM live, which makes viostor
  boot-start. The image then boots from virtio-blk on Cloud Hypervisor with
  no offline registry work.
- OpenSSH Server comes from the Feature on Demand (needs the build VM's
  internet); the firewall rule must cover every profile, because a box's
  network is Public.
- Cloud Hypervisor exposes no COM1 Windows can find: cloudbase-init logs
  "could not open port 'COM1'" and nothing reaches `ch.log` after the
  firmware. EMS/SAC is set in the image but untested; don't count on the
  serial console.
- Remote Desktop works without a display device. The image enables it (all
  three firewall rules, every profile). From a Mac: set a password over SSH
  (`net user Administrator ...`), `ssh -N -L 13389:<box-ip>:3389 <ch-host>`,
  then Windows App to `localhost:13389`.
- The build check: a VM shutting down doesn't prove sysprep worked. The
  script reads `Windows/Setup/State/State.ini` from the disk (ntfs3,
  read-only) and requires `IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE`;
  `setup.ps1` writes `SYSPREP-FAILED` to COM1 so the script stops early.
- Reading a running VM's NTFS disk from the host shows stale data (the guest
  caches writes) and the volume is "dirty"; a reflink copy is fine for a
  glance, not for conclusions. Power off first: Cloud Hypervisor's
  `PUT /api/v1/vm.power-button` does a clean ACPI shutdown.

## onctl findings (cdalar/onctl, not fixed yet)

- `onctl create` gives up on the first "connection reset by peer" while
  Windows is still in first boot, although the box comes up minutes later.
  It should keep retrying until its timeout.
- onctl prefers `./.onctl` over `$HOME/.onctl`. Running a test config with
  `HOME=...` from a directory that has `.onctl` (e.g. `/home/cd` on aimax)
  silently uses that config instead; one test box landed in root's
  `/opt/ch-vms` that way.
- TESTING-ch-windows.md only covers Windows Server; items 3-6 above belong
  in it, and `pkg/cloud/ch.go` points at a `docs/windows-ch.md` that
  doesn't exist.

## Where it stands, and what is left

On aimax (all root-owned):

- `/opt/win-images/windows-11-iot-build/`: the build directory (ISOs,
  `admin-password`, `serial.log`, `build.out`).
- `/opt/win-images/boxctl-images-recipe/`: the copy of this branch's recipe
  the last run used.
- `/opt/win11-test/`: isolated onctl test setup (own `onctl.yaml` on bridge
  `chbr4`, 172.23.0.1/24, state in `ch-vms/`, SSH key in `home/.ssh`, onctl
  binary in `bin/`). Run it from `/opt/win11-test`:
  `HOME=/opt/win11-test/home /opt/win11-test/bin/onctl -p ch ls`.
- `/opt/win-images/win11-iot/`: the first attempt (eval ISO, virtio-win,
  cloudbase-init MSI, `windows-11-iot.pre-sysprep.raw`); can be deleted.
- The last end-to-end run (systemd unit `win11-e2e`, output in
  `/opt/win11-test/e2e.out`, script `/tmp/e2e.sh`): clean build from this
  branch, then `onctl create win11-final`; it passes only if key SSH works
  and `hostname` is `win11-final`; then `onctl ssh whoami`, RDP port check,
  `onctl destroy`. It passed, though it printed `RESULT ok=0`: Windows
  ends lines with `\r`, so the script's exact `grep -x win11-final` never
  matched; the hostname lines in `e2e.out` show the right name. (Its tap
  count line counts other ch VMs' taps too; ignore it.)

Next:

1. Open the PR for this branch; once merged, bump `boxctl-images` in
   boxctl-io/boxctl and check boxctl lists and boots `windows-11-iot` on a
   ch host that has the file.
2. The onctl fixes above, as their own PRs.
