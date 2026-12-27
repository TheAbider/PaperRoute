# PaperRoute

![CI](https://github.com/TheAbider/PaperRoute/actions/workflows/ci.yml/badge.svg)

A print server for Windows networks that never got a domain. One script turns
a machine into the print server, one pasted command attaches each workstation,
and a background task keeps every machine's printers matching the server from
then on. Like a paper route: the printers get delivered to every doorstep on a
schedule, whether or not anyone remembered to ask.

## The problem

Windows print deployment assumes Active Directory. Group Policy pushes the
connections, Point and Print trusts the domain servers, and nobody thinks
about it again. Plenty of real networks have no domain and never will: small
clinics, shops, satellite offices, machines that a vendor or policy keeps off
AD. Printing there means walking machine to machine, adding printers by hand,
and doing the walk again every time a queue is added, renamed, or a server is
replaced.

PaperRoute replaces the walk. It grew out of a real deployment where the
print server could not join a domain, then got generalized so the whole
thing is config-driven. You can run it entirely from scripts, or from a
graphical console.

![PaperRoute Console](docs/images/console-dashboard.png)

## What you get

- A **console app** (`PaperRouteConsole.exe`, a single self-elevating EXE)
  that does all of the below from a UI: server status at a glance, install
  and repair, queue sharing, driver export, settings, and a fleet
  deployment tab. It drives the same scripts, so nothing is hidden. See
  [docs/CONSOLE.md](docs/CONSOLE.md).
- A **server installer** that automates the entire host setup: a package
  share, a low-privilege read-only account for clients to fetch from, NTFS
  and share permissions, firewall rules (never on Public profiles), a
  scheduled task that publishes the shared queue list, and a generated
  one-line join command for workstations.
- A **client setup** that runs once per workstation (elevated, or as SYSTEM
  through any RMM): scopes Point and Print trust to your server only,
  pre-installs any staged driver packages that Point and Print cannot
  deliver, and registers the reconcile task.
- A **reconciler** that runs hidden as each user at logon and on an interval:
  adds new queues, removes ones the server dropped, dedupes name-vs-IP
  duplicates, purges connections to retired servers, and optionally enforces
  a default printer rule. If the server is unreachable or reports zero
  queues, it changes no printer connections.
- A **fleet deployer** that pushes the client join to every workstation you
  administer, over WinRM or WMI, using a local admin credential you supply.
  Discover a subnet, watch each host go green. See
  [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md).
- A **driver exporter** for the awkward drivers (unsigned, custom raster,
  ancient Type 3 with no INF package) that normal Point and Print refuses to
  deliver.
- Uninstallers for both ends.

Everything is Windows PowerShell 5.1 compatible, so stock Windows 10 and 11
machines run it with nothing preinstalled. Client output is a single status
line per run, so RMM job logs stay readable. The console auto-updates itself
from GitHub releases.

## Requirements

| Where | Needs |
| --- | --- |
| Server | Windows 10/11 or Server 2016+, static IP or DHCP reservation, local admin to install |
| Clients | Windows 10/11, local admin (or SYSTEM via RMM) for the one-time join |
| Network | Clients can reach the server over SMB (TCP 445) and RPC for printing |

No domain, no cloud dependency, no agents beyond two scheduled tasks.

## Quick start

Two ways to set up the server. Both leave you in the same place.

### With the console

1. Install your printers and share each queue.
2. Download **PaperRouteConsole.exe** from
   [Releases](https://github.com/TheAbider/PaperRoute/releases) and run it. It
   is self-contained, so it runs from anywhere with nothing beside it.
3. Open **Settings**, fill in what you want (all optional), **Save**.
4. Open **Setup**, click **Preview (dry run)** to see the plan, then
   **Install / repair**.
5. Open **Deploy to workstations** to push it to your fleet.

### With scripts

On the machine that will be the print server:

1. Install the printers and share each queue (Printer properties, Sharing
   tab, or `Set-Printer -Name 'X' -Shared $true -ShareName 'X'`).
2. Get this repo onto the box (clone it or grab a release zip).
3. Create your config:

   ```powershell
   Copy-Item .\paperroute.config.example.json .\paperroute.config.json
   notepad .\paperroute.config.json    # every field is optional; blank = sensible default
   ```

4. From an elevated PowerShell prompt:

   ```powershell
   .\server\Install-PaperRouteServer.ps1
   ```

   Add `-DryRun` first if you want to see every planned change before it
   happens.

The installer prints a one-line join command (also saved to
`JOIN-COMMAND.txt` in the share). Paste it into an elevated PowerShell
prompt on each workstation, push it as a SYSTEM job from your RMM, or use the
[fleet deployer](docs/DEPLOYMENT.md) to reach them all at once. That is the
entire client rollout. Printers appear for every user of the machine at next
logon and stay in sync from then on.

### Deploy to every workstation

Once the server is up, push the client to your whole network from the server:

```powershell
$cred = Get-Credential                                    # local admin on the PCs
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred
```

or do the same thing from the console's **Deploy** tab. See
[docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for RMM snippets and the full picture.

## How it works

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

The join command copies the client payload from the share to a temp folder
and runs `setup.ps1` once:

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

Two design points worth knowing:

- **Queue discovery is manifest-based.** The server publishes `queues.json`
  into the share; clients read it instead of parsing `net view` output,
  which is locale-dependent and only exists as a fallback.
- **The reconciler fails safe.** Server unreachable, share gone, or a
  zero-queue manifest all result in no changes and a log line, never a
  machine with its printers stripped.

## Configuration

All of `paperroute.config.json`. Every field may be omitted or left blank. (A
config named `defaults.json` from an earlier version is still read if present.)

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

Changing config later: edit `paperroute.config.json` and rerun the installer (it
updates everything in place). Queue changes reach clients on their own
through the published manifest; every other client-visible field
(`serverName`, `serverIp`, `shareName`, `shareUser`, `sharePassword`,
`reconcileEveryHours`, `retiredServers`, `defaultPrinter.*`) lives in the
config each client copied at join time, so rerun the join command on the
workstations after changing any of those. If the server name or IP changed,
the installer automatically adds the old identity to `retiredServers` so
rejoined clients clean up the stale connections.

## Custom driver packages

Most drivers need nothing: Point and Print delivers them from the server on
first connect. The exceptions are drivers Windows refuses to ship that way,
which typically means unsigned, custom raster, or bare Type 3 drivers with
no real driver package. For those, export a package from the server:

```powershell
.\server\Export-DriverPackage.ps1 -DriverName 'Some Custom Raster Printer'
```

If the driver has an INF in the driver store you get an `inf` package that
clients install with `pnputil`. If it does not (or you force `-Raw`), you
get a `raw` package: the driver files plus a registry export, which client
setup replays with the spooler stopped. Raw mode is blunt but it moves
drivers that never had an installable package, and it only supports Type 3.

Packages install during client setup, so rerun the join command on machines
that need a newly exported driver.

## Retiring an old print server

Migrating from a previous server? Put its name in `retiredServers`:

```json
"retiredServers": ["OLDPRINTSRV"]
```

Every reconcile purges connections pointing at it, so the old box can be
switched off without a machine-by-machine cleanup.

## Default printer rule

Off unless `preferPattern` is set. When the current default is missing,
points at a retired server, or matches `avoidPattern` (fresh Windows
installs default to Microsoft Print to PDF), the first printer matching
`preferPattern` becomes the default. It never overrides a user's deliberate
choice of another real printer.

Note: Windows 10/11 has "Let Windows manage my default printer", which sets
the default to the last printer used and can fight any policy. See
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Day-2 operations

| Task | How |
| --- | --- |
| Check the server is healthy | `.\server\Test-PaperRoute.ps1` (or the console's Health tab) |
| Add or rename a shared printer | Share it on the server; publish task picks it up, clients follow on their next sync |
| Force a client to sync now | `Start-ScheduledTask -TaskName 'PaperRoute Reconcile'` |
| Check what a client did | `%LOCALAPPDATA%\PaperRoute\last.log` (per user) |
| Republish the queue list now | `.\server\Publish-Queues.ps1` on the server |
| Rotate the share password | `.\server\Install-PaperRouteServer.ps1 -RotatePassword`, then rerun the join command on every client (their access, printing included, rides the old credential until then) |
| Remove a client | `powershell -ExecutionPolicy Bypass -File C:\ProgramData\PaperRoute\uninstall.ps1` (elevated) |
| Remove the server | `.\server\Uninstall-PaperRouteServer.ps1 [-RemoveUser] [-RemoveFiles]` |

## Security

Short version: a workgroup has no machine identity, so clients authenticate
to the print server with a shared low-privilege account whose password is
deliberately treated as low-value. The account belongs to no groups and has
read access to one folder of things every client is meant to read; it also
serves as the identity workstations print with (workgroup clients have no
account the server would recognize), which is exactly why it stays
unprivileged. Point and Print driver installation is opened for standard
users, but scoped to exactly one server: yours.

Read [docs/SECURITY.md](docs/SECURITY.md) before deploying. It spells out
the threat model, what each Point and Print policy value does, and the
hardening that is on you (mainly: keep the print server patched, and do not
reuse that password anywhere).

## More docs

- [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md): the "just tell me what to type"
  rollout guide, RMM snippets, and the fleet deployer.
- [docs/CONSOLE.md](docs/CONSOLE.md): the graphical console, tab by tab.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): every file, every task, and
  why the design is the way it is.
- [docs/SECURITY.md](docs/SECURITY.md): threat model and hardening notes.
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): logs, common failures,
  and fixes.

## License

MIT. See [LICENSE](LICENSE).
