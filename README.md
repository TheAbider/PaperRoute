<p align="center">
  <img src=".github/assets/banner.png" alt="PaperRoute" width="100%">
</p>
<p align="center">
  <strong>Every printer on every doorstep. No domain needed.</strong>
</p>
<p align="center">
  One script sets up the print server, one pasted command connects each workstation, and the printers stay in sync from then on.
</p>
<p align="center">
  <a href="#features">Features</a> &bull;
  <a href="#quick-start">Quick Start</a> &bull;
  <a href="#how-it-works">How It Works</a> &bull;
  <a href="#configuration">Configuration</a> &bull;
  <a href="#day-to-day">Day to Day</a> &bull;
  <a href="#security">Security</a> &bull;
  <a href="CHANGELOG.md">Changelog</a>
</p>
<p align="center">
  <a href="https://github.com/TheAbider/PaperRoute/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/TheAbider/PaperRoute/actions/workflows/ci.yml/badge.svg"></a>
  <a href="https://github.com/TheAbider/PaperRoute/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/TheAbider/PaperRoute?color=6f42c1"></a>
  <img alt="PowerShell 5.1+" src="https://img.shields.io/badge/PowerShell-5.1%2B-blue?logo=powershell&logoColor=white">
  <img alt="Windows 10, 11 and Server 2016+" src="https://img.shields.io/badge/Windows-10%20%7C%2011%20%7C%20Server%202016%2B-0078D4?logo=windows&logoColor=white">
  <img alt="License MIT" src="https://img.shields.io/badge/license-MIT-green">
</p>

---

Windows print deployment assumes Active Directory. Plenty of real networks have no domain and never will: small clinics, shops, satellite offices, machines that a vendor or a policy keeps out of AD. Printing there means walking from machine to machine and adding printers by hand, then doing the walk again every time a queue is added or renamed, or the server is replaced.

PaperRoute replaces the walk. Like a paper route, it delivers the printers to every doorstep on a schedule, whether or not anyone remembered to ask. It grew out of a real deployment where the print server couldn't join a domain. Run it from scripts or from a graphical console.

![The PaperRoute console, showing the state of the print server](docs/images/console-dashboard.png)

## Features

**Server installer.** Automates the whole host setup: a package share, a read-only account for clients, share and NTFS permissions, firewall rules (never on Public profiles), a task that publishes the queue list, and a one-line join command for your workstations.

**Client setup.** Runs once per workstation, elevated or as SYSTEM through any RMM. It trusts your print server and no other, installs the drivers Windows won't deliver by itself, and registers the task that keeps the printers in sync.

**Always in sync.** At logon and every few hours, each user's machine adds new queues, removes the ones you dropped, cleans up duplicates, and forgets retired servers. If the server can't be reached or reports zero queues, nothing changes.

**Fleet deployment.** Pushes the client to every workstation you administer, over WinRM or WMI. Discover a subnet and watch each host go green. See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).

**Awkward drivers.** Exports the ones Point and Print refuses to deliver: unsigned, custom raster, or old Type 3 drivers with no INF package.

**A console, if you want one.** `PaperRouteConsole.exe` is a single file that does all of this with buttons, shows the server's health, and updates itself from GitHub releases. It runs the same scripts, so nothing is hidden. See [docs/CONSOLE.md](docs/CONSOLE.md).

**Nothing to install first.** Everything runs on Windows PowerShell 5.1, which every Windows 10 and 11 machine already has. No domain, no cloud, no agents beyond two scheduled tasks, and uninstallers for both ends.

## Quick Start

| Where | Needs |
| --- | --- |
| Server | Windows 10/11 or Server 2016+, a static IP or DHCP reservation, local admin to install |
| Clients | Windows 10/11, local admin (or SYSTEM via RMM) for the one-time join |
| Network | Clients can reach the server over SMB (TCP 445) and RPC for printing |

There are two ways to set up the server. Both end in the same place.

### With the Console

