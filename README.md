# RustDesk Installer

[![Release](https://img.shields.io/github/v/release/Sir-MmD/rustdesk-installer)](https://github.com/Sir-MmD/rustdesk-installer/releases/latest)

Install [RustDesk Server](https://github.com/rustdesk/rustdesk-server) (hbbs + hbbr) as a system service on Linux and Windows.

## Install

Linux:

```sh
curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash
```

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1 | iex
```

Run it as a normal user; it asks for sudo or UAC when needed. Run it again to upgrade, reinstall, show the server info or uninstall.

## Uninstall

```sh
curl -fsSL https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.sh | bash -s -- --uninstall
```

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Sir-MmD/rustdesk-installer/main/rustdesk-installer.ps1))) --uninstall
```

The server keys are kept unless you choose to delete them.

## Features

- Installs the latest RustDesk Server release and verifies its SHA-256
- Works with systemd, OpenRC, runit, dinit and SysV init
- Opens the ports in ufw, firewalld, CSF, iptables, nftables or Windows Firewall
- Optional automatic updates every 30 minutes, with rollback if the new version fails
- No package manager or extra software needed

## Requirements

- Linux: bash 4 or later on x86_64, i686, aarch64 or armv7
- Windows: Windows 10, 11 or Server 2016 and later, PowerShell 3.0 or later

Clients must be able to reach TCP ports 21115-21119 and UDP port 21116.

## Client setup

At the end, the installer prints the ID server, relay server and key. Enter them in RustDesk under **Settings > Network > ID/Relay server**, or copy the printed import string and use **Import server config**.

## Files

| | Linux | Windows |
|---|---|---|
| Programs | `/opt/rustdesk-server` | `C:\Program Files\RustDesk Server` |
| Keys and database | `/var/lib/rustdesk-server` | `C:\ProgramData\RustDesk Server` |
| Log | `/var/log/rustdesk-installer.log` | `C:\ProgramData\rustdesk-installer.log` |

---

Not affiliated with the RustDesk project.
