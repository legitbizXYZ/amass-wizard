#!/usr/bin/env bash
#
# amass_wizard.sh — Interactive install & configuration wizard for OWASP Amass (v5+).
#
# Usage:
#   ./amass_wizard.sh              # interactive wizard
#   ./amass_wizard.sh --free       # walk the free data sources your Amass uses
#   ./amass_wizard.sh --check      # report current status only
#   ./amass_wizard.sh --list       # show the catalog, grouped by what your Amass uses
#   ./amass_wizard.sh --info NAME  # what a source does, its strengths, and its limits
#   ./amass_wizard.sh --verify     # live-validate all configured keys in parallel
#   ./amass_wizard.sh --import     # import keys from subfinder/uncover/bbot/theHarvester/env
#   ./amass_wizard.sh --yes        # auto-confirm non-destructive prompts (e.g. with --import)
#
set -euo pipefail

AMASS_CONFIG_DIR="${AMASS_CONFIG_DIR:-}"
if [[ -z "$AMASS_CONFIG_DIR" ]]; then
  # amass reads from os.UserConfigDir()/amass: ~/Library/Application Support/amass
  # on macOS, ${XDG_CONFIG_HOME:-$HOME/.config}/amass elsewhere.
  if [[ "$(uname -s)" == "Darwin" ]]; then
    AMASS_CONFIG_DIR="$HOME/Library/Application Support/amass"
    # keep using a config directory written by older versions of the wizard
    if [[ ! -d "$AMASS_CONFIG_DIR" && -d "$HOME/.config/amass" ]]; then
      AMASS_CONFIG_DIR="$HOME/.config/amass"
    fi
  else
    AMASS_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/amass"
  fi
fi
MAIN_CFG="$AMASS_CONFIG_DIR/config.yaml"
DS_CFG="$AMASS_CONFIG_DIR/datasources.yaml"
NONINTERACTIVE=false
LIST_ONLY=false
VERIFY_ONLY=false
FREE_ONLY=false
IMPORT_ONLY=false
ASSUME_YES=false
SHOW_HELP=false
INFO_NAME=""
VERSION="0.2.0"

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  while [[ $# -gt 0 ]]; do
    arg="$1"; shift
    case "$arg" in
      --info)
        [[ -n "${1:-}" && "$1" != -* ]] || { echo "--info needs a source name, e.g. --info Shodan" >&2; exit 1; }
        INFO_NAME="$1"; shift ;;
      --info=?*) INFO_NAME="${arg#*=}" ;;
      --check)   NONINTERACTIVE=true ;;
      --list)    LIST_ONLY=true ;;
      --verify)  VERIFY_ONLY=true ;;
      --free)    FREE_ONLY=true ;;
      --import)  IMPORT_ONLY=true ;;
      -y|--yes)  ASSUME_YES=true ;;
      -h|--help) SHOW_HELP=true ;;
      *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
  done
fi

# ---------- UI helpers -------------------------------------------------------
BOLD=$'\033[1m'; DIM=$'\033[2m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
RED=$'\033[31m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
step() { printf "\n%s== %s ==%s\n" "$BOLD" "$1" "$RESET"; }
ok()   { printf "  %s✔%s %s\n" "$GREEN" "$RESET" "$1"; }
warn() { printf "  %s!%s %s\n" "$YELLOW" "$RESET" "$1"; }
fail() { printf "  %s✘%s %s\n" "$RED" "$RESET" "$1" >&2; }
link() { printf "  %s➜%s %s\n" "$CYAN" "$RESET" "$1"; }

# legit{biz} house palette (Research Noir, shared with doxxx/govint/lockbox).
# Used by the banner and --help; plain when piped or when NO_COLOR is set.
if [[ -t 1 && -z "${NO_COLOR+x}" && "${TERM:-}" != "dumb" ]]; then
  C_EM=$'\033[38;2;16;185;129m';  C_EMB=$'\033[1;38;2;16;185;129m'
  C_EMDIM=$'\033[38;2;5;150;105m'; C_FG=$'\033[1;38;2;228;228;231m'
  C_MUTED=$'\033[38;2;161;161;170m'; C_DIM=$'\033[38;2;113;113;122m'
  C_BORDER=$'\033[38;2;63;63;70m'; C_AMBER=$'\033[38;2;245;158;11m'
  C_UL=$'\033[4m'; C_RST=$'\033[0m'
else
  C_EM=; C_EMB=; C_EMDIM=; C_FG=; C_MUTED=; C_DIM=; C_BORDER=; C_AMBER=; C_UL=; C_RST=
fi

confirm() {
  if $ASSUME_YES; then return 0; fi
  local reply; read -r -p "$1 [y/N] " reply </dev/tty || return 1
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

have() { command -v "$1" >/dev/null 2>&1; }

have_yq_v4() {
  have yq && yq --version 2>&1 | grep -Eq 'mikefarah|version v?4\.'
}

require_yq_v4() {
  if ! have yq; then
    fail "yq not found. Install mikefarah/yq v4 (e.g. 'brew install yq')."
    return 1
  fi
  if ! have_yq_v4; then
    fail "Incompatible yq detected ($(yq --version 2>&1 | head -1)). Install mikefarah/yq v4."
    return 1
  fi
  return 0
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

mask_key() {
  local k="$1" len=${#1}
  if [[ $len -le 4 ]]; then
    printf '****'
  elif [[ $len -le 7 ]]; then
    printf '%s****%s' "${k:0:1}" "${k:$((len - 1)):1}"
  else
    printf '%s****%s' "${k:0:2}" "${k:$((len - 2)):2}"
  fi
}

# Hidden read: read_secret "prompt" -> echoes value, prints newline to tty.
read_secret() {
  local __val=""
  read -r -s -p "$1" __val </dev/tty || __val=""
  printf '\n' >/dev/tty 2>/dev/null || printf '\n' >&2
  printf '%s' "$__val"
}

read_visible() {
  local __val=""
  read -r -p "$1" __val </dev/tty || __val=""
  printf '%s' "$__val"
}

# Escape a string for safe inclusion inside double quotes in `curl -K -` stdin.
curl_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# Percent-encode a string for safe inclusion in URL path/query segments.
urlencode() {
  local s="$1" i c out=""
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9._~-]) out+="$c" ;;
      *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

trim_ws() {
  local s="${1//$'\r'/}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

tier_badge() {
  case "$1" in
    free)     printf "%s[FREE ★]%s" "$GREEN" "$RESET" ;;
    freemium) printf "%s[FREEMIUM]%s" "$CYAN" "$RESET" ;;
    paid)     printf "%s[PAID]%s" "$DIM" "$RESET" ;;
    retired)  printf "%s[RETIRED]%s" "$YELLOW" "$RESET" ;;
    *)        printf "[%s]" "$1" ;;
  esac
}

# ---------- Config bootstrapping ---------------------------------------------
ensure_config_dir() {
  if [[ ! -d "$AMASS_CONFIG_DIR" ]]; then
    (umask 077 && mkdir -p "$AMASS_CONFIG_DIR")
  fi
  chmod 700 "$AMASS_CONFIG_DIR" 2>/dev/null || true
}

ensure_datasources_cfg() {
  require_yq_v4 || return 1
  ensure_config_dir
  if [[ ! -s "$DS_CFG" ]]; then
    (
      umask 077
      cat >"$DS_CFG" <<'EOF'
datasources: []
global_options:
  minimum_ttl: 1440
EOF
    )
  else
    (umask 077 && yq -i '.datasources = (.datasources // []) | .global_options.minimum_ttl = (.global_options.minimum_ttl // 1440)' "$DS_CFG")
  fi
  chmod 600 "$DS_CFG" 2>/dev/null || true
}

ensure_main_cfg() {
  require_yq_v4 || return 1
  ensure_config_dir
  if [[ ! -s "$MAIN_CFG" ]]; then
    (
      umask 077
      cat >"$MAIN_CFG" <<'EOF'
options:
  datasources: "./datasources.yaml"
EOF
    )
  else
    (umask 077 && yq -i '.options.datasources = (.options.datasources // "./datasources.yaml")' "$MAIN_CFG")
  fi
  chmod 600 "$MAIN_CFG" 2>/dev/null || true
}

# ---------- Data source catalog ------------------------------------------------
# The 48 names from Amass's sample datasources.yaml, plus Aviato and Prospeo.
# Being listed here does not mean Amass uses the key: see SOURCE_INFO below.
# Format: NAME|TTL(minutes)|signup URL|credential type|tier
#   credtype: key | keysecret | userpass | userkey | dualkey | dualapp
#   tier:     free | freemium | paid | retired
SOURCES=(
  "Shodan|10080|https://account.shodan.io/register|key|free"
  "Censys|10080|https://platform.censys.io/account/api|keysecret|free"
  "GitHub|4320|https://github.com/settings/tokens/new?description=Amass|key|free"
  "GitLab|4320|https://gitlab.com/-/user_settings/personal_access_tokens|key|free"
  "Chaos|4320|https://cloud.projectdiscovery.io/settings/api-key|key|free"
  "URLScan|1440|https://urlscan.io/user/signup|key|free"
  "VirusTotal|10080|https://www.virustotal.com/gui/join-us|key|free"
  "AlienVault|1440|https://otx.alienvault.com/|key|free"
  "SecurityTrails|1440|https://securitytrails.com/app/account|key|free"
  "Hunter|1440|https://hunter.io/users/sign_up|key|free"
  "IPinfo|1440|https://ipinfo.io/|key|free"
  "HackerTarget|1440|https://hackertarget.com/member/|key|free"
  "LeakIX|1440|https://leakix.net/settings/api|key|free"
  "FullHunt|1440|https://fullhunt.io/|key|free"
  "Netlas|1440|https://netlas.io/|key|freemium"
  "IPdata|1440|https://ipdata.co/|key|freemium"
  "WhoisXMLAPI|1440|https://main.whoisxmlapi.com/signup|key|freemium"
  "BeVigil|1440|https://bevigil.com/|key|freemium"
  "ONYPHE|4320|https://www.onyphe.io/login|key|freemium"
  "FOFA|10080|https://fofa.info/|userkey|freemium"
  "ZoomEye|1440|https://www.zoomeye.ai/|userpass|freemium"
  "Quake|4320|https://quake.360.net/|key|freemium"
  "IntelX|1440|https://intelx.io/|key|freemium"
  "CIRCL|1440|https://www.circl.lu/services/passive-dns/|userpass|freemium"
  "Spamhaus|1440|https://www.spamhaus.org/|userpass|freemium"
  "CertCentral|1440|https://www.digicert.com/account/login.php|userkey|freemium"
  "FacebookCT|4320|https://developers.facebook.com/|dualapp|freemium"
  "Yandex|1440|https://yandex.cloud/en/services/search-api|userkey|freemium"
  "SOCRadar|1440|https://socradar.io/labs/|key|freemium"
  "DNSRepo|1440|https://dnsrepo.noc.org/?apiaccess|key|paid"
  "PublicWWW|10080|https://publicwww.com/|key|freemium"
  "BigDataCloud|1440|https://www.bigdatacloud.com/|key|freemium"
  "ASNLookup|1440|https://www.asnlookup.com/|key|freemium"
  "BinaryEdge|10080|https://app.binaryedge.io/account/api|key|retired"
  "PassiveTotal|10080|https://passivetotal.riskiq.com/|userkey|retired"
  "DNSDB|4320|https://www.domaintools.com/products/farsight-dnsdb/|key|paid"
  "BuiltWith|10080|https://builtwith.com/|key|paid"
  "Ahrefs|4320|https://ahrefs.com/|key|paid"
  "C99|4320|https://api.c99.nl/|dualkey|paid"
  "Pastebin|10080|https://pastebin.com/doc_scraping_api|key|paid"
  "PentestTools|10080|https://pentest-tools.com/|key|paid"
  "ZETAlytics|1440|https://zetalytics.com/|key|paid"
  "ThreatBook|1440|https://x.threatbook.com/|key|paid"
  "DNSlytics|1440|https://dnslytics.com/api|key|paid"
  "Deepinfo|1440|https://www.deepinfo.com/|key|paid"
  "Detectify|1440|https://detectify.com/|key|paid"
  "360PassiveDNS|3600|https://360.passivedns.cn/|key|paid"
  "BufferOver|1440|https://bufferover.io|key|retired"
  "Aviato|10080|https://data.aviato.co|key|paid"
  "Prospeo|10080|https://app.prospeo.io/api|key|freemium"
)

