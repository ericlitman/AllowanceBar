# Allowance Bar — Agent Context

macOS menu bar app (SwiftUI, Swift Package, macOS 14+) showing AI coding usage
limits for Codex, Cursor, Claude Code, Gemini, Muse Code, Claude API reporting (multiple accounts each),
every CLIProxyAPI login (Claude, Codex, Antigravity, Gemini), and
pay-as-you-go balances for OpenRouter, DeepSeek, Kimi, Z.ai, and Venice.
Public repo: https://github.com/gilitos92/AllowanceBar, a fork of
https://github.com/fdtorres1/AgentMeter (MIT; remote `origin` = this
repo; upstream has no remote). Rebranded to Allowance Bar at 2.0.0 (bundle ID
`com.ggv.AllowanceBar`, URL scheme `allowancebar://`, CLI `allowancebar`).
Source folders, Swift targets/modules, and type names deliberately keep the
`AgentMeter` naming to ease upstream merges; only user-facing names changed.
Test suite: `swift test`.

**If `HANDOFF.md` exists in the repo root, read it first.** It is the
gitignored, machine-local session handoff (current state, pending work,
announcement drafts, environment specifics) and complements this file.

## Architecture

- One file per provider in `Sources/AgentMeter/Providers/`, each implementing
  the `UsageProvider` protocol (`id`, `displayName`, `shortCode`, `isDetected`,
  `fetch() -> ProviderUsage`, optional `assessCredential()`,
  `credentialHelpText`, `apiKeyPlaceholder`, `dashboardURL`). Built by
  `UsageStore.defaultProviders(extraAccounts:)` — the list is DYNAMIC: extra
  accounts (`ProviderAccountConfig.makeProvider()`, id `<base>:<uuid>`) are
  inserted after their base provider, and `UsageStore.rebuildProviders()` runs
  when `SettingsStore.extraAccounts` changes. `ProviderAccountSupport` says
  how each base provider's accounts work: `.folder` (another tool's login in
  its own folder: `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `GEMINI_CLI_HOME`, Cursor
  `--user-data-dir`; with login command and `~/.<tool>-*` discovery) or
  `.apiKey` (Keychain item `apikey.<id>` follows the account's id). Use
  `ProviderAccountConfig.baseProviderID(of:)` for per-provider branching
  (badge colors etc.). Every base provider must support accounts (tested).
- `UsageStore` (@MainActor ObservableObject): per-provider `ProviderState`
  (`loading`/`ready`/`stale`/`error`), refresh timer, `DispatchSource` file
  watcher on the newest Codex session file, wake/credential-change observers,
  menu bar title/entries + spoken `menuBarAccessibilityDescription`, and the
  post-refresh `StatusSnapshotWriter` call.
- `SettingsStore` (UserDefaults): per-provider visibility (`auto`/`on`/`off`;
  `auto` = show only when `isDetected`), refresh interval (30s/1m/5m),
  notifications + thresholds, count direction, reset-time style, menu bar
  style (full/compact/icon), `agentAccessEnabled`, `extraAccounts`
  (`[ProviderAccountConfig]`, JSON key `providerExtraAccounts`; migrated from
  and still mirrored to the Codex-only `codexExtraAccounts` key so
  downgrades keep Codex accounts), `subscriptionRenewals`
  (`[providerID: SubscriptionRenewal]`, JSON).
- UI ("Glass Modules" design, shared styles in `GlassStyle.swift`):
  `MenuContent` (dropdown with a display-bounded scrolling provider list
  and a fixed footer; short lists shrink to their content); provider
  modules live in `ProviderUsageSections.swift` (`ProviderModule`; a
  provider's accounts share one module via `ProviderGroup`) and are shared
  with `UsageDetailsView`, the ⌘D / `allowancebar://details` window with
  full, mini, nano and vertical nano views (`UsageDetailsMode`; the
  vertical nano symbol is the nano one turned 90°; saved as
  `usageDetailsNano` + `usageDetailsNanoVertical`). Vertical nano stacks
  each account (`NanoMeterStack`, `store.nanoMeterEntries`, one vertical
  `UsageMeterBar` per limit). Only the user's choice of view sets the
  layout: dropping the panel at a screen edge changes nothing (automatic
  edge switching and snapping were tried and rejected). While nano, the
  window keeps its bottom edge and the side edge of the screen half it
  sits in (chosen on moves, not resizes, so switching views never drifts
  it) and keeps ≥ 40 pt on screen. `SettingsWindow` (tabbed
  Settings: General / Providers / Display / Alerts / Agents) draws its own
  cards with `SettingsCards.swift` instead of grouped forms; the Providers
  pane lists providers beside one page per provider, with account sheets
  and account discovery (`~/.<tool>-*` homes). `AboutWindow`. Menu bar
  title is a rendered `NSImage` (`MenuBarTitleRenderer`) with an
  `accessibilityDescription`.
