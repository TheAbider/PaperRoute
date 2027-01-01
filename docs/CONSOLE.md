# PaperRoute Console

A window for everything PaperRoute does. It runs the same scripts as the command
line, so anything you can click, you can also script.

<picture>
  <source media="(max-width: 600px)" srcset="images/console-dashboard-phone.png">
  <img alt="The dashboard: the server, its share, firewall, and tasks, and buttons for the common jobs" src="images/console-dashboard.png">
</picture>

## Getting it

The console ships two ways:

- **PaperRouteConsole.exe**: a single, self-contained, self-elevating app,
  attached to every
  [GitHub release](https://github.com/TheAbider/PaperRoute/releases). Download
  just the EXE and run it from anywhere; it carries every script inside it and
  extracts what it needs to a per-user folder on launch. (The
  `PaperRoute-<version>.zip` also has the loose scripts, if you want them.)
- **gui\PaperRouteConsole.ps1**: the same thing as source, if you cloned the
  repo. Run it from an elevated PowerShell:

  ```powershell
  powershell -STA -ExecutionPolicy Bypass -File .\gui\PaperRouteConsole.ps1
  ```

Either way it needs to run on the **print server**, elevated (the EXE asks for
elevation automatically; the badge in the sidebar warns you if it is not
elevated).

## What each tab does

**Dashboard**: the state of the server: its name, whether the package share is up, the share account exists, the firewall rules are on, the
publish task is registered, how many queues are shared, and when the manifest
was last published. A red dot needs attention. **Refresh** re-reads everything. Below the quick-action cards, the one-line **join command** is shown
with a **Copy** button, so you can grab it for a workstation or your RMM without
opening the share.

**Health check**: changes nothing. **Run check** looks at every part
(share, permissions, account, firewall, services, publish task, manifest
freshness, static IP, join command) and shows each as a color-coded OK / WARN /
FAIL row with a plain-language reason and an overall banner. **Save HTML report**
writes and opens a shareable report.

<picture>
  <source media="(max-width: 600px)" srcset="images/console-health-phone.png">
  <img alt="The health check: one row per check, each marked OK or WARN, with the reason below it" src="images/console-health.png">
</picture>

**Setup**: install or repair the server from your current settings. **Preview
(dry run)** shows every change it would make without making any. **Install /
repair** applies them. **Rotate share password** mints a new one (rerun the join
on clients afterward). **Uninstall server** removes the share and task. Output
streams into the log pane as it runs.

**Queues**: the printers on this machine. Select one and **Share selected** to
offer it to clients, or **Unshare selected** to stop. **Publish now** updates the
manifest so clients pick up the change on their next sync.

**Deploy to workstations**: push the client join to your fleet. Covered in
detail in [DEPLOYMENT.md](DEPLOYMENT.md).

**Drivers**: most drivers reach clients automatically through Point and Print.
For the ones that will not (unsigned or custom raster drivers), select the
driver and **Export** a package that client setup pre-installs. INF mode for
normal driver stores, raw mode for bare Type 3 drivers.

**Settings**: every value in `paperroute.config.json`, editable in place.
**Save** writes the file atomically; the installer and deploy read it.
**Generate** makes a strong share password. This is the same file you would edit
by hand.

**About**: version, links, and updates.

## Updates

The console checks GitHub for a newer release on launch and shows a badge if one
is out. On **About**, **Check for updates** re-checks on demand, and **Update
now** (EXE only) downloads the new release, swaps itself in place while keeping
your `paperroute.config.json`, and relaunches. **Install to this PC** copies the
app to your user profile; from the packaged EXE it also drops a Start Menu
shortcut so you can run it normally and future updates land in the same place
(running from source, it copies the files but adds no shortcut).

Apart from the Deploy tab, which contacts the workstations you point it at, the
only network calls the console makes are to your own print server and, for update
checks, to GitHub.

## Building the EXE yourself

```powershell
Install-Module ps2exe -Scope CurrentUser      # once
.\gui\Build-Console.ps1
```

That produces `builds\PaperRouteConsole.exe` and a `builds\PaperRoute-<version>.zip`
package. `builds\` is gitignored; it is a local artifact.