# ---------- What each source is good for, and whether Amass uses it ------------
# Checked 2026-12-21 against the Amass v5.1.3 source, the v4.2.0 scripts, and the
# upstream branch feature/ai-investigation-inference.
# Format: NAME|support|what it is|best for|watch out|what Amass gets from it
#   support:
#     used     v5.1.3 has a plugin that reads this key
#     broken   v5.1.3 reads this key, but the service no longer answers
#     keyless  v5.1.3 queries this source but ignores the key
#     dev      an unreleased Amass branch reads this key; v5.1.3 does not
#     unused   worked in v4.2.0; no plugin reads this key in v5.1.3
# These are defaults. source_support() corrects them for the installed Amass.
KNOWN_AMASS="v5.1.3"
SOURCE_INFO=(
  "Shodan|dev|Search engine for internet-connected devices, built from its own scans.|Open ports, service banners and exposed devices.|Search needs query credits, and free accounts get few or none.|subdomains"
  "Censys|dev|Internet-wide host and TLS certificate search.|Finding hosts and names through certificates.|The in-development plugin wants an API ID and secret, not a Platform token, so expect to re-enter it.|subdomains from certificates"
  "GitHub|unused|Code hosting and code search.|Hostnames and secrets that leaked into public code.|Use a token with no scopes. The in-development GitHub plugin does not use a key.|subdomains found in code"
  "GitLab|unused|Code hosting and code search.|Hostnames leaked in public GitLab projects.|Use a read-only token. The in-development GitLab plugin does not use a key.|subdomains found in code"
  "Chaos|used|ProjectDiscovery's subdomain dataset, collected from many sources.|A fast, broad first pass, especially on bug bounty targets.|Free for personal use only. Limited to 60 requests a minute per IP.|subdomains"
  "URLScan|unused|Public archive of scanned web pages and the requests they make.|Live web hosts and third-party links.|Scans you submit can be public. The in-development plugin does not use a key.|subdomains"
  "VirusTotal|used|Malware and URL scanner with a large passive DNS store.|Wide subdomain coverage from a free key.|Public keys allow 500 requests a day, 4 a minute, for non-commercial use.|subdomains"
  "AlienVault|unused|Open Threat Exchange (OTX), a community threat-intelligence feed.|Passive DNS on infrastructure seen in threat reports.|Community data, so quality and freshness vary.|subdomains and related domains"
  "SecurityTrails|used|Historical DNS and WHOIS database.|Old and forgotten subdomains that no longer show up elsewhere.|The free quota is small and paid plans are expensive. Check your account page for the limit.|subdomains"
  "Hunter|unused|Finds business email addresses for a domain.|Staff emails and the email format a company uses.|Mostly email data. v5.1.3 contains a Hunter plugin, but it is switched off.|subdomains from email sources"
  "IPinfo|dev|IP address data: network owner, ASN and location.|Working out who runs an IP range.|Adds network context, not subdomains.|ASN and netblock details"
  "HackerTarget|keyless|Hosted recon tools, including a DNS host search.|Quick subdomain lookups with no signup.|v5.1.3 always sends keyless requests, so a paid key does not raise the limit.|subdomains"
  "LeakIX|used|Indexes exposed services, misconfigurations and leaks.|Hosts that are exposed right now.|Free plan: 3,000 requests a month, 1 a second, capped subdomain results, and a 15-day delay.|subdomains"
  "FullHunt|unused|Attack-surface database of internet-facing assets.|A second opinion on a company's exposed hosts.|Free credits are limited.|subdomains"
  "Netlas|unused|Internet scan data with DNS, WHOIS and certificate search.|Searching hosts by response content or certificate.|The free plan has a request limit.|subdomains"
  "IPdata|unused|IP geolocation and threat data.|ASN and location lookups.|Adds network context, not subdomains.|ASN and netblock details"
  "WhoisXMLAPI|unused|Large WHOIS and DNS data provider.|Reverse WHOIS: other domains with the same owner.|Uses credits, and different products draw on different balances.|subdomains, related domains and netblocks"
  "BeVigil|unused|Data extracted from Android apps.|Hosts and API endpoints hidden inside mobile apps.|Only helps if the target has mobile apps.|subdomains found in apps"
  "ONYPHE|unused|Search engine combining scans, passive DNS and threat data.|Linking IPs, domains and exposed services.|The most useful data is on paid plans.|subdomains and related domains"
  "FOFA|dev|Chinese internet-wide asset search engine.|Hosts in Asia that Western scanners miss.|Results cost points. Your queries go to a service in China.|subdomains"
  "ZoomEye|dev|Chinese search engine for devices and web services.|A second view of exposed services, strong in Asia.|The in-development plugin wants an API key, not a username and password, so expect to re-enter it.|subdomains"
  "Quake|unused|Internet asset search engine from Qihoo 360.|Coverage of Chinese networks.|The site is mostly in Chinese and signup can be difficult from abroad.|subdomains"
  "IntelX|unused|Search engine for leaks, pastes and dark-web content.|Hostnames that appear in leaked data.|Results may contain stolen personal data. Free access is limited.|subdomains found in leaks"
  "CIRCL|unused|Passive DNS run by Luxembourg's national CERT.|Trusted historical DNS records.|Access is granted on request, mainly to security teams and researchers.|subdomains"
  "Spamhaus|unused|Passive DNS from a major anti-abuse organisation.|Infrastructure linked to spam or malware.|Access needs a Spamhaus account and may be paid.|subdomains"
  "CertCentral|unused|DigiCert's certificate management platform.|Names on certificates issued by DigiCert.|Meant for DigiCert customers.|subdomains from certificates"
  "FacebookCT|unused|Meta's certificate transparency search.|Names on newly issued certificates.|Needs a Meta developer app. crt.sh gives Amass similar data without a key.|subdomains from certificates"
  "Yandex|unused|Russian search engine with a search API.|Indexed pages that Google and Bing miss.|Now part of Yandex Cloud, so older keys may not work.|subdomains from search results"
  "SOCRadar|unused|Threat-intelligence and attack-surface platform.|Extra coverage if your company already pays for it.|Aimed at business customers.|subdomains"
  "DNSRepo|used|DNS archive from NOC.org.|Extra subdomains from a separate dataset.|Keys start at 20 dollars a month by email request. Without one, Amass still uses the public page.|subdomains"
  "PublicWWW|unused|Search engine for website source code.|Sites that share a snippet, such as an analytics ID.|Free results are limited to popular sites.|subdomains found in page source"
  "BigDataCloud|unused|IP geolocation and network data.|ASN and network lookups.|Adds network context, not subdomains.|ASN and netblock details"
  "ASNLookup|unused|ASN lookup service sold through RapidAPI.|Mapping a company to its IP ranges.|Needs a RapidAPI key. Amass already gets similar data from RDAP and BGP sources.|ASN and netblock details"
  "BinaryEdge|broken|Internet scanning platform bought by Coalition.|Nothing now. It was a scan and subdomain database.|Shut down on 31 March 2025. Old keys are rejected.|subdomains"
  "PassiveTotal|broken|RiskIQ's passive DNS platform, bought by Microsoft.|Nothing now. It was a DNS and WHOIS history service.|Its API host no longer answers. Microsoft moved the data into Defender.|subdomains"
  "DNSDB|unused|Farsight's passive DNS database, now owned by DomainTools.|Deep DNS history, among the largest available.|Paid, and priced for organisations.|subdomains"
  "BuiltWith|unused|Tracks the technology that websites use.|Tech stacks, and sites linked by shared tracking IDs.|Focused on websites, not DNS.|subdomains"
  "Ahrefs|unused|SEO tool with a large web crawl.|Subdomains that receive links or search traffic.|Expensive if you only want it for recon.|subdomains"
  "C99|unused|Collection of small lookup APIs, including a subdomain finder.|Cheap extra subdomain coverage.|A small provider that says little about where its data comes from.|subdomains"
  "Pastebin|unused|Paste site often used to share leaked text.|Hostnames and credentials in pastes.|The v4 script used psbdmp.ws, not Pastebin itself.|subdomains found in pastes"
  "PentestTools|unused|Online security scanners with an API.|Subdomain scans run from someone else's servers.|Paid, and it actively scans. Only use it on targets you may test.|subdomains"
  "ZETAlytics|used|Passive DNS provider, also known as Zone Cruncher.|Deep DNS history for investigations.|Prices are not public. You have to ask for access.|subdomains"
  "ThreatBook|unused|Chinese threat-intelligence platform.|Context on malicious infrastructure in Asia.|Paid. Your queries go to a service in China.|subdomains"
  "DNSlytics|unused|DNS, IP and domain relationship data.|Domains sharing an IP, name server or analytics ID.|The API is paid.|related domains and netblocks"
  "Deepinfo|unused|Domain, DNS and attack-surface data provider.|Finding related domains and subdomains together.|Aimed at business customers.|subdomains, related domains and netblocks"
  "Detectify|unused|Attack-surface monitoring service.|Pulling in assets you already monitor there.|Needs a paid account.|subdomains from your Detectify account"
  "360PassiveDNS|unused|Passive DNS from Qihoo 360.|DNS history for Chinese networks.|Access is restricted, and the site did not respond when checked in December 2026.|subdomains"
  "BufferOver|unused|Subdomain lookups from DNS and TLS scan data.|Nothing for new users. It was a popular free source.|The free API has been retired.|subdomains"
  "Aviato|used|Company and people data provider.|Company details, employees and funding rounds.|Access goes through their sales team. It does not find subdomains.|company details, employees and funding"
  "Prospeo|broken|Business email finder.|Nothing in Amass for now. It found staff emails for a domain.|Prospeo removed the API that Amass v5.1.3 calls, so a key has no effect.|email addresses"
)

# Sets INFO to the SOURCE_INFO line for a catalog name.
INFO=""
source_info() {
  for INFO in "${SOURCE_INFO[@]}"; do
    [[ "${INFO%%|*}" == "$1" ]] && return 0
  done
  INFO=""
  return 1
}

# Go binaries keep the names of the functions linked into them, and the linker
# drops plugins that Amass doesn't register. So the constructors found in the
# binary are the plugins that this Amass runs, whatever its version.
#   AMASS_DETECTED: plugins = read from the binary | v4 = v3/v4 scripts | none
AMASS_DETECTED=""
AMASS_PLUGINS=""
AMASS_LABEL=""
detect_amass() {
  [[ -z "$AMASS_DETECTED" ]] || return 0
  local bin ver=""
  AMASS_DETECTED="none"
  AMASS_LABEL="Amass $KNOWN_AMASS"
  bin="${AMASS_BIN:-$(type -P amass || true)}"
  [[ -n "$bin" && -r "$bin" ]] || return 0
  ver="$("$bin" -version 2>&1 </dev/null | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  if [[ "$ver" =~ ^v?[34]\. ]]; then
    AMASS_DETECTED="v4"
    AMASS_LABEL="Amass v${ver#v}"
    return 0
  fi
  AMASS_PLUGINS="$(LC_ALL=C grep -aoE 'amass/v[0-9]+/engine/plugins/[A-Za-z0-9_/]+\.New[A-Za-z0-9]+' "$bin" 2>/dev/null \
    | sed 's/.*\.New//' | sort -u || true)"
  # A wrapper script or an unexpected build has no plugin names: use the defaults.
  [[ -n "$AMASS_PLUGINS" ]] || return 0
  AMASS_DETECTED="plugins"
  AMASS_LABEL="Amass${ver:+ v${ver#v}}"
}

