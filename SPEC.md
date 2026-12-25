# Authdog CLI — product specification (refactor target)

Canonical API contracts: **`GET https://api.authdog.com/v1/openapi`** (implemented in `platform-next/services/api`). Identity CLI OAuth: **`platform-next/apps/identity`** (`/api/v1/cli/oauth/*`, `/api/v1/identity/:environmentId/impersonate`).

This document defines the terminal-first CLI we are building on top of the existing Zig binary (`authdog`). It is the source of truth for command behavior, API mapping, and delivery phases.

---

## 1. Goals

1. **From repo to working auth in one flow** — detect the app stack, link a tenant/project/environment, install the right SDK, write env vars, and apply minimal integration files without manual copy-paste from the dashboard.
2. **Operate Authdog from the shell** — same bearer session as today’s `login`, calling `/v1/*` for management tasks agents and CI can automate.
3. **Local developer ergonomics** — webhook testing and signature verification without requiring a public tunnel when possible; user impersonation for support/debug with full audit trail.
4. **Production readiness** — guided checks for domains, OAuth connections, and security posture before go-live.
5. **Agent-native** — stable `--json`, non-interactive flags, exit codes, and optional MCP registration so coding agents can drive setup safely.

## 2. Non-goals (initial phases)

- Replacing the hosted console for all configuration.
- Embedding a JavaScript runtime in the Zig binary (package install and file patches may shell out to `npm`/`bun`/`pnpm`/`yarn` when present).
- Implementing every `/v1` route as its own subcommand. `authdog api METHOD /v1/…` calls one published route with the saved session and redacts secret fields before printing.
- Hosting a proprietary webhook relay SaaS (prefer replay/verify locally; optional tunnel documented as bring-your-own).

## 3. Current baseline (keep and extend)

| Today | Keep |
|-------|------|
| `login` / `logout` / `status` | Yes; optionally alias under `authdog auth login` |
| Loopback OAuth via Identity | Yes |
| `credentials.json` (0600) | Yes; add optional **API profile** fields (see §4) |
| `-o json` / `--json` | Yes; extend to all new commands |
| `AUTHDOG_IDENTITY_ORIGIN`, `AUTHDOG_CONFIG_DIR`, `AUTHDOG_CONSOLE_ENVIRONMENT_ID` | Yes |

New global flags (all commands):

| Flag | Purpose |
|------|---------|
| `--api-origin` | Default `https://api.authdog.com`; env `AUTHDOG_API_ORIGIN` |
| `--project-file` | Path to link manifest (default `.authdog/project.json`) |
| `--non-interactive` | Fail instead of prompting (required for CI/agents) |
| `--yes` | Accept defaults in wizards |

Exit codes: `0` success, `2` usage/validation, `3` auth required, `4` API error (print stable `error` JSON field when `-o json`).

## 4. Project link manifest

Written by `init` / `link`; read by all project-scoped commands.

**Path:** `.authdog/project.json` (git-trackable; no secrets).

```json
{
  "schemaVersion": 1,
  "tenantId": "uuid",
  "applicationId": "uuid",
  "environmentId": "uuid",
  "apiOrigin": "https://api.authdog.com",
  "identityOrigin": "https://identity.authdog.com",
  "linkedAt": "2026-10-09T00:00:00Z"
}
```

**Credentials** (`credentials.json`) remain separate and hold only OAuth tokens. Optional extension:

```json
{
  "access_token": "…",
  "refresh_token": "…",
  "api_origin": "https://api.authdog.com"
}
```

## 5. Internal architecture (Zig)

| Module | Responsibility |
|--------|----------------|
| `src/cli.zig` | Top-level routing, global flags, help |
| `src/tui.zig`, `src/tui/` | Full-screen TUI when invoked with no subcommand (TTY) or `authdog tui` (§7.12) |
| `src/login.zig`, `src/session.zig` | Unchanged responsibilities |
| `src/api/client.zig` | HTTPS client, bearer injection, token refresh hook, JSON decode helpers |
| `src/api/openapi.zig` | Optional: pinned path constants generated from `/v1/openapi` in CI |
| `src/project.zig` | Load/save `.authdog/project.json`, validate UUIDs |
| `src/detect.zig` | Framework + package manager detection from `package.json`, `pyproject.toml`, etc. |
| `src/commands/*.zig` | One file per command group |
| `src/ui.zig` | Progress steps (◇/✓), spinners, stderr vs stdout discipline |

HTTP: use Zig std HTTP client; respect `AUTHDOG_API_ORIGIN`; never log tokens.

