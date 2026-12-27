# Architecture

## Repository layout

| Path | Runs on | Purpose |
| --- | --- | --- |
| `server/Install-PaperRouteServer.ps1` | server, elevated | The whole server setup, idempotent, has `-DryRun` |
| `server/Publish-Queues.ps1` | server, task | Writes `queues.json` (shared queue list) into the share |
| `server/Export-DriverPackage.ps1` | server, elevated | Packages a driver for client-side pre-install |
| `server/Deploy-Workstations.ps1` | server/admin box, elevated | Authenticated fleet push of the client join; dot-sourceable |
| `server/Test-PaperRoute.ps1` | server | Read-only health check ("doctor"); dot-sourceable, `-Html` report |
| `server/Uninstall-PaperRouteServer.ps1` | server, elevated | Removes share, task, optionally account and files |
| `client/setup.ps1` | client, elevated, once | Policy trust, driver packages, reconcile task |
| `client/reconcile.ps1` | client, per user, recurring | The sync engine |
| `client/uninstall.ps1` | client, elevated | Removes everything setup added |
| `gui/PaperRouteConsole.ps1` | server, elevated | The WPF console; drives the scripts above |
| `gui/Build-Console.ps1` | dev | ps2exe build + release zip packaging |
| `tests/PaperRoute.Tests.ps1` | CI/dev | Pester unit tests for the pure functions |
| `paperroute.config.example.json` | n/a | Config schema; copy to `paperroute.config.json` (gitignored) |

The three `client/` scripts never run from the repo: the installer stages
them into the share, and the join command copies them from there to a temp
folder on each workstation.

**Console over scripts.** `gui/PaperRouteConsole.ps1` gathers read-only status
in process (fast `Get-*` probes) but shells the heavy actions out to the
`server/*.ps1` scripts and streams their output: install, publish, driver
export, health check, and uninstall all run through the vetted scripts. Three
things run in process rather than through a script: fleet deployment (by
dot-sourcing `Deploy-Workstations.ps1` in a background runspace so it can pass a
`PSCredential` object without putting a password on a command line), printer
share/unshare (a single `Set-Printer` call, the same one-liner the README
documents), and saving settings (an atomic write of the config file). The
result: one implementation per heavy action, whether you click or type.

## Data flow

```mermaid
---
config:
  look: classic
  theme: base
  htmlLabels: false
  flowchart: {wrappingWidth: 900, padding: 16, diagramPadding: 10, nodeSpacing: 30, rankSpacing: 42}
  themeVariables: {primaryColor: "#1b2733", primaryTextColor: "#e6edf3", primaryBorderColor: "#3fb68b", lineColor: "#7d8794", clusterBkg: "#8b949e1f", clusterBorder: "#8b949e80", titleColor: "#737d88", edgeLabelBackground: "#303a46"}
  themeCSS: ".node rect, .cluster rect {rx: 8px; ry: 8px} .edgeLabel rect, .edgeLabel .background {opacity: 1; fill: #303a46; rx: 5px} .edgeLabel text, .edgeLabel tspan {fill: #e6edf3; font-size: 14px} .cluster-label text, .cluster-label tspan {font-weight: 600}"
---
flowchart TB
    DJ["paperroute.config.json"] --> INST["Install-PaperRouteServer.ps1"]
    INST -->|"creates"| ACC["local account,<br/>read-only"]
    INST -->|"creates"| SH[("package share")]
    INST -->|"stages"| PAY["client payload<br/>+ config.json"]
    INST -->|"registers"| PUB["Publish Queues task"]
    INST -->|"prints"| JOIN["join one-liner"]
    PUB -->|"every 30 min"| QJ["queues.json"]
    PAY --- SH
    QJ --- SH
    JOIN -->|"pasted on client"| SET["setup.ps1"]
    SET -->|"writes"| PD[C:\ProgramData\PaperRoute]
    SET -->|"registers"| RT["Reconcile task"]
    RT -->|"logon + interval,<br/>per user"| REC["reconcile.ps1"]
    SH -->|"queues.json"| REC
    REC -->|"Add-Printer /<br/>Remove-Printer"| CONN["per-user printer<br/>connections"]
```

## State on each machine

Server:

- Local account from `shareUser`, no group memberships, password never
  expires (a workgroup has no policy engine to handle rotation gracefully;
  see SECURITY.md for why this credential is deliberately low-value).
- `stagingPath` (default `C:\PaperRoute`), NTFS: Administrators + SYSTEM
  full, share account read. Shared as `shareName`, share ACL matching.
- Scheduled task `PaperRoute Publish Queues` (SYSTEM, at startup + every
  `publishEveryMinutes`).

Client, machine-wide (written by `setup.ps1`, elevated):

- `HKLM:\Software\Policies\Microsoft\Windows NT\Printers\PointAndPrint`
  scoped to the one server.