has_plugin() {
  local want="$1" p
  case "$want" in
    GitHub) want="GitHubOrganizations" ;;
    GitLab) want="GitLabGroups" ;;
    Hunter) want="HunterIO" ;;
  esac
  for p in $AMASS_PLUGINS; do
    same_name "$p" "$want" && return 0
  done
  return 1
}

# Sets SUPPORT for a source on the installed Amass. Besides the values above,
# "new" means this Amass has a plugin that the wizard doesn't know about yet.
SUPPORT=""
source_support() {
  local name="$1"
  detect_amass
  SUPPORT="unused"
  if source_info "$name"; then
    SUPPORT="${INFO#*|}"
    SUPPORT="${SUPPORT%%|*}"
  fi
  case "$AMASS_DETECTED" in
    v4)
      # Every catalog source had a v4 script except these two v5 additions.
      case "$name" in
        Aviato|Prospeo) SUPPORT="unused" ;;
        BufferOver) SUPPORT="broken" ;;
        *) [[ "$SUPPORT" == "broken" ]] || SUPPORT="used" ;;
      esac
      ;;
    plugins)
      if has_plugin "$name"; then
        case "$SUPPORT" in
          dev) SUPPORT="used" ;;
          unused)
            SUPPORT="new"
            # Upstream's new plugins for these three work without a key.
            case "$name" in GitHub|GitLab|URLScan) SUPPORT="keyless" ;; esac
            ;;
        esac
      else
        case "$SUPPORT" in used|broken|keyless) SUPPORT="unused" ;; esac
      fi
      ;;
  esac
}

support_line() {
  case "$1" in
    used)    printf '%s✔ %s uses this key%s' "$GREEN" "$AMASS_LABEL" "$RESET" ;;
    broken)  printf '%s✘ %s reads this key, but the service is gone%s' "$RED" "$AMASS_LABEL" "$RESET" ;;
    keyless) printf '%s! %s queries this source but ignores your key%s' "$YELLOW" "$AMASS_LABEL" "$RESET" ;;
    new)     printf '%s? %s has a plugin for this; key use not confirmed%s' "$CYAN" "$AMASS_LABEL" "$RESET" ;;
    dev)     printf '%s! Not used by %s yet; support is in development%s' "$YELLOW" "$AMASS_LABEL" "$RESET" ;;
    *)       printf '%s! Not used by %s%s' "$YELLOW" "$AMASS_LABEL" "$RESET" ;;
  esac
}

# info_row LABEL TEXT: a labelled line, wrapped to fit 80 columns.
info_row() {
  local label="$1" line
  while IFS= read -r line; do
    printf '  %s%-10s%s %s\n' "$DIM" "$label" "$RESET" "${line% }"
    label=""
  done < <(printf '%s\n' "$2" | fold -s -w 66)
}

print_source_card() {
  local name="$1" what best watch gets
  source_support "$name"
  printf '  %s\n' "$(support_line "$SUPPORT")"
  [[ -n "$INFO" ]] || return 0
  IFS='|' read -r _ _ what best watch gets <<<"$INFO"
  info_row "What" "$what"
  info_row "Best for" "$best"
  info_row "Watch out" "$watch"
  case "$SUPPORT" in
    used|keyless) info_row "In Amass" "$gets" ;;
    unused|dev) [[ "$name" == "Aviato" || "$name" == "Prospeo" ]] || info_row "In v4" "$gets" ;;
  esac
}

print_info() {
  local entry name ttl url type tier
  entry="$(lookup_catalog_entry "$1")" || { fail "Unknown source '$1'. Run --list for valid names."; return 1; }
  IFS='|' read -r name ttl url type tier <<<"$entry"
  printf '\n%s%s[%s]%s %s\n' "$BOLD" "$CYAN" "$name" "$RESET" "$(tier_badge "$tier")"
  print_source_card "$name"
  info_row "Shape" "$type, refreshed every $ttl minutes"
  [[ "$SUPPORT" == "broken" ]] || info_row "Get a key" "$url"
  echo
}

# Names in datasources.yaml that have a credential, one per line.
configured_names() {
  [[ -f "$DS_CFG" ]] && have_yq_v4 || return 0
  yq -r '.datasources[]? | select(([.creds[]? | (.apikey // .password // .secret // "")] | map(select(. != "" and . != "null")) | length) > 0) | .name' "$DS_CFG" 2>/dev/null | sort -u || true
}

# Saved sources whose key the installed Amass uses.
used_count() {
  local n=0 name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    source_support "$name"
    [[ "$SUPPORT" == "used" ]] && n=$((n + 1))
  done < <(configured_names)
  printf '%s' "$n"
}

progress_line() {
  detect_amass
  printf '%s saved, %s used by %s' "$(configured_count)" "$(used_count)" "$AMASS_LABEL"
}

# same_name A B: case-insensitive compare that starts no processes, because
# the lookups below run it thousands of times.
same_name() {
  local rc=1
  shopt -s nocasematch
  [[ "$1" == "$2" ]] && rc=0
  shopt -u nocasematch
  return $rc
}

lookup_catalog_entry() {
  local e
  for e in "${SOURCES[@]}"; do
    if same_name "${e%%|*}" "$1"; then
      printf '%s' "$e"
      return 0
    fi
  done
  return 1
}

# ---------- Live key validation (22 verified sources) ------------------------
# Secrets are passed via `curl -K -` stdin so they never appear in `ps` argv.
# Return codes:
#   0 = valid (populates VALIDATION_NOTE with plan/quota when available)
#   1 = rejected (401/403/invalid key)
#   2 = no online probe available (or curl missing)
#   3 = inconclusive (network error, timeout, 429 rate-limit, 5xx)
VALIDATION_NOTE=""

# Allows test suites to route probes to a local mock server via AMASS_WIZARD_MOCK_URL.
api_url() {
  local src="$1" real_url="$2"
  if [[ -n "${AMASS_WIZARD_MOCK_URL:-}" ]]; then
    local q=""
    [[ "$real_url" == *\?* ]] && q="?${real_url#*\?}"
    printf '%s/%s%s' "${AMASS_WIZARD_MOCK_URL%/}" "$src" "$q"
  else
    printf '%s' "$real_url"
  fi
}

HTTP_CODE=""
HTTP_BODY=""

# Reads curl `-K -` lines from stdin, populates HTTP_CODE and HTTP_BODY.
http_fetch_from_cfg() {
  local tmpbody
  tmpbody="$(mktemp)"
  HTTP_CODE="$(curl -sS -m 10 -o "$tmpbody" -w '%{http_code}' -K - 2>/dev/null || true)"
  HTTP_CODE="${HTTP_CODE:-000}"
  HTTP_BODY="$(cat "$tmpbody" 2>/dev/null || true)"
  rm -f "$tmpbody"
}

classify_http_status() {
  local code="$1"
  case "$code" in
    200|204) return 0 ;;
    401|403) return 1 ;;
    429) VALIDATION_NOTE="rate-limited (HTTP 429)"; return 3 ;;
    000) VALIDATION_NOTE="network/timeout error"; return 3 ;;
    *)   VALIDATION_NOTE="unexpected HTTP $code"; return 3 ;;
  esac
}

jq_extract() {
  have jq || return 0
  printf '%s' "$HTTP_BODY" | jq -r "$1" 2>/dev/null || true
}

validate_key() {
  local name="$1" key="$2" extra="${3:-}"
  VALIDATION_NOTE=""
  have curl || { VALIDATION_NOTE="curl not installed"; return 2; }

  local ek uk ue target
  ek="$(curl_escape "$key")"
  uk="$(urlencode "$key")"
  ue="$(urlencode "$extra")"

  case "$name" in
    Shodan)
      target="$(api_url "Shodan" "https://api.shodan.io/api-info?key=${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        if have jq; then
          local info
          info="$(jq_extract 'if .plan != null and .error == null then "plan: \(.plan)" + (if .query_credits != null then ", \(.query_credits) credits" else "" end) else empty end')"
          if [[ -n "$info" ]]; then
            VALIDATION_NOTE="$info"
            return 0
          fi
          return 1
        else
          [[ "$HTTP_BODY" == *'"plan"'* && "$HTTP_BODY" != *'"error"'* ]] && return 0 || return 1
        fi
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    Censys)
      # Censys Legacy Search (search.censys.io) was decommissioned Sept 30, 2026.
      # Validate single-token credentials as Censys Platform v3 Bearer PATs.
      if [[ -z "$extra" ]]; then
        target="$(api_url "Censys" "https://api.platform.censys.io/v3/global/asset/host/8.8.8.8")"
        http_fetch_from_cfg <<EOF
url = "${target}"
header = "Accept: application/json"
header = "Authorization: Bearer ${ek}"
EOF
        classify_http_status "$HTTP_CODE"
        return $?
      else
        VALIDATION_NOTE="legacy ID+secret saved (Platform v3 uses Bearer PAT)"
        return 2
      fi
      ;;
    GitHub)
      target="$(api_url "GitHub" "https://api.github.com/user")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "Authorization: Bearer ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local login; login="$(jq_extract '.login // empty')"
        [[ -n "$login" ]] && VALIDATION_NOTE="@$login"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    GitLab)
      target="$(api_url "GitLab" "https://gitlab.com/api/v4/user")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "PRIVATE-TOKEN: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local login; login="$(jq_extract '.username // empty')"
        [[ -n "$login" ]] && VALIDATION_NOTE="@$login"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    SecurityTrails)
      target="$(api_url "SecurityTrails" "https://api.securitytrails.com/v1/ping")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "APIKEY: ${ek}"
EOF
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    BinaryEdge)
      target="$(api_url "BinaryEdge" "https://api.binaryedge.io/v2/user/subscription")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-Key: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local left; left="$(jq_extract 'if .requests_left != null then "\(.requests_left) requests left" else empty end')"
        [[ -n "$left" ]] && VALIDATION_NOTE="$left"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    VirusTotal)
      target="$(api_url "VirusTotal" "https://www.virustotal.com/api/v3/users/${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "x-apikey: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local quota; quota="$(jq_extract 'if .data.attributes.quotas.api_requests_daily.allowed != null then "\(.data.attributes.quotas.api_requests_daily.used // 0)/\(.data.attributes.quotas.api_requests_daily.allowed) daily" else empty end')"
        [[ -n "$quota" ]] && VALIDATION_NOTE="$quota"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    URLScan)
      target="$(api_url "URLScan" "https://urlscan.io/user/quotas")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "API-Key: ${ek}"
EOF
      [[ "$HTTP_CODE" == "400" ]] && return 1
      if [[ "$HTTP_CODE" == "200" ]]; then
        local rem; rem="$(jq_extract 'if .limits.search.day.remaining != null then "\(.limits.search.day.remaining) daily searches left" else empty end')"
        [[ -n "$rem" ]] && VALIDATION_NOTE="$rem"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    Hunter)
      target="$(api_url "Hunter" "https://api.hunter.io/v2/account?api_key=${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local hinfo; hinfo="$(jq_extract 'if .data.plan_name != null then "plan: \(.data.plan_name)" + (if .data.requests.searches.available != null then ", \(.data.requests.searches.available - (.data.requests.searches.used // 0))/\(.data.requests.searches.available) left" else "" end) else empty end')"
        [[ -n "$hinfo" ]] && VALIDATION_NOTE="$hinfo"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    IPinfo)
      target="$(api_url "IPinfo" "https://ipinfo.io/me")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "Authorization: Bearer ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local irem; irem="$(jq_extract 'if .requests.remaining != null then "\(.requests.remaining) requests left" else empty end')"
        [[ -n "$irem" ]] && VALIDATION_NOTE="$irem"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    IPdata)
      target="$(api_url "IPdata" "https://api.ipdata.co/?api-key=${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      [[ "$HTTP_CODE" == "400" ]] && return 1
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    AlienVault)
      target="$(api_url "AlienVault" "https://otx.alienvault.com/api/v1/users/me")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-OTX-API-KEY: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local otxu; otxu="$(jq_extract 'if .username != null then "@\(.username)" else empty end')"
        [[ -n "$otxu" ]] && VALIDATION_NOTE="$otxu"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    Chaos)
      target="$(api_url "Chaos" "https://dns.projectdiscovery.io/dns/example.com/subdomains")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "Authorization: ${ek}"