- macOS 26+ layout gotchas: a `.sidebar` List in Settings becomes the
  window's sidebar, and on macOS 27.2 panes run under the translucent title
  bar, where each scroll view's top edge effect shows on toolbar hover, so
  the Providers pane uses one full-width scroll view with the list floating
  over it. A titled window with a toolbar can't be shorter than 52 pt, so
  the nano view detaches the toolbar.
- Cross-cutting: `CredentialAssessment` (key-type detection + plain-language
  explainers), `UsageMeterSeverity` (shared 60/85% thresholds, symbols,
  spoken qualifiers), `NotificationManager` (`ThresholdTracker`,
  `RenewalTracker`), `SubscriptionRenewal` (anniversary math; billing dates
  are NEVER merged with usage windows), `ErrorRedaction`, `Diagnostics`,
  `DebugLog` (`ALLOWANCEBAR_DEBUG=1` stderr tracing; never credentials).
- Agent/CLI interface (v1.9.0): opt-in `status.json` snapshot in Application
  Support written by `StatusSnapshotWriter` after each refresh; shared schema
  lives in the `AgentMeterStatusKit` library target; target `agentmeter-cli`
  builds the read-only executable product `allowancebar-cli`, installed as
  `Contents/Helpers/allowancebar`. The app binary is product `AllowanceBar`
  (target `AgentMeter`). GOTCHA: the CLI product MUST keep its `-cli` suffix
  and ship in `Helpers/` — "allowancebar" and "AllowanceBar" clobber each
  other on case-insensitive APFS (both in `.build/release/` and in
  `Contents/MacOS/`). Schema doc:
  docs/AGENT_INTERFACE.md (additive changes only within schemaVersion 1).
  `allowancebar skill` prints `docs/agent-skill/SKILL.md`, embedded as
  `AgentSkill.markdown` — a test enforces byte identity, so edit the .md and
  regenerate the Swift constant together (see Conventions).

## Provider data sources (validated formats)

- **Codex** (v1.11.0+): primary source is the Codex CLI app-server protocol.
  `CodexAppServerClient` spawns `codex app-server` (resolved from
  /opt/homebrew/bin, /usr/local/bin, ~/.local/bin, PATH, then `zsh -lc`),
  speaks newline-delimited JSON-RPC over stdio: `initialize` (clientInfo) →
  `initialized` notification → `account/read` (`{account:{email,planType}}`
  or `account:null`) → `account/rateLimits/read` (`rateLimits.primary/
  secondary{usedPercent,windowDurationMins,resetsAt(epoch s)}`, `credits`,
  `planType`; error "authentication required" when signed out). Pipelining
  all four lines up front is fine; skip lines without our ids. ~1 s round
  trip; process is terminated afterwards — never persistent. Polled at most
  every 5 min per account (`CodexAppServerClient.pollInterval`), cached in
  `CodexAccountCache`. Extra accounts = `ProviderAccountConfig` entries with base
  `codex` in `SettingsStore.extraAccounts`, each with its own `CODEX_HOME`; the
  user signs in via `mkdir -p <home> && CODEX_HOME=<home> codex login` (Codex refuses a nonexistent CODEX_HOME) — Allowance Bar never logs
  in or reads auth.json. The protocol has NO account-switch method;
  `~/.codex/accounts.json` is written by the Codex desktop app only.
  FALLBACK (primary account only): parse newest
  `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` backwards for the last
  `rate_limits` snapshot (`primary`/`secondary`, `used_percent`, `resets_at`,
  `plan_type`); also preferred when its timestamp is newer than the cache.
  `allowancebar` tracing: `ALLOWANCEBAR_DEBUG=1` (DebugLog) prints structural
  info to stderr — NOTE: when launched directly from a shell (not via `open`)
  the initial refresh may not complete; test with `open`.
