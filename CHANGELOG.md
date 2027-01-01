# Changelog

## 1.1.4 (2027-01-01)

- **Security: setup no longer goes through the temp folder.** The join command
  and the driver packages used it, and as SYSTEM that's a folder where every
  user of the PC can create files. Somebody signed in there could have swapped a
  script before it ran. Both go through Program Files now. Run the server
  installer once after the update: it writes the new join command. If your RMM
  has the old one saved, replace it there. PCs that are connected already don't
  need anything.
- Setup stops if somebody else puts a file into `C:\ProgramData\PaperRoute`
  while it's being made.
- Console: the words on the buttons have room on both sides again, long
  explanations wrap instead of running out of the window, the tables line up
  with their headings, and the scroll bars are dark like the rest.
- Console: nothing gets cut off in a small window anymore. The **Discover** and
  **Generate** buttons stay whole, the dashboard scrolls, and the table of
  deployments keeps room for its rows.

## 1.1.3 (2026-07-17)

- **Fix: the standalone EXE now works from any folder.** It used to look for
  the `server\` scripts beside itself and fail with "Deploy-Workstations.ps1
  not found" when run on its own (from Downloads, say). The console is now
  self-contained: the build embeds every server and client script into the
  EXE, and it extracts them to a per-user folder on launch. Nothing needs to
  sit beside the EXE anymore.
- `Install to this PC` copies just the self-contained EXE and its Start Menu
  shortcut, since it no longer needs the loose scripts.

## 1.1.2 (2026-07-17)

- The console now has a proper app icon (a printer mark), replacing the
  generic default on the EXE, taskbar, and Start Menu shortcut.
- Health tab: results render as colour-coded status rows (OK / WARN / FAIL)
  with an overall banner, instead of a plain text log. The check runs in
  process now, so it is faster and does not spawn a child window.
- Dashboard: the one-line join command is shown with a Copy button, so you
  can grab it without opening the share.

## 1.1.1 (2026-07-16)

- Console redesign: refreshed dark theme, a sidebar with icons and an
  active-item highlight, a responsive dashboard with an overall status pill
  and quick-action cards, and refined typography and spacing throughout.
- Performance: server status is now gathered on a background thread, so the
  console opens and navigates instantly instead of freezing on the first
  status probe (which could take several seconds while its modules loaded).

## 1.1.0 (2026-07-16)

- **PaperRoute Console**: a WPF GUI (`gui/PaperRouteConsole.ps1`, compiled to a
  single self-elevating `PaperRouteConsole.exe`) covering server status,
  install/repair with a dry-run preview, queue sharing, driver export,
  settings editing, and fleet deployment. Read-only status is gathered in
  process; state changes run through the same vetted server scripts.
- **Fleet deployment** (`server/Deploy-Workstations.ps1`): authenticated,
  agentless push of the client join to workstations you administer, over WinRM
  with a WMI/DCOM fallback. Subnet discovery, per-host status, `-WhatIf` and
  `-DiscoverOnly`. Dot-sourceable so the console and CLI share one
  implementation.
- **Health check** (`server/Test-PaperRoute.ps1`): a read-only doctor for the
  server with a `-Html` report and exit-code mode, surfaced in the console's
  Health tab.
- **Auto-update**: the console checks GitHub releases on launch and can
  download and swap itself in place, preserving your config. Plus an
  "install to this PC" option that adds a Start Menu shortcut.
- Config file renamed to `paperroute.config.json` (namespaced to avoid
  collisions); a legacy `defaults.json` is still read if present.
- **Build tooling** (`gui/Build-Console.ps1`): ps2exe wrapper that produces the
  EXE and a release zip package.
- Deployment and console guides (`docs/DEPLOYMENT.md`, `docs/CONSOLE.md`).

## 1.0.0 (2026-07-16)

Initial release.

- Server installer: read-only package share, low-privilege share account,
  firewall rules, queue manifest publisher task, generated one-line join
  command for workstations.
- Client setup: Point and Print trust scoped to the one server, staged
  driver package install (INF and raw modes), reconcile task registration.
- Reconciler: adds new queues, removes retired ones, dedupes name/IP
  duplicates, purges connections to retired servers, optional default
  printer rule, per-user log.
- Driver package exporter for drivers that Point and Print cannot deliver.
- Uninstallers for both server and client.