EOF
      [[ "$HTTP_CODE" == "400" ]] && return 1
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    FullHunt)
      target="$(api_url "FullHunt" "https://fullhunt.io/api/v1/auth/status")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-API-KEY: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local fhc; fhc="$(jq_extract 'if .user_credits.remaining_credits != null then "\(.user_credits.remaining_credits) credits left" else empty end')"
        [[ -n "$fhc" ]] && VALIDATION_NOTE="$fhc"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    Netlas)
      target="$(api_url "Netlas" "https://app.netlas.io/api/users/current/")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-API-Key: ${ek}"
EOF
      [[ "$HTTP_CODE" == "400" ]] && return 1
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    ONYPHE)
      target="$(api_url "ONYPHE" "https://www.onyphe.io/api/v2/user")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "Authorization: apikey ${ek}"
EOF
      [[ "$HTTP_CODE" == "400" ]] && return 1
      if [[ "$HTTP_CODE" == "200" ]]; then
        if have jq; then
          local oerr; oerr="$(jq_extract '.error // 0')"
          [[ "$oerr" != "0" ]] && return 1
          local ocred; ocred="$(jq_extract 'if .results[0].credits != null then "\(.results[0].credits) credits" else empty end')"
          [[ -n "$ocred" ]] && VALIDATION_NOTE="$ocred"
        fi
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    FOFA)
      # FOFA is `userkey`: key = email/username, extra = apikey. Returns HTTP 200 with {"error":true} when invalid.
      target="$(api_url "FOFA" "https://fofa.info/api/v1/info/my?email=${uk}&key=${ue}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        if have jq; then
          local ferr; ferr="$(jq_extract 'if .error == false then "ok" else "err" end')"
          if [[ "$ferr" == "ok" ]]; then
            local fuser; fuser="$(jq_extract 'if .username != null then "@\(.username)" else empty end')"
            [[ -n "$fuser" ]] && VALIDATION_NOTE="$fuser"
            return 0
          fi
          return 1
        else
          [[ "$HTTP_BODY" == *'"error":false'* ]] && return 0 || return 1
        fi
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    BuiltWith)
      # BuiltWith returns HTTP 200 with {"Errors":[...]} when invalid.
      target="$(api_url "BuiltWith" "https://api.builtwith.com/usagev2/api.json?KEY=${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        if have jq; then
          local berr; berr="$(jq_extract '(.Errors // []) | length')"
          if [[ "${berr:-1}" == "0" ]]; then
            local brem; brem="$(jq_extract 'if .remaining != null then "\(.remaining) remaining" else empty end')"
            [[ -n "$brem" ]] && VALIDATION_NOTE="$brem"
            return 0
          fi
          return 1
        else
          [[ "$HTTP_BODY" != *'"Errors":[{"'* ]] && return 0 || return 1
        fi
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    WhoisXMLAPI)
      target="$(api_url "WhoisXMLAPI" "https://user.whoisxmlapi.com/user-service/account-balance?apiKey=${uk}")"
      http_fetch_from_cfg <<EOF
url = "${target}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        local wbal; wbal="$(jq_extract 'if (.data | type) == "array" and (.data[0].credits != null) then "\(.data[0].credits) credits" else empty end')"
        [[ -n "$wbal" ]] && VALIDATION_NOTE="$wbal"
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    LeakIX)
      target="$(api_url "LeakIX" "https://leakix.net/api/subdomains/example.com")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "Accept: application/json"
header = "api-key: ${ek}"
EOF
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    BeVigil)
      target="$(api_url "BeVigil" "https://osint.bevigil.com/api/example.com/subdomains/")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-Access-Token: ${ek}"
EOF
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    Quake)
      target="$(api_url "Quake" "https://quake.360.net/api/v3/user/info")"
      http_fetch_from_cfg <<EOF
url = "${target}"
header = "X-QuakeToken: ${ek}"
EOF
      if [[ "$HTTP_CODE" == "200" ]]; then
        if have jq; then
          local qcode; qcode="$(jq_extract '.code // empty')"
          if [[ "$qcode" == "0" ]]; then
            local qcred; qcred="$(jq_extract 'if .data.credit != null then "\(.data.credit) credits" else empty end')"
            [[ -n "$qcred" ]] && VALIDATION_NOTE="$qcred"
            return 0
          fi
          return 1
        fi
        return 0
      fi
      classify_http_status "$HTTP_CODE"
      return $?
      ;;
    *) return 2 ;;
  esac
}

# ---------- Existing-entry lookup & multi-account introspection ---------------
# Prints the first non-empty secret/credential scalar for a source, or "".
# Ignores `apikey: null` placeholders from upstream examples/datasources.yaml.
existing_entry() {
  local name="$1"
  [[ -f "$DS_CFG" ]] && have_yq_v4 || { echo ""; return; }
  DS_NAME="$name" yq -r '[.datasources[]? | select(.name == strenv(DS_NAME)) | .creds[]? | (.password // .secret // .apikey // "")] | map(select(. != "" and . != "null")) | .[0] // ""' "$DS_CFG" 2>/dev/null || echo ""
}

# Prints all non-empty secret scalars for a source (one per line).
existing_secrets_list() {
  local name="$1"
  [[ -f "$DS_CFG" ]] && have_yq_v4 || return 0
  DS_NAME="$name" yq -r '[.datasources[]? | select(.name == strenv(DS_NAME)) | .creds[]? | (.password // .secret // .apikey // "")] | map(select(. != "" and . != "null")) | .[]' "$DS_CFG" 2>/dev/null || true
}

# Prints masked summary of all configured accounts on a source, e.g. "ab****cd, ef****gh (2 keys)".
existing_masked_summary() {
  local name="$1" s count=0 joined=""
  while IFS= read -r s; do
    [[ -z "$s" ]] && continue
    count=$((count + 1))
    if [[ -z "$joined" ]]; then
      joined="$(mask_key "$s")"
    else
      joined="$joined, $(mask_key "$s")"
    fi
  done < <(existing_secrets_list "$name")
  if [[ $count -gt 1 ]]; then
    printf '%s (%d keys)' "$joined" "$count"
  else
    printf '%s' "$joined"
  fi
}

# Checks if a concrete secret scalar is already saved under a source (for deduping imports).
source_has_secret() {
  local name="$1" candidate="$2" s
  while IFS= read -r s; do
    [[ "$s" == "$candidate" ]] && return 0
  done < <(existing_secrets_list "$name")
  return 1
}

# Extracts `<slot>\t<primary>\t<secondary>` lines for all populated accounts of a source.
existing_pairs_all() {
  local name="$1" type="$2"
  [[ -f "$DS_CFG" ]] && have_yq_v4 || return 0
  case "$type" in
    keysecret|dualapp)
      DS_NAME="$name" yq -r '.datasources[]? | select(.name == strenv(DS_NAME)) | .creds | to_entries[]? | select((.value.apikey // .value.secret // "") != "") | (.key + "\t" + (.value.apikey // "") + "\t" + (.value.secret // ""))' "$DS_CFG" 2>/dev/null || true
      ;;
    userpass)
      DS_NAME="$name" yq -r '.datasources[]? | select(.name == strenv(DS_NAME)) | .creds | to_entries[]? | select((.value.password // "") != "") | (.key + "\t" + (.value.username // "") + "\t" + (.value.password // ""))' "$DS_CFG" 2>/dev/null || true
      ;;
    userkey)
      DS_NAME="$name" yq -r '.datasources[]? | select(.name == strenv(DS_NAME)) | .creds | to_entries[]? | select((.value.apikey // "") != "") | (.key + "\t" + (.value.username // "") + "\t" + (.value.apikey // ""))' "$DS_CFG" 2>/dev/null || true
      ;;
    *)
      DS_NAME="$name" yq -r '.datasources[]? | select(.name == strenv(DS_NAME)) | .creds | to_entries[]? | select((.value.apikey // "") != "") | (.key + "\t" + (.value.apikey // "") + "\t")' "$DS_CFG" 2>/dev/null || true
      ;;
  esac
}

# Backwards-compatible helper returning `<primary>\t<secondary>` for the first populated slot.
existing_pair() {
  local line
  line="$(existing_pairs_all "$1" "$2" | head -1)"
  [[ -n "$line" ]] || return 1
  printf '%s\n' "${line#*$'\t'}"
}

configured_count() {
  [[ -f "$DS_CFG" ]] && have_yq_v4 || { echo 0; return; }
  yq -r '[.datasources[]? | select(([.creds[]? | (.apikey // .password // .secret // "")] | map(select(. != "" and . != "null")) | length) > 0) | .name] | unique | length' "$DS_CFG" 2>/dev/null || echo 0
}

delete_source() {
  local name="$1"
  [[ -f "$DS_CFG" ]] && require_yq_v4 || return 0
  (umask 077 && DS_NAME="$name" yq -i '.datasources |= map(select(.name != strenv(DS_NAME)))' "$DS_CFG")
  chmod 600 "$DS_CFG" 2>/dev/null || true
}

# ---------- Upsert & multi-key append into datasources.yaml ------------------
# Uses environment variables + `strenv()` so secrets never hit `ps` argv and
# special characters (quotes, backslashes, numeric IDs) never break YAML.
cred_value_expr() {
  local type="$1" extra="${2:-}"
  case "$type" in
    key|dualkey) printf '{"apikey": strenv(DS_KEY)}' ;;
    keysecret)
      if [[ -n "$extra" ]]; then
        printf '{"apikey": strenv(DS_KEY), "secret": strenv(DS_EXTRA)}'
      else
        printf '{"apikey": strenv(DS_KEY)}'
      fi
      ;;
    userpass) printf '{"username": strenv(DS_KEY), "password": strenv(DS_EXTRA)}' ;;
    userkey)  printf '{"username": strenv(DS_KEY), "apikey": strenv(DS_EXTRA)}' ;;
    dualapp)  printf '{"apikey": strenv(DS_KEY), "secret": strenv(DS_EXTRA)}' ;;
    *) return 1 ;;
  esac
}

upsert_source() {
  local name="$1" ttl="$2" type="$3" key="$4" extra="${5:-}" app2_key="${6:-}" app2_sec="${7:-}"
  ensure_datasources_cfg || return 1
  ensure_main_cfg || return 1

  local expr
  case "$type" in
    key)
      expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account": {"apikey": strenv(DS_KEY)}}}'
      ;;
    keysecret)
      if [[ -n "$extra" ]]; then
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account": {"apikey": strenv(DS_KEY), "secret": strenv(DS_EXTRA)}}}'
      else
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account": {"apikey": strenv(DS_KEY)}}}'
      fi
      ;;
    userpass)
      expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account": {"username": strenv(DS_KEY), "password": strenv(DS_EXTRA)}}}'
      ;;
    userkey)
      expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account": {"username": strenv(DS_KEY), "apikey": strenv(DS_EXTRA)}}}'
      ;;
    dualkey)
      if [[ -n "$extra" ]]; then
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account1": {"apikey": strenv(DS_KEY)}, "account2": {"apikey": strenv(DS_EXTRA)}}}'
      else
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"account1": {"apikey": strenv(DS_KEY)}}}'
      fi
      ;;
    dualapp)
      if [[ -n "$app2_key" && -n "$app2_sec" ]]; then
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"app1": {"apikey": strenv(DS_KEY), "secret": strenv(DS_EXTRA)}, "app2": {"apikey": strenv(DS_APP2_KEY), "secret": strenv(DS_APP2_SEC)}}}'
      else
        expr='{"name": strenv(DS_NAME), "ttl": (env(DS_TTL) | tonumber), "creds": {"app1": {"apikey": strenv(DS_KEY), "secret": strenv(DS_EXTRA)}}}'
      fi
      ;;
    *) fail "Unknown credential type: $type"; return 1 ;;
  esac

  (
    umask 077
    DS_NAME="$name" DS_TTL="$ttl" DS_KEY="$key" DS_EXTRA="$extra" \
    DS_APP2_KEY="$app2_key" DS_APP2_SEC="$app2_sec" \
      yq -i "(.datasources |= (map(select(.name != strenv(DS_NAME))) + [$expr]))" "$DS_CFG"
  )
  chmod 600 "$DS_CFG" 2>/dev/null || true
}

