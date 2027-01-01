# PaperRoute

Print server setup for Windows networks without a domain. One script sets up the server, and one pasted command per PC connects it. After that, each PC keeps its printers in sync with the server.

Windows expects Active Directory for this. Without it you end up adding printers by hand on every PC, and again when a queue is renamed or the server gets replaced. PaperRoute grew out of a real deployment where the print server couldn't join a domain.

The server publishes its list of printers to a share every 30 minutes. Each PC reads that list at logon and every 10 hours, adds what's new, and removes what's gone. If the server can't be reached or the list is empty, nothing changes.

You can do everything from scripts, or from a console that runs the same scripts:

<picture>
  <source media="(max-width: 600px)" srcset="docs/images/console-dashboard-phone.png">
  <img alt="The PaperRoute console, showing the state of the print server" src="docs/images/console-dashboard.png">
</picture>

## Setup

| Where | Needs |
| --- | --- |
| Server | Windows 10/11 or Server 2016+, a static IP or DHCP reservation, local admin to install |
| PCs | Windows 10/11, and local admin (or SYSTEM through an RMM) for the one-time join |
| Network | PCs can reach the server over SMB (TCP 445) and RPC |

There's nothing to install first. It all runs on the PowerShell 5.1 that comes with Windows.

### With the console

1. Install your printers on the server and share each queue.
2. Download **PaperRouteConsole.exe** from [Releases](https://github.com/TheAbider/PaperRoute/releases) and run it.
3. Open **Settings**, fill in what you want (everything is optional), and click **Save**.
4. Open **Setup**, look at **Preview (dry run)** if you like, then click **Install / repair**.
5. Open **Deploy to workstations** to push it to your PCs, or paste the join command on each one.

### With scripts

1. Install your printers on the server and share each queue.
2. Get this repo onto the server: clone it or download a release zip.
3. Copy `paperroute.config.example.json` to `paperroute.config.json` and change what you need. Every field is optional.
4. Run this as administrator. Add `-DryRun` to see what it would change.

   ```powershell
   .\server\Install-PaperRouteServer.ps1
   ```

It prints a join command and saves it as `JOIN-COMMAND.txt` in the share. Paste it into an administrator PowerShell on each PC, or run it as SYSTEM through your RMM. The printers show up for every user of that PC at the next logon.

To push it to a whole subnet from the server instead:

```powershell
$cred = Get-Credential    # local admin on the PCs
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred
```

[docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) has more ways to roll it out.

## Configuration

Everything in `paperroute.config.json`:

| Field | Default | Meaning |
| --- | --- | --- |
| `serverName` | this machine's name | The name PCs try first |
| `serverIp` | detected | Used when the name doesn't resolve, and for the first download |
| `shareName` | `PaperRoute` | Name of the share |
| `shareUser` | `paperroute` | Local account the PCs sign in with (created for you) |
| `sharePassword` | generated | Password for that account |
| `stagingPath` | `C:\PaperRoute` | Folder behind the share |
| `reconcileEveryHours` | `10` | How often PCs sync, besides every logon |
| `publishEveryMinutes` | `30` | How often the server publishes `queues.json` |
| `retiredServers` | `[]` | Old print servers whose printers should be removed from the PCs |
| `defaultPrinter.preferPattern` | empty (off) | Regex. The first printer that matches becomes the default when the current one is missing, retired, or matches `avoidPattern` |
| `defaultPrinter.avoidPattern` | PDF/XPS/OneNote/Fax | Regex. Printers that shouldn't be the default |

After a change, run the installer again. PCs get printer changes by themselves, but the other settings are copied when a PC joins, so run the join command again if you change one of those. If the server's name or IP changed, the installer puts the old one into `retiredServers` for you.

**Drivers.** Most drivers reach the PCs through Point and Print. For the ones Windows won't deliver that way (unsigned, custom raster, or old Type 3 drivers), export a package on the server and run the join command again on the PCs that need it:

```powershell
.\server\Export-DriverPackage.ps1 -DriverName 'Some Custom Raster Printer'
```

If the driver has an INF, PCs install it with `pnputil`. If it doesn't, or you add `-Raw`, the package holds the driver files and a registry export. That only works for Type 3 drivers.

## Everyday tasks

| Task | How |
| --- | --- |
| Check the server | `.\server\Test-PaperRoute.ps1`, or the console's Health tab |
| Add or rename a printer | Share it on the server. The PCs follow on their next sync |
| Sync a PC now | `Start-ScheduledTask -TaskName 'PaperRoute Reconcile'` |
| See what a PC did | `%LOCALAPPDATA%\PaperRoute\last.log` (per user) |
| Publish the list now | `.\server\Publish-Queues.ps1` on the server |
| Change the share password | `.\server\Install-PaperRouteServer.ps1 -RotatePassword`, then run the join command on every PC. Until then they can't print or sync |
| Remove it from a PC | `powershell -ExecutionPolicy Bypass -File C:\ProgramData\PaperRoute\uninstall.ps1` (as administrator) |
| Remove it from the server | `.\server\Uninstall-PaperRouteServer.ps1 [-RemoveUser] [-RemoveFiles]` |

## Security

Without a domain, the PCs sign in to the print server with one shared account, and its password is stored on every PC. The account isn't in any group and can only read the share. Don't use that password anywhere else.

The PCs also let standard users install printer drivers, but only from your print server. So keep that server patched.

Read [docs/SECURITY.md](docs/SECURITY.md) before you roll this out.

## Docs

- [Deployment](docs/DEPLOYMENT.md): every way to get it onto the PCs, with RMM examples
- [Console](docs/CONSOLE.md): what each tab does
- [Architecture](docs/ARCHITECTURE.md): the files, the scheduled tasks, and why it's built this way
- [Security](docs/SECURITY.md): the threat model and hardening
- [Troubleshooting](docs/TROUBLESHOOTING.md): logs and common problems
- [Changelog](CHANGELOG.md)

MIT license.