## 6. Command tree (target)

```
authdog
├── auth
│   ├── login
│   ├── logout
│   └── status
├── init
├── link
├── unlink
├── whoami
├── init-config | config
│   ├── pull
│   ├── patch
│   └── diff
├── webhooks
│   ├── listen
│   └── verify
├── impersonate (alias: imp)
│   ├── create-grant   (optional helper)
│   └── revoke
├── deploy
│   └── status
├── mcp
│   ├── install
│   ├── list
│   └── uninstall
├── doctor             # --mcp, --agent-sign-in
├── agent
│   ├── doctor
│   ├── prove          # requires --accept-disclosure
│   ├── rp-init        # management GraphQL; login + linked project
│   ├── wait           # --poll; optional headless redirect capture
│   └── onboard        # REST POST …/agents/onboard; login + linked project; secret once
├── device
│   └── authorize      # RFC 8628; --poll, --issuer, client env
├── tui                      # also bare `authdog` in a terminal
└── api METHOD PATH          # /v1 only; --data for POST PUT PATCH
```

Backward compatibility: bare `authdog login|logout|status` remain indefinitely.

---

## 7. Command specifications

### 7.1 `authdog init`

**Purpose:** Bootstrap auth in an existing repository (or `--starter` template in a later phase).

**Steps (interactive default):**

1. **Detect framework** — inspect lockfiles and dependencies:
   - `next` → `nextjs`
   - `@authdog/react`, `@authdog/javascript` → `javascript` / `react`
   - `@authdog/express` → `express`
   - FastAPI / `authdog` Python package → `fastapi`
   - Unknown → prompt or `--framework`
2. **Authenticate** — run login flow if no valid session.
3. **Link project** — if no manifest:
   - `GET /v1/tenants`
   - `GET /v1/tenants/{tenantId}/projects`
   - User picks tenant + project + environment (or flags `--tenant-id`, `--application-id`, `--environment-id`).
4. **Resolve SDK wiring** — obtain publishable key, OIDC `clientId`, endpoints, env-var names (see §8.1).
5. **Install SDK** — exec detected PM: e.g. `npm install @authdog/nextjs` (matrix in §9).
6. **Write env file** — merge into `.env.local` / `.env` (detect existing; never overwrite unrelated keys):
   - `PK_AUTHDOG` / `NEXT_PUBLIC_PK_AUTHDOG` / `VITE_AUTHDOG_PK` (framework-specific)
   - `AUTHDOG_CLIENT_ID` (OIDC hex client id, **not** the publishable key)
7. **Apply integration snippets** — copy from embedded catalog mirroring `platform-next/packages/sdk-snippets` (provider, middleware, callback route).
8. **Write** `.authdog/project.json`.
9. Print next steps (run dev server, claim production, link docs).

**Flags:** `--framework`, `--pm`, `--env-file`, `--dry-run`, `--non-interactive`, `--skip-install`.

**API:** tenants list, projects list, project details, environment list, SDK config aggregate (§8.1).

---

### 7.2 `authdog link` / `unlink`

**link:** Bind cwd to an existing tenant/project/environment without installing packages.

**unlink:** Remove `.authdog/project.json` only (does not logout).

---

### 7.3 `authdog whoami`

**Purpose:** Human/agent sanity check of the management session.

**API:** `GET /v1/userinfo` with bearer token.

**Output (text):** display name, email, environment id from payload; **never** print raw JWT.

**Output (json):** subset of userinfo response + `credentialsPath`.

---

### 7.4 `authdog config pull|patch|diff`

**Purpose:** Manage a **narrow, version-controlled** slice of environment settings as JSON on disk.

**Default file:** `.authdog/config.json`

**pull:** Download and normalize:

| Config key | API source (initial scope) |
|------------|----------------------------|
| `redirectUris` | `GET …/environments/{environmentId}/redirect-uris` (see environments routes) |
| `session` | `GET …/session-config` (env-settings) |
| `oidcClients` | `GET …/oidc-clients` (read-only snapshot) |
| `webhooks` | `GET …/webhooks` (secrets redacted) |

**patch:** Apply JSON merge patch; call corresponding PUT/POST routes. Support `--dry-run` (validate + show diff only).

**diff:** Compare disk vs live pull without writing.

**Out of scope for v1 patch:** full parity with every env-settings route; expand incrementally.

---

### 7.5 `authdog webhooks listen`

**Purpose:** Forward webhook deliveries to a local HTTP handler for development.