# Appends an additional named credential slot (`account2`, `account3`, ... or `app2`, ...)
# under an existing datasource entry for Amass multi-key rate-limit rotation.
append_source_cred() {
  local name="$1" ttl="$2" type="$3" key="$4" extra="${5:-}"
  ensure_datasources_cfg || return 1
  ensure_main_cfg || return 1

  if [[ -z "$(existing_entry "$name")" ]]; then
    upsert_source "$name" "$ttl" "$type" "$key" "$extra"
    return $?
  fi

  local prefix="account"
  [[ "$type" == "dualapp" ]] && prefix="app"

  local used n=1 slot=""
  used="$(DS_NAME="$name" yq -r '.datasources[]? | select(.name == strenv(DS_NAME)) | .creds | keys | .[]' "$DS_CFG" 2>/dev/null || true)"
  while true; do
    n=$((n + 1))
    slot="${prefix}${n}"
    if ! printf '%s\n' "$used" | grep -qx "$slot"; then
      break
    fi
  done

  local vexpr
  vexpr="$(cred_value_expr "$type" "$extra")" || return 1

  (
    umask 077
    DS_NAME="$name" DS_SLOT="$slot" DS_KEY="$key" DS_EXTRA="$extra" \
      yq -i "(.datasources[] | select(.name == strenv(DS_NAME)) | .creds[strenv(DS_SLOT)]) = $vexpr" "$DS_CFG"
  )
  chmod 600 "$DS_CFG" 2>/dev/null || true
}

# ---------- Credential collection per shape ----------------------------------
prompt_credentials() {
  local name="$1" type="$2" single_slot="${3:-false}"
  PROMPT_KEY=""
  PROMPT_EXTRA=""
  PROMPT_APP2_KEY=""
  PROMPT_APP2_SEC=""

  case "$type" in
    key)
      PROMPT_KEY="$(trim_ws "$(read_secret "  Paste your $name API key (hidden): ")")"
      [[ -n "$PROMPT_KEY" ]] || { warn "Empty key — skipped."; return 1; }
      ;;
    keysecret)
      if [[ "$name" == "Censys" ]]; then
        PROMPT_KEY="$(trim_ws "$(read_secret "  Paste your Censys Platform PAT (or legacy API ID) (hidden): ")")"
        [[ -n "$PROMPT_KEY" ]] || { warn "Empty key — skipped."; return 1; }
        PROMPT_EXTRA="$(trim_ws "$(read_secret "  Paste legacy Censys Secret (hidden, or Enter if using PAT): ")")"
      else
        PROMPT_KEY="$(trim_ws "$(read_secret "  Paste your $name API key / ID (hidden): ")")"
        [[ -n "$PROMPT_KEY" ]] || { warn "Empty key — skipped."; return 1; }
        PROMPT_EXTRA="$(trim_ws "$(read_secret "  Paste your $name SECRET (hidden): ")")"
        [[ -n "$PROMPT_EXTRA" ]] || { warn "Empty secret — skipped."; return 1; }
      fi
      ;;
    userpass)
      PROMPT_KEY="$(trim_ws "$(read_visible "  Enter your $name username / email: ")")"
      [[ -n "$PROMPT_KEY" ]] || { warn "Empty username — skipped."; return 1; }
      PROMPT_EXTRA="$(read_secret "  Paste your $name password (hidden): ")"
      PROMPT_EXTRA="${PROMPT_EXTRA//$'\r'/}"
      [[ -n "$PROMPT_EXTRA" ]] || { warn "Empty password — skipped."; return 1; }
      ;;
    userkey)
      PROMPT_KEY="$(trim_ws "$(read_visible "  Enter your $name username / email: ")")"
      [[ -n "$PROMPT_KEY" ]] || { warn "Empty username — skipped."; return 1; }
      PROMPT_EXTRA="$(trim_ws "$(read_secret "  Paste your $name API key (hidden): ")")"
      [[ -n "$PROMPT_EXTRA" ]] || { warn "Empty API key — skipped."; return 1; }
      ;;
    dualkey)
      PROMPT_KEY="$(trim_ws "$(read_secret "  Paste your $name API key (hidden): ")")"
      [[ -n "$PROMPT_KEY" ]] || { warn "Empty key — skipped."; return 1; }
      if [[ "$single_slot" != "true" ]]; then
        PROMPT_EXTRA="$(trim_ws "$(read_secret "  Paste second $name API key (hidden, Enter if none): ")")"
      fi
      ;;
    dualapp)
      PROMPT_KEY="$(trim_ws "$(read_visible "  Enter your $name App ID: ")")"
      [[ -n "$PROMPT_KEY" ]] || { warn "Empty App ID — skipped."; return 1; }
      PROMPT_EXTRA="$(trim_ws "$(read_secret "  Paste your $name App Secret (hidden): ")")"
      [[ -n "$PROMPT_EXTRA" ]] || { warn "Empty App Secret — skipped."; return 1; }
      if [[ "$single_slot" != "true" ]]; then
        PROMPT_APP2_KEY="$(trim_ws "$(read_visible "  Enter second $name App ID (Enter if none): ")")"
        if [[ -n "$PROMPT_APP2_KEY" ]]; then
          PROMPT_APP2_SEC="$(trim_ws "$(read_secret "  Paste second $name App Secret (hidden): ")")"
          [[ -n "$PROMPT_APP2_SEC" ]] || { warn "Empty second App Secret — dropping app2."; PROMPT_APP2_KEY=""; }
        fi
      fi
      ;;
    *) fail "Unknown credential type: $type"; return 1 ;;
  esac
  return 0
}

# ---------- One source walkthrough -------------------------------------------
setup_one_source() {
  require_yq_v4 || return 1
  local entry="$1" name ttl url type tier existing reply mode="replace"
  IFS='|' read -r name ttl url type tier <<<"$entry"
  existing="$(existing_entry "$name")"

  echo
  printf "%s%s[%s]%s %s %s(ttl: %sm, shape: %s)%s\n" \
    "$BOLD" "$CYAN" "$name" "$RESET" "$(tier_badge "$tier")" "$DIM" "$ttl" "$type" "$RESET"
  print_source_card "$name"
  [[ "$SUPPORT" == "broken" ]] || link "Signup / key page:  $url"

  if [[ -n "$existing" ]]; then
    ok "Already configured: $(existing_masked_summary "$name")"
    read -r -p "  [a]dd another key (rotate), [r]eplace all, [d]elete, [k]eep: " reply </dev/tty || return 0
    case "$reply" in
      [Aa]) mode="append" ;;
      [Rr]) mode="replace" ;;
      [Dd]) delete_source "$name"; ok "Removed $name."; return 0 ;;
      *)    return 0 ;;
    esac
  fi

  read -r -p "  [o]pen link, [e]nter credentials, [s]kip: " reply </dev/tty || return 0
  case "$reply" in
    o|O)
      if have open; then open "$url"
      elif have xdg-open; then xdg-open "$url"
      else link "Visit: $url"; fi
      ;;
    e|E) ;;
    *) warn "Skipped $name."; return 0 ;;
  esac

  local single_slot="false"
  [[ "$mode" == "append" ]] && single_slot="true"
  prompt_credentials "$name" "$type" "$single_slot" || return 0

  echo -n "  Verifying credentials... "
  set +e; validate_key "$name" "$PROMPT_KEY" "$PROMPT_EXTRA"; local rc=$?; set -e
  local detail=""
  [[ -n "$VALIDATION_NOTE" ]] && detail=" ($VALIDATION_NOTE)"
  case "$rc" in
    0)
      printf "%svalid ✔%s%s\n" "$GREEN" "$RESET" "$detail"
      ;;
    1)
      printf "%srejected ✘%s%s\n" "$RED" "$RESET" "$detail"
      confirm "  Save anyway?" || return 0
      ;;
    3)
      printf "%scould not verify%s%s\n" "$YELLOW" "$RESET" "$detail"
      confirm "  Save anyway?" || return 0
      ;;
    *)
      printf "%sno online check available%s%s\n" "$YELLOW" "$RESET" "$detail"
      ;;
  esac

  if [[ "$mode" == "append" ]]; then
    append_source_cred "$name" "$ttl" "$type" "$PROMPT_KEY" "$PROMPT_EXTRA"
  else
    upsert_source "$name" "$ttl" "$type" "$PROMPT_KEY" "$PROMPT_EXTRA" "$PROMPT_APP2_KEY" "$PROMPT_APP2_SEC"
  fi
  local shown="$PROMPT_KEY"
  [[ -n "$PROMPT_EXTRA" && "$type" != "dualkey" ]] && shown="$PROMPT_EXTRA"
  ok "Saved $name ($(mask_key "$shown"))."
}

# ---------- Parallel verification of all configured keys ---------------------
verify_configured_keys() {
  step "Verify configured API keys"
  require_yq_v4 || return 1
  if [[ ! -f "$DS_CFG" ]] || [[ "$(configured_count)" -eq 0 ]]; then
    warn "No configured keys found in $DS_CFG"
    return 0
  fi

  local tmpdir
  tmpdir="$(mktemp -d)"
  chmod 700 "$tmpdir" 2>/dev/null || true

  local e name type row slot k extra rest label idx=0 running=0
  for e in "${SOURCES[@]}"; do
    IFS='|' read -r name _ _ type _ <<<"$e"
    [[ -n "$(existing_entry "$name")" ]] || continue
    local slot_count
    slot_count="$(existing_pairs_all "$name" "$type" | wc -l | tr -d ' ')"

    while IFS= read -r row; do
      [[ -n "$row" ]] || continue
      slot="${row%%$'\t'*}"
      rest="${row#*$'\t'}"
      k="${rest%%$'\t'*}"
      extra="${rest#*$'\t'}"
      [[ "$rest" != *$'\t'* ]] && extra=""

      label="$name"
      [[ "$slot_count" -gt 1 ]] && label="$name ($slot)"
      idx=$((idx + 1))

      (
        set +e
        validate_key "$name" "$k" "$extra"
        rc=$?
        printf '%d|%s|%s\n' "$rc" "$label" "${VALIDATION_NOTE:-}" >"$tmpdir/$idx.res"
      ) &
      running=$((running + 1))
      if [[ $running -ge 10 ]]; then
        wait
        running=0
      fi
    done < <(existing_pairs_all "$name" "$type")
  done
  wait

  local i rc note valid_n=0 bad_n=0 skip_n=0
  for ((i = 1; i <= idx; i++)); do
    [[ -f "$tmpdir/$i.res" ]] || continue
    IFS='|' read -r rc label note <"$tmpdir/$i.res"
    local suffix=""
    [[ -n "$note" ]] && suffix=" ($note)"
    printf "  %-24s " "$label"
    case "$rc" in
      0) printf "%s✔ valid%s%s\n" "$GREEN" "$RESET" "$suffix"; valid_n=$((valid_n + 1)) ;;
      1) printf "%s✘ rejected%s%s\n" "$RED" "$RESET" "$suffix"; bad_n=$((bad_n + 1)) ;;
      3) printf "%s! inconclusive%s%s\n" "$YELLOW" "$RESET" "$suffix"; skip_n=$((skip_n + 1)) ;;
      *) printf "%s- unchecked%s%s\n" "$DIM" "$RESET" "$suffix"; skip_n=$((skip_n + 1)) ;;
    esac
  done
  rm -rf "$tmpdir"

  echo
  ok "Checked $idx credential(s): $valid_n valid, $bad_n rejected, $skip_n unchecked/inconclusive."
  [[ $bad_n -eq 0 ]]
}

