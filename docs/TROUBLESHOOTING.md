# Troubleshooting

## Where the evidence lives

| What | Where |
| --- | --- |
| Client reconcile log | `%LOCALAPPDATA%\PaperRoute\last.log` (per user, overwritten each run) |
| Client install | `C:\ProgramData\PaperRoute\` (config, reconcile.ps1, launch.vbs, uninstall.ps1) |
| Client task | Task Scheduler, `PaperRoute Reconcile` |
| Server task | Task Scheduler, `PaperRoute Publish Queues` |
| Queue manifest | `<stagingPath>\queues.json` on the server |
| Join command | `<stagingPath>\JOIN-COMMAND.txt` on the server |

First move on any client problem: run the task by hand and read the log.

```powershell
Start-ScheduledTask -TaskName 'PaperRoute Reconcile'
Get-Content "$env:LOCALAPPDATA\PaperRoute\last.log"
```

The log is written even when the run changes nothing, and every skipped or
failed action says why.

## Common log lines and what they mean

| Log line | Meaning |
| --- | --- |
| `server unreachable, no connection changes` | Neither the manifest nor `net view` could reach the server. Network, firewall, or the server is off. No printer connections were changed (stored credentials are refreshed from config.json on every run, including aborted ones). |
| `zero queues found, aborting for safety` | The server answered but reported no shared queues. The reconciler refuses to strip the machine. Check sharing on the server and `queues.json`. |
| `name does not resolve, using IP` | Normal on many workgroups. Connections get made against the IP. If the IP ever changes, update the config, rerun the installer (it retires the old identity automatically), and rerun the join command. |
| `add FAILED <queue> : ...` | The connect failed; the message is the Windows error. Usually driver-related; see below. |
| `net view fallback found ...` | The manifest was unreadable, so the locale-dependent fallback ran. Check that `queues.json` exists in the share and the publish task is alive. |

## Specific problems

### The join command prints FAIL cannot reach package share

The workstation could not fetch the payload. In order of likelihood:

1. Wrong network profile on the server: the installer warns when the LAN is
   marked Public. Fix with
   `Set-NetConnectionProfile -InterfaceIndex <n> -NetworkCategory Private`
   on the server and rerun the installer.
2. TCP 445 blocked between client and server (third-party firewall or
   network gear).
3. The password was rotated after the join command was generated. Grab the
   current one from `JOIN-COMMAND.txt` on the server.

Test from the client:

```powershell
Test-NetConnection <serverIp> -Port 445
net use \\<serverIp>\<shareName> /user:<serverName>\<shareUser> <password>
```

### Printers add for one user but not another

Connections are per-user by design. The other user's reconcile runs at
their next logon, or start the task while they are logged on. Check their
`last.log`, not yours.

### add FAILED with a driver error (0x80070bcb or similar)

The client refused or failed to fetch the driver via Point and Print.

- Confirm the policy took: the
  `HKLM:\Software\Policies\Microsoft\Windows NT\Printers\PointAndPrint`
  values from [SECURITY.md](SECURITY.md) should all be present. Rerun the
  join command if not.
- Confirm `ServerList` contains the name the connection is actually using
  (both `serverName` and `serverIp` should be listed; the reconciler
  connects via whichever resolved).
- If the driver is unsigned or packageless, Point and Print will never
  deliver it. Export it as a package on the server
  (`.\server\Export-DriverPackage.ps1 -DriverName '...'`) and rerun the
  join command on the client, which pre-installs it.

### The default printer keeps changing back

Windows 10/11 "Let Windows manage my default printer" sets the default to
the last printer used, which fights any rule. Turn it off per user
(Settings > Bluetooth & devices > Printers, or
`Set-ItemProperty 'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows' -Name LegacyDefaultPrinterMode -Value 1`).
PaperRoute deliberately does not force this; it is a user-visible behavior
choice that belongs to whoever runs the site.

### Non-English Windows and the net view fallback

Queue discovery normally reads `queues.json` from the share and works in
any language. The fallback parser requires the English word `Print` in the
Type column of `net view` output and will find zero queues on non-English
systems, which triggers the safety abort (no connection changes). If you see
`net view fallback found 0 queue(s)` on a non-English machine, fix whatever
broke manifest access rather than the parser: is `queues.json` present in
the share, and is the publish task running on the server?

### The publish task stopped updating queues.json

```powershell
Get-ScheduledTask -TaskName 'PaperRoute Publish Queues' | Get-ScheduledTaskInfo
.\server\Publish-Queues.ps1    # run it by hand and read the error, if any
```

The `generated` timestamp inside `queues.json` tells you how stale it is.
Clients log that timestamp on every run.

### A queue was renamed on the server and clients now have both

They will not for long: the old share name disappears from the manifest, so
the next reconcile removes the old connection and adds the new one. If it
lingers, the machine has not synced; run the task and read the log.

### Reconcile task exists but never seems to run

It runs at logon and on the repetition interval, as the logged-on user.
Verify the trigger fired: Task Scheduler, task history for
`PaperRoute Reconcile`. If the task is missing entirely, rerun the join
command. Note the task never fires reliably for sessions that were already
logged on when it was created until the first interval elapses; setup
kicks it once immediately to cover that.
