# Security policy

## Supported version

Security fixes are provided for the latest published release of WinSetupMate.

## Reporting a vulnerability

Please use the repository's private **Security → Report a vulnerability** flow. Do not publish installer-source, command-injection, privilege-escalation, or update-integrity vulnerabilities in a public issue before a fix is available.

Include the affected version, Windows version, reproduction steps, relevant log lines with personal data removed, and the expected security impact.

## Trust model

- WinGet packages are selected by exact package identifier and WinGet verifies installer hashes against its manifests.
- GitHub Release downloads are restricted to the repositories and filename patterns declared in `packages.json`.
- GitHub asset size and download origin are checked before execution.
- Authenticode signatures are validated when present. Unsigned GitHub installers require explicit user confirmation; invalid or untrusted signatures are rejected.
- WinSetupMate does not disable Windows Defender, UAC, Windows Update, or other Windows security mechanisms.