# ---------- Import from subfinder / uncover / bbot / theHarvester / env ------
# Discovered items are collected into IMPORT_ITEMS as:
#   NAME|ORIGIN|KEY|EXTRA
IMPORT_ITEMS=()

queue_import_candidate() {
  local name="$1" origin="$2" key="$3" extra="${4:-}"
  key="$(trim_ws "$key")"
  extra="$(trim_ws "$extra")"
  [[ -n "$key" ]] || return 0
  [[ "$key" == "null" || "$key" == "YOUR_"* || "$key" == "REPLACE_"* ]] && return 0

  local entry type
  entry="$(lookup_catalog_entry "$name")" || return 0
  IFS='|' read -r name _ _ type _ <<<"$entry"

  local secret_scalar="$key"
  [[ "$type" == "userpass" || "$type" == "userkey" || "$type" == "dualapp" ]] && secret_scalar="$extra"
  [[ -n "$extra" && "$type" == "keysecret" ]] && secret_scalar="$extra"
  [[ -n "$secret_scalar" && "$secret_scalar" != "null" ]] || return 0

  # Skip if already stored in datasources.yaml or already queued in this import batch.
  source_has_secret "$name" "$secret_scalar" && return 0
  local item existing_name existing_key existing_extra existing_rest
  for item in "${IMPORT_ITEMS[@]+"${IMPORT_ITEMS[@]}"}"; do
    existing_name="${item%%|*}"
    existing_rest="${item#*|}"
    existing_rest="${existing_rest#*|}"
    existing_key="${existing_rest%%|*}"
    existing_extra="${existing_rest#*|}"
    if [[ "$existing_name" == "$name" && "$existing_key" == "$key" && "$existing_extra" == "$extra" ]]; then
      return 0
    fi
  done

  IMPORT_ITEMS+=("$name|$origin|$key|$extra")
}

scan_env_imports() {
  local pair var src
  local simple_vars=(
    "SHODAN_API_KEY:Shodan"
    "GITHUB_TOKEN:GitHub"
    "GH_TOKEN:GitHub"
    "GITLAB_TOKEN:GitLab"
    "PDCP_API_KEY:Chaos"
    "CHAOS_KEY:Chaos"
    "VIRUSTOTAL_API_KEY:VirusTotal"
    "VT_API_KEY:VirusTotal"
    "URLSCAN_API_KEY:URLScan"
    "OTX_API_KEY:AlienVault"
    "ALIENVAULT_API_KEY:AlienVault"
    "SECURITYTRAILS_API_KEY:SecurityTrails"
    "HUNTER_API_KEY:Hunter"
    "IPINFO_TOKEN:IPinfo"
    "IPDATA_API_KEY:IPdata"
    "FULLHUNT_API_KEY:FullHunt"
    "NETLAS_API_KEY:Netlas"
    "LEAKIX_API_KEY:LeakIX"
    "BINARYEDGE_API_KEY:BinaryEdge"
    "WHOISXML_API_KEY:WhoisXMLAPI"
    "BUILTWITH_API_KEY:BuiltWith"
    "BEVIGIL_API_KEY:BeVigil"
    "ONYPHE_API_KEY:ONYPHE"
    "QUAKE_TOKEN:Quake"
    "HACKERTARGET_API_KEY:HackerTarget"
    "CENSYS_PAT:Censys"
    "CENSYS_API_TOKEN:Censys"
  )
  for pair in "${simple_vars[@]}"; do
    var="${pair%%:*}"
    src="${pair#*:}"
    if [[ -n "${!var:-}" ]]; then
      queue_import_candidate "$src" "env:$var" "${!var}" ""
    fi
  done

  if [[ -n "${CENSYS_API_ID:-}" && -n "${CENSYS_API_SECRET:-}" ]]; then
    queue_import_candidate "Censys" "env:CENSYS_API_ID" "$CENSYS_API_ID" "$CENSYS_API_SECRET"
  fi
  if [[ -n "${FOFA_EMAIL:-}" && -n "${FOFA_KEY:-}" ]]; then
    queue_import_candidate "FOFA" "env:FOFA_KEY" "$FOFA_EMAIL" "$FOFA_KEY"
  fi
}

scan_pd_provider_yaml() {
  local file="$1" label="$2"
  [[ -f "$file" ]] && have_yq_v4 || return 0

  local mapping=(
    "shodan:Shodan:single"
    "github:GitHub:single"
    "gitlab:GitLab:single"
    "chaos:Chaos:single"
    "virustotal:VirusTotal:single"
    "urlscan:URLScan:single"
    "alienvault:AlienVault:single"
    "securitytrails:SecurityTrails:single"
    "hunter:Hunter:single"
    "ipinfo:IPinfo:single"
    "fullhunt:FullHunt:single"
    "netlas:Netlas:single"
    "leakix:LeakIX:single"
    "binaryedge:BinaryEdge:single"
    "whoisxmlapi:WhoisXMLAPI:single"
    "builtwith:BuiltWith:single"
    "bevigil:BeVigil:single"
    "onyphe:ONYPHE:single"
    "quake:Quake:single"
    "hackertarget:HackerTarget:single"
    "dnsdb:DNSDB:single"
    "dnsrepo:DNSRepo:single"
    "threatbook:ThreatBook:single"
    "intelx:IntelX:strip_host"
    "censys:Censys:optional_colon"
    "fofa:FOFA:colon"
    "passivetotal:PassiveTotal:colon"
    "zoomeye:ZoomEye:colon"
  )

  local m keyname amass_name mode val p1 p2
  for m in "${mapping[@]}"; do
    keyname="${m%%:*}"
    m="${m#*:}"
    amass_name="${m%%:*}"
    mode="${m#*:}"
    while IFS= read -r val; do
      val="$(trim_ws "$val")"
      [[ -z "$val" || "$val" == "null" ]] && continue
      case "$mode" in
        single)
          queue_import_candidate "$amass_name" "$label" "$val" ""
          ;;
        strip_host)
          [[ "$val" == *:* ]] && val="${val#*:}"
          queue_import_candidate "$amass_name" "$label" "$val" ""
          ;;
        optional_colon)
          if [[ "$val" == *:* ]]; then
            p1="${val%%:*}"; p2="${val#*:}"
            queue_import_candidate "$amass_name" "$label" "$p1" "$p2"
          else
            queue_import_candidate "$amass_name" "$label" "$val" ""
          fi
          ;;
        colon)
          if [[ "$val" == *:* ]]; then
            p1="${val%%:*}"; p2="${val#*:}"
            queue_import_candidate "$amass_name" "$label" "$p1" "$p2"
          fi
          ;;
      esac
    done < <(PD_KEY="$keyname" yq -r '.[strenv(PD_KEY)][]? // ""' "$file" 2>/dev/null || true)
  done
}

scan_theharvester_yaml() {
  local file="$1"
  [[ -f "$file" ]] && have_yq_v4 || return 0
  local pairs=(
    "shodan:Shodan"
    "github:GitHub"
    "virustotal:VirusTotal"
    "securityTrails:SecurityTrails"
    "hunter:Hunter"
    "bevigil:BeVigil"
    "binaryedge:BinaryEdge"
    "builtwith:BuiltWith"
    "fullhunt:FullHunt"
    "intelx:IntelX"
    "netlas:Netlas"
    "onyphe:ONYPHE"
    "pentestTools:PentestTools"
    "projectDiscovery:Chaos"
    "urlscan:URLScan"
    "whoisxml:WhoisXMLAPI"
  )
  local p hk src v cid csec
  for p in "${pairs[@]}"; do
    hk="${p%%:*}"; src="${p#*:}"
    v="$(TH_KEY="$hk" yq -r '.apikeys[strenv(TH_KEY)].key // ""' "$file" 2>/dev/null || true)"
    [[ -n "$v" && "$v" != "null" ]] && queue_import_candidate "$src" "theHarvester" "$v" ""
  done
  cid="$(yq -r '.apikeys.censys.id // ""' "$file" 2>/dev/null || true)"
  csec="$(yq -r '.apikeys.censys.secret // ""' "$file" 2>/dev/null || true)"
  if [[ -n "$cid" && "$cid" != "null" ]]; then
    [[ "$csec" == "null" ]] && csec=""
    queue_import_candidate "Censys" "theHarvester" "$cid" "$csec"
  fi
}

scan_bbot_yaml() {
  local file="$1"
  [[ -f "$file" ]] && have_yq_v4 || return 0
  local pairs=(
    "shodan_dns:Shodan"
    "virustotal:VirusTotal"
    "github:GitHub"
    "gitlab:GitLab"
    "chaos:Chaos"
    "securitytrails:SecurityTrails"
    "urlscan:URLScan"
    "hunterio:Hunter"
    "fullhunt:FullHunt"
    "bevigil:BeVigil"
    "builtwith:BuiltWith"
    "leakix:LeakIX"
    "otx:AlienVault"
    "ipdata:IPdata"
    "c99:C99"
    "censys:Censys"
  )
  local p mod src v
  for p in "${pairs[@]}"; do
    mod="${p%%:*}"; src="${p#*:}"
    v="$(BB_MOD="$mod" yq -r '.modules[strenv(BB_MOD)].api_key // ""' "$file" 2>/dev/null || true)"
    if [[ -n "$v" && "$v" != "null" ]]; then
      if [[ "$src" == "Censys" && "$v" == *:* ]]; then
        queue_import_candidate "Censys" "bbot" "${v%%:*}" "${v#*:}"
      else
        queue_import_candidate "$src" "bbot" "$v" ""
      fi
    fi
  done
}

