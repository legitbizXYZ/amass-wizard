# amass-wizard

[![ci](https://github.com/legitbizXYZ/amass-wizard/actions/workflows/ci.yml/badge.svg)](https://github.com/legitbizXYZ/amass-wizard/actions/workflows/ci.yml)
[![aur](https://img.shields.io/aur/version/amass-wizard?color=10b981&labelColor=050505)](https://aur.archlinux.org/packages/amass-wizard)
![shell](https://img.shields.io/badge/bash-3.2%2B-050505?logo=gnubash&logoColor=10b981)
![license](https://img.shields.io/badge/license-MIT-050505)
[![legit{biz}](https://img.shields.io/badge/legit%7Bbiz%7D-%E2%80%94research-10b981?labelColor=050505)](https://research.legitbiz.xyz)

Interactive install, credential import, & live-validation wizard for **OWASP Amass v5**.

Amass v5.1.3's sample `datasources.yaml` lists 38 sources, but **only 8 of them have a plugin that reads your key**. Aviato and Prospeo also read keys but aren't in the sample. **Of those 10, 3 have shut down or removed the API that Amass calls.** Amass accepts the rest without a warning. `amass-wizard` shows which keys your installed Amass uses, explains what each source is good for, and gets you to a verified setup in minutes.

## Which keys does Amass v5 use?

| | Sources |
|---|---|
| **Used by v5.1.3** | Chaos, VirusTotal, SecurityTrails, LeakIX, DNSRepo, ZETAlytics, Aviato |
| **Read, but the service is gone** | BinaryEdge, PassiveTotal, Prospeo |
| **Queried, but the key is ignored** | HackerTarget |
| **In development upstream** | Shodan, Censys, IPinfo, FOFA, ZoomEye |
| **Not used** | The other 34, including GitHub, GitLab, URLScan and AlienVault. They worked in v4.2.0. |

The wizard's catalog has 50 sources: the 48 in Amass v4.2.0's sample file, plus Aviato and Prospeo. The v5 rewrite removed the v4 source scripts, and most have not been rebuilt. This table was checked against the source code on 2026-12-21. The wizard reads the plugin list from your installed Amass, so its answer follows your version when you upgrade. If it can't read the list, it says so and assumes v5.1.3.

---

## What's New in This Update

- **Source details (`--info NAME`):** What each source is, what it's best for, its limits, and whether your Amass uses it. The same details appear before each key prompt.
- **Honest status (`--check`, `--list`):** Keys that Amass uses are shown separately from keys that are saved but do nothing.
- **Free-Tier Quickstart (`--free`) & Catalog Tiers:** Every data source is now tagged (`[FREE ★]`, `[FREEMIUM]`, `[PAID]`, `[RETIRED]`) and the quickstart begins with the free sources your Amass uses. The other free ones are optional.
- **One-Command Key Import (`--import`):** Automatically discovers, deduplicates, and imports existing keys from **`subfinder`**, **`uncover`**, **`bbot`**, **`theHarvester`**, and standard **environment variables** (`SHODAN_API_KEY`, `GITHUB_TOKEN`, `PDCP_API_KEY`, etc.)—including stripping host prefixes (e.g. `2.intelx.io:key`) and splitting `email:key` pairs.
- **Parallel Live Verification (`--verify`) Across 22 APIs + Quota Readouts:** Expanded live validation from 7 → **22 sources**, executed **in parallel**, with plan/credit telemetry (remaining searches, credits, `@username`) and accurate separation between bad keys (`401`/`403` + HTTP-200 JSON error payloads) and transient rate limits (`429`/`5xx`/timeouts).
- **Multi-Key Rate-Limit Rotation:** Add multiple keys per source (`[a]dd another key` → `account1`, `account2`, `account3`, ...) so Amass can use more than one key on rate-limited APIs like VirusTotal.
- **Scope Blacklists & Live Amass v5 Smoke Test:** Manage both in-scope root domains (`scope.domains`) and out-of-scope blacklisted subdomains (`scope.blacklist`), plus run an optional 60-second passive smoke test against `owasp.org` using Amass v5 (`amass enum` + `amass subs`).
- **Hardened Security & Fresh-Install Bootstrap:** Auto-creates `{config,datasources}.yaml` in amass's own config directory (`~/.config/amass` on Linux, `~/Library/Application Support/amass` on macOS; `chmod 700`/`600` via `umask 077`), auto-wires `options.datasources: "./datasources.yaml"`, keeps secrets out of `ps` process arguments (`curl -K -` stdin + env-scoped `yq strenv()`), ignores `apikey: null` template placeholders, and ships with an offline mock-HTTP + Bash 3.2/5.x test suite (`tests/test_wizard.sh`) and GitHub Actions CI.

---

## Install

### Homebrew (recommended — auto-installs `amass`, `yq`, and `jq`)
```bash
brew install legitbizXYZ/tap/amass-wizard
amass-wizard --free
```

### Arch Linux (AUR)
```bash
yay -S amass-wizard
```

### One-line run / install
```bash
# run interactively
curl -fsSL https://research.legitbiz.xyz/amass_wizard.sh | bash

# or pass flags directly (e.g. --free, --import, --verify)
curl -fsSL https://research.legitbiz.xyz/amass_wizard.sh | bash -s -- --free

# or install to ~/.local/bin
curl -fsSL https://research.legitbiz.xyz/amass_wizard.sh -o ~/.local/bin/amass-wizard && chmod +x ~/.local/bin/amass-wizard
```

### From source
```bash
git clone https://github.com/legitbizXYZ/amass-wizard
cd amass-wizard
chmod +x amass_wizard.sh
# optional: expose on PATH
ln -sf "$PWD/amass_wizard.sh" ~/.local/bin/amass-wizard
```

### Requirements
- **Amass v5** (`brew install amass`, or `go install -v github.com/owasp-amass/amass/v5/cmd/amass@master`)
- **yq** (`mikefarah/yq` v4) — `brew install yq` — required for safe YAML merges
- `curl`, `jq` — for live API key validation and quota extraction
- macOS (`open`) or Linux (`xdg-open`) for opening signup URLs in your browser

---

## Usage

```bash
./amass_wizard.sh              # interactive main menu
./amass_wizard.sh --free       # walk the free sources your Amass uses
./amass_wizard.sh --import     # import keys from subfinder/uncover/bbot/theHarvester/env
./amass_wizard.sh --import -y  # non-interactive import (auto-confirm)
./amass_wizard.sh --verify     # parallel live health & quota check on all saved keys
./amass_wizard.sh --list       # show all 50 sources, grouped by what your Amass uses
./amass_wizard.sh --info shodan  # what a source does, its strengths, and its limits
./amass_wizard.sh --check      # status & masked credential summary
```

Inside the interactive API-keys menu (`3) Configure data source API keys`):

- **`free`** — walk the free sources your Amass uses, then offer the rest
- **`import`** — scan recon tools & env vars and merge newly discovered keys
- **`verify`** — run parallel live checks across all configured credentials
- **`list`** — display all 50 sources, grouped by what your Amass uses
- **`info <name>`** — show what a source does, its strengths, and its limits
- **`<source name>`** — e.g. `shodan` or `GitHub` (case-insensitive) — configure, `[a]dd` a rotation key, `[r]eplace`, or `[d]elete`
- **`all`** — walk the sources your Amass uses, then offer the rest
- **`done`** — return to main menu

---

## Live API Validation (22 Sources)

Before saving (and whenever you run `--verify`), `amass-wizard` probes these 22 APIs—catching typos, revoked keys, and APIs that return `200 OK` with an embedded JSON error object:

| Source | Live Probe | Telemetry Extracted |
|---|---|---|
| **Shodan** | `GET /api-info` | Plan name & remaining query credits |
| **Censys** | `GET /v3/global/asset/host/8.8.8.8` (Platform v3 Bearer PAT) | Validated status |
| **GitHub** | `GET /user` | `@login` handle |
| **GitLab** | `GET /api/v4/user` | `@username` handle |
| **Chaos** | `GET /dns/example.com/subdomains` | Validated status |
| **URLScan** | `GET /user/quotas` | Remaining daily searches |
| **VirusTotal** | `GET /api/v3/users/{key}` | Daily API request usage/allowance |
| **AlienVault** | `GET /api/v1/users/me` | `@username` handle |
| **SecurityTrails** | `GET /v1/ping` | Validated status |
| **Hunter** | `GET /v2/account` | Plan name & searches left |
| **IPinfo** | `GET /me` | Remaining monthly requests |
| **FullHunt** | `GET /api/v1/auth/status` | Remaining credits |
| **LeakIX** | `GET /api/subdomains/example.com` | Validated status |
| **Netlas** | `GET /api/users/current/` | Validated status |
| **IPdata** | `GET /?api-key=...` | Validated status |
| **WhoisXMLAPI** | `GET /user-service/account-balance` | Credit balance |
| **BeVigil** | `GET /api/example.com/subdomains/` | Validated status |
| **ONYPHE** | `GET /api/v2/user` (checks `.error == 0`) | Remaining credits |
| **FOFA** | `GET /api/v1/info/my` (checks `.error == false`) | `@username` handle |
| **Quake** | `GET /api/v3/user/info` (checks `.code == 0`) | Credit balance |
| **BinaryEdge** | `GET /v2/user/subscription` | Requests left |
| **BuiltWith** | `GET /usagev2/api.json` (checks `.Errors` empty) | Remaining lookups |

All other sources save cleanly with `no online check available`.

---

## Automatic Key Import (`--import`)

`./amass_wizard.sh --import` checks the following locations (deduplicating against keys already in `datasources.yaml` and preserving multi-key arrays for rotation):

1. **ProjectDiscovery `subfinder`:** `~/.config/subfinder/provider-config.yaml` (override with `AMASS_IMPORT_SUBFINDER`)
2. **ProjectDiscovery `uncover`:** `~/.config/uncover/provider-config.yaml` (override with `AMASS_IMPORT_UNCOVER`)
3. **`bbot`:** `~/.config/bbot/secrets.yml` (override with `AMASS_IMPORT_BBOT`)
4. **`theHarvester`:** `~/.theHarvester/api-keys.yaml` (override with `AMASS_IMPORT_HARVESTER`)
5. **Environment variables:** `SHODAN_API_KEY`, `GITHUB_TOKEN` / `GH_TOKEN`, `GITLAB_TOKEN`, `PDCP_API_KEY` / `CHAOS_KEY`, `VIRUSTOTAL_API_KEY` / `VT_API_KEY`, `URLSCAN_API_KEY`, `OTX_API_KEY` / `ALIENVAULT_API_KEY`, `SECURITYTRAILS_API_KEY`, `HUNTER_API_KEY`, `IPINFO_TOKEN`, `IPDATA_API_KEY`, `FULLHUNT_API_KEY`, `NETLAS_API_KEY`, `LEAKIX_API_KEY`, `BINARYEDGE_API_KEY`, `WHOISXML_API_KEY`, `BUILTWITH_API_KEY`, `BEVIGIL_API_KEY`, `ONYPHE_API_KEY`, `QUAKE_TOKEN`, `HACKERTARGET_API_KEY`, `CENSYS_PAT` / `CENSYS_API_TOKEN` (or `CENSYS_API_ID` + `CENSYS_API_SECRET`), and `FOFA_EMAIL` + `FOFA_KEY`.

---

## Credential Shapes & Multi-Key Rotation

Supports all six credential structures from upstream [`examples/datasources.yaml`](https://github.com/owasp-amass/amass/blob/v4.2.0/examples/datasources.yaml) (v4.2.0), plus arbitrary `account2`, `account3`, ... rotation slots:

- `account.apikey` — most sources
- `account.apikey` (+ optional `account.secret`) — Censys
- `account.username` + `account.password` — CIRCL, Spamhaus, ZoomEye
- `account.username` + `account.apikey` — PassiveTotal, FOFA, Yandex, CertCentral
- `account1` / `account2` apikeys — C99 (and any source with rotated keys)
- `app1` / `app2` with `apikey` + `secret` — FacebookCT

---

## Safety & Testing

- **Scoped writes:** Touches only `datasources.yaml` and `config.yaml` in amass's config directory (`~/.config/amass` on Linux, `~/Library/Application Support/amass` on macOS; override directory via `AMASS_CONFIG_DIR`).
- **No process-list leaks:** `curl` receives URLs and headers via stdin (`curl -K -`), and `yq` receives secrets via environment-scoped `strenv()`, keeping credentials out of `ps` `argv` and immune to YAML special-character injection.
- **Strict file modes:** Config directory locked to `700` and YAML files created/updated under `umask 077` (`600`).
- **Test suite:** Run offline unit, YAML, import, rotation, Bash 3.2/5.x, and local mock-HTTP server tests with:
  ```bash
  ./tests/test_wizard.sh          # hermetic offline + mock-API suite
  ./tests/test_wizard.sh --live   # also verify dummy-key rejection against live APIs
  ./tests/check_upstream.sh       # has Amass changed which sources read a key?
  ```

---

## Why

See the write-up: [Half Your Amass Sources Are Silent. I Counted, Then Built the Wizard.](https://medium.com/@NPCmillionaire) — and the proposal on the amass repo: [owasp-amass/amass#1159](https://github.com/owasp-amass/amass/issues/1159).

The article says that keys for sources like Shodan, Censys and GitHub improve v5 results. That was wrong: v5.1.3 has no plugin for them. See [Which keys does Amass v5 use?](#which-keys-does-amass-v5-use)

## License

MIT

---

## More from [`legit{biz} —research`](https://research.legitbiz.xyz)

| Tool | What it does | Install |
|---|---|---|
| **[doxxx](https://github.com/legitbizXYZ/doxxx)** | Local-first username, email & phone OSINT CLI + MCP server (3,158 modules, 5-hop pivots) | `uv tool install doxxx` · `brew install legitbizXYZ/tap/doxxx` · `yay -S doxxx` |
| **[govint](https://github.com/legitbizXYZ/govint)** | Public-records OSINT across 20 US databases into one entity graph & sourced dossier | `uv tool install govint` · `brew install legitbizXYZ/tap/govint` · `yay -S govint` |
| **[unredact.tools](https://github.com/legitbizXYZ/unredact.tools)** | Inspect & scrub leaking metadata, failed PDF redactions, hidden layers & tracking dots | `uv tool install unredact-tools` · `brew install legitbizXYZ/tap/unredact-tools` · `yay -S unredact-tools` |
| **[keyhound](https://github.com/legitbizXYZ/keyhound)** | Parallel Rust TUI & scanner for secrets, PII & cards across trees, git, archives & mail | `cargo install --git https://github.com/legitbizXYZ/keyhound` · `yay -S keyhound` · `pacman -S keyhound` |
| **[bettertui](https://github.com/legitbizXYZ/bettertui)** | Textual TUI & local web dashboard driving `bettercap` over its REST/WebSocket API | `uv tool install bettercaptui` · `brew install legitbizXYZ/tap/bettertui` · `yay -S bettertui` |
| **[hydra-onion](https://github.com/legitbizXYZ/hydra-onion)** | Hardened loopback-only Tor v3 onion service wrapper with x25519 client auth | `git clone https://github.com/legitbizXYZ/hydra-onion` |