**Invocation:**

```text
authdog webhooks listen --forward http://127.0.0.1:3000/webhooks/authdog [--environment-id …]
```

**Behavior (phased):**

- **Phase A (no new infra):** Poll `GET …/webhooks/deliveries?limit=…` on an interval; for each new delivery id, fetch payload from delivery record (or Management-backed fields returned by API), POST to `--forward`, print summary. Optionally call `POST …/deliveries/{deliveryId}/redeliver` when the platform supports targeting a alternate URL (if not, replay body client-side).
- **Phase B:** `listen --tunnel URL --channel-id ID --restore-url URL --yes` PUTs the tunnel onto that endpoint, polls, then PUTs `--restore-url` back. The list API redacts `webhookUrl`, so the operator must supply the URL to restore. `--yes` is the consent. Name, `enabled`, and `eventTypes` are copied from the list response. Signing secrets are not sent or printed. Ctrl+C stops the poll and still restores.

**Requirements:** Linked project; bearer auth; respects signing secret from endpoint creation/rotation.

---

### 7.6 `authdog webhooks verify`

**Purpose:** Offline HMAC verification of a captured delivery (stdin or file).

**Input:** Raw body + headers (or `--secret` + `--timestamp` + `--signature` flags matching Authdog’s webhook signing scheme used by notification channels).

**Output:** `valid: true|false` (+ json).

**Note:** Implement verifier to match Management’s webhook signing format (document scheme in this repo once confirmed from `platform-next` notification dispatch). Does **not** require login when secret is passed explicitly.

---

### 7.7 `authdog impersonate` (`imp`)

**Purpose:** Mint a short-lived impersonation session for debugging, tied to the operator’s account and grant policy.

**Flow:**

1. Require linked `environmentId` + `tenantId` (manifest or flags).
2. Resolve target user: `--user-id` or `authdog users search` (future); initial phase: required `--user-id`.
3. Ensure grant exists:
   - If none: `POST /v1/tenants/{tenantId}/environments/{environmentId}/impersonation-grants` with `actorUserId` from userinfo, `targetUserId`, `durationMinutes`, optional `reason`.
   - Or require pre-approved grant (stricter orgs): `--grant-id` only.
4. Call Identity (not REST API worker):
   - `POST {identity}/api/v1/identity/{environmentId}/impersonate`
   - Body: `{ "userId", "tenantId", "callbackUrl"? }`
   - Header: `Authorization: Bearer <cli access token>`
5. Response: `{ "token", "redirectTo"? }` — print a **sign-in URL**:
   - If `redirectTo` present: `{redirectTo}?token={token}` (only when platform allows; respect `sanitizePlatformRedirectUri` rules).
   - Else: print token + instructions to paste into app callback handler (`?token=` pattern used by JS SDK).
6. Audit: rely on platform logging (`user_impersonation_started`).

**Subcommand `impersonate revoke`:** `POST …/impersonation-grants/{grantId}/revoke`.

**Safety:** Refuse `--non-interactive` without `--reason` when tenant policy requires it (future); always log grant id in json output.

---

### 7.8 `authdog deploy` / `deploy status`

**Purpose:** Guided production readiness for the linked environment.

**status checks (read-only API calls):**

| Check | API |
|-------|-----|
| Security posture score & findings | `GET …/security/posture` |
| Vanity domains + DNS state | `GET …/vanity-domains`, `POST …/vanity-domains/{id}/check` |
| OIDC / redirect configuration | environments + oidc-clients routes |
| Webhook endpoints configured | `GET …/webhooks` |

**deploy (interactive wizard):** Sequential prompts with doc links — register vanity hostname, show CNAME target from API, list connected OAuth grants (`connected-apps` routes), remind to rotate secrets off disk.

**Does not:** auto-DNS; may shell out to `dig`/`nslookup` for hints only.

---

### 7.9 `authdog mcp install|list|uninstall`

**Purpose:** Register the **Authdog MCP server** (hosted on the API worker) in local AI clients.

**Server URL:** `https://api.authdog.com/mcp` (streamable HTTP; see `platform-next/services/api/src/mcp/index.ts`).

**install:**