import_existing_keys() {
  step "Import credentials from recon tools & environment"
  require_yq_v4 || return 1

  IMPORT_ITEMS=()
  local sf_cfg="${AMASS_IMPORT_SUBFINDER:-$HOME/.config/subfinder/provider-config.yaml}"
  local uc_cfg="${AMASS_IMPORT_UNCOVER:-$HOME/.config/uncover/provider-config.yaml}"
  local th_cfg="${AMASS_IMPORT_HARVESTER:-$HOME/.theHarvester/api-keys.yaml}"
  local bb_cfg="${AMASS_IMPORT_BBOT:-$HOME/.config/bbot/secrets.yml}"

  scan_env_imports
  scan_pd_provider_yaml "$sf_cfg" "subfinder"
  scan_pd_provider_yaml "$uc_cfg" "uncover"
  scan_theharvester_yaml "$th_cfg"
  scan_bbot_yaml "$bb_cfg"

  local total=${#IMPORT_ITEMS[@]}
  if [[ $total -eq 0 ]]; then
    warn "No new credentials found in env vars, subfinder, uncover, theHarvester, or bbot."
    return 0
  fi

  echo "  Found ${BOLD}${total}${RESET} new credential(s) not yet in datasources.yaml:"
  echo
  printf "    %-16s %-16s %s\n" "SOURCE" "ORIGIN" "CREDENTIAL"
  local item name origin key extra rest shown
  for item in "${IMPORT_ITEMS[@]}"; do
    name="${item%%|*}"
    rest="${item#*|}"
    origin="${rest%%|*}"
    rest="${rest#*|}"
    key="${rest%%|*}"
    extra="${rest#*|}"
    shown="$key"
    [[ -n "$extra" ]] && shown="$extra"
    printf "    %-16s %-16s %s\n" "$name" "$origin" "$(mask_key "$shown")"
  done
  echo

  confirm "  Import these $total credential(s) into $DS_CFG?" || { warn "Import cancelled."; return 0; }

  local imported=0 entry ttl type
  for item in "${IMPORT_ITEMS[@]}"; do
    name="${item%%|*}"
    rest="${item#*|}"
    rest="${rest#*|}"
    key="${rest%%|*}"
    extra="${rest#*|}"

    entry="$(lookup_catalog_entry "$name")" || continue
    IFS='|' read -r name ttl _ type _ <<<"$entry"

    if [[ -n "$(existing_entry "$name")" ]]; then
      append_source_cred "$name" "$ttl" "$type" "$key" "$extra"
    else
      upsert_source "$name" "$ttl" "$type" "$key" "$extra"
    fi
    imported=$((imported + 1))
  done

  ok "Imported $imported credential(s). Sources: $(progress_line)."
  echo "  Tip: run './amass_wizard.sh --verify' to live-check all imported keys."
}

# ---------- Free-tier quickstart ---------------------------------------------
# count_free used|other
count_free() {
  local e name tier n=0
  for e in "${SOURCES[@]}"; do
    IFS='|' read -r name _ _ _ tier <<<"$e"
    [[ "$tier" == "free" ]] || continue
    source_support "$name"
    if [[ "$1" == "used" ]]; then
      [[ "$SUPPORT" == "used" ]] && n=$((n + 1))
    elif [[ "$SUPPORT" != "used" ]]; then
      n=$((n + 1))
    fi
  done
  printf '%s' "$n"
}

# walk_sources free|all used|other: guided setup for one group.
walk_sources() {
  local e name tier
  for e in "${SOURCES[@]}"; do
    IFS='|' read -r name _ _ _ tier <<<"$e"
    [[ "$tier" != "retired" ]] || continue
    [[ "$1" == "all" || "$tier" == "free" ]] || continue
    source_support "$name"
    if [[ "$2" == "used" ]]; then
      [[ "$SUPPORT" == "used" ]] || continue
    else
      [[ "$SUPPORT" != "used" && "$SUPPORT" != "broken" ]] || continue
    fi
    setup_one_source "$e" || true
  done
}

# Sources this Amass ignores are offered separately, and --yes never adds them.
offer_other_sources() {
  $ASSUME_YES && return 0
  echo
  if confirm "  Also set up $2 sources that $AMASS_LABEL doesn't use? The keys won't change its results yet."; then
    walk_sources "$1" other
  fi
}

walk_free_sources() {
  require_yq_v4 || return 1
  detect_amass
  step "Free-tier quickstart ($(count_free used) free sources used by $AMASS_LABEL)"
  walk_sources free used
  offer_other_sources free "$(count_free other) more free"
  ok "Free-tier pass complete. Sources: $(progress_line)."
}

# ---------- API keys menu -----------------------------------------------------
setup_api_keys() {
  require_yq_v4 || return 1
  step "Data source API keys — guided setup"
  echo "  Type a ${BOLD}source name${RESET} (case-insensitive), ${BOLD}free${RESET} for the free ones,"
  echo "  ${BOLD}info <name>${RESET} for details, ${BOLD}import${RESET} from subfinder/env,"
  echo "  ${BOLD}verify${RESET} saved keys, ${BOLD}list${RESET} catalog, ${BOLD}all${RESET}, or ${BOLD}done${RESET}."
  while true; do
    read -r -p "  > source / info <name> / free / import / verify / list / all / done: " choice </dev/tty || break
    local lchoice; lchoice="$(lower "$(trim_ws "$choice")")"
    case "$lchoice" in
      done|""|"q") break ;;
      list)   print_catalog ;;
      free)   walk_free_sources ;;
      import) import_existing_keys || true ;;
      verify) verify_configured_keys || true ;;
      all)
        detect_amass
        walk_sources all used
        offer_other_sources all "the remaining"
        ;;
      "info "*) print_info "$(trim_ws "${lchoice#info }")" || true ;;
      *)
        local match=""
        if match="$(lookup_catalog_entry "$lchoice")"; then
          setup_one_source "$match"
        else
          warn "Unknown source '$choice'. Type 'list' for valid names."
        fi
        ;;
    esac
    ok "Sources: $(progress_line)."
  done
}

print_catalog() {
  local group title e name tier what mark saved rows cols=1000
  detect_amass
  [[ -t 1 ]] && cols="$(term_cols)"
  saved=$'\n'"$(configured_names)"$'\n'
  echo
  echo "  ${BOLD}Catalog (${#SOURCES[@]} sources, checked against $AMASS_LABEL)${RESET}"
  [[ "$AMASS_DETECTED" == "none" ]] &&
    warn "Couldn't read plugins from an installed Amass, so this assumes $KNOWN_AMASS."
  for group in used new keyless dev broken unused; do
    case "$group" in
      used)    title="Used: these keys improve your results" ;;
      new)     title="Plugin found: key use not confirmed by this wizard version" ;;
      keyless) title="Queried without a key: your key is ignored" ;;
      dev)     title="In development: not used yet, but worth keeping a key" ;;
      broken)  title="Service gone: Amass reads the key, but it does nothing" ;;
      unused)  title="Not used by $AMASS_LABEL" ;;
    esac
    rows=""
    for e in "${SOURCES[@]}"; do
      IFS='|' read -r name _ _ _ tier <<<"$e"
      source_support "$name"
      [[ "$SUPPORT" == "$group" ]] || continue
      IFS='|' read -r _ _ what _ <<<"$INFO"
      mark=" "
      [[ "$saved" == *$'\n'"$name"$'\n'* ]] && mark="${GREEN}✔${RESET}"
      (( ${#what} > cols - 32 )) && what="${what:0:$((cols - 35))}..."
      rows+="$(printf '  %s %-15s %-9s %s' "$mark" "$name" "$tier" "$what")"$'\n'
    done
    [[ -n "$rows" ]] && printf '\n  %s%s%s\n%s' "$BOLD" "$title" "$RESET" "$rows"
  done
  printf '\n  ✔ = key saved. Details: --info NAME\n\n'
}

# ---------- Scope domains & out-of-scope blacklists ---------------------------
is_valid_domain() {
  local d="$1"
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

add_scope_domain() {
  local d; d="$(lower "$(trim_ws "$1")")"
  is_valid_domain "$d" || return 1
  ensure_main_cfg || return 1
  (umask 077 && DOMAIN="$d" yq -i '.scope.domains = ((.scope.domains // []) + [strenv(DOMAIN)] | unique | sort)' "$MAIN_CFG")
  chmod 600 "$MAIN_CFG" 2>/dev/null || true
}

remove_scope_domain() {
  local d; d="$(lower "$(trim_ws "$1")")"
  [[ -f "$MAIN_CFG" ]] && require_yq_v4 || return 0
  (umask 077 && DOMAIN="$d" yq -i 'if .scope.domains then .scope.domains |= map(select(. != strenv(DOMAIN))) else . end' "$MAIN_CFG")
  chmod 600 "$MAIN_CFG" 2>/dev/null || true
}

add_scope_blacklist() {
  local d; d="$(lower "$(trim_ws "$1")")"
  is_valid_domain "$d" || return 1
  ensure_main_cfg || return 1
  (umask 077 && DOMAIN="$d" yq -i '.scope.blacklist = ((.scope.blacklist // []) + [strenv(DOMAIN)] | unique | sort)' "$MAIN_CFG")
  chmod 600 "$MAIN_CFG" 2>/dev/null || true
}

remove_scope_blacklist() {
  local d; d="$(lower "$(trim_ws "$1")")"
  [[ -f "$MAIN_CFG" ]] && require_yq_v4 || return 0
  (umask 077 && DOMAIN="$d" yq -i 'if .scope.blacklist then .scope.blacklist |= map(select(. != strenv(DOMAIN))) else . end' "$MAIN_CFG")
  chmod 600 "$MAIN_CFG" 2>/dev/null || true
}

setup_scope() {
  step "Scope: target domains & out-of-scope blacklist"
  ensure_main_cfg || return 1

  while true; do
    local current bl line
    current="$(yq -r '.scope.domains[]? // ""' "$MAIN_CFG" 2>/dev/null || true)"
    bl="$(yq -r '.scope.blacklist[]? // ""' "$MAIN_CFG" 2>/dev/null || true)"

    if [[ -n "$current" ]]; then
      echo "  In-scope domains:"
      while IFS= read -r line; do
        [[ -n "$line" ]] && printf "    %s+%s %s\n" "$GREEN" "$RESET" "$line"
      done <<<"$current"
    else
      warn "No domains in scope yet."
    fi

    if [[ -n "$bl" ]]; then
      echo "  Blacklisted (out-of-scope) subdomains:"
      while IFS= read -r line; do
        [[ -n "$line" ]] && printf "    %s-%s %s\n" "$RED" "$RESET" "$line"
      done <<<"$bl"
    fi

    local reply d
    read -r -p "  [a]dd domain, [r]emove domain, [b]lacklist subdomain, [u]nblacklist, [d]one: " reply </dev/tty || break
    case "$reply" in
      [Aa])
        read -r -p "  Domain to add (e.g. example.com): " d </dev/tty || break
        [[ -z "$d" ]] && continue
        if add_scope_domain "$d"; then ok "Added $(lower "$(trim_ws "$d")")"; else warn "Invalid domain '$d'."; fi
        ;;
      [Rr])
        read -r -p "  Domain to remove: " d </dev/tty || break
        [[ -z "$d" ]] && continue
        remove_scope_domain "$d"
        ok "Removed $(lower "$(trim_ws "$d")")"
        ;;
      [Bb])
        read -r -p "  Out-of-scope subdomain to blacklist (e.g. oos.example.com): " d </dev/tty || break
        [[ -z "$d" ]] && continue
        if add_scope_blacklist "$d"; then ok "Blacklisted $(lower "$(trim_ws "$d")")"; else warn "Invalid hostname '$d'."; fi
        ;;
      [Uu])
        read -r -p "  Blacklisted subdomain to remove: " d </dev/tty || break
        [[ -z "$d" ]] && continue
        remove_scope_blacklist "$d"
        ok "Unblacklisted $(lower "$(trim_ws "$d")")"
        ;;
      ""|[Dd]|[Qq]) break ;;
      *) warn "Choose a, r, b, u, or d." ;;
    esac
  done
}

# ---------- Install ------------------------------------------------------------
install_amass() {
  step "Install Amass"
  if have amass; then ok "Installed: $(amass -version 2>&1 | head -1)"; return; fi
  if have brew; then
    echo "  Installing with Homebrew (this can take a while)..."
    brew install amass
    have amass && ok "Amass installed." || fail "'amass' not on PATH — restart shell."
  elif have go; then
    if confirm "  Homebrew not found, but Go is installed. Install Amass v5 via 'go install'?"; then
      go install -v github.com/owasp-amass/amass/v5/cmd/amass@master
      local gobin; gobin="$(go env GOPATH 2>/dev/null)/bin"
      if have amass; then
        ok "Amass installed."
      else
        warn "Installed to $gobin — add it to your PATH: export PATH=\"\$PATH:$gobin\""
      fi
    fi
  else
    fail "Neither Homebrew nor Go found. Install Homebrew or Go, then run:"
    echo "    go install -v github.com/owasp-amass/amass/v5/cmd/amass@master" >&2
    return 1
  fi
}

