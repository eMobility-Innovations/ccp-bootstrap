# ccp-bootstrap

Installers for eMobility-Innovations staff workstations.

These scripts hold no secrets and no configuration. Everything they set up needs a company
sign-in, and only works for an account that has already been given access.

Setup guide (company sign-in required): https://dojo.fiszu.com/systems/claude-code-setup/

## Workstation setup

Run as your normal user, not as root or Administrator:

| Machine | Command |
|---|---|
| macOS / Linux / WSL | `curl -fsSL https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/setup.sh \| bash` |
| Windows | `irm https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/setup.ps1 \| iex` |

## Single tools

Workspace client only:

```bash
(set -e; installer=$(mktemp); trap "rm -f -- \"$installer\"" EXIT; curl -fsSLo "$installer" https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/install-ccp.sh; bash "$installer")
```

Company data connectors for Claude Code (`fiszu-connect`):

```bash
curl -fsSL https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/install-fiszu-connect.sh | bash
```

Grafana from the command line (`grafana-api`, signs in through `fiszu-connect`):

```bash
mkdir -p ~/.local/bin && curl -fsSL https://raw.githubusercontent.com/eMobility-Innovations/ccp-bootstrap/main/grafana-api -o ~/.local/bin/grafana-api && chmod +x ~/.local/bin/grafana-api
```

## Security

Found a security problem? Report it privately through this repository's **Security** tab
("Report a vulnerability"), not in a public issue.

This repository is generated from a private source; changes made directly here are overwritten.
