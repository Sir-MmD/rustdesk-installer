<div align="center">

```text
 ___         _   ___         _     ___         _        _ _
| _ \_  _ __| |_|   \ ___ __| |__ |_ _|_ _  __| |_ __ _| | |___ _ _
|   / || (_-<  _| |) / -_|_-< / /  | || ' \(_-<  _/ _` | | / -_) '_|
|_|_\\_,_/__/\__|___/\___/__/_\_\ |___|_||_/__/\__\__,_|_|_\___|_|
```

**Install, update and remove a self-hosted [RustDesk Server](https://github.com/rustdesk/rustdesk-server) with one command, on any Linux distribution or Windows machine.**

![Linux](https://img.shields.io/badge/Linux-any%20distribution-1793d1)
![Windows](https://img.shields.io/badge/Windows-10%20%7C%2011%20%7C%20Server%202016%2B-0078d4)
![Shell](https://img.shields.io/badge/bash%204%2B%20%7C%20PowerShell%203%2B-4eaa25)
![Dependencies](https://img.shields.io/badge/dependencies-none-success)

</div>

---

`rustdesk-installer` downloads the latest RustDesk Server release (hbbs + hbbr), installs it as startup services, opens the firewall, and prints everything your RustDesk clients need to connect. It never uses a package manager and installs no extra tools: it works with what the system already has. Its output follows the style of Arch Linux's pacman.

```text
:: Synchronizing package databases...
 rustdesk-server                                     [-------------------] 100%

:: Server address (public IP or domain name clients will connect to) [203.0.113.10]:
:: Open ports 21115-21119/tcp and 21116/udp in ufw? [Y/n]

resolving dependencies...
looking for conflicting packages...

Packages (1) rustdesk-server-1.1.16-x86_64

Total Download Size:    5.74 MiB
Install Path:           /opt/rustdesk-server
Data Path:              /var/lib/rustdesk-server
Services:               rustdesk-hbbs, rustdesk-hbbr (systemd)
Server Address:         203.0.113.10
Firewall:               ufw (open 21115-21119/tcp, 21116/udp)

:: Proceed with installation? [Y/n]
:: Retrieving packages...
 rustdesk-server-1.1.16    5.7 MiB   6.5 MiB/s 00:01 [---------C  o  o  ]  57%
