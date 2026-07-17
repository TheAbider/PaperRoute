# Contributing to PaperRoute

Thanks for looking. PaperRoute exists to make no-domain print deployment
painless, and fixes or ideas from people who run these networks are welcome.

## Ground rules

- **Everything runs on Windows PowerShell 5.1.** No PowerShell 7-only syntax
  (no ternary `? :`, no `&&`/`||`, no null-coalescing, wrap pipelines in `@()`
  before `.Count`). Stock Windows 10/11 must run it with nothing installed.
- **All `.ps1` files are UTF-8 with BOM.** Editors sometimes strip it; re-save
  before committing.
- **State changes go through the vetted scripts.** The console gathers status
  in process but never re-implements an action; it shells out to
  `server\*.ps1`. Keep it that way so there is one implementation to audit.
- **Fail safe.** The reconciler never strips a machine on an ambiguous signal
  (unreachable server, empty manifest). Preserve that bias in any change to it.

## Before you open a PR

Run the same checks CI runs:

```powershell
# Style (0 findings expected)
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1

# Every script parses under the 5.1 engine
Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
    $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$e)
    if ($e.Count) { $_.Name; $e }
}

# Unit tests
Invoke-Pester ./tests
```

If you touched a `.ps1`, add or update a Pester test in `tests/` where it makes
sense. The suite covers the pure, dot-sourceable functions.

## Reporting a security issue

Use GitHub's private vulnerability reporting rather than a public issue. The
threat model is documented in [docs/SECURITY.md](docs/SECURITY.md); a finding
that contradicts something there is exactly the kind of report that helps most.

## Versioning

Semantic versioning. Bug fixes are a patch bump, new features a minor bump. The
version string lives in the script headers and `gui/Build-Console.ps1`.
