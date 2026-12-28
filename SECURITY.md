# Security reporting

If private vulnerability reporting is enabled, use **Security → Report a vulnerability**. Otherwise, open a public issue requesting a private contact channel without sharing details.

Include the version, macOS release and a minimal reproduction with synthetic inputs. Remove account identifiers, prompts, local paths, tokens and personal readings. Do not attach your app data folder.

## Installation

Choose a signed app from [Releases](https://github.com/agkingg16/ops-local/releases) or build from reviewed source with `./scripts/install-local.sh`. Local builds use ad hoc signatures. A checksum detects a changed ZIP when its expected value comes from a trusted channel. It does not establish who built the app. Never disable Gatekeeper to install a preview.

Connect only trusted tools and servers. Review [Privacy](PRIVACY.md) before using optional integrations.

## Optional sources in the 0.10.0 local preview

- Review the selected CLI, its resolved location and any adjacent runtime
  before enabling automatic limit checks. A saved path does not authenticate
  the code at that location. Disable checks before replacing a tool.
- Claude Duet reading needs system-wide Accessibility permission. Only
  enable it for a build you trust. Turn off the reader and remove the app
  from macOS Accessibility settings to revoke access.
- Keep session and workflow folders local, owned by your account and
  protected from writes by others. Use a dedicated results directory
  with opaque run IDs. Never place credentials, log output or private
  project names in a result. Treat results as the writer’s claims.
- Profiles separate local settings and history. All profiles run with the
  same macOS user privileges. Avoid sharing screenshots of folder paths,
  model and project labels, app identifiers or run IDs in public reports.
  Never attach `archive.json` or a transcript to a public issue.