```

## Contents

- [Features](#features)
- [Quick start](#quick-start)
- [Requirements](#requirements)
- [What the installer asks](#what-the-installer-asks)
- [What gets installed](#what-gets-installed)
- [Automatic updates](#automatic-updates)
- [Connecting RustDesk clients](#connecting-rustdesk-clients)
- [Managing the server](#managing-the-server)
- [Uninstalling](#uninstalling)
- [Security](#security)
- [Troubleshooting](#troubleshooting)
- [How it works](#how-it-works)
- [Reporting issues](#reporting-issues)
- [Credits](#credits)

## Features

- **Runs straight from the web.** Pipe it into bash or PowerShell, or run it as a file.
- **Elevates itself.** Start it as a normal user: it asks for root through `sudo`, `doas` or `su` on Linux, and for administrator rights through UAC on Windows.
- **Always the latest release.** Every install, upgrade and automatic update fetches the newest RustDesk Server from GitHub, checked against its published SHA-256.
- **No dependencies.** No package manager, no `unzip`, no extra downloads. Linux needs only bash and the tools of a base system; Windows uses the C# compiler that ships with the .NET Framework.
- **Works with your init system.** systemd, OpenRC, runit, dinit and SysV init are supported natively; anything else gets a built-in supervisor.
- **Works with your firewall.** ufw, firewalld, CSF, iptables, nftables and Windows Defender Firewall.
- **Automatic updates with rollback.** Optionally checks for a new release every 30 minutes and goes back to the previous version if the new one does not start.
- **Ready-to-use client settings.** Prints the ID server, relay server and public key, plus an import string for the RustDesk client.
- **Safe to re-run.** On an installed machine it offers to upgrade, reinstall, show the server info or uninstall, and keeps your keys.
- **Clean uninstall.** `--uninstall` removes services, files, firewall rules and the service user, and asks before deleting the keys.

## Quick start

### Linux

```sh
curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash
```

Without curl:

```sh
wget -qO- https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash
```

To read the script before running it:

```sh
curl -fsSLO https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh
less rustdesk-installer.sh
bash rustdesk-installer.sh
```

### Windows

Open PowerShell (no need to run it as administrator) and run:

```powershell
irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1 | iex
```

From a downloaded file:

```powershell
powershell -ExecutionPolicy Bypass -File .\rustdesk-installer.ps1
```

A UAC prompt opens a second, elevated window that does the work and waits for Enter at the end. The server info is then printed again in the window you started from.

### Options

`--uninstall` is the only option; everything else is asked interactively.

| Platform | Command |
|---|---|
| Linux, from the web | `curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh \| bash -s -- --uninstall` |
| Linux, from a file | `bash rustdesk-installer.sh --uninstall` |
| Windows, from the web | `& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1))) --uninstall` |
| Windows, from a file | `powershell -ExecutionPolicy Bypass -File .\rustdesk-installer.ps1 --uninstall` |

## Requirements

### Linux

| | |
|---|---|
| CPU | x86_64, i686, aarch64 (arm64) or armv7 |
| Shell | bash 4 or later |
| Download tool | any one of curl, wget, busybox wget, python3, or perl with HTTP::Tiny and IO::Socket::SSL |
| Base tools | gzip, awk, sed, grep, od, head, tail, find (present on every distribution) |
| Init system | systemd, OpenRC, runit, dinit, SysV init, or anything that runs `/etc/rc.local` or cron `@reboot` |
| Privileges | root, or a user with sudo, doas or su |

Bare metal, virtual machines, VPSes and containers with an init system all work. On restricted VPSes that do not let systemd apply resource limits or sandboxing (common with OpenVZ and LXC), the installer notices and falls back to plain service units.

### Windows

| | |
|---|---|
| Windows | 10, 11, Server 2016 or later (the requirement of RustDesk Server itself) |
| CPU | x64, or ARM64 Windows 11 through x64 emulation |
| PowerShell | 3.0 or later (Windows PowerShell 5.1 and PowerShell 7 both work) |
| .NET Framework | 4.x (built into every supported Windows) |
| Privileges | an account that can approve the UAC prompt |

The installer runs on older Windows versions too, but it test-runs `hbbs.exe` first and stops with a clear message if RustDesk Server cannot run there.

### Network

| Port | Protocol | Used by |
|---|---|---|
| 21115 | TCP | hbbs, NAT type test |
| 21116 | TCP + UDP | hbbs, ID registration, heartbeat and hole punching |
| 21117 | TCP | hbbr, relay |
| 21118 | TCP | hbbs, web client |
| 21119 | TCP | hbbr, web client |

These ports must be reachable from your clients. The installer opens them in the local firewall; port forwarding on your router and cloud security groups are up to you.

## What the installer asks

| Question | Default |
|---|---|
| Server address: the public IP or domain name clients will use | your detected public IP, or the previous value on a reinstall |
| Open the ports in the firewall (only when an active firewall is found) | yes |
| Continue anyway (only when another program already uses the ports) | no |
| Proceed with the installation | yes |
| Keep RustDesk Server updated automatically (asked at the end) | yes, or the previous choice on a reinstall |

When no terminal is available, for example in automation, the defaults are used.

On a machine where RustDesk Server is already installed, a menu comes first:

```text
:: rustdesk-server 1.1.15 is installed, 1.1.16 is available
:: There are 4 actions available:
   1) upgrade to 1.1.16  2) show info  3) uninstall  4) quit

