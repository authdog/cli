<p align="center">
  <img width="420" alt="Authdog" src="https://raw.githubusercontent.com/authdog/.github/main/profile/logo-light.svg#gh-light-mode-only" />
  <img width="420" alt="Authdog" src="https://raw.githubusercontent.com/authdog/.github/main/profile/logo-dark.svg#gh-dark-mode-only" />
</p>

<p align="center">
<b>Official CLI for Authdog — sign in, link a project, and run the console from the terminal.</b>
</p>

<p align="center">
  <a href="https://github.com/authdog/cli/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/authdog/cli/actions/workflows/ci.yml/badge.svg" /></a>
  <a href="https://github.com/authdog/cli/releases"><img alt="GitHub Release" src="https://img.shields.io/github/v/release/authdog/cli?display_name=release&sort=semver" /></a>
  <a href="https://opensource.org/licenses/MIT"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-yellow.svg" /></a>
</p>

<p align="center">
<a href="https://www.authdog.com">Website</a> ·
<a href="https://www.authdog.com/docs">Docs</a> ·
<a href="https://www.authdog.com/pricing">Pricing</a> ·
<a href="https://console.authdog.com">Console</a> ·
<a href="https://status.authdog.com">Status</a>
</p>

<p align="center">
  <a href="https://authdog.github.io/cli/terminal-ui/"><img alt="The Authdog terminal UI listing the projects of a tenant" src="docs/images/tui-projects.png" /></a>
</p>

## Install

```bash
# Linux and macOS
curl -fsSL https://cli.auth.dog/install | bash
```

```powershell
# Windows
iwr -useb https://cli.auth.dog/install.ps1 | iex
```

To pin a version, change the directory, or skip the prompt, see [install options](https://authdog.github.io/cli/install/#options).

## Quick start

```bash
authdog login    # sign in with the browser
authdog init     # link this folder, write env vars, install the SDK
authdog          # open the terminal UI
```

With several tenants or projects, run [`authdog link`](https://authdog.github.io/cli/projects/#link) before `init`.

## Documentation

The full documentation is at **<https://authdog.github.io/cli/>**.

- [Terminal UI](https://authdog.github.io/cli/terminal-ui/): screens, keys, and `:` commands
- [Commands](https://authdog.github.io/cli/commands/): projects, webhooks, agents and MCP, CI, configuration
- [Development](https://authdog.github.io/cli/development/): build, test, release
- [Specification](SPEC.md): full behavior and API mapping

Agents can start from [`/llms.txt`](https://www.authdog.com/llms.txt). See also the [web SDKs](https://github.com/authdog/web-sdk), [language SDKs](https://github.com/authdog/sdk), [keylab](https://github.com/authdog/keylab), and [agent skills](https://github.com/authdog/agent-skills).

## License

[MIT](https://opensource.org/licenses/MIT)