1. Install your printers and share each queue.
2. Download **PaperRouteConsole.exe** from [Releases](https://github.com/TheAbider/PaperRoute/releases) and run it. It's a single file, so it runs from anywhere.
3. Open **Settings**, fill in what you want (everything is optional), and click **Save**.
4. Open **Setup** and click **Preview (dry run)** to see the plan, then **Install / repair**.
5. Open **Deploy to workstations** to push it to your fleet.

### With Scripts

On the machine that will be the print server:

1. Install the printers and share each queue (Printer properties, Sharing tab, or `Set-Printer -Name 'X' -Shared $true -ShareName 'X'`).
2. Get this repo onto the machine: clone it or download a release zip.
3. Create your config:

   ```powershell
   Copy-Item .\paperroute.config.example.json .\paperroute.config.json
   notepad .\paperroute.config.json    # every field is optional; blank = sensible default
   ```

4. From an elevated PowerShell prompt:

   ```powershell
   .\server\Install-PaperRouteServer.ps1
   ```

   Add `-DryRun` first if you want to see every planned change before it happens.

The installer prints a one-line join command and saves it to `JOIN-COMMAND.txt` in the share. Paste it into an elevated PowerShell prompt on each workstation or push it as a SYSTEM job from your RMM. That's the whole client rollout. The printers appear for every user of the machine at the next logon.

### To Every Workstation at Once

Once the server is up, push the client to your whole network from the server, or do the same from the console's **Deploy** tab:

```powershell
$cred = Get-Credential                                    # local admin on the PCs
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred
```

## How It Works

```mermaid
---
config:
  look: classic
  theme: base
  htmlLabels: false
  flowchart: {wrappingWidth: 900, padding: 16, diagramPadding: 10, nodeSpacing: 30, rankSpacing: 42}
  themeVariables: {primaryColor: "#1b2733", primaryTextColor: "#e6edf3", primaryBorderColor: "#3fb68b", lineColor: "#7d8794", clusterBkg: "#8b949e1f", clusterBorder: "#8b949e80", titleColor: "#737d88", edgeLabelBackground: "#303a46"}
  themeCSS: ".node rect, .cluster rect {rx: 8px; ry: 8px} .edgeLabel rect, .edgeLabel .background {opacity: 1; fill: #303a46; rx: 5px} .edgeLabel text, .edgeLabel tspan {fill: #e6edf3; font-size: 14px} .cluster-label text, .cluster-label tspan {font-weight: 600} .cluster[id$=-WS] .cluster-label {translate: -43px 0} .cluster[id$=-SRV] .cluster-label {translate: -301px 0}"
---
flowchart TB
    subgraph SRV [Print server]
        Q["Shared printer queues"]
        PT["Publish task<br/>every 30 min"] --> M["queues.json"]
        M --- SH[("Package share<br/>read-only")]
        C["client payload<br/>+ driver packages"] --- SH
    end
    subgraph WS [Each workstation]
        RT["Reconcile task<br/>logon + every 10 h"] --> R["reconcile.ps1"]
    end
    R -- "reads manifest" --> SH
    R -- "add / remove<br/>connections" --> Q
```

The join command copies the client files from the share to a temp folder and runs `setup.ps1` once:

```mermaid
---
config:
  look: classic
  theme: base
  sequence: {diagramMarginX: 24, diagramMarginY: 18, actorMargin: 50, width: 170, height: 52, messageMargin: 30, wrap: false, mirrorActors: false, useMaxWidth: true}
  themeVariables: {fontSize: "15px", actorBkg: "#1b2733", actorBorder: "#3fb68b", actorTextColor: "#e6edf3", actorLineColor: "#7d8794", signalColor: "#7d8794", signalTextColor: "#e6edf3", labelBoxBkgColor: "#303a46", labelBoxBorderColor: "#4b5866", labelTextColor: "#e6edf3", loopTextColor: "#e6edf3", noteBkgColor: "#303a46", noteBorderColor: "#4b5866", noteTextColor: "#e6edf3"}
  themeCSS: ".actor {rx: 8px; ry: 8px} .rect {rx: 8px; ry: 8px} .loopLine {stroke: #7d8794} .messageText {paint-order: stroke; stroke: #1b2733; stroke-width: 6px; stroke-linejoin: round}"
---
sequenceDiagram
    participant A as Admin (or RMM)
    participant W as Workstation
    participant S as Print server
    rect rgb(27, 39, 51)
        A->>W: paste the join command<br/>(elevated)
        W->>S: net use with the share account
        S-->>W: client payload<br/>(setup, reconcile, config)
        W->>W: setup.ps1: Point and Print trust,<br/>driver packages, reconcile task
        W->>W: first reconcile fires
        loop logon + every 10 h, per user
            W->>S: read queues.json
            W->>W: add / remove / dedupe connections
        end
    end
```

**Queues come from a list.** The server publishes `queues.json` into the share, and the clients read that. Parsing the output of `net view` depends on the language of Windows, so it's only the fallback.

**It fails safe.** Server unreachable, share gone, or an empty queue list: all of them mean no changes and a line in the log, never a machine with its printers stripped.

## Configuration

All of `paperroute.config.json`. You can leave out any field or leave it blank. (A config named `defaults.json` from an earlier version is still read.)

| Field | Default | Meaning |
| --- | --- | --- |
| `serverName` | this machine's name | NetBIOS/DNS name clients use first |
| `serverIp` | auto-detected | Fallback when the name does not resolve; used for the initial fetch |
| `shareName` | `PaperRoute` | Package share name |
| `shareUser` | `paperroute` | Local account clients authenticate with (created for you) |
| `sharePassword` | generated | Password for that account; leave blank to get a strong generated one |
| `stagingPath` | `C:\PaperRoute` | Folder that backs the share |
| `reconcileEveryHours` | `10` | Client sync interval (plus every logon) |
| `publishEveryMinutes` | `30` | How often the server republishes `queues.json` |
| `retiredServers` | `[]` | Old print server names whose connections clients should purge |
| `defaultPrinter.preferPattern` | empty (off) | Regex; first matching printer becomes default when the rule fires |
| `defaultPrinter.avoidPattern` | PDF/XPS/OneNote/Fax | Regex; a default matching this triggers the rule |

**Changing it later.** Edit `paperroute.config.json` and rerun the installer, which updates everything in place. Changes to the queues reach the clients by themselves. Every other field a client uses (`serverName`, `serverIp`, `shareName`, `shareUser`, `sharePassword`, `reconcileEveryHours`, `retiredServers`, `defaultPrinter.*`) was copied when it joined, so rerun the join command on the workstations after changing one of those. If the server's name or IP changed, the installer adds the old one to `retiredServers`, so rejoined clients clean up after themselves.

**Custom driver packages.** Most drivers need nothing, because Point and Print delivers them on first connect. For the ones Windows refuses to ship that way (unsigned, custom raster, or bare Type 3), export a package on the server:

```powershell
.\server\Export-DriverPackage.ps1 -DriverName 'Some Custom Raster Printer'
```

A driver with an INF in the driver store becomes an `inf` package that clients install with `pnputil`. A driver without one (or with `-Raw`) becomes a `raw` package: the driver files plus a registry export, which the client setup replays while the spooler is stopped. Raw mode is blunt, but it moves drivers that never had an installable package. It only supports Type 3. Packages are installed during client setup, so rerun the join command on machines that need a new one.

**Retiring an old print server.** Put its name in `retiredServers`, for example `"retiredServers": ["OLDPRINTSRV"]`. Every sync removes the connections that point to it, so you can switch the old box off without a cleanup tour.

**Default printer.** Off unless you set `preferPattern`. When the current default is missing, points to a retired server, or matches `avoidPattern` (fresh installs of Windows default to Microsoft Print to PDF), the first printer that matches `preferPattern` becomes the default. It never overrides a real printer somebody picked. Windows can also change the default by itself ("Let Windows manage my default printer"): see [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Day to Day

| Task | How |
| --- | --- |
| Check that the server is healthy | `.\server\Test-PaperRoute.ps1` (or the console's Health tab) |
| Add or rename a shared printer | Share it on the server. The publish task picks it up, and clients follow on their next sync |
| Make a client sync now | `Start-ScheduledTask -TaskName 'PaperRoute Reconcile'` |
| See what a client did | `%LOCALAPPDATA%\PaperRoute\last.log` (per user) |
| Publish the queue list now | `.\server\Publish-Queues.ps1` on the server |
| Change the share password | `.\server\Install-PaperRouteServer.ps1 -RotatePassword`, then rerun the join command on every client. Until then they can't print or sync |
| Remove a client | `powershell -ExecutionPolicy Bypass -File C:\ProgramData\PaperRoute\uninstall.ps1` (elevated) |
| Remove the server | `.\server\Uninstall-PaperRouteServer.ps1 [-RemoveUser] [-RemoveFiles]` |

## Security

A workgroup has no machine identities, so clients sign in to the print server with one shared account whose password is deliberately treated as low-value. The account is in no groups and can read one folder of things every client is meant to read. It's also the identity the workstations print with, which is exactly why it stays unprivileged. Standard users may install printer drivers, but only from one server: yours.

Read [docs/SECURITY.md](docs/SECURITY.md) before you deploy. It covers the threat model, what each Point and Print policy does, and the part that's up to you: keep the print server patched, and don't use that password anywhere else.

## More Docs

- [Deployment](docs/DEPLOYMENT.md): the "just tell me what to type" guide, RMM snippets, and the fleet deployer
- [Console](docs/CONSOLE.md): the graphical console, tab by tab
- [Architecture](docs/ARCHITECTURE.md): every file, every task, and why the design is the way it is
- [Security](docs/SECURITY.md): threat model and hardening notes
- [Troubleshooting](docs/TROUBLESHOOTING.md): logs, common failures, and fixes

## License

MIT. See [LICENSE](LICENSE).