Enter a number (default=1):
```

## What gets installed

### Linux

| Item | Location |
|---|---|
| Programs | `/opt/rustdesk-server/bin/` (hbbs, hbbr, rustdesk-utils) |
| Keys and database | `/var/lib/rustdesk-server/` |
| Installer state | `/opt/rustdesk-server/installer.state` |
| Installer log | `/var/log/rustdesk-installer.log` |
| Service user | `rustdesk` (system account, no login) |

Services, by init system:

| Init system | Services | Program logs |
|---|---|---|
| systemd | `rustdesk-hbbs.service`, `rustdesk-hbbr.service` | `journalctl -u rustdesk-hbbs -u rustdesk-hbbr` |
| OpenRC | `/etc/init.d/rustdesk-hbbs`, `/etc/init.d/rustdesk-hbbr` | `/var/log/rustdesk-server/*.log` |
| runit | `rustdesk-hbbs`, `rustdesk-hbbr` service directories | `/var/log/rustdesk-server/*/current` |
| dinit | `/etc/dinit.d/rustdesk-hbbs`, `/etc/dinit.d/rustdesk-hbbr` | `/var/log/rustdesk-server/*.log` |
| SysV init | `/etc/init.d/rustdesk-server` (built-in supervisor) | `/var/log/rustdesk-server/*.log` |
| Other | built-in supervisor started from `/etc/rc.local` or cron `@reboot` | `/var/log/rustdesk-server/*.log` |

### Windows

| Item | Location |
|---|---|
| Programs | `C:\Program Files\RustDesk Server\` (hbbs.exe, hbbr.exe, rustdesk-utils.exe, rustdesk-service.exe) |
| Keys and database | `C:\ProgramData\RustDesk Server\` |
| Program logs | `C:\ProgramData\RustDesk Server\logs\` |
| Installer log | `C:\ProgramData\rustdesk-installer.log` |
| Services | `rustdesk-hbbs`, `rustdesk-hbbr` (automatic start, LocalSystem) |
| Firewall rules | `RustDesk Server (TCP)`, `RustDesk Server (UDP)` |

## Automatic updates

At the end of every install the installer asks whether to keep RustDesk Server updated automatically. When enabled:

1. Every 30 minutes it asks GitHub for the latest RustDesk Server release.
2. If it is newer than the installed version, it downloads it, verifies its SHA-256 and test-runs it.
3. It keeps a copy of the current programs, installs the new ones and restarts the services.
4. If the new version does not stay running, it puts the previous programs back and restarts them.

Every update and rollback is written to the installer log.

| Platform | How the check runs |
|---|---|
| Linux, systemd | `rustdesk-updater.timer` (5 minutes after boot, then every 30 minutes) |
| Linux, OpenRC, runit, dinit | a small `rustdesk-updater` service |
| Linux, built-in supervisor | the supervisor itself |
| Windows | scheduled task `RustDesk Server Auto Update`, running as SYSTEM |

To turn automatic updates on or off, run the installer again, choose **reinstall** and answer the last question. To check for an update right away:

```sh
sudo /opt/rustdesk-server/libexec/update                      # Linux
```

```powershell
Start-ScheduledTask -TaskName 'RustDesk Server Auto Update'   # Windows, as administrator
```

## Connecting RustDesk clients

When it finishes, the installer prints the server info:

```text
==> RustDesk Server 1.1.16 is up and running

Name            : rustdesk-server
Version         : 1.1.16
Services        : rustdesk-hbbs active (enabled at boot, systemd)
                  rustdesk-hbbr active (enabled at boot, systemd)
Ports           : 21115-21119/tcp  21116/udp
Firewall        : ufw (ports opened)
Auto Update     : enabled, checks every 30 minutes

:: Client settings (RustDesk > Settings > Network > ID/Relay server)
ID Server       : 203.0.113.10
Relay Server    : 203.0.113.10
API Server      : (leave empty)
Key             : kgiE1JYTgyKdw5lgM75RNiUBya2VktQa9aLiFN8xU0Y=

:: Import string (copy it, then use "Import server config" in the same settings page)
=0nI9kFMVhHOOZUaMFWOhFFdrZlMhlnQVlmTSVzNNdGb1cHZLl3ZUllSxUUantmI6ISeltmIsIiI6...
```

In every RustDesk client, open **Settings > Network > ID/Relay server** and either:

- enter the **ID Server**, **Relay Server** and **Key** shown above, or
- copy the **import string** and click **Import server config**.

The server only accepts clients that use this key. Run the installer again and choose **show info** to print these values at any time.

## Managing the server

<details>
<summary><b>systemd</b></summary>

```sh
systemctl status rustdesk-hbbs rustdesk-hbbr
sudo systemctl restart rustdesk-hbbs rustdesk-hbbr
journalctl -u rustdesk-hbbs -u rustdesk-hbbr -f
systemctl list-timers rustdesk-updater.timer
```
</details>

<details>
<summary><b>OpenRC</b></summary>

```sh
rc-service rustdesk-hbbs status
sudo rc-service rustdesk-hbbs restart
sudo rc-service rustdesk-hbbr restart
tail -f /var/log/rustdesk-server/hbbs.log
```
</details>

<details>
<summary><b>runit</b></summary>

The service directory is `/var/service` on Void Linux and `/run/runit/service` on Artix.

```sh
sudo sv status /var/service/rustdesk-hbbs
sudo sv restart /var/service/rustdesk-hbbs /var/service/rustdesk-hbbr
tail -f /var/log/rustdesk-server/hbbs/current
```
</details>

<details>
<summary><b>dinit</b></summary>

```sh
dinitctl status rustdesk-hbbs
sudo dinitctl restart rustdesk-hbbs
tail -f /var/log/rustdesk-server/hbbs.log
```
</details>

<details>
<summary><b>Built-in supervisor (SysV init and others)</b></summary>

```sh
sudo /opt/rustdesk-server/libexec/rustdesk-server-ctl status
sudo /opt/rustdesk-server/libexec/rustdesk-server-ctl restart
tail -f /var/log/rustdesk-server/hbbs.log
```

On SysV init the same script is installed as `/etc/init.d/rustdesk-server`.
</details>

<details>
<summary><b>Windows</b></summary>

```powershell
Get-Service rustdesk-hbbs, rustdesk-hbbr
Restart-Service rustdesk-hbbs, rustdesk-hbbr        # as administrator
Get-Content 'C:\ProgramData\RustDesk Server\logs\hbbs.log' -Tail 50 -Wait
```
</details>

## Uninstalling

Run the installer with `--uninstall` (see [Options](#options)), or run it again and choose **uninstall**:

```text
checking dependencies...

Packages (1) rustdesk-server-1.1.16

Total Removed Size:     13.12 MiB

:: Do you want to remove these packages? [Y/n]
warning: /var/lib/rustdesk-server holds the server key; without it every client needs the new key
:: Also delete the keys and database in /var/lib/rustdesk-server? [y/N]
```

This removes the services, the automatic updates, the programs, the firewall rules and the `rustdesk` user. The keys and database are kept unless you choose to delete them; a later install then reuses the same key, so clients keep working without changes.

## Security

- **Key enforcement.** hbbs and hbbr both run with `-k _`, so only clients configured with your server's key can use it.
- **Least privilege on Linux.** The servers run as the unprivileged `rustdesk` user. Under systemd they are also sandboxed (`NoNewPrivileges`, `ProtectSystem`, `ProtectHome`, `PrivateTmp`) wherever the system allows it.
- **Protected keys.** On Linux the data directory is readable by the service user only. On Windows it is limited to SYSTEM and Administrators; the public key is kept in the install directory so the info can be shown without elevation.
- **Verified downloads.** Releases are checked against the SHA-256 that GitHub publishes. On Linux every unpacked file is also checked against its CRC32.
- **No partial runs.** Both scripts are wrapped so that nothing runs until the whole script has been downloaded.
- **One run at a time.** A lock file on Linux and a system-wide mutex on Windows keep two installers, or an installer and an update, from running at once.
- **Nothing third-party.** Besides RustDesk Server itself, nothing is downloaded or installed.

## Troubleshooting

<details>
<summary><b>"the RustDesk ports are already in use by other programs"</b></summary>

Another RustDesk Server, for example in Docker or from a distribution package, is already listening on the ports. Stop or remove it first, or answer yes to continue anyway.
</details>

<details>
<summary><b>"failed to synchronize all databases"</b></summary>

GitHub could not be reached. Check the server's internet access and DNS. When the GitHub API rate limit is hit, the installer automatically falls back to the release page.
</details>

<details>
<summary><b>"this system does not allow systemd resource limits or sandboxing"</b></summary>

Some VPSes and containers (often OpenVZ and LXC) do not let systemd raise the open files limit or set up sandboxing, and a service with those settings fails with `status=205/LIMITS` or `status=226/NAMESPACE`. The installer detects this, rewrites the units without them and starts the services again. Nothing needs to be done; the warning only tells you that the extra hardening is not active.
</details>

<details>
<summary><b>"hbbs.exe does not run on this version of Windows"</b></summary>

The current RustDesk Server needs Windows 10, Windows Server 2016 or newer. Older Windows versions cannot run it.
</details>

<details>
<summary><b>"failed to init transaction (unable to lock database)"</b></summary>

Another copy of the installer, or an automatic update, is running. Wait for it to finish. On Linux, if no installer is running, delete the file named in the message.
</details>

<details>
<summary><b>Clients cannot connect</b></summary>

- Check that the services are running (see [Managing the server](#managing-the-server)).
- Check that the ports are open in the cloud or router firewall, not only on the server.
- Check that the clients use the exact key printed by the installer.
- If clients connect from both your LAN and the internet, use a domain name that resolves correctly from both.
</details>

<details>
<summary><b>NixOS and other systems with a read-only <code>/etc/systemd/system</code></b></summary>

When systemd units cannot be written, the installer falls back to its built-in supervisor and starts it from `/etc/rc.local` or cron `@reboot`. On NixOS, declaring the services in `configuration.nix` is the better long-term choice.
</details>

All installer activity, including automatic updates, is logged to `/var/log/rustdesk-installer.log` on Linux and `C:\ProgramData\rustdesk-installer.log` on Windows.

## How it works

<details>
<summary><b>Linux</b></summary>

- The whole script is a set of bash functions called from its last line. To get root it rebuilds itself from the loaded functions into a temporary file and runs that through sudo, doas or su, so elevation works even when the script arrives through a pipe.
- Release information comes from the GitHub API. The release zip is unpacked without `unzip`: each entry gets a gzip header and trailer built from the zip's central directory, and `gzip` inflates and verifies it.
- A copy of the installer is kept in `/opt/rustdesk-server/lib`. The services, the firewall step and the updater all run that copy through small wrapper scripts in `/opt/rustdesk-server/libexec`.
- Rules added directly to iptables or nftables are applied again at every boot (by `rustdesk-firewall.service` on systemd, and whenever hbbs starts on other init systems), so they survive reboots.
</details>

<details>
<summary><b>Windows</b></summary>

- The whole script is one script block. To get administrator rights it writes its own text to a temporary file and relaunches it elevated, so it also works through `irm | iex`.
- hbbs and hbbr are plain console programs, so the installer compiles a small service wrapper (`rustdesk-service.exe`) with the `csc.exe` of the .NET Framework. The wrapper restarts the program if it exits and writes its output to the log directory.
- The release zip is unpacked with .NET's `DeflateStream`, with no dependency on newer .NET versions.
- Automatic updates run a copy of the installer (`rustdesk-updater.ps1`) from a scheduled task.
</details>

## Reporting issues

Found a bug or a system where the installer does not work? [Open an issue](https://github.com/Sir-MmD/rustdesk-installer/issues) with your distribution or Windows version and the output of the installer. The installer log (`/var/log/rustdesk-installer.log` or `C:\ProgramData\rustdesk-installer.log`) usually shows what went wrong.

## Credits

RustDesk and RustDesk Server are developed by the [RustDesk project](https://github.com/rustdesk) and licensed under the AGPL-3.0. This installer is an independent project and is not affiliated with RustDesk.
