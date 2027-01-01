# Security model

Read this before deploying. PaperRoute makes two security trades to work on
networks with no directory. This page explains them and what limits them.

## The two trades

### 1. A shared plaintext credential

Workgroup machines have no machine identity, so there is nothing like a
domain computer account to authenticate with. Clients therefore use a shared
local account (`shareUser` in the config) to read the package share, and its
password necessarily lives in plaintext on every client
(`C:\ProgramData\PaperRoute\config.json`, plus each user's credential store
via `cmdkey`).

The design response is to make that credential worth as little as possible:

- The account is created by the installer with **no group memberships**. On
  a default Windows install that leaves network access and nothing else; it
  grants no interactive logon through any standard path.
- It has **read access to a single folder** whose entire content is meant to
  be readable by every client anyway: the client scripts, the queue list,
  and driver packages.
- NTFS permissions on the staging folder are explicitly reset to
  Administrators + SYSTEM full, share account read-only, so a compromised
  client credential cannot tamper with the payload other machines fetch.

Be clear about one consequence: the credential is stored per user with
`cmdkey` against the server's name and IP, and Windows uses stored
credentials for **all** SMB and spooler traffic to that host. So on a
workgroup, printer connections and print jobs also authenticate as this
account. That is what makes printing work at all when client user accounts
do not exist on the server, and it is exactly why the account must stay
unprivileged. Two implications to plan around:

- Job accounting on the server shows the shared identity, not the person.
  The job owner recorded on the client side is still the real user.
- Rotating the password interrupts printing for clients that have not rerun
  the join command yet, not just package fetching.

What the password protects: whoever has it can read your queue names and
driver binaries, and can print. Treat it accordingly: not secret enough to
reuse anywhere else, not valuable enough to rotate on a schedule. Rotate it
if you think it leaked somewhere that matters
(`Install-PaperRouteServer.ps1 -RotatePassword`, then rerun the join
command on every client).

### 2. Point and Print without elevation, scoped to one server

Since the 2021 PrintNightmare fixes, Windows by default requires admin
rights to install a printer driver, even via Point and Print
(`RestrictDriverInstallationToAdministrators=1`). On a domain, admins relax
this via Group Policy scoped to trusted print servers. PaperRoute sets the
same policy keys locally:

- `Restricted` = `1` turns the Point and Print Restrictions policy on. Without
  it the server list isn't enforced.
- `RestrictDriverInstallationToAdministrators` = `0` lets standard users install
  Point and Print drivers.
- `TrustedServers` = `1` allows that only from servers on the list.
- `ServerList` = `<serverName>;<serverIp>` is the list: exactly your server, by
  both names.
- `NoWarningNoElevationOnInstall` = `1`: no elevation prompt when connecting to
  a listed server.
- `UpdatePromptSettings` = `2`: no prompt on driver updates from a listed
  server.

The net effect: standard users can silently receive drivers **from your
print server and nowhere else**. The trust boundary this creates is real
and worth stating plainly:

> Whoever controls the print server can deliver driver code (kernel-adjacent,
> SYSTEM-level) to every workstation. This is inherent to Windows printing,
> domain or not. The print server is infrastructure; patch it, back it up,
> and do not let it double as somebody's browsing machine.

## Hardening checklist

- Give the server a static IP or DHCP reservation. A hijacked name or
  address on the `ServerList` is the main way the scoped trust could be
  abused, and name resolution on workgroup networks (NetBIOS, LLMNR, mDNS)
  is spoofable by anyone on the LAN. If you can, also disable NetBIOS and
  LLMNR on the server and clients; PaperRoute works fine with plain DNS or
  the IP fallback.
- Keep the server patched. All of the 2021+ print spooler fixes assume the
  server end is current.
- Do not put the share account into any group, and do not reuse its
  password. The installer generates a strong one; let it.
- The firewall step enables the built-in File and Printer Sharing rules and
  narrows any that also covered Public down to Domain and Private, so
  nothing is opened on Public networks. If the installer warns that your
  LAN is Public, fix the profile rather than opening the rules on Public.