- With no client flag, write Cursor only: `~/.cursor/mcp.json` key `mcpServers`.
- `--client cursor|claude|vscode|codex` writes that one user-global file. `--all` writes every detected client and skips clients that are not installed.
- Claude Code: `~/.claude.json` key `mcpServers`, entry `type: http` plus `url`. Other root keys stay.
- VS Code user profile: `mcp.json` under `Code/User` (`servers`, `type: http`). Linux uses `$XDG_CONFIG_HOME` or `~/.config`.
- Codex: `~/.codex/config.toml` table `[mcp_servers.authdog]` with `url` only. Other tables stay.
- The entry is the server URL only. The client performs OAuth when the server challenges. The CLI does not write tokens or Authorization headers.
- Invalid JSON or a NUL-containing Codex file fails usage and is not rewritten. Existing file mode is kept; a new file is mode `0600`.

**list / uninstall:** Manage entries tagged `authdog` only. `list` prints each client path. Uninstall removes the Authdog entry and leaves every other server.

**doctor:** Ping `/.well-known/oauth-protected-resource/mcp` and report reachability.

---

### 7.10 `authdog doctor`

**Purpose:** Pre-flight diagnostics.

| Check | Method |
|-------|--------|
| CLI version | local |
| Logged in | `credentials.json` |
| Identity reachable | `GET {identity}/…` or redeem endpoint HEAD |
| API reachable | `GET /v1/health` |
| Token valid | `GET /v1/userinfo` |
| Linked project | manifest parse + optional `GET …/applications/{id}` |
| MCP endpoint | optional `--mcp` |
| Agent Sign-In key + issuer | optional `--agent-sign-in` (same signal as `authdog agent doctor`) |

Output table (text) or structured json array `{ name, ok, detail }`.

---

### 7.11 `authdog api`

**Purpose:** Call one published Management route without a dedicated subcommand.

```text
authdog api GET /v1/userinfo
authdog api POST /v1/tenants/{tenantId}/applications/{applicationId}/environments --data '{"name":"dev"}'
```

The path must start with `/v1` on the configured API origin. Absolute URLs and `..` are rejected. `--data` is allowed only for `POST`, `PUT`, and `PATCH`. The saved session is sent as the bearer token and is never printed. JSON responses are printed with secret fields replaced by `***` (`signingSecret`, `clientSecret`, `access_token`, `refresh_token`, `token`, `secret`, `password`, and the other write-only channel secrets). A non-JSON body is not printed. HTTP 401 exits 3. Any other non-2xx response exits 4 after the redacted body.

---

### 7.12 `authdog tui`