- **Cursor**: reads `cursorAuth/accessToken` from
  `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
  (SQLite, read-only, queried in place — the DB is multi-GB, do not copy it).
  Cookie is `WorkosCursorSessionToken=<jwt-sub>::<token>` (percent-encoded);
  the `sub` claim MUST come from the JWT payload — the short `userId` from
  `~/.cursor/cli-config.json` only works on the legacy `/api/usage` endpoint,
  not `GET https://cursor.com/api/usage-summary`. Summary has
  `individualUsage.plan.{totalPercentUsed,autoPercentUsed,apiPercentUsed}`,
  with fallbacks to `individualUsage.overall` and `teamUsage.pooled`
  (used/limit cents) for team/enterprise accounts.
- **Claude**: OAuth creds from `~/.claude/.credentials.json`, falling back to
  Keychain item `Claude Code-credentials` via `/usr/bin/security
  find-generic-password` (`ClaudeKeychainReader`, five-second timeout,
  cancellable, stdout held in memory only). Direct Security.framework secret
  reads are avoided: Claude renewals can reset the app's partition grant even
  while its trusted-app entry remains. Detection is a metadata-only,
  no-interaction Security.framework query. `expiresAt` is in **milliseconds**.
  Usage: `GET https://api.anthropic.com/api/oauth/usage` with
  `anthropic-beta: oauth-2025-04-20` and a `claude-code/x.y.z` User-Agent;
  windows `five_hour`/`seven_day`/`seven_day_opus` with `utilization` percent
  and `resets_at` ISO8601, plus `limits[]`: each `kind: "weekly_scoped"`
  entry (`percent` 0-100, `resets_at` ISO8601 or epoch s,
  `scope.model.display_name`) is a model's own weekly limit, shown as
  "Weekly (Fable)" / short "Fable" (format from T3 Code's
  `cliproxyApi.ts` and Claude Code's `/usage`). NEVER refresh these tokens: rotating them in memory
  revokes Claude Code's saved refresh token and signs the user out. When they
  have expired, show `refreshRequired` and ask the user to run Claude Code.
  Extra accounts (`CLAUDE_CONFIG_DIR=<dir>`): `<dir>/.credentials.json`, then
  Keychain item `Claude Code-credentials-<first 8 hex of SHA-256(dir path)>`
  (undocumented Claude Code naming; `ClaudeProvider.keychainService`).
  CLIProxyAPI fallback (`CLIProxyClient.swift`): when the local token is
  missing/expired (or gets 401) and a management key is saved (Keychain
  `cliproxy.managementKey`, address in defaults `cliProxyURL`), `GET
  /v8/management/credentials` lists logins. Only HTTP 404 falls back to
  `GET /v0/management/auth-files`. Each account keeps its management version
  for `POST /v8/management/requests/api-call` or `POST /v0/management/api-call`
  with `auth_index` and header `Authorization: Bearer $TOKEN$`. The proxy
  substitutes the token and returns `{status_code, body}`, so no Claude
  token reaches the app.
  Login match: `cliProxyClaudeEmails[providerID]`, else
  `<config dir>/.claude.json` `oauthAccount.emailAddress`. Remote proxies need
  `management.allow-remote: true` (403 "remote management disabled"). Plain
  http only to loopback or `*.ts.net` (never raw 100.x: carrier-grade NAT).
  The proxy bans an IP for 30 min after 5 bad keys, so `CLIProxyAccountCache`
  stops after `invalidKey` until address/key change, waits out
  `tooManyAttempts`, and shares one login list per refresh.
  Rate limits (v2.9.2, `ClaudeRateLimitGate`): after a 429 on usage or
  profile, a Claude account (key `account|<email>`, shared by its local and
  proxy rows; without an email `local|<id>` or `proxy|<identity>|
  <auth_index>`) sends nothing to Anthropic until `Retry-After` (60 s–1 h;
  the proxy passes upstream headers in `api-call`'s `header`), else 5 min
  doubling to 30 min; forced refreshes wait too; a 200 resets it. A 403
  whose body is `permission_error` (Anthropic refuses the usage of an
  account without a paid plan, then answers hour-long 429s) waits 6 h
  (`usageUnavailable`). The Claude plan lookup through the proxy runs
  BEFORE the usage request (cached 6 h), never alongside it: a profile
  that says free (`ClaudeProvider.freePlan`) skips the usage request and
  shows `ProviderUsage.note` instead (free accounts can't run
  Claude Code either: 403 `oauth_not_allowed_for_organization`), unless
  the proxy has fresh header numbers for it (then the plan is out of
  date); Refresh re-asks a cached free plan. The profile names the plan
  of an expired local login; a valid one's saved `subscriptionType`
  still counts. `ClaudeUsageRequests` (key `account|<email>`) shares one
  proxied request in flight, and its answer for 2 min unless forced,
  between an account's proxy row and its expired local row. Requests
  with this Mac's own token stay apart, so a proxy-only failure never
  reaches a row whose own login works.
- **CLIProxyAPI rows** (v2.7.0, `CLIProxyAccountProvider.swift`): every
  enabled `claude`/`codex`/`antigravity`/`agy-pool`/`gemini-cli` login
  becomes a row with id `<base>:proxy-<12 hex of SHA-256(kind, email,
  gemini project, codex workspace id)>` (`CLIProxyLoginKey`; one email can
  have a personal and a team ChatGPT workspace), saved in defaults
  `cliProxyLogins`. `UsageStore.refresh` syncs that list next to the
  fetches (a slow proxy never delays other rows), rebuilds the rows when it
  changes, then fetches the new ones; injected provider lists (tests) never
  sync.
  Antigravity logins with `quota_plugin_id` use `GET
  /v8/management/plugins/<id>/quota?auth_index=<index>` and take precedence
  over native logins with the same email. Never ask Google for quota or a
  plan for `agy-pool`, even when the plugin ID is missing.
  Native requests use `api-call` with `$TOKEN$`. Codex `GET
  chatgpt.com/backend-api/wham/usage` (+ `Chatgpt-Account-Id` from the
  list's decoded `id_token` claims; `rate_limit.primary_window/
  secondary_window{used_percent, limit_window_seconds, reset_at s}`);
  Antigravity `POST .../v1internal:retrieveUserQuotaSummary` `{"project"}`
  on three hosts in turn (`groups[].buckets[]{window 5h/weekly,
  remainingFraction, resetTime}`); Gemini `retrieveUserQuota`. Plans
  (v2.9.1, `CLIProxyClient.plan(for:)`, best effort, run with `async let`
  next to the usage request, 8 s timeout, `CLIProxyPlanCache`: 6 h,
  failures retried after 15 min, last plan kept; the lookup runs in its own
  `Task`, shared while in flight, so a cancelled caller still caches it): Claude `GET
  api.anthropic.com/api/oauth/profile` (order from the Management Center's
  `claude/data.ts`: active `claude_team` org → `has_claude_max` →
  `has_claude_pro` → `organization_type` minus `claude_` → both flags false
  = free; mapped to Claude Code's `subscriptionType` words); Gemini
  `loadCodeAssist` with the login's project (`cloudaicompanionProject` +
  `metadata.duetProject`); Antigravity `daily-cloudcode-pa…:loadCodeAssist`
  `{"metadata":{"ideType":"ANTIGRAVITY"}}` (Management Center's
  `antigravitySubscription.ts`); Codex from the login list. Google tiers:
  `GeminiProvider.tierName` shows `paidTier` before `currentTier` (Pro/Ultra
  report a free current tier), using Google's `name`, like gemini-cli
  `setup.ts`; ids only as fallback. Formats copied
  from CLIProxyAPI's Management Center (`src/features/quota/providers`).
  Never download auth files (they hold tokens). `CLIProxyUsageCache` reuses
  a row's answer for 2 min unless forced. Dedupe: a proxy row on Auto hides
  while a shown local account of the same base reports the same
  `ProviderUsage.accountEmail` (Claude `.claude.json`, Codex app-server,
  Gemini `google_accounts.json`) and, for Codex, the same plan when both are
  known; never when several proxy logins fit one local account; remembered in defaults
  `cliProxyLocalAccountEmails` for the loading phase; a local error, or
  stale for over 10 min (`localFailureGrace`), shows the proxy row.
  Proxy numbers first (`ClaudeProxyQuota`): the login list carries each Claude
  login's `quota{observed_at, signals}` — the `anthropic-ratelimit-unified-
  {5h,7d}-{utilization (0..1), reset (epoch s), status}` headers of its last
  proxied message, kept in the proxy's memory only (lost on restart; none
  until a message passes). Younger than 15 min (`maxAge`), they replace the
  usage request for proxy rows AND for local Claude rows whose login is on
  the proxy (`ClaudeProvider.proxyNumbers`, which waits at most 3 s for the
  list via `Deadline`, then falls through to the local token). `asOf` =
  `observed_at`; `rejected` = 100%; a passed reset = 0% and no reset. No
  Opus window from headers. Fable's weekly limit is the `7d_oi` headers
  (Claude Code's `seven_day_overage_included`, "Fable limit"), present
  only on some replies (an Opus-only stretch left them out), so
  `ClaudeModelLimitMemory` keeps each account's per-model windows from its
  last usage answer (keyed by the proxy login's email) and adds them;
  header numbers ask the usage endpoint when that answer is missing or
  older than 15 min, and are kept if the request fails (next try in
  15 min; remembered limits older than 15 min date the row's `asOf` back
  to their answer). The `7d_oi` window takes the remembered Fable model's name. `api-call` itself has no cache: every relayed
  request reaches Anthropic and counts toward the account's limit. A local
  Claude row that falls back to the proxy keeps its answer in
  `ClaudeUsageRequests` (2 min, shared with the account's proxy row)
  unless forced, like proxy rows.
- **Claude API** (`claude-api`, v1.12.0): separate from subscription Claude.
  Keychain API key must have organization reporting access. Read-only GET
  `/v1/organizations/cost_report` and `/v1/organizations/usage_report/messages`
  return organization-wide UTC monthly spend and token categories. Costs are
  decimal-string cents; convert to USD. Daily report end is next UTC midnight
  to include today's partial bucket. Paginate both reports. Cache for five
  minutes (60-second failure cooldown), keyed by credential digest and month;
  explicit menu/CLI refresh bypasses successful cached reports. Concurrent
  refreshes share a request; failed refreshes cannot reuse an old cached success.
  Actual coverage `periodEnd` comes from returned bucket ends, capped at fetch
  time, using the older of cost and token coverage. API `asOf` is last checked;
  do not claim the current day is reported just because a fetch succeeded.
  do not log keys or response bodies. No public prepaid-credit endpoint:
  explicitly unavailable plus billing link, never an estimated balance.
  `ProviderUsage.apiUsage` holds the detail; `.spent` balance supports menu
  summaries and old CLI readers. Key changes clear state and ignore old fetches.
- **Gemini**: OAuth creds from `~/.gemini/oauth_creds.json` (`expiry_date` in
  ms). Refresh via `oauth2.googleapis.com/token` with the Gemini CLI's public
  installed-app client (constants in `GeminiProvider`, split into string
  fragments only so GitHub secret scanning doesn't false-positive — Google
  documents installed-app secrets as non-confidential). Quota: POST
  `https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota` (body
  `{"project": id}` when `:loadCodeAssist` returns one); buckets have
  `modelId`, `remainingFraction` (0..1 remaining, invert for used), `resetTime`.
  Extra accounts: `GEMINI_CLI_HOME=<dir>` moves the whole `.gemini` folder to
  `<dir>/.gemini/oauth_creds.json` (gemini-cli `packages/core/src/utils/paths.ts`).
- **Muse Code** (`muse`, Meta): `MuseServeClient` spawns `muse serve
  --no-session-log` (resolved via `CommandLocator`, like Codex) with cwd in
  the temp folder and speaks MSP, newline-delimited JSON-RPC 2.0 (schema:
  github.com/meta-models/muse-code-sdk `schema/msp`). The host REJECTS
  requests sent before `initialize` is answered (no pipelining), and
  `clientInfo.name` must match `^[a-z0-9_]+$`. `initialize` asks
  `capabilities.experimentalApi`; then `initialized`, experimental
  `account/read` (`state` loggedOut/apiKey/envKey/accountLogin, `label`)
  and experimental `usage/refresh` (`{usage{observedAtMs, tier,
  window{usedPercent, resetsAtMs, windowDurationMins}, weekly{usedPercent,
  resetsAtMs}}, tierName, subscriptionActive}`; error kinds
  `usageRefreshUnavailable` -32081 = no Meta-account login,
  `usageRefreshRateLimited` -32080 with `retryAfterMs`, one refresh per
  host per 60 s, `usageRefreshFailed` -32082 whose `data.failureKind`
  (credential_rejected, payment_subscription_required, onboarding,
  age_requirement, transient, terminal) is the branch point, never
  `message`). Stable `usage/read` is useless here: a new host returns
  `{}`. No prompt is spent. Polled every 5 min, cached in `MuseUsageCache`;
  failures are remembered too (`MuseServeClient.retryInterval`: 5 min for
  states only the user can change, else 1 min) so an API-key login does
  not start `muse serve` on every refresh.
  `META_API_KEY` is removed from the child's environment. Detection:
  `~/.config/muse/auth.json` (the login itself is in Keychain item
  `ai.meta.dev.credentials`, account `meta`, read only by Muse Code).
  Extra accounts: folder = `XDG_CONFIG_HOME`, PLUS
  `TBH_CREDENTIAL_BACKEND=file` (undocumented): the Keychain item is shared
  by every folder, and `muse` run without that variable MOVES a folder's
  file login into it, replacing the default login. `MuseServeClient.
  environment` sets both. Pay-as-you-go API keys have no balance endpoint.

## Ground rules (project's core promise — do not violate)

- Credentials are read fresh from the other apps' own stores on each refresh,
  never written to disk, never logged, never sent anywhere except that
  provider's own API. Refreshed tokens live in memory only.
- `isDetected` must be cheap and prompt-free: file existence only. No Keychain
  reads (prompts), no network. (Claude's Keychain check uses
  `SecItemCopyMatching` without returning data, which does not prompt.)
- No analytics/telemetry, no third-party dependencies.
- Reading the desktop app containers (Claude.app cookies, Gemini.app auth blob)
  was considered and REJECTED: values are AES-encrypted via Keychain
  "Safe Storage" keys; decrypting them is fragile and trust-damaging. The CLI
  credential files are the intended source.

## Build / test

```bash
swift build                 # NOTE: run outside the tool sandbox; SwiftPM's own
                            # sandbox conflicts and errors with "sandbox_apply:
                            # Operation not permitted". Use full permissions.
swift test                  # live-network tests are opt-in via env
                            # (CURSOR_LIVE_TEST=1) and skip by default.
scripts/bundle.sh [--install]   # builds "Allowance Bar.app"; Developer ID signed
                                # (needs the network for the timestamp) when
                                # that identity is in the keychain, else ad-hoc
```

- `bundle.sh` passes the SDK version to the linker (`-platform_version macos
  14.0 <SDK>`). Without it SwiftPM records SDK 14.0, and macOS runs the app
  in compatibility mode with the pre-macOS 26 controls. Check with
  `otool -l "Allowance Bar.app/Contents/MacOS/AllowanceBar" | grep -A4
  LC_BUILD_VERSION` (`sdk` should match `xcrun --show-sdk-version`).
- There is no GitHub Actions CI. Before merging, run `swift build` and
  `swift test` locally; nothing else checks that a pushed branch builds.
- There is no release workflow: releases are cut LOCALLY (see runbook below).
- Every build is signed with the hardened runtime (blocks `DYLD_*` code
  injection that would inherit the app's Keychain access). Releases (and
  local `bundle.sh` builds when the identity is in the keychain) use the
  Developer ID Application certificate, team `GC28C3K5G9`, with a secure
  timestamp and no entitlements. The team ID gives Keychain items the stable
  partition `teamid:GC28C3K5G9`; a certificate without a team ID (the old
  self-signed GGV, used up to 2.9.2, or ad-hoc) gets one `cdhash:` per build,
  which re-prompted after every build or update. Ad-hoc builds add
  `Resources/AllowanceBar.entitlements` (disable-library-validation) so
  Sparkle loads.

## Release runbook (the actual, tested end-to-end flow)

Releases are cut locally. Full detail in [docs/RELEASING.md](docs/RELEASING.md).

This repo is public: never write where credentials or their backups are
kept (vaults, item names, keychain accounts, profile names, which machine
holds them) into tracked files, commits, PRs or release notes. That belongs
in `HANDOFF.md` (gitignored) or the maintainer's private notes.

Credentials (do NOT prompt for them; never print them):
- Signing identity: the Developer ID Application identity of team
  `GC28C3K5G9`; `scripts/signing-identity.sh` finds it by team.
  `release.sh` refuses any other identity.
- Notarization: a notarytool keychain profile (App Store Connect API key,
  Developer role); reuse the existing one, don't create another.
- Sparkle EdDSA key: in the release Mac's keychain. NEVER change it together
  with the signing certificate: Sparkle accepts an update when either the
  EdDSA signature or the code signature matches the installed app.
- `release.sh` reads `NOTARY_PROFILE` and `SPARKLE_ACCOUNT` from the
  environment or `~/.config/allowancebar/release.env` (outside the repo).
- Never sign public builds with the Apple Development certificate: it is
  for testing, not distribution.

Steps (bump `X.Y.Z`, keep `CHANGELOG.md` updated first):
1. Branch `Release-X.Y.Z` from `Development`, commit "Prepare Allowance Bar
   X.Y.Z release", merge `--no-ff` into `main` and `Development`.
2. `ALLOWANCEBAR_VERSION=X.Y.Z scripts/release.sh` — builds, signs with
   Developer ID (inside-out incl. Sparkle), notarizes and staples, zips
   `AllowanceBar.zip`, verifies the unzipped copy ("Notarized Developer
   ID"), then writes a signed `appcast.xml`.
3. `git tag vX.Y.Z` on `main`; `git push origin main Development vX.Y.Z`.
4. `gh release create vX.Y.Z AllowanceBar.zip appcast.xml -R gilitos92/AllowanceBar
   --title "Allowance Bar X.Y.Z" --notes ...` — BOTH assets; the app's
   SUFeedURL is `releases/latest/download/appcast.xml`. Notes say the
   build is Developer ID signed and notarized.
5. Install locally to verify (`cp -R "Allowance Bar.app" /Applications/`).

Gotchas:
- `generate_appcast` or `codesign` may trigger a Keychain prompt for the
  Sparkle or Developer ID key. Approve with "Always Allow".
- `appcast.xml` and `AllowanceBar.zip` are gitignored (release assets only).
  The old `AgentMeter.zip` is still tracked (historical); leave it alone.
- `.build/`, `*.app/`, `HANDOFF.md` are gitignored.
- Running the app binary directly from a shell (for `ALLOWANCEBAR_DEBUG`) can
  leave the initial refresh incomplete; verify behavior with `open`.

## Conventions

- Keep PR titles human-readable; they show up in the repo history.
- Public issue tracking only (no Discussions).
- Avoid rewriting history (the upstream history was recreated once to strip a
  secret-scanner false positive).
- Localization: every user-facing string goes through `L()` and gets en + es
  entries in `Sources/AgentMeter/Resources/Localizable.xcstrings`; then run
  `xcrun xcstringstool compile Sources/AgentMeter/Resources/Localizable.xcstrings
  --output-directory Sources/AgentMeter/Resources` (bundle.sh does this too).
  CLI output and docs are English-only.
- App icon: `Resources/AppIcon.svg` is canonical (drawn for Allowance Bar;
  never reuse AgentMeter artwork). After editing it run `scripts/make-icon.sh`
  (needs `brew install librsvg`) to regenerate `AppIcon.icns` and
  `AppIcon-source.png`.
- Agent skill: `docs/agent-skill/SKILL.md` is canonical; after editing it,
  regenerate `Sources/AgentMeterStatusKit/AgentSkill.swift` so the raw-string
  constant is byte-identical (`AgentSkillTests` fails otherwise).
- Snapshot schema (`AgentMeterStatusKit`): additive optional fields only
  within `schemaVersion` 1; update docs/AGENT_INTERFACE.md tables and the
  fixture test in the same change.
- Accessibility: every new meter/row is one accessibility element with a
  label + value; severity carries VoiceOver qualifiers and shows warning/critical
  symbols when macOS Differentiate Without Color is enabled (`UsageMeterSeverity`);
  state changes post `AccessibilityNotification.Announcement`.
- Delegation pattern that has worked: spec bounded implementation tasks to a
  subagent, then review every diff, run the suite, and live-test against the
  installed app before releasing. Subagents sometimes create a stray branch
  at HEAD — `git checkout main` carries the working tree back.