# ---------- Status / smoke test -------------------------------------------------
status_report() {
  step "Status"
  have amass && ok "amass: $(command -v amass) ($(amass -version 2>&1 | head -1))" || warn "amass: not installed"
  have_yq_v4 && ok "yq: $(yq --version 2>&1 | head -1)" || warn "yq: mikefarah/yq v4 missing"
  have curl && ok "curl: $(command -v curl)" || warn "curl: not installed (live checks disabled)"
  if [[ -f "$MAIN_CFG" ]]; then
    local linked=""
    if have_yq_v4; then
      linked="$(yq -r '.options.datasources // ""' "$MAIN_CFG" 2>/dev/null || true)"
    fi
    if [[ -n "$linked" ]]; then
      ok "config.yaml exists (datasources -> $linked)"
    else
      warn "config.yaml exists, but options.datasources is not set"
    fi
  else
    warn "config.yaml missing (will be created automatically)"
  fi

  if [[ -f "$DS_CFG" ]] && have_yq_v4; then
    ok "datasources.yaml: $(progress_line)"
    detect_amass
    [[ "$AMASS_DETECTED" == "none" ]] &&
      warn "Couldn't read plugins from an installed Amass, so this assumes $KNOWN_AMASS."
    local name used_rows="" idle_rows="" row reason
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      source_support "$name"
      row="$(printf '    %-16s %s' "$name" "$(existing_masked_summary "$name")")"
      if [[ "$SUPPORT" == "used" ]]; then
        used_rows+="$row"$'\n'
      else
        case "$SUPPORT" in
          broken)  reason="service gone" ;;
          keyless) reason="key ignored" ;;
          dev)     reason="in development" ;;
          new)     reason="plugin found, key use not confirmed" ;;
          *)       reason="no plugin"
                   lookup_catalog_entry "$name" >/dev/null || reason="unknown name, check the spelling" ;;
        esac
        idle_rows+="$row ($reason)"$'\n'
      fi
    done < <(configured_names)
    [[ -n "$used_rows" ]] && printf '\n  %sKeys %s will use%s\n%s' "$BOLD" "$AMASS_LABEL" "$RESET" "$used_rows"
    [[ -n "$idle_rows" ]] && printf '\n  %sSaved, but not improving results%s\n%s' "$BOLD" "$RESET" "$idle_rows"
    return 0
  else
    warn "datasources.yaml missing (will be created when you add your first key)"
  fi
}

smoke_test() {
  step "Smoke test"
  if [[ -f "$DS_CFG" ]] && have_yq_v4; then
    if yq '.datasources | length' "$DS_CFG" >/dev/null 2>&1; then
      ok "datasources.yaml syntax valid"
    else
      fail "datasources.yaml failed YAML parse!"
    fi
  fi
  if [[ -f "$MAIN_CFG" ]] && have_yq_v4; then
    if yq '.' "$MAIN_CFG" >/dev/null 2>&1; then
      ok "config.yaml syntax valid"
    else
      fail "config.yaml failed YAML parse!"
    fi
  fi

  if ! have amass; then
    fail "amass not found on PATH."
    return 0
  fi
  ok "amass on PATH: $(command -v amass)"
  echo "  Example run (Amass v5):"
  echo "    amass enum -config \"$MAIN_CFG\" -d example.com"
  echo "    amass subs -names -d example.com -o \"$HOME/amass_subdomains.txt\""
  echo

  if ! $NONINTERACTIVE && confirm "  Run a quick 1-minute passive smoke test against owasp.org?"; then
    ensure_main_cfg || return 1
    local tmpdir count
    tmpdir="$(mktemp -d)"
    echo "  Running passive enumeration (up to 60s)..."
    amass enum -config "$MAIN_CFG" -dir "$tmpdir" -log "$tmpdir/amass.log" -d owasp.org -timeout 1 >/dev/null 2>&1 || true
    count="$(amass subs -dir "$tmpdir" -names -d owasp.org 2>/dev/null | wc -l | tr -d ' ')"
    ok "Passive smoke test finished: discovered $count subdomain(s) for owasp.org."
    if [[ -s "$tmpdir/amass.log" ]]; then
      local errs line
      errs="$(grep -iE 'error|unauthorized|invalid|forbidden|401|403' "$tmpdir/amass.log" 2>/dev/null | head -5 || true)"
      if [[ -n "$errs" ]]; then
        warn "Recent warnings in amass.log:"
        while IFS= read -r line; do
          printf "    %s\n" "$line"
        done <<<"$errs"
      fi
    fi
    rm -rf "$tmpdir"
  fi
}

# ---------- Main ------------------------------------------------------------------
# term_cols: terminal width. Call it as $(term_cols) only after checking
# [[ -t 1 ]] yourself: inside $(...) stdout is a pipe, so neither tput nor
# a -t 1 test can see the terminal.
term_cols() {
  local c
  c="$(stty size </dev/tty 2>/dev/null)" && c="${c##* }"
  [[ "$c" =~ ^[0-9]+$ ]] || c="${COLUMNS:-80}"
  printf '%s' "$c"
}

# rule N: a line of N box-drawing dashes (no tr: BSD tr mangles UTF-8).
rule() {
  local i out=""
  for ((i = 0; i < $1; i++)); do out+="─"; done
  printf '%s%s%s\n' "$C_BORDER" "$out" "$C_RST"
}

# A loving parody of Amass's own banner.
banner() {
  local cols="${COLUMNS:-80}"
  [[ -t 1 ]] && cols="$(term_cols)"
  if (( cols < 80 )); then
    printf '\n %s▌WIZARD%s %sv%s%s  %samass v5 setup%s   %slegit{biz} —research%s\n\n' \
      "$C_EMB" "$C_RST" "$C_DIM" "$VERSION" "$C_RST" "$C_MUTED" "$C_RST" "$C_FG" "$C_RST"
    return
  fi
  printf '\n%s' "$C_EM"
  cat <<'EOF'
      .+++:.         .o.                                                  .+&
    +W@@@@@@@8+:.    :@:                                                  &@+
    o@+   .+.   +@o       :W@@WWW@@8     .+o8W8o.    &@+ .+W@@o     .+o8W8o&@+
    W@:   &@+   :@W .o@   ..    .#@o   :#@#+..+@@:   &@+o@#:.:@&  :#@#+..+@@+
    &@+   &@+   +@& :@@        .@W:   +@W.     &@+   &@@W.       +@W.     &@+
    +@W   &@+   W@+  @@       o@#.    @@.      &@+   &@W         @@.      &@+
    .@@.  8@8  .@@.  @@      W@o      @@       &@+   &@+         @@       &@+
     W@: .@@@. :@W   @@     +@8.      W@:     .@@+   &@+         W@:     .@@+
     :@W.W@ @W.W@:   @@    &@+        :@W:  .+@#@+   &@+         :@W:  .+@#@+
      +@@#. .#@@+    W@.  o@@WWWW@@&.  :W@WW@#:#@:   &@+          :W@WW@#:#@:
       .:     :.     :@W:         .:+   .+oo+.  :@W: :&:           .+oo+.  :@W:
      +o&&&&&&&+.     ..
EOF
  printf '%s\n' "$C_RST"
  printf '%s%79s%s\n' "$C_DIM" "v$VERSION" "$C_RST"
  # Pre-padded: printf pads by bytes, and the em dash is 3 of them.
  printf '%s%s%s\n' "$C_MUTED" "                                            legit{biz} —research - @legitbizXYZ" "$C_RST"
  printf '%s%s%s\n\n' "$C_MUTED" "                                  In-depth API Key Wrangling and YAML Avoidance" "$C_RST"
}

HELP_TIPS=(
  "--import pulls keys from subfinder, uncover, bbot and theHarvester."
  "--verify live-checks your keys in parallel. typos show in seconds."
  "--free walks the free sources your amass really uses. start there."
  "--info NAME says what a source is good for, and if amass uses it."
  "AMASS_CONFIG_DIR points the wizard at a different amass config."
  "keys are masked on screen and the config dir is locked to chmod 700."
)

print_help() {
  banner
  local e tier total=${#SOURCES[@]} free=0 keys cols="${COLUMNS:-80}"
  [[ -t 1 ]] && cols="$(term_cols)"
  (( cols > 80 )) && cols=80
  for e in "${SOURCES[@]}"; do
    IFS='|' read -r _ _ _ _ tier <<<"$e"
    [[ "$tier" == "free" ]] && free=$((free + 1))
  done

  printf '%sUsage:%s %samass-wizard%s %s[--free|--import|--verify|--check|--list|--info NAME] [-y]%s\n\n' \
    "$C_DIM" "$C_RST" "$C_EMB" "$C_RST" "$C_FG" "$C_RST"
  local row
  for row in \
    "(none)|Interactive install & config wizard" \
    "--free|Walk the free data sources your Amass uses" \
    "--import|Import keys from subfinder/uncover/bbot/theHarvester/env" \
    "--verify|Live-validate all configured keys in parallel" \
    "--check|Report current status only" \
    "--list|Show all $total sources, grouped by what your Amass uses" \
    "--info NAME|What a source does, its strengths, and its limits" \
    "-y, --yes|Auto-confirm non-destructive prompts (e.g. with --import)" \
    "-h, --help|Show the program usage message"; do
    printf '  %s%-12s%s %s%s%s\n' "$C_EMB" "${row%%|*}" "$C_RST" "$C_MUTED" "${row#*|}" "$C_RST"
  done
  echo

  rule "$cols"
  printf ' %s●%s %s%s%s%s sources%s   %s●%s %s%s%s%s free%s   ' \
    "$C_EM" "$C_RST" "$C_FG" "$total" "$C_RST" "$C_MUTED" "$C_RST" \
    "$C_EM" "$C_RST" "$C_FG" "$free" "$C_RST" "$C_MUTED" "$C_RST"
  if [[ ! -f "$DS_CFG" ]]; then
    printf '%s▲%s %skeys: none yet (run the wizard)%s\n' "$C_AMBER" "$C_RST" "$C_DIM" "$C_RST"
  elif ! have_yq_v4; then
    printf '%s▲%s %skeys: install yq v4 to count%s\n' "$C_AMBER" "$C_RST" "$C_DIM" "$C_RST"
  else
    keys="$(configured_count)"
    printf '%s●%s %s%s/%s keys set (--verify)%s\n' "$C_EM" "$C_RST" "$C_DIM" "$keys" "$total" "$C_RST"
  fi
  rule "$cols"
  printf ' %s┃%s %slegit{biz} —research%s   %s%sresearch.legitbiz.xyz%s\n' \
    "$C_EM" "$C_RST" "$C_FG" "$C_RST" "$C_EM" "$C_UL" "$C_RST"
  printf ' %s┃%s %swe find it before they do.%s\n' "$C_EM" "$C_RST" "$C_MUTED" "$C_RST"
  printf ' %stip ›%s %s%s%s\n\n' "$C_EMB" "$C_RST" "$C_DIM" "${HELP_TIPS[RANDOM % ${#HELP_TIPS[@]}]}" "$C_RST"
}

[[ "${BASH_SOURCE[0]:-$0}" != "$0" ]] && return 0

if $SHOW_HELP; then print_help; exit 0; fi

if $NONINTERACTIVE; then banner; status_report; exit 0; fi

banner
if $LIST_ONLY; then print_catalog; exit 0; fi
if [[ -n "$INFO_NAME" ]]; then print_info "$INFO_NAME"; exit $?; fi
if $VERIFY_ONLY; then verify_configured_keys; exit $?; fi
if $IMPORT_ONLY; then import_existing_keys; exit $?; fi
if $FREE_ONLY; then walk_free_sources; exit 0; fi

require_yq_v4 || true

while true; do
  step "Main menu"
  echo "   1) Install Amass"
  echo "   2) Free-tier quickstart (free sources your Amass uses)"
  echo "   3) Configure data source API keys (all ${#SOURCES[@]})"
  echo "   4) Import keys from subfinder / uncover / bbot / theHarvester / env"
  echo "   5) Verify configured API keys (parallel live check)"
  echo "   6) Manage scope domains & blacklist"
  echo "   7) Status & smoke test"
  echo "   q) Quit"
  read -r -p "  Choose: " m </dev/tty || exit 0
  case "$m" in
    1) install_amass || true ;;
    2) walk_free_sources || true ;;
    3) setup_api_keys || true ;;
    4) import_existing_keys || true ;;
    5) verify_configured_keys || true ;;
    6) setup_scope || true ;;
    7) status_report; smoke_test ;;
    q|Q|"" ) break ;;
    *) warn "1-7 or q." ;;
  esac
done
step "Done"
