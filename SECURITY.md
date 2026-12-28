# Security reporting

If private vulnerability reporting is enabled, use **Security → Report a vulnerability**. Otherwise, open a public issue requesting a private contact channel without sharing details.

Include the version, macOS release and a minimal reproduction with synthetic inputs. Remove account identifiers, prompts, local paths, tokens and personal readings. Do not attach your app data folder.

## Installation

Choose a signed app from [Releases](https://github.com/agkingg16/ops-local/releases) or build from reviewed source with `./scripts/install-local.sh`. Local builds use ad hoc signatures. A checksum detects a changed ZIP when its expected value comes from a trusted channel. It does not establish who built the app. Never disable Gatekeeper to install a preview.

Connect only trusted tools and servers. Review [Privacy](PRIVACY.md) before using optional integrations.