- Isolate the print server VLAN/subnet from guest networks if the site has
  them. Anything that can reach TCP 445 on the server can read the share
  with the password, and printing requires that reachability anyway.

## Fleet deployment (`Deploy-Workstations.ps1` and the console Deploy tab)

The fleet deployer is authenticated, agentless remote execution: you supply a
local admin credential valid on the targets, and PaperRoute runs the client
join on each machine over WinRM or WMI/DCOM. It is the same category of tool as
PDQ Deploy, PsExec, or a login script. What that means for security:

- **It only reaches machines your credential already administers.** It exploits
  nothing. Remote WinRM/WMI with an admin credential is a documented Windows
  capability; PaperRoute drives it, it does not bypass anything. Deploy only to
  machines you are authorized to manage.
- **Credentials are passed as a `PSCredential`, never on a command line.** The
  WinRM path uses `Invoke-Command -Credential`; the WMI path uses a
  `New-CimSession -Credential` DCOM session. The console runs this in a
  background runspace and hands the credential in as an object, so the admin
  password is not exposed in any process's command line.
- **The share password rides along in the join command.** That is the
  low-value credential discussed above, not the admin credential. On the WMI
  path the join is passed base64-encoded (obfuscation, not encryption); the
  DCOM channel itself is packet-privacy encrypted. Treat the share password
  accordingly, as the rest of this document already says.
- **WinRM TrustedHosts is touched surgically.** Workgroup WinRM requires the
  target in the client's TrustedHosts. PaperRoute appends the single target for
  the duration of the call and removes it afterward; it never sets `*`.
- **Nothing meaningful persists beyond the documented client.** A deployed
  machine ends up with what a manual join produces: the Point and Print policy,
  the reconcile task, and the files under `C:\ProgramData\PaperRoute`, all
  removed by `client\uninstall.ps1`. One caveat on the WMI fallback path: it
  writes the join's output to `C:\Program Files\PaperRouteDeploy.result` and
  reads it back over the admin share; if that read-back cannot run (C$
  unreachable), that one-line status file (no secrets) is left behind.
- **Setup runs from a folder that only administrators can write to.** The join
  command copies the scripts to `C:\Program Files\PaperRouteSetup`, and driver
  packages go through Program Files, too. Before 1.1.4 that was the temp folder.
  For SYSTEM, which is what an RMM runs as, everybody may create files there, so
  somebody signed in to that PC could have swapped a script before it ran.

## Self-update (the console)

The console checks GitHub's releases API on launch and can download and apply an
update. The trust boundary:

- The only update source is `https://api.github.com/repos/TheAbider/PaperRoute`
  and the release assets it points to. There is no third-party update server.
- The download is served over TLS from GitHub. The current build does not
  verify a separate signature on the downloaded zip, so the integrity guarantee
  is TLS plus GitHub's control of the release assets. If you require more, build
  the EXE yourself from source (`gui\Build-Console.ps1`) and skip the updater.
- The updater preserves your `paperroute.config.json` and never purges files it
  did not ship. It runs as your user; it does not add any scheduled task or
  service, and it only relaunches after a successful copy.

## What PaperRoute does not do

- It does not open any inbound port on clients.
- It does not run anything on clients as SYSTEM after setup; the reconcile
  task runs as the logged-on user, who can already add and remove their own
  printer connections. The payload the task runs
  (`C:\ProgramData\PaperRoute`) is locked to admin-write during setup so no
  standard user can swap in a script that other users' sessions would
  execute.
- It does not disable any spooler mitigation other than the scoped Point
  and Print values above. In particular it never touches
  `AllowPrintSpoolerToAcceptClientConnections` on clients, and it does not
  reenable the spooler on machines where you disabled it.

## Reporting

Found something wrong with the model above, or a bug with security impact?
Open a GitHub issue. If it is sensitive, use GitHub private vulnerability
reporting instead of a public issue.