**Purpose:** Browse organizations, tenants, projects, and environments in a full-screen terminal UI modelled on k9s, built on [zigtui](https://github.com/dbrrt/zigtui).

Opens for `authdog tui`, and for `authdog` without a command when stdin and stdout are both terminals. With `--json`, `--non-interactive`, or a pipe, bare `authdog` prints help and `authdog tui` exits 2.

**API:** `GET /v1/organizations`, `/v1/tenants`, `/v1/tenants/{id}/projects`, `/v1/tenants/{id}/applications/{id}/environments`, `/v1/userinfo`.

**Selection:** saved in `credentials.json` as `current_organization_id`, `current_tenant_id`, `current_application_id`, and `current_environment_id`. It does not touch `.authdog/project.json`. `authdog login` clears it.

**Safety:** secret fields are redacted as in `authdog api`. The session's token is only sent to the `api_origin` it was issued for. Origins must be https, or http on this machine. An expired token is reported as expired, because the API answers it with empty lists.

---

## 8. API mapping summary

Base: `{apiOrigin}/v1` with `Authorization: Bearer {access_token}`.

| CLI need | REST (existing in `services/api`) |
|----------|-----------------------------------|
| Session identity | `GET /userinfo` |
| Tenants | `GET /tenants`, create/update when needed |
| Projects | `GET /tenants/{id}/projects`, `GET /tenants/{tenantId}/applications/{applicationId}` |
| Environments | `…/applications/{applicationId}/environments` |
| OIDC clients / redirects | `oidc-clients`, `environments` redirect URI routes |
| Webhooks | `…/webhooks`, deliveries, rotate-secret, redeliver |
| Impersonation grants | `…/impersonation-grants` |
| Impersonation token | Identity `POST /api/v1/identity/{environmentId}/impersonate` |
| Security / go-live | `…/security/posture`, `…/vanity-domains` |
| OpenAPI | `GET /openapi` |

### 8.1 SDK config REST endpoint (satisfied)

**Shipped:** `GET /v1/tenants/{tenantId}/environments/{environmentId}/sdk-config?projectId={applicationId}` on `api.authdog.com` returns the same aggregate as MCP `getSdkConfig` (public key, recommended OIDC `clientId`, endpoints, env-var hints; no secrets).

**CLI:** `authdog init` loads wiring via this REST route (`src/sdk_config.zig`). OpenAPI contract pin: `platform-next/specs/025-authdog-cli-enhancements/contracts/openapi-sdk-config-pin.json`.

---

## 9. Framework / SDK matrix (init)

Aligned with `@authdog/sdk-snippets` catalog (`express`, `fastapi`, `javascript`, `nextjs`):

| Framework | Package | Env vars |
|-----------|---------|----------|
| nextjs | `@authdog/nextjs` | `NEXT_PUBLIC_PK_AUTHDOG`, `NEXT_PUBLIC_AUTHDOG_CLIENT_ID` |
| javascript / react | `@authdog/javascript` or `@authdog/react` | `PK_AUTHDOG`, `AUTHDOG_CLIENT_ID` |
| express | `@authdog/express` | `PK_AUTHDOG` |
| fastapi | `authdog` (Python) | `PK_AUTHDOG` |

Snippets ship embedded in CLI release artifact (generated in CI from `sdk-snippets` to avoid drift).

---

## 10. Agent / CI mode

- All commands accept `--json` and `--non-interactive`.
- `init --non-interactive` requires tenant/project/environment ids + `--framework` + `--pm`.
- Stable json schema version field on structured output: `{ "schemaVersion": 1, … }`.
- Document prompt recipes in `.cursor/skills/authdog-cli-platform/` (operator flows: init, webhooks, impersonate, deploy).

---

## 11. Phased delivery

| Phase | Scope | Outcome |
|-------|--------|---------|
| **P0** | `api` client, refresh token, `whoami`, `link`, `doctor`, manifest | CLI talks to production API reliably |
| **P1** | `init` (nextjs + express first), SDK REST endpoint in API repo | One-command app bootstrap |
| **P2** | `config pull`, `config diff`, `config patch --dry-run`, `webhooks verify`, `webhooks listen` (poll + `--forward`) | Day-2 dev workflows (025 T017 checkpoint in platform-next `specs/025-authdog-cli-enhancements/contracts/`) |
| **P3** | `impersonate`, `deploy status` | Support & go-live (025 T018) |
| **P4** | `mcp install`, `config patch`, starter templates | MCP install shipped; `config patch` applies session + redirect URIs; starters still open (025 T019) |

---

## 12. Testing

- Unit: parse tests per command (existing `cli.zig` pattern).
- HTTP: mock stub server for API client (Zig tests).
- Integration (optional CI job): `authdog doctor` against staging with secret credentials; no token echo.
- Contract: CI diff CLI pinned paths vs `/v1/openapi` export from `services/api`.

---

## 13. Documentation & install

- User-facing: `README.md` command reference links to this spec.
- Install worker (`install/SPEC.md`) unchanged; optional docs link on `cli.auth.dog`.
- Versioning: continue `release.toml` semver; breaking CLI json schema bumps minor with changelog.

---

## 14. Open questions

1. **Resolved (2026-10-17):** Identity CLI OAuth exposes `start`, `poll`, and `redeem` only. Redeem returns `access_token` and `refresh_token` and does not offer a refresh route. Expired sessions must ask the operator to `login` again (`specs/001-command-fidelity` Wave 2). Do not invent a refresh call.
2. **Resolved:** Webhook signatures use `X-Authdog-Signature: t=<unix>, v1=<hex>` with HMAC-SHA256 over `{t}.{rawBody}`. `webhooks verify` already implements that scheme.
3. `config patch` authorization: which Management scopes are required per sub-resource?
4. Should `init` create a dev environment automatically (`POST …/environments`) or only link existing? Wave 5 links existing environments only.

---

## 15. Cross-repo program (platform-next)

Implementation phases above stay authoritative for **this repo**. Acceptance
criteria, platform API gaps (sdk-config REST, device-grant live bar), and
**Agent Sign-In CLI** (`authdog agent doctor|prove`, device poll, registered
RP helper) are tracked in:

`platform-next/specs/025-authdog-cli-enhancements/` (spec, plan, tasks, research).

Interim Bun scripts live in `platform-next/services/openid-server/scripts/agent-signin-*.ts`
until 025 Wave 1 ships in the Zig binary.

The next CLI program, after 025 waves 1–5, is
[`specs/001-command-fidelity/`](specs/001-command-fidelity/spec.md): ten
waves that make the shipped commands safe and complete (MCP merge,
session expiry, config diff and patch, init files, framework install,
webhook forward honesty, impersonation, deploy checklist, contract tests).
