# RustDesk Installer

[![Release](https://img.shields.io/github/v/release/Sir-MmD/rustdesk-installer)](https://github.com/Sir-MmD/rustdesk-installer/releases/latest)

Installs a self-hosted [RustDesk Server](https://github.com/rustdesk/rustdesk-server) (hbbs and hbbr) on Linux or Windows with a single command. The installer fetches the latest release, sets it up as a system service, opens the firewall and prints the settings your RustDesk clients need. It does not use a package manager or install any other software.

```text
 ___         _   ___         _     ___         _        _ _
| _ \_  _ __| |_|   \ ___ __| |__ |_ _|_ _  __| |_ __ _| | |___ _ _
|   / || (_-<  _| |) / -_|_-< / /  | || ' \(_-<  _/ _` | | / -_) '_|
|_|_\\_,_/__/\__|___/\___/__/_\_\ |___|_||_/__/\__\__,_|_|_\___|_|  v1.0.0

:: Synchronizing package databases...
 rustdesk-server                                     [-------------------] 100%
:: Proceed with installation? [Y/n]
:: Retrieving packages...
 rustdesk-server-1.1.16    5.7 MiB   6.5 MiB/s 00:01 [---------C  o  o  ]  57%
```

## Installation

Run as a regular user. The script requests root (sudo, doas or su) or administrator rights (UAC) when it needs them.

**Linux**

```sh
curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash
```

**Windows** (PowerShell)

```powershell
irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1 | iex
```

The scripts can also be downloaded from the [releases page](https://github.com/Sir-MmD/rustdesk-installer/releases) and run locally with `bash rustdesk-installer.sh` or `powershell -ExecutionPolicy Bypass -File rustdesk-installer.ps1`.

The installer asks for the server's public address, whether to open the firewall ports and, at the end, whether to enable automatic updates. Running it again on a configured machine offers to upgrade, reinstall, show the server details or uninstall.

## Uninstallation

```sh
curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash -s -- --uninstall
```

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1))) --uninstall
```

Services, files and firewall rules are removed. The server keys are kept unless you choose to delete them, so a later installation keeps working with existing clients.

## Requirements

| | Linux | Windows |
|---|---|---|
| System | any distribution on x86_64, i686, aarch64 or armv7 | Windows 10, 11 or Server 2016 and later, x64 |
| Shell | bash 4 or later | PowerShell 3.0 or later |
| Other | curl, wget, python3 or perl for downloading | .NET Framework 4 (included with Windows) |

Supported service managers are systemd, OpenRC, runit, dinit and SysV init; other systems get a built-in supervisor. Supported firewalls are ufw, firewalld, CSF, iptables, nftables and Windows Firewall.

The server listens on TCP ports 21115 to 21119 and UDP port 21116. Make sure they are reachable from your clients, including through any cloud or router firewall.

## Client configuration

When the installation finishes, the installer prints the ID server, relay server and public key. Enter them in the RustDesk client under **Settings > Network > ID/Relay server**, or copy the printed import string and use **Import server config**. The server only accepts clients that use this key.

To display these details again, run the installer and choose **show info**.

## Automatic updates

When enabled, the installer checks GitHub for a new RustDesk Server release every 30 minutes. A new version is verified, installed and started; if it fails to start, the previous version is restored. Results are written to the installer log.

On Linux the check runs as a systemd timer or a small service, and on Windows as the scheduled task "RustDesk Server Auto Update".

## File locations

| | Linux | Windows |
|---|---|---|
| Programs | `/opt/rustdesk-server` | `C:\Program Files\RustDesk Server` |
| Keys and database | `/var/lib/rustdesk-server` | `C:\ProgramData\RustDesk Server` |
| Installer log | `/var/log/rustdesk-installer.log` | `C:\ProgramData\rustdesk-installer.log` |
| Services | `rustdesk-hbbs`, `rustdesk-hbbr` | `rustdesk-hbbs`, `rustdesk-hbbr` |

On Linux the services run as an unprivileged `rustdesk` user. On Windows the data directory is accessible only to SYSTEM and administrators.

## Troubleshooting

- **Ports already in use.** Another RustDesk Server, for example a Docker container or a distribution package, is running. Remove it before installing.
- **Warning about systemd resource limits or sandboxing.** Some VPS platforms, such as OpenVZ and LXC, restrict these systemd features. The installer detects this and runs the services without them.
- **hbbs.exe does not run on this version of Windows.** RustDesk Server requires Windows 10 or Windows Server 2016 and later.

For other problems, check the installer log and [open an issue](https://github.com/Sir-MmD/rustdesk-installer/issues) with your operating system and the installer output.

## Acknowledgements

RustDesk and RustDesk Server are developed by the [RustDesk project](https://github.com/rustdesk) and released under the AGPL-3.0. This installer is an independent project and is not affiliated with RustDesk.
