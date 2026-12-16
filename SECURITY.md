# Security policy

## Reporting a vulnerability

If you spot a security bug (like manifest command injections, path traversal in template writes or rollback, bundle integrity bypasses, or unsafe privilege handling), please do not open a public issue. Instead, please report it privately by opening a [draft security advisory](https://github.com/roypriyanshu02/rigrc/security/advisories/new) on GitHub under the Security tab.

I will reply within 72 hours. Please give me some time to patch the issue before you share it publicly. I will credit you in the release notes unless you want to stay anonymous.

## Threat model and scope

### In-scope vulnerabilities

I track these security vulnerabilities:

- Path traversal and symlink attacks: template writes, backups, or `--rollback` reading or overwriting files outside `$HOME`, `$DOTFILES_DIR`, or `~/.dotfiles.bak`.
- Command injection: crafted `.conf` manifests, provider specs, or CLI arguments executing unintended commands.
- Bundle integrity and transport issues: bypassing `rigrc.sh` payload SHA-256 verification, hijacking extracted bundle assets, or downloading scripts without HTTPS/TLS enforcement.
- Privilege and secret exposure: unsafe `sudo` or `/tmp` script handling, weak file permissions on sensitive dotfiles (`.ssh`, `.gnupg`, `.docker`, `.cloudflared`), or leaking tokens (`GITHUB_TOKEN`, `GH_TOKEN`) via process arguments.

### Out-of-scope issues

I do not track these issues as security vulnerabilities:

- Vulnerabilities in upstream package managers or third-party installers (`apt`, `dnf`, `pacman`, `brew`, `mise`, `uv`, `stow`, `skills`, or vendor install scripts) themselves, unless `rigrc` calls them insecurely.
- Expected `sudo` prompts or root writes when installing system packages or writing `/etc` configuration files you enabled.
- Standard functional bugs, lint errors, or test failures that do not expose your system or data to exploits.

## Supported versions

I release `rigrc` directly from `main` as standalone commit-tagged bundles. I push security patches to `main` and do not maintain or backport fixes to older commit tags, so please keep your `rigrc.sh` bundle up to date.

## Privacy, network access, and offline use

`rigrc` does not collect telemetry, usage metrics, or crash logs. Your configuration, dotfiles (`~/.dotfiles`), and backups (`~/.dotfiles.bak`) stay on your local machine.

`rigrc` only makes network requests to:

- Run preflight connectivity checks (`1.1.1.1` and `cloudflare.com`) during normal runs.
- Query the GitHub API rate limit in `--doctor` (using `GITHUB_TOKEN` or `GH_TOKEN` if set) and probe manifest URLs in `--lint --online`.
- Download and install the packages, runtimes, and skills you select.

### Verifying releases

Before running a downloaded release bundle, verify its SHA-256 checksum (`rigrc.sh.sha256`) and GitHub build provenance attestation (`gh attestation verify rigrc.sh -R roypriyanshu02/rigrc`). You can also inspect install scripts interactively before execution with `--verify-scripts`.

### Running offline or previewing changes

1. Run `./rigrc.sh --dry-run` to preview package actions, template writes, rollbacks, and symlink cleanups without modifying files.
2. Run `./rigrc.sh --offline` to skip remote downloads and only apply local templates and dotfiles.
