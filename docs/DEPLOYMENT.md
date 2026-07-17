# Deploying PaperRoute to your workstations

This is the "just tell me what to type" guide. Three ways to get printers onto
every machine, fastest first. Pick one. You do not need a domain, an RMM, or
any paid tool for any of them.

If you have not set up the server yet, do that first: the
[README quick start](../README.md#quick-start) takes about five minutes. Everything
below assumes `\\SERVER\PaperRoute` exists and your printers are shared.

- [The 30-second version](#the-30-second-version)
- [Option A: the console (point and click)](#option-a-the-console-point-and-click)
- [Option B: paste one command on each PC](#option-b-paste-one-command-on-each-pc)
- [Option C: push to the whole network at once](#option-c-push-to-the-whole-network-at-once)
- [Pushing through an RMM you already own](#pushing-through-an-rmm-you-already-own)
- [What a client actually ends up with](#what-a-client-actually-ends-up-with)
- [Removing it](#removing-it)
- [When a machine will not take it](#when-a-machine-will-not-take-it)

---

## The 30-second version

On the server, open **PaperRoute Console**, go to **Deploy to workstations**,
type your network like `10.0.0.0/24`, click **Discover**, enter a local admin
username and password that works on those machines, and click **Deploy to
targets**. Watch the grid go green. Done.

Prefer the command line? On the server:

```powershell
$cred = Get-Credential                                    # local admin on the PCs
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred
```

The rest of this page explains each path and what to do when a machine is
stubborn.

---

## Option A: the console (point and click)

Best if you like a UI or you are doing this once.

![PaperRoute Console - Deploy tab](images/console-deploy.png)

1. On the print server, run **PaperRouteConsole.exe** (it asks for admin once)
   or launch `gui\PaperRouteConsole.ps1` from an elevated PowerShell.
2. Click **Deploy to workstations**.
3. In **Discover a /24**, type your subnet, e.g. `10.0.0.0/24`, and click
   **Discover**. PaperRoute pings the range and lists every Windows machine
   that answers. The list drops into the **Targets** box, which you can edit.
4. On the right, enter a **local admin username and password** that is valid on
   those workstations. (In a workgroup every PC has its own local admin; use an
   account that exists on all of them, or deploy in batches.)
5. Leave **Method** on **Auto** unless you have a reason not to (see
   [methods](#deployment-methods)).
6. Click **Deploy to targets** and confirm. Each row turns **Deployed**,
   **Failed**, **Unreachable**, **Timeout**, or **Unknown** (the join ran but
   the result could not be confirmed), with the reason next to it.

That is the entire rollout. Printers appear for every user of each machine at
their next sign-in and stay in sync forever after.

---

## Option B: paste one command on each PC

Best for a handful of machines, or when you are already remoted into them.

The server installer prints a one-line join command and saves it to
`JOIN-COMMAND.txt` in the share. It looks like this (your IP, share, and
password will differ):

```powershell
$s='\\10.0.0.28\PaperRoute'; $t=Join-Path $env:TEMP 'PaperRouteSetup'; net use $s /user:000-PS1\paperroute 'PASSWORD' 2>&1 | Out-Null; if (Test-Path "$s\client\setup.ps1") { Remove-Item $t -Recurse -Force -ErrorAction SilentlyContinue; New-Item $t -ItemType Directory -Force | Out-Null; Copy-Item "$s\client\*" $t -Force; net use $s /delete 2>&1 | Out-Null; powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$t\setup.ps1"; Remove-Item $t -Recurse -Force -ErrorAction SilentlyContinue } else { net use $s /delete 2>&1 | Out-Null; Write-Output "$env:COMPUTERNAME : FAIL cannot reach package share" }
```

On each workstation, open an **elevated** PowerShell (right-click, Run as
administrator) and paste it. It prints one status line and you are done. That
same line is exactly what every other method runs under the hood.

---

## Option C: push to the whole network at once

Best for real rollouts. This is authenticated, agentless deployment: you hand
PaperRoute a local admin credential, it finds the machines, and it runs the
join on each one for you. No agent is installed and nothing persists beyond the
normal PaperRoute client.

> **Only deploy to machines you are authorized to administer.** This is a
> management tool, the same category as PDQ Deploy, PsExec, or a login script.
> It needs admin credentials you already hold for your own fleet.

### Discover, then deploy

```powershell
# See what is out there first, change nothing
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -DiscoverOnly

# Deploy to everything that answered (the server excludes itself)
$cred = Get-Credential
.\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred
```

### Deploy to a named list

```powershell
$cred = Get-Credential
.\server\Deploy-Workstations.ps1 -ComputerName PC-01,PC-02,PC-03 -Credential $cred
```

### See what would happen without touching anything

```powershell
.\server\Deploy-Workstations.ps1 -ComputerName PC-01 -Credential $cred -WhatIf
```

You get a per-host result table:

```
ComputerName Status       Method  Detail
------------ ------       ------  ------
10.0.0.41    Deployed     WinRM   000-PS1 : PaperRoute client v1.1.0 ready
10.0.0.42    Deployed     WinRM   000-PS1 : PaperRoute client v1.1.0 ready
10.0.0.55    Unreachable          No response on TCP 445 or 5985
```

### Deployment methods

PaperRoute reaches each machine one of two ways. On **Auto** (the default) it
tries them in order and uses whichever works.

| Method | Uses | Needs on the target | Notes |
| --- | --- | --- | --- |
| **WinRM** | PowerShell remoting (5985) | WinRM enabled | Best: captures the real result line from each PC. PaperRoute adds the target to your machine's TrustedHosts for the call and removes it after. |
| **WMI** | `Win32_Process.Create` over DCOM | Remote WMI allowed | Fallback. Launches the join and confirms completion; reads the result back over the admin share if it can. |

Force one with `-Method WinRM` or `-Method WMI` if you know what your fleet
allows.

**Reality check for bare workgroups:** a freshly imaged Windows 10/11 machine
has *no* remote management enabled by default, so neither method can reach it
until you turn one on. That is not a PaperRoute limitation, it is Windows. If
your machines are truly untouched, the honest fastest path is
[Option B](#option-b-paste-one-command-on-each-pc) during imaging, your
[existing RMM](#pushing-through-an-rmm-you-already-own), or enabling WinRM once
as part of your build. To enable WinRM on a machine you are standing at:

```powershell
Enable-PSRemoting -Force
```

Once a machine has WinRM (or remote WMI), Option C reaches it from then on.

---

## Pushing through an RMM you already own

If you have a tool that runs a script on your endpoints, you do not need
PaperRoute's push at all. Run the join command as **SYSTEM** or a local admin.
Copy the exact line from `JOIN-COMMAND.txt`.

**NinjaOne / Datto / ConnectWise / Atera / Action1 / Syncro**: paste the join
command into a PowerShell script step, target your device group, run once. It
is idempotent, so running it again is harmless.

**PDQ Deploy / PDQ Connect**: new package, PowerShell step, paste the join
command, deploy to your collection.

**Microsoft Intune** (if these machines are Intune-managed but not domain
joined) - Devices > Scripts > add a Windows PowerShell script, run in 64-bit,
run as system. Paste the join command.

**A plain scheduled task or login script**: point it at a `.ps1` containing the
join command. It self-cleans each run.

Every one of these does the same thing the built-in push does: run one join
line, elevated, once per machine.

---

## What a client actually ends up with

So you know exactly what you are rolling out:

- A machine-wide policy that trusts **only your print server** for driver
  installs (Point and Print, scoped - see [SECURITY.md](SECURITY.md)).
- A per-user scheduled task, **PaperRoute Reconcile**, that runs at sign-in and
  on an interval and makes that user's printer connections match the server.
- The files under `C:\ProgramData\PaperRoute` (locked to admin-write).
- Any custom driver packages you exported, pre-installed.

No service, no background agent beyond that one scheduled task, no network
calls except to your print server.

---

## Removing it

On a workstation, elevated:

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\PaperRoute\uninstall.ps1
```

That removes the task, the connections for the current user, the policy, and
the files. To pull it from the whole fleet, run that line through the same RMM
or push channel you deployed with.

---

## When a machine will not take it

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Unreachable` | Machine off, or no remote management open | Turn on WinRM (`Enable-PSRemoting -Force`) or use Option B / your RMM |
| `Failed - access denied` | The credential is not a local admin there | Use an admin account valid on that machine |
| `Failed - WMI/DCOM error` | Remote WMI blocked | Try `-Method WinRM`, or deploy that machine manually |
| `Timeout` | Join is slow (big driver) | Give it a minute and check the machine; it often finishes on its own |
| `Unknown` | The join launched but its result could not be confirmed (WMI session dropped, or C$ was not reachable to read the result back) | Check the workstation, or rerun with `-Method WinRM` for a confirmed result |
| Deploys, but no printers for a user | Connections are per-user | They appear at that user's next sign-in; or run the task while they are logged in |

Deeper diagnostics (logs, the reconcile lifecycle, non-English quirks) live in
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).