- `C:\ProgramData\PaperRoute\`: `config.json`, `reconcile.ps1`,
  `launch.vbs`, `uninstall.ps1`. The folder is recreated at setup and locked
  to Administrators + SYSTEM write, Users read, so no standard user can
  tamper with what other users' sessions execute.
- Pre-installed driver packages, if any were staged.
- Scheduled task `PaperRoute Reconcile` (BUILTIN\Users principal, hidden,
  at logon + every `reconcileEveryHours`).

Client, per-user (written by `reconcile.ps1` as that user):

- Stored credentials for the server name and IP (`cmdkey`).
- Printer connections.
- `%LOCALAPPDATA%\PaperRoute\last.log`.

## The reconcile pass

Order matters and each step is deliberate:

1. **Refresh credentials.** Delete and re-add `cmdkey` entries for both the
   server name and IP. Re-adding every run means a password rotation plus
   join rerun propagates to all users without extra plumbing. This happens
   before the reachability gates by necessity (discovery needs the
   credentials), so even a run that ends in "no connection changes" has
   refreshed them.
2. **Pick the target.** Use the server name if DNS resolves it, else the
   IP. Workgroup name resolution is unreliable; the IP fallback keeps the
   route working when NetBIOS/mDNS lookups do not.
3. **Discover queues.** Read `queues.json` from the share (locale-proof,
   atomic writes server-side). Fall back to parsing `net view` only if the
   manifest is unreadable. Unreachable server = log and stop, touch nothing.
4. **Safety gate.** Zero queues = log and stop. An empty manifest is far
   more likely to be a server-side problem than a real intent to remove
   every printer from every machine.
5. **Purge retired servers.** Connections matching `retiredServers` names
   are removed (the current server identity is skipped defensively, and the
   installer refuses a config that lists it). This is how a migration ends:
   point clients at the new server, list the old one, done. When a reinstall
   changes the server name or IP, the installer appends the previous
   identity to the staged list automatically.
6. **Dedupe.** A machine that connected via IP while the name was down (or
   vice versa) ends up with `\\NAME\Q` and `\\IP\Q`. Keep the name-based
   one, drop the other.
7. **Converge.** Add manifest queues that are missing; remove managed
   connections whose queue left the manifest. Only connections pointing at
   this server (either name) are ever considered "managed"; a personal
   printer or another server's connection is never touched.
8. **Default printer rule** (optional). Only fires when the default is
   absent, matches `avoidPattern`, or points at a retired server. A user's
   deliberate choice of a real printer is left alone.

## Design decisions

**Why a manifest instead of `net view`?** `net view` output is localized
text made for humans; parsing it breaks on non-English Windows. A JSON file
the server publishes is exact, cheap, and doubles as a health signal (its
`generated` timestamp). The `net view` parser remains as a fallback so a
missing manifest degrades instead of failing.

**Why `net use`/`cmdkey` instead of PowerShell credentials?** The stored
credential is not just for reading the share: Windows consults it for all
SMB and spooler traffic to that host, which is what lets a workgroup user
(whose local account the server has never heard of) connect to queues and
print at all. A `New-PSDrive -Credential` session would die with the
script and add SecureString theater around a password that is already, by
design, on disk in the config. The flip side, spelled out in
[SECURITY.md](SECURITY.md): print jobs authenticate to the server as the
shared account.

**Why a VBS launcher for the reconcile task?** The task runs in the user's
interactive session; launching `powershell.exe` directly flashes a console
window at every logon. `wscript.exe //B` with `Run ..., 0, False` is the
one reliable, dependency-free way to keep it invisible on stock Windows.

**Why BUILTIN\Users as the task principal?** Printer connections and the
default printer are per-user state, so the reconciler must run as whoever
is logged on, whoever that is, including users created after setup. A
group principal does exactly that; per-user task registration would leave
new users unmanaged.

**Why is the client config world-readable?** The reconciler runs as
standard users, so they must be able to read it, password included. That is
accepted and priced in: see the credential section of
[SECURITY.md](SECURITY.md).

**Why pre-install some drivers instead of letting Point and Print do it?**
Point and Print only delivers proper, signed driver packages. Sites that
need this tool often have exactly one horrible exception (a label printer,
a custom raster driver for some instrument) that Windows will never accept
that way. Raw mode reproduces what the server has: files in the spool
directory plus the driver's registry definition, applied with the spooler
stopped. It is the same driver the server itself runs, byte for byte.

**Why 10 hours and 30 minutes as defaults?** The reconcile interval only
matters for already-logged-on sessions (logon triggers cover the common
case), so slower than a shift length is fine and keeps SMB chatter near
zero. The publish interval bounds how stale the manifest can be after you
add a printer; 30 minutes is a compromise between freshness and never
thinking about it. Both are config fields, not opinions you are stuck with.

## Versioning

Semantic versioning. The version constant lives in the installer, client
setup, and reconciler; the reconcile log's first line includes it, which is
how you tell what a fleet is actually running.
