#!/usr/bin/env bash
set -euo pipefail

# ──────────────────────────────────────────────────────────────────────────────
# Ekai deployer
# Usage: curl -fsSL https://raw.githubusercontent.com/ekai-ai/ekai-deployer/refs/heads/main/install.sh | bash
#        curl -fsSL .../install.sh | bash -s -- [options]    (see --help)
# ──────────────────────────────────────────────────────────────────────────────

usage() {
  cat <<'EOF'
Ekai deployer

Usage: install.sh [options]

With no options it asks what to deploy and where. Options:

  --config <file>   Deploy to Azure from a settings file instead of answering
                    questions: the JSON terraform-azurerm-ekai reads from
                    env/<env>.tfvars.json. It is checked, then copied there.
                    Relative file paths in it (tls.cert_file, tls.key_file)
                    are relative to the terraform-azurerm-ekai folder.
  --preflight       Check only: download the Terraform repo, write and check
                    the settings, run its preflight checks and the permission
                    check, print the report and exit (non-zero if anything
                    failed). Creates nothing in the cloud.
  --yes, -y         With --config: don't ask, take the default for every
                    confirmation. Runs the preflight checks first and
                    deploys only if they pass. Doesn't install missing tools.
                    With --preflight too it needs no terminal.
  --version <tag>   Which release of the Terraform repo to download, e.g.
                    v0.2.0, or "main". Default for Azure: the latest release
                    (main while there is none); AWS and GCP: main.
  -h, --help        Show this help.

Examples:
  install.sh --config ./prod.tfvars.json --preflight
  install.sh --config ./prod.tfvars.json --yes --version v0.2.0
EOF
}

CONFIG_FILE=""
PREFLIGHT_ONLY=0
ASSUME_YES=0
REPO_VERSION=""
DEPLOY_TOKEN="" # set once the browser login has run
# A function, so "$@" is still the original arguments for the re-exec below.
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --config | --version)
        if [ $# -lt 2 ] || [ -z "$2" ] || [ "${2#-}" != "$2" ]; then
          echo "ERROR: $1 needs a value (see --help)." >&2
          exit 2
        fi
        if [ "$1" = "--config" ]; then CONFIG_FILE="$2"; else REPO_VERSION="$2"; fi
        shift 2
        ;;
      --config=*) CONFIG_FILE="${1#*=}"; shift ;;
      --version=*) REPO_VERSION="${1#*=}"; shift ;;
      --preflight) PREFLIGHT_ONLY=1; shift ;;
      --yes | -y) ASSUME_YES=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *)
        echo "ERROR: unknown option: $1 (see --help)." >&2
        exit 2
        ;;
    esac
  done
  # Without a settings file the first question (local or cloud) has no default,
  # so --yes alone could only stop there.
  if [ "$ASSUME_YES" -eq 1 ] && [ -z "$CONFIG_FILE" ]; then
    echo "ERROR: --yes needs --config <file>: without a settings file there are questions only you can answer." >&2
    exit 2
  fi
  if [ -n "$REPO_VERSION" ] && [[ ! "$REPO_VERSION" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "ERROR: --version \"${REPO_VERSION}\" isn't a release tag like v0.2.0." >&2
    exit 2
  fi
}
parse_args "$@"

# Everything below needs a real controlling terminal -- the re-exec further
# down redirects from /dev/tty, and most of the script prompts for input via
# `read ... < /dev/tty`. Fail fast with a clear message instead of letting
# some read deep in the script die with a cryptic "/dev/tty: No such device
# or address" when there's no terminal at all (CI, nohup, any other fully
# non-interactive context). The one exception: --config --preflight --yes
# asks nothing, so it can run in CI.
HAVE_TTY=0
{ : < /dev/tty; } 2>/dev/null && HAVE_TTY=1
if [ "$HAVE_TTY" -eq 0 ] && ! { [ -n "$CONFIG_FILE" ] && [ "$PREFLIGHT_ONLY" -eq 1 ] && [ "$ASSUME_YES" -eq 1 ]; }; then
  echo "ERROR: this installer needs an interactive terminal (it prompts for input and redirects via /dev/tty) -- it can't run in a non-interactive context. Only a check (--config <file> --preflight --yes) can run without one." >&2
  exit 1
fi

# Only line to touch when merging dev -> staging -> main — everything below
# derives from it, so PORTAL_URL and BASE_URL can't drift out of sync with
# each other the way they did before.
DEPLOYER_ENV="staging"  # dev | staging | main
if [ "$DEPLOYER_ENV" = "main" ]; then
  PORTAL_URL="https://licensing.ekai.ai"
else
  PORTAL_URL="https://${DEPLOYER_ENV}.licensing.ekai.ai"
fi
CALLBACK_PORT="${EKAI_CALLBACK_PORT:-9999}"
BASE_URL="https://raw.githubusercontent.com/ekai-ai/ekai-deployer/refs/heads/${DEPLOYER_ENV}"
COMPOSE_URL="${BASE_URL}/local-deploy/docker-compose.yml"
ENV_EXAMPLE_URL="${BASE_URL}/local-deploy/.env.example"
ENV_FILE=".env"
COMPOSE_FILE="docker-compose.yml"
LOCAL_DIR="ekai-local-deployment" # relative to cwd; holds the local deploy's compose + env
NORTHWIND_DIR_URL="${BASE_URL}/local-deploy/northwind"  # load.sh + setup.sql
NORTHWIND_DB="northwind"
NORTHWIND_USER="northwind"
NORTHWIND_PASSWORD="northwind"
PG_CONTAINER="ekai-postgres"
# All three self-service Terraform repos follow the same
# terraform-<segment>-ekai naming -- GCP's repo says "google", not "gcp",
# and Azure's says "azurerm" (the real Terraform provider name), not
# "azure" -- the Terraform Registry derives a module's provider strictly
# from this same repo-name segment, so this isn't just cosmetic -- so the
# provider->segment mapping is its own one-line lookup rather than
# assuming the cloud name always matches the repo name.
cloud_repo_segment() {
  case "$1" in
    gcp)   echo "google" ;;
    azure) echo "azurerm" ;;
    *)     echo "$1" ;;
  esac
}
cloud_repo_name() {
  echo "terraform-$(cloud_repo_segment "$1")-ekai"
}
cloud_deploy_dir() {
  echo "terraform-$(cloud_repo_segment "$1")-ekai" # relative to cwd, downloaded below
}

GCP_DEPLOY_DIR=$(cloud_deploy_dir gcp)
AWS_DEPLOY_DIR=$(cloud_deploy_dir aws)
AZURE_DEPLOY_DIR=$(cloud_deploy_dir azure)

# When run via `curl ... | bash`, this script's own stdin is a pipe, not a
# real terminal -- and with the whole process tree rooted that way, deeply
# nested children (self-deploy.sh's own terraform calls, two levels down in
# the cloud deploy paths) can lose proper foreground-terminal association
# and silently suppress their live progress output, even though fd 1
# nominally still points at the terminal (confirmed live: a targeted apply
# ran and completed correctly with zero output reaching the terminal).
# Re-exec from a freshly-downloaded real file instead of continuing to run
# from the pipe -- a real file as $0 restores normal job-control/foreground
# behavior for everything this script goes on to run. Re-downloads rather
# than trying to recover the remainder of the current pipe, since bash may
# have already buffered an unknown amount of this script's own source out
# of it by this point.
#
# With no terminal at all (a CI check: --config --preflight --yes), the same
# re-exec takes stdin from /dev/null instead: bash would otherwise keep
# reading this script from the pipe that every child (preflight.sh, az, jq)
# inherits, and one that reads stdin would eat part of the script. Only when
# bash really is reading the script from stdin (no BASH_SOURCE): run from a
# file, there's no pipe to protect, and re-downloading would swap the file
# for another version.
REEXEC_STDIN=/dev/tty
[ "$HAVE_TTY" -eq 1 ] || REEXEC_STDIN=/dev/null
if [ ! -t 0 ] && [ -z "${EKAI_INSTALL_REEXEC:-}" ] &&
  { [ "$HAVE_TTY" -eq 1 ] || [ "${#BASH_SOURCE[@]}" -eq 0 ]; }; then
  # No .sh suffix: BSD mktemp (macOS) only randomizes a trailing run of X's
  # -- X's followed by a suffix are left completely literal, so every run
  # tried to create the exact same /tmp/ekai-install-XXXXXX.sh and failed
  # with "File exists" the moment a prior run's copy was still there.
  # `|| true` kept, not removed -- mktemp failing here is meant to fall
  # through to the else branch below (continue from the pipe) rather than
  # kill the whole install under set -e. Dropped 2>/dev/null specifically so
  # the real reason (disk full, permissions, ...) actually reaches the
  # user instead of being silently swallowed.
  SELF_COPY=$(mktemp /tmp/ekai-install-XXXXXX || true)
  if [ -n "$SELF_COPY" ] && curl -fsSL "${BASE_URL}/install.sh" -o "$SELF_COPY"; then
    chmod +x "$SELF_COPY"
    # Only drain/discard the rest of curl | bash's own pipe now, right
    # before exec -- never before knowing we'll actually reach it. Starting
    # this any earlier races bash's own need to keep reading ITS script
    # from this same fd if mktemp/curl above fail instead and the else
    # branch below runs with no exec: confirmed live, the background cat
    # had already silently drained the rest of the script out from under
    # bash by the time execution reached here, so everything after this
    # whole if/fi block silently never ran, with bash exiting 0 as if it
    # had. Without this at all, the `< /dev/tty` redirect on the exec
    # below closes this pipe's read end while curl (the outer one, piping
    # this whole script in) may still be mid-write, and IT exits with
    # "curl: (23) Failure writing output to destination".
    cat <&0 >/dev/null &
    EKAI_INSTALL_REEXEC=1 exec bash "$SELF_COPY" "$@" < "$REEXEC_STDIN"
  else
    echo "Warning: could not re-download install.sh for a clean re-exec; continuing from the pipe as-is (live progress output may be suppressed for nested Terraform runs)." >&2
    rm -f "$SELF_COPY"
  fi
fi

# We're now running as the freshly-downloaded $SELF_COPY from the exec above
# (EKAI_INSTALL_REEXEC=1 and $0 is that temp file) -- the process that
# created it replaced itself via exec, so it never got a chance to clean it
# up afterward. Unlinking the still-running script file is safe (standard
# self-deleting-script trick); the trap covers every exit path (success,
# error under set -e, Ctrl-C), not just the happy one, so these don't pile
# up in /tmp across repeated runs -- confirmed to be what caused the earlier
# mktemp "File exists" collisions (same path left behind by a prior
# successful run, before the fix was in place to randomize it properly).
if [ -n "${EKAI_INSTALL_REEXEC:-}" ]; then
  trap 'rm -f -- "$0"' EXIT
fi

# ── Colours ───────────────────────────────────────────────────────────────────
bold=$(tput bold 2>/dev/null || true)
reset=$(tput sgr0 2>/dev/null || true)
green=$(tput setaf 2 2>/dev/null || true)
yellow=$(tput setaf 3 2>/dev/null || true)
red=$(tput setaf 1 2>/dev/null || true)
cyan=$(tput setaf 6 2>/dev/null || true)

info()    { echo "${cyan}${bold}→${reset} $*"; }
success() { echo "${green}${bold}✓${reset} $*"; }
warn()    { echo "${yellow}${bold}!${reset} $*"; }
error()   { echo "${red}${bold}✗${reset} $*" >&2; }
die()     { error "$*"; exit 1; }

# ── OS check ──────────────────────────────────────────────────────────────────
case "$(uname -s)" in
  Linux|Darwin) ;;
  MINGW*|MSYS*|CYGWIN*)
    die "Native Windows is not supported. Please run this script inside WSL2." ;;
  *)
    warn "Unrecognised OS: $(uname -s) — proceeding anyway." ;;
esac

# ── Dependency checks ─────────────────────────────────────────────────────────
# need() records a missing tool instead of dying immediately, so a batch of
# independent checks (e.g. all GCP prereqs) can run to completion and report
# everything that's missing — each with how to install it — in one go, rather
# than stopping at the first. Each miss is warned inline (with remediation) as
# it's found; fail_if_missing_tools just dies afterward without repeating it.
# Usage: need <tool> [remediation text]
_missing_tools=""
need() {
  local tool="$1"
  local remediation="${2:-Please install it and re-run.}"
  command -v "$tool" &>/dev/null || {
    warn "Required tool not found: ${tool}. ${remediation}"
    _missing_tools="${_missing_tools} ${tool}"
    return 1
  }
  return 0
}

fail_if_missing_tools() {
  [ -z "$_missing_tools" ] || die "Missing required tools:${_missing_tools}. Install them (see above) and re-run."
}

reset_missing_tools() { _missing_tools=""; }

# ── Auto-install ──────────────────────────────────────────────────────────────
detect_pkg_manager() {
  if [ "$(uname -s)" = "Darwin" ]; then
    command -v brew &>/dev/null && { echo "brew"; return; }
  else
    command -v apt-get &>/dev/null && { echo "apt-get"; return; }
    command -v dnf &>/dev/null && { echo "dnf"; return; }
    command -v yum &>/dev/null && { echo "yum"; return; }
  fi
  echo "none"
}

# Per-tool, per-package-manager install commands for the GCP deploy path
# (gcloud, terraform, kubectl, gke-gcloud-auth-plugin, jq, dig). Binary name
# doesn't always match package name (e.g. `dig` ships in `dnsutils`/`bind-utils`),
# and gcloud/terraform aren't in the default apt/yum repos, so each needs its
# own real install command rather than a generic "<pkg-manager> install <tool>".
# Usage: install_cmd_for <tool> <pkg-manager> — prints the command, or nothing
# if there's no known auto-install path for that combination.
install_cmd_for() {
  local tool="$1" mgr="$2"
  case "${tool}:${mgr}" in
    gcloud:brew)
      echo "brew install --cask google-cloud-sdk" ;;
    gcloud:apt-get)
      echo 'curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list && sudo apt-get update && sudo apt-get install -y google-cloud-cli' ;;
    gcloud:dnf|gcloud:yum)
      echo "sudo ${mgr} install -y google-cloud-cli" ;;
    terraform:brew)
      echo "brew tap hashicorp/tap && brew install hashicorp/tap/terraform" ;;
    terraform:apt-get)
      echo 'curl -fsSL https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg && echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list && sudo apt-get update && sudo apt-get install -y terraform' ;;
    terraform:dnf|terraform:yum)
      echo "sudo ${mgr} install -y -q dnf-plugins-core 2>/dev/null; sudo ${mgr} config-manager --add-repo https://rpm.releases.hashicorp.com/RHEL/hashicorp.repo; sudo ${mgr} install -y terraform" ;;
    kubectl:brew)
      echo "brew install kubectl" ;;
    kubectl:apt-get|kubectl:dnf|kubectl:yum)
      # Installed as a gcloud component instead of via the package manager —
      # simpler than adding the separate Kubernetes apt/yum repo, and this
      # box already needs gcloud for the GCP path anyway.
      echo "gcloud components install kubectl --quiet" ;;
    gke-gcloud-auth-plugin:*)
      echo "gcloud components install gke-gcloud-auth-plugin --quiet" ;;
    jq:brew)
      echo "brew install jq" ;;
    jq:apt-get)
      echo "sudo apt-get install -y jq" ;;
    jq:dnf|jq:yum)
      echo "sudo ${mgr} install -y jq" ;;
    dig:brew)
      echo "brew install bind" ;;
    dig:apt-get)
      echo "sudo apt-get install -y dnsutils" ;;
    dig:dnf|dig:yum)
      echo "sudo ${mgr} install -y bind-utils" ;;
    docker-compose:apt-get)
      # docker-compose-plugin lives in Docker's own repo, not the distro's, so
      # add it first — the distro's docker.io package is what leaves a machine
      # with a daemon but no Compose in the first place.
      echo 'curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /usr/share/keyrings/docker.gpg && echo "deb [signed-by=/usr/share/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list && sudo apt-get update && sudo apt-get install -y docker-compose-plugin' ;;
    docker-compose:dnf|docker-compose:yum)
      echo "sudo ${mgr} config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo && sudo ${mgr} install -y docker-compose-plugin" ;;
  esac
}

# Offers to auto-install every tool in $_missing_tools, once, with a single
# y/N prompt — rather than asking per-tool, which would be tedious when
# several are missing at once (the common case on a fresh machine). Anything
# that installs successfully is removed from $_missing_tools; anything that
# fails, or that the user declines, is left for the caller's existing
# fail_if_missing_tools / manual-instructions path to report.
offer_auto_install_missing_tools() {
  [ -n "$_missing_tools" ] || return 0

  local mgr
  mgr=$(detect_pkg_manager)
  if [ "$mgr" = "none" ]; then
    warn "No supported package manager found (brew/apt-get/dnf/yum) — can't auto-install."
    return 0
  fi
  # Installing needs sudo and its password: not something to do unasked.
  [ "$ASSUME_YES" -eq 1 ] && return 0

  echo "" >/dev/tty
  echo "${bold}Missing tools:${reset}${_missing_tools}" >/dev/tty
  printf "Try to install these automatically now (using %s)? [Y/n]: " "$mgr" >/dev/tty
  local answer
  read -r answer </dev/tty
  case "$answer" in
    n|N|no|No) return 0 ;;
  esac

  local still_missing="" tool cmd
  for tool in $_missing_tools; do
    cmd=$(install_cmd_for "$tool" "$mgr")
    if [ -z "$cmd" ]; then
      warn "No known auto-install command for ${tool} on ${mgr}."
      still_missing="${still_missing} ${tool}"
      continue
    fi
    info "Installing ${tool}: ${cmd}"
    if eval "$cmd" </dev/tty && command -v "$tool" &>/dev/null; then
      success "${tool} installed"
    else
      error "Failed to install ${tool}."
      still_missing="${still_missing} ${tool}"
    fi
  done

  _missing_tools="$still_missing"
}

need curl "Install it with: brew install curl (macOS) or apt-get install curl / yum install curl (Linux)."
fail_if_missing_tools

# ── Answers under --yes ───────────────────────────────────────────────────────
# no_default <question>: --yes reached a question only a person can answer.
no_default() {
  die "--yes: \"$1\" has no default, so it needs an answer. Put it in a settings file (--config <file>) or run without --yes."
}

# read_answer <var> <question> [default]: reads one line from the terminal
# into <var>. With --yes nothing is read: <var> gets the default, and a
# question without one ends the run rather than waiting for an answer.
read_answer() {
  if [ "$ASSUME_YES" -eq 1 ]; then
    [ $# -ge 3 ] || no_default "$2"
    echo "${3:-(none)} (--yes)" >&2
    printf -v "$1" '%s' "$3"
    return 0
  fi
  read -r "${1?}" </dev/tty
}

# ── Downloading the Terraform repos ───────────────────────────────────────────
# Clouds whose Terraform repo publishes GitHub releases; the others are
# downloaded from main unless --version names a tag.
RELEASED_CLOUDS="azure"

# repo_ref <cloud>: the git ref to download, "tags/<tag>" or "heads/main".
# Called in $(...): messages go to stderr, and a die only ends the
# subshell, so callers add || exit 1.
repo_ref() {
  local repo body headers code tag="" reset_at resets
  repo=$(cloud_repo_name "$1")
  if [ "$REPO_VERSION" = "main" ]; then
    echo "heads/main"
    return 0
  elif [ -n "$REPO_VERSION" ]; then
    echo "tags/${REPO_VERSION}"
    return 0
  elif [[ " ${RELEASED_CLOUDS} " != *" $1 "* ]]; then
    echo "heads/main"
    return 0
  fi
  body=$(mktemp)
  headers=$(mktemp)
  code=$(curl -sS -o "$body" -D "$headers" -w '%{http_code}' -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/ekai-ai/${repo}/releases/latest") || code=000
  case "$code" in
    200)
      tag=$(jq -r '.tag_name // empty' "$body" 2>/dev/null || true)
      ;;
    404)
      warn "${repo} has no release yet; downloading its main branch instead." >&2
      tag="main"
      ;;
    403 | 429)
      if grep -qi 'rate limit' "$body"; then
        reset_at=$(tr -d '\r' <"$headers" | grep -i '^x-ratelimit-reset:' | head -1 | sed 's/^[^:]*: *//' || true)
        resets=""
        [[ "$reset_at" =~ ^[0-9]+$ ]] && resets=" It resets in about $(((reset_at - $(date +%s) + 59) / 60)) minutes."
        rm -f "$body" "$headers"
        die "GitHub's limit on anonymous API requests (60 an hour per IP address) is used up, so the latest ${repo} release can't be looked up.${resets} Wait, or name the release with --version <tag> (see https://github.com/ekai-ai/${repo}/releases)."
      fi
      ;;
  esac
  rm -f "$body" "$headers"
  case "$tag" in
    "")
      [ "$code" = "000" ] && die "Couldn't reach api.github.com to look up the latest ${repo} release. Check this machine's connection, or name the release with --version <tag>."
      die "Couldn't look up the latest ${repo} release (api.github.com answered HTTP ${code}). Name the release with --version <tag> instead."
      ;;
    main) echo "heads/main" ;;
    *) echo "tags/${tag}" ;;
  esac
}

# download_cloud_repo <cloud> <dir>: downloads the cloud's Terraform repo into
# <dir>, at --version or the latest release (repo_ref). An existing <dir> is
# reused as-is; the ref it was downloaded at is kept in <dir>/.ekai-ref.
download_cloud_repo() {
  local cloud="$1" dir="$2" repo ref have tarball
  repo=$(cloud_repo_name "$cloud")
  if [ -d "$dir" ]; then
    warn "${dir} already exists — reusing it as-is (no auto-update). Delete it first for a fresh checkout."
    have=$(cat "${dir}/.ekai-ref" 2>/dev/null || true)
    if [ -n "$REPO_VERSION" ] && [ "${have#*/}" != "$REPO_VERSION" ]; then
      [ -n "$have" ] && have="${have#*/}" || have="an unknown version"
      warn "It was downloaded at ${have}, not --version ${REPO_VERSION}. Move it away and re-run to download ${REPO_VERSION}."
    fi
    return 0
  fi
  ref=$(repo_ref "$cloud") || exit 1
  info "Downloading ${repo} (${ref#*/})…"
  tarball=$(mktemp)
  if ! curl -fsSL "https://github.com/ekai-ai/${repo}/archive/refs/${ref}.tar.gz" -o "$tarball"; then
    rm -f "$tarball"
    die "Couldn't download ${repo} ${ref#*/}. Check the name against https://github.com/ekai-ai/${repo}/releases."
  fi
  mkdir -p "$dir"
  tar -xzf "$tarball" --strip-components=1 -C "$dir"
  rm -f "$tarball"
  echo "$ref" >"${dir}/.ekai-ref"
  success "Downloaded ${repo} ${ref#*/}"
}

# Prompts for "<prompt>: " and keeps re-asking "<prompt> (required): " until
# something non-empty comes back, then writes it into the caller's variable.
# Pass -s to read silently (for secrets) -- it still re-prompts the same
# way, just without echoing input, and prints the newline -s itself
# swallows once a value is accepted. Replaces the same ~10-line
# while-read-or-reprompt block that used to be copy-pasted once per field
# across deploy_gcp/deploy_aws.
ask_required() {
  local __var="$1" __prompt="$2" __silent="${3:-}" __value=""
  [ "$ASSUME_YES" -eq 1 ] && no_default "$__prompt"
  printf "%s: " "$__prompt" >/dev/tty
  while [ -z "$__value" ]; do
    if [ "$__silent" = "-s" ]; then
      read -rs __value </dev/tty
      [ -n "$__value" ] || printf "\n%s (required): " "$__prompt" >/dev/tty
    else
      read -r __value </dev/tty
      [ -n "$__value" ] || printf "%s (required): " "$__prompt" >/dev/tty
    fi
  done
  [ "$__silent" = "-s" ] && echo "" >/dev/tty
  printf -v "$__var" '%s' "$__value"
}

# ── Step 1: get deploy token via browser login ─────────────────────────────────
get_token_via_browser() {
  local callback_url="http://localhost:${CALLBACK_PORT}/token"
  local portal_page="${PORTAL_URL}/install?callback=${callback_url}"

  # Spin up a Python HTTP server that stays alive across multiple connections.
  # It writes the received token to a temp file and exits once it has one.
  local token_file
  token_file=$(mktemp)

  # Redirected: this runs in the background for the rest of the function, and
  # get_token_via_browser's stdout is captured wholesale by the caller — an
  # unexpected traceback or warning from this process would otherwise land in
  # the token value instead of the terminal.
  python3 - "$CALLBACK_PORT" "$token_file" <<'PYEOF' &>/dev/null &
import sys, json, threading
from http.server import HTTPServer, BaseHTTPRequestHandler

port      = int(sys.argv[1])
token_file = sys.argv[2]
received  = threading.Event()

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass  # silence access log
    def do_OPTIONS(self):
        self.send_response(200)
        self._cors()
        self.end_headers()
    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        body   = self.rfile.read(length)
        self.send_response(200)
        self._cors()
        self.end_headers()
        try:
            tok = json.loads(body).get('exchangeToken', '')
        except Exception:
            tok = ''
        if tok:
            open(token_file, 'w').write(tok)
            received.set()
            threading.Thread(target=srv.shutdown, daemon=True).start()
    def _cors(self):
        self.send_header('Access-Control-Allow-Origin',  '*')
        self.send_header('Access-Control-Allow-Methods', 'POST, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')

srv = HTTPServer(('127.0.0.1', port), Handler)
srv.timeout = 180
received.wait(timeout=0)  # non-blocking
srv.serve_forever()
PYEOF
  local py_pid=$!

  # Make sure the callback server is always killed, even on Ctrl+C or early exit,
  # so it doesn't linger holding CALLBACK_PORT. A custom INT/TERM trap suppresses
  # bash's default terminate-on-signal behavior, so exit explicitly here too.
  trap 'kill "$py_pid" 2>/dev/null || true; rm -f "$token_file"; exit 130' INT TERM
  trap 'kill "$py_pid" 2>/dev/null || true; rm -f "$token_file"' EXIT

  # Give Python a moment to bind the port before opening the browser
  sleep 1

  echo "" >/dev/tty
  info "Opening your browser to log in to the ekai portal…" >/dev/tty
  echo "  ${bold}${portal_page}${reset}" >/dev/tty
  echo "" >/dev/tty

  # get_token_via_browser's stdout is captured wholesale by the caller (as
  # the deploy token), so every one of these must have its own stdout/stderr
  # redirected away — e.g. linux `xdg-open` prints "Opening in existing browser
  # session." to stdout, which would otherwise land in the token value.
  if command -v open &>/dev/null; then
    open "$portal_page" &>/dev/null
  elif command -v xdg-open &>/dev/null; then
    xdg-open "$portal_page" &>/dev/null
  elif command -v wslview &>/dev/null; then
    # WSL2: xdg-open needs a desktop environment stock WSL2 doesn't have.
    # wslview (from the `wslu` package) hands the URL to the Windows side instead.
    wslview "$portal_page" &>/dev/null
  elif command -v powershell.exe &>/dev/null; then
    # WSL2 fallback when wslu isn't installed — powershell.exe is on PATH by
    # default and can launch the Windows default browser directly.
    powershell.exe /c start "$portal_page" &>/dev/null
  else
    warn "Could not open browser automatically. Please open the URL above manually." >/dev/tty
  fi

  info "Waiting for token from portal (listening on port ${CALLBACK_PORT})…" >/dev/tty
  echo "  If the browser doesn't open, visit the URL above to log in — the" >/dev/tty
  echo "  page will send the token here automatically once you do." >/dev/tty
  echo "" >/dev/tty

  # Give it 3 minutes to receive the token.
  local exchange_token=""
  local deadline=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    exchange_token=$(cat "$token_file" 2>/dev/null || true)
    if [ -n "$exchange_token" ]; then
      break
    fi
    sleep 1
  done
  kill "$py_pid" 2>/dev/null || true
  rm -f "$token_file"
  trap - EXIT INT TERM

  if [ -z "$exchange_token" ]; then
    die "Did not receive a token from the portal within 3 minutes. Make sure you logged in at the URL above, then re-run the installer."
  fi

  # Redeem the exchange token for the deploy token + email
  info "Redeeming token…" >/dev/tty
  local redeem_response
  # || true: under set -e, a failing command inside a bare var=$(...)
  # assignment kills the script right there -- the die below would never
  # run otherwise (confirmed: without this, a curl failure here exits
  # silently, no message, before the empty-token check ever executes).
  redeem_response=$(curl -s -X POST "${PORTAL_URL}/api/auth/exchange-token/redeem" \
    -H "Content-Type: application/json" \
    -d "{\"exchangeToken\":\"${exchange_token}\"}" || true)

  local deploy_token
  local user_email
  deploy_token=$(printf '%s' "$redeem_response" | python3 -c "import sys,json; print(json.load(sys.stdin)['apiKey'])" 2>/dev/null || true)
  user_email=$(printf '%s' "$redeem_response" | python3 -c "import sys,json; print(json.load(sys.stdin)['email'])" 2>/dev/null || true)

  if [ -z "$deploy_token" ]; then
    die "Failed to redeem token. Please re-run the installer and try again."
  fi
  if [ -z "$user_email" ]; then
    warn "Could not read your email back from the portal response -- account seeding will be skipped for the local Docker path (cloud deploys aren't affected)." >/dev/tty
  fi

  printf '%s\n%s' "$deploy_token" "$user_email"
}

# ── Step 2: deployment type ───────────────────────────────────────────────────
ask_deployment_type() {
  echo "" >/dev/tty
  echo "${bold}Where do you want to deploy ekai?${reset}" >/dev/tty
  echo "  1) Local  (Docker on this machine)" >/dev/tty
  echo "  2) Cloud  (Kubernetes via Helm)" >/dev/tty
  echo "" >/dev/tty
  printf "Enter choice [1/2]: " >/dev/tty
  read_answer choice "Where do you want to deploy ekai?"
  case "$choice" in
    1|local|Local)   echo "local" ;;
    2|cloud|Cloud)   echo "cloud" ;;
    *)               die "Invalid choice: $choice" ;;
  esac
}

# ── Local deployment ──────────────────────────────────────────────────────────
detect_arch() {
  local arch
  arch=$(uname -m)
  case "$arch" in
    arm64|aarch64)  echo "linux/arm64" ;;
    x86_64|amd64)   echo "linux/amd64" ;;
    *)
      warn "Unknown architecture: $arch — defaulting to linux/amd64" >/dev/tty
      echo "linux/amd64"
      ;;
  esac
}

# v2 required: the compose file is Compose Spec, which v1 can't run.
# String not array — bash 3.2 (macOS) errors on empty array + set -u.
COMPOSE=""

# Remediation text for a missing/too-old Compose, using this box's package
# manager — same install_cmd_for pattern as the other prereqs.
compose_remediation() {
  if [ "$(uname -s)" = "Darwin" ]; then
    echo "Install/update Docker Desktop, which bundles Compose v2 — https://www.docker.com/products/docker-desktop/"
    return
  fi
  local cmd
  cmd=$(install_cmd_for docker-compose "$(detect_pkg_manager)")
  if [ -n "$cmd" ]; then
    echo "Install it with: ${cmd}"
  else
    echo "Install it — see https://docs.docker.com/compose/install/"
  fi
}

detect_compose() {
  if docker compose version &>/dev/null; then
    COMPOSE="docker compose"
    return
  fi

  if command -v docker-compose &>/dev/null; then
    local v
    v=$(docker-compose version --short 2>/dev/null || echo "")
    case "$v" in
      2.*|v2.*) COMPOSE="docker-compose"; return ;;
      *) die "Docker Compose ${v:-v1} is too old to run this stack (v2+ required). $(compose_remediation)" ;;
    esac
  fi

  die "Docker Compose is not installed (v2+ required). $(compose_remediation)"
}

check_local_requirements() {
  reset_missing_tools
  need docker "Install Docker Desktop from https://www.docker.com/products/docker-desktop/ (on WSL2, install it on Windows and enable WSL2 integration for this distro in Docker Desktop → Settings → Resources → WSL Integration)."
  fail_if_missing_tools

  # Docker running? This gates every other check below (they all shell out
  # to `docker info`), so it still has to fail fast on its own.
  docker info &>/dev/null || die "Docker is not running. Please start Docker Desktop and re-run."
  success "Docker is running"

  # Compose must be resolved before any $COMPOSE call below.
  detect_compose
  success "Docker Compose: $($COMPOSE version --short 2>/dev/null || echo "$COMPOSE")"

  # Remaining checks are independent of each other — run them all and only
  # report the disk-space failure (the one that's fatal) after the rest.
  local disk_ok=1

  # Available disk space >= 3 GB (in the Docker VM / current mount)
  local free_kb
  free_kb=$(df -Pk . | awk 'NR==2 {print $4}')
  local free_gb=$(( free_kb / 1024 / 1024 ))
  if [ "$free_gb" -lt 3 ]; then
    error "Not enough disk space: ${free_gb} GB free, 3 GB required."
    disk_ok=0
  else
    success "Disk space: ${free_gb} GB free"
  fi

  # CPUs available to Docker >= 6
  local cpus
  cpus=$(docker info --format '{{.NCPU}}' 2>/dev/null || echo 0)
  if [ "$cpus" -lt 6 ]; then
    warn "Docker has ${cpus} CPU(s) available; 6 recommended. Performance may be degraded."
    warn "Increase CPU allocation in Docker Desktop → Settings → Resources."
  else
    success "Docker CPUs: ${cpus}"
  fi

  # Memory available to Docker >= 8 GB
  local mem_bytes
  mem_bytes=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)
  local mem_gb=$(( mem_bytes / 1024 / 1024 / 1024 ))
  if [ "$mem_gb" -lt 8 ]; then
    warn "Docker has ${mem_gb} GB RAM allocated; 8 GB recommended."
    warn "Increase memory allocation in Docker Desktop → Settings → Resources."
  else
    success "Docker memory: ${mem_gb} GB"
  fi

  [ "$disk_ok" -eq 1 ] || die "Free up disk space and re-run."
}

# ── Northwind sample data ─────────────────────────────────────────────────────
# The work lives in local-deploy/northwind/{load.sh,setup.sql}; this file only
# prompts, fetches them and runs load.sh.
NORTHWIND_LOADED=0

# Existing local install = our postgres container exists (running or stopped).
local_install_exists() {
  command -v docker &>/dev/null || return 1
  docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$PG_CONTAINER"
}

# y/N prompt on the tty. $2 = default answer (y|n).
ask_yes_no() {
  local prompt="$1" default="${2:-n}" answer hint="[y/N]"
  [ "$default" = "y" ] && hint="[Y/n]"
  if [ "$ASSUME_YES" -eq 1 ]; then
    printf "%s %s " "$prompt" "$hint" >&2
  else
    printf "%s %s " "$prompt" "$hint" >/dev/tty
  fi
  read_answer answer "$prompt" "$default"
  answer="${answer:-$default}"
  case "$answer" in y|Y|yes|Yes) return 0 ;; *) return 1 ;; esac
}

# Runs load.sh with the given subcommand (exists|load) from a temp dir.
run_northwind() {
  local dir rc=0
  dir=$(mktemp -d)
  curl -fsSL "${NORTHWIND_DIR_URL}/load.sh" -o "${dir}/load.sh" \
    && curl -fsSL "${NORTHWIND_DIR_URL}/setup.sql" -o "${dir}/setup.sql" \
    || { rm -rf "$dir"; die "Could not download the Northwind sample data scripts."; }
  bash "${dir}/load.sh" "$1" "$NORTHWIND_DB" "$NORTHWIND_USER" "$NORTHWIND_PASSWORD" || rc=$?
  rm -rf "$dir"
  return "$rc"
}

# $1 = "ask" (rerun: always prompt, default No) or "auto" (fresh install: load
# without a question). An already-existing northwind DB always prompts, since
# loading replaces everything in it.
maybe_load_northwind() {
  local mode="${1:-ask}"
  local choice="${EKAI_LOAD_SAMPLE_DATA:-}"
  case "$choice" in no|No|NO|false|0) info "Skipping Northwind sample data (EKAI_LOAD_SAMPLE_DATA=no)."; return 0 ;; esac

  # Stopped install (e.g. user said no to redeploy): don't hang waiting on it.
  docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$PG_CONTAINER" \
    || die "${PG_CONTAINER} is not running. Start Ekai first (or choose to redeploy) and re-run."

  local exists=0
  run_northwind exists && exists=1
  if [ "$mode" = "ask" ] || [ "$exists" = "1" ]; then
    echo "" >/dev/tty
    echo "${bold}Northwind sample data${reset} is a demo dataset for trying Ekai without your own data." >/dev/tty
    echo "It goes into its own '${NORTHWIND_DB}' database, never into Ekai's own." >/dev/tty
    warn "If '${NORTHWIND_DB}' already exists, ALL of its contents (data and any schemas or dbt models you created there) will be overwritten." >/dev/tty
    case "$choice" in
      yes|Yes|YES|true|1) ;;
      *) ask_yes_no "Load the Northwind sample data?" n || { info "Skipping Northwind sample data."; return 0; } ;;
    esac
  fi
  run_northwind load || die "Northwind sample data load failed."
  NORTHWIND_LOADED=1
}

print_northwind_info() {
  [ "$NORTHWIND_LOADED" = "1" ] || return 0
  echo ""
  echo "${bold}Northwind sample data${reset} — add it with the Postgres connector:"
  echo "  Host:      ekai-postgres   (not localhost — Ekai connects from inside Docker)"
  echo "  Port:      5432"
  echo "  Database:  ${NORTHWIND_DB}"
  echo "  User:      ${NORTHWIND_USER}"
  echo "  Password:  ${NORTHWIND_PASSWORD}"
  echo "  Schema:    public"
  echo "  Use SSL:   off  (the bundled Postgres has no SSL)"
}

deploy_local() {
  local token="$1"
  local user_email="${2:-}"
  local is_rerun="${3:-0}"

  # Keep the compose file and .env in their own directory rather than scattering
  # them in the cwd. Entered before the disk-space check so `df .` measures the
  # mount we actually deploy onto.
  mkdir -p "$LOCAL_DIR"
  cd "$LOCAL_DIR"
  success "Using ${bold}$(pwd)${reset}"

  check_local_requirements

  local platform
  platform=$(detect_arch)
  success "Detected architecture: ${platform}"

  # Download the standalone compose file
  info "Downloading ${COMPOSE_FILE}…"
  curl -fsSL "$COMPOSE_URL" -o "$COMPOSE_FILE"  # commented out for local testing
  success "Downloaded ${COMPOSE_FILE}"

  # Bootstrap .env from example
  info "Downloading ${ENV_FILE}.example…"
  curl -fsSL "$ENV_EXAMPLE_URL" -o "${ENV_FILE}.example"  # commented out for local testing
  cp "${ENV_FILE}.example" "$ENV_FILE"                     # commented out for local testing
  success "Downloaded ${ENV_FILE}.example"

  # ekai-erd's bash sandbox requires the Landlock LSM (Linux 5.13+). That's a
  # kernel feature, not an architecture one — irrelevant to Intel vs Apple
  # Silicon — but Docker Desktop's VM (macOS/Windows) doesn't expose it to
  # containers regardless of host CPU. Only native Linux Docker Engine shares
  # the host kernel directly, so only keep the sandbox required there.
  local sandbox_required="true"
  if [ "$(uname -s)" != "Linux" ]; then
    sandbox_required="false"
    warn "Non-Linux host detected — Landlock sandbox is unavailable under Docker Desktop, disabling SANDBOX_REQUIRED."
  fi

  # Inject / update EKAI_DEPLOY_TOKEN, EKAI_LICENSING_PORTAL_URL,
  # DOCKER_PLATFORM, and SANDBOX_REQUIRED.
  local tmp
  tmp=$(mktemp)
  grep -v -E "^EKAI_DEPLOY_TOKEN=|^EKAI_LICENSING_PORTAL_URL=|^DOCKER_PLATFORM=|^SANDBOX_REQUIRED=" "$ENV_FILE" > "$tmp" || true
  {
    echo "EKAI_DEPLOY_TOKEN=${token}"
    echo "EKAI_LICENSING_PORTAL_URL=${PORTAL_URL}"
    echo "DOCKER_PLATFORM=${platform}"
    echo "SANDBOX_REQUIRED=${sandbox_required}"
  } >> "$tmp"
  mv "$tmp" "$ENV_FILE"
  success "${ENV_FILE} updated (EKAI_DEPLOY_TOKEN + EKAI_LICENSING_PORTAL_URL + DOCKER_PLATFORM + SANDBOX_REQUIRED set)"

  # Pull images one at a time. --parallel is not available on all Compose
  # versions (e.g. 2.3.3), so pull each service individually instead — this
  # works everywhere and avoids bursting the registry's rate limit.
  echo ""
  info "Pulling images…"
  local svc
  for svc in $($COMPOSE -f "$COMPOSE_FILE" --env-file "$ENV_FILE" config --services); do
    info "Pulling ${svc}…"
    $COMPOSE -f "$COMPOSE_FILE" --env-file "$ENV_FILE" pull "$svc"
  done

  # Bring up the stack
  echo ""
  info "Starting ekai with Docker Compose…"
  $COMPOSE -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --force-recreate

  # Seed the user account if we have an email and it isn't already there.
  local user_exists=""
  if [ -n "$user_email" ] && [ "$is_rerun" = "1" ]; then
    user_exists=$(printf '%s\n' "SELECT 1 FROM \"Users\" WHERE email = :'email' LIMIT 1;" \
      | docker exec -i "$PG_CONTAINER" psql -U ekai -d ekaibackend -tAq -v email="${user_email}" 2>/dev/null || true)
  fi
  if [ "$user_exists" = "1" ]; then
    success "Account for ${user_email} already exists — skipping user seeding"
  elif [ -n "$user_email" ]; then
    info "Waiting for database migrations to complete…"
    until docker exec ekai-postgres psql -U ekai -d ekaibackend -c '\dt "Users"' 2>/dev/null | grep -q Users; do
      sleep 3
    done
    success "Database is ready"

    info "Seeding user account (${user_email})…"
    # -v email=... + :'email' lets psql quote the value itself, instead of us
    # dropping it into the SQL as a literal string.
    docker exec -i ekai-postgres psql -U ekai -d ekaibackend -v ON_ERROR_STOP=1 -v email="${user_email}" -q <<'SQL'
INSERT INTO "Users" (id, email, name, status, "roleId", "createdAt")
VALUES (gen_random_uuid(), :'email', :'email', 'active', 4, now())
ON CONFLICT (email) DO NOTHING;

INSERT INTO "UserCredentials" ("userId", password, "createdAt", "updatedAt")
SELECT id, NULL, now(), now() FROM "Users" WHERE email = :'email'
ON CONFLICT ("userId") DO NOTHING;

INSERT INTO "Tenants" (name, "subscriptionId", "createdById")
SELECT 'My Tenant', s.id, u.id
FROM "Subscription" s, "Users" u
WHERE s.name = 'Trial' AND u.email = :'email'
  AND NOT EXISTS (SELECT 1 FROM "Tenants" LIMIT 1);

INSERT INTO "TenantUsers" ("tenantId", "userId")
SELECT t.id, u.id
FROM "Tenants" t, "Users" u
WHERE u.email = :'email'
ORDER BY t.id
LIMIT 1
ON CONFLICT DO NOTHING;
SQL
    local seeded_email
    seeded_email=$(printf '%s\n' "SELECT email FROM \"Users\" WHERE email = :'email' LIMIT 1;" \
      | docker exec -i ekai-postgres psql -U ekai -d ekaibackend -tAq -v email="${user_email}" 2>/dev/null || true)
    if [ "$seeded_email" = "$user_email" ]; then
      success "Account ready for ${user_email}"
    else
      die "User seeding failed for ${user_email} — account was not created in the database."
    fi
  fi

  if [ "$is_rerun" = "1" ]; then
    maybe_load_northwind ask
  else
    maybe_load_northwind auto
  fi

  echo ""
  success "Ekai is running!"
  echo ""
  echo "  ${bold}Ekai:${reset}   http://localhost:80"
  echo "  ${bold}Files:${reset}  $(pwd)"
  print_northwind_info
  echo ""
  echo "From ${bold}$(pwd)${reset}:"
  echo "To stop:   ${bold}${COMPOSE} -f ${COMPOSE_FILE} down${reset}"
  echo "To update: ${bold}for s in \$(${COMPOSE} -f ${COMPOSE_FILE} config --services); do ${COMPOSE} -f ${COMPOSE_FILE} pull \"\$s\"; done && ${COMPOSE} -f ${COMPOSE_FILE} up -d${reset}"
}

# ── Cloud deployment ──────────────────────────────────────────────────────────
ask_cloud_provider() {
  echo "" >/dev/tty
  echo "${bold}Which cloud provider?${reset}" >/dev/tty
  echo "  1) AWS" >/dev/tty
  echo "  2) Azure" >/dev/tty
  echo "  3) GCP" >/dev/tty
  echo "  4) Other (manual)" >/dev/tty
  echo "" >/dev/tty
  printf "Enter choice [1-4]: " >/dev/tty
  read_answer choice "Which cloud provider?"
  case "$choice" in
    1|AWS|aws)    echo "aws" ;;
    2|Azure|azure) echo "azure" ;;
    3|GCP|gcp)    echo "gcp" ;;
    4|other|Other) echo "other" ;;
    *)            die "Invalid choice: $choice" ;;
  esac
}

check_cloud_cli() {
  local provider="$1"
  case "$provider" in
    aws)
      if command -v aws &>/dev/null; then
        success "AWS CLI found: $(aws --version 2>&1 | head -1)"
        info "Checking AWS credentials…"
        if aws sts get-caller-identity &>/dev/null; then
          success "AWS credentials valid"
          aws sts get-caller-identity
        else
          warn "AWS CLI found but not authenticated. Run: aws configure"
          return 1
        fi
      else
        warn "AWS CLI not found. Install it from https://aws.amazon.com/cli/"
        return 1
      fi
      ;;
    azure)
      if command -v az &>/dev/null; then
        success "Azure CLI found: $(az version --query '"azure-cli"' -o tsv 2>/dev/null || az --version 2>&1 | head -1)"
        info "Checking Azure credentials…"
        if az account show &>/dev/null; then
          success "Azure credentials valid"
          az account show --query '{subscription:name, id:id}' -o table
        else
          warn "Azure CLI found but not authenticated. Run: az login"
          return 1
        fi
      else
        warn "Azure CLI not found. Install it from https://docs.microsoft.com/en-us/cli/azure/install-azure-cli"
        return 1
      fi
      ;;
    gcp)
      if command -v gcloud &>/dev/null; then
        success "gcloud CLI found: $(gcloud --version 2>/dev/null | head -1)"
        info "Checking GCP credentials…"
        if gcloud auth print-access-token &>/dev/null; then
          success "GCP credentials valid"
          gcloud config list account --format 'value(core.account)' 2>/dev/null
        else
          warn "gcloud found but not authenticated. Run: gcloud auth login"
          return 1
        fi
      else
        warn "gcloud CLI not found. Install it from https://cloud.google.com/sdk/docs/install (on Windows, install it inside WSL following the Linux instructions)"
        return 1
      fi
      ;;
  esac
  return 0
}

# terraform/kubectl/jq/dig are needed by every cloud deploy path, identically
# -- self-deploy.sh's cicd apply needs kubectl to auth against the cluster it
# just created, jq to parse the cloud CLI's JSON output, and dig to poll DNS
# propagation for the delegated zone. Only the cloud CLI itself (gcloud/aws/az)
# and any CLI-specific plugin (gke-gcloud-auth-plugin) differ per cloud, so
# each check_<cloud>_tools layers those around this shared core instead of
# repeating the 4 identical `need` calls three times. Doesn't call
# reset_missing_tools or offer_auto_install_missing_tools itself -- callers
# that need to `need` a cloud CLI first (GCP) do so before/after this runs,
# into the same _missing_tools accumulator, and offer the combined install in
# one pass.
need_common_cloud_tools() {
  need terraform "Install it: see https://developer.hashicorp.com/terraform/install (on Windows, install it inside WSL following the Linux instructions)"
  need kubectl "Install it: see https://kubernetes.io/docs/tasks/tools/ (on Windows, install it inside WSL following the Linux instructions)"
  need jq "Install it with: brew install jq (macOS) or sudo apt install jq / sudo yum install jq (Linux) — on Windows, install it inside WSL following the Linux instructions."
  need dig "Install it with: brew install bind (macOS) or sudo apt install dnsutils / sudo yum install bind-utils (Linux) — on Windows, install it inside WSL following the Linux instructions."
}

# Checks every tool the GCP deploy path needs (gcloud, terraform, kubectl,
# gke-gcloud-auth-plugin, jq, dig), offers to auto-install whatever's missing,
# and reports anything still missing afterward — all before asking any of
# deploy_gcp's project/region/env/dns_zone questions, so a failure here isn't
# discovered only after the user has already answered all of those.
check_gcp_tools() {
  reset_missing_tools
  need gcloud "Install it from https://cloud.google.com/sdk/docs/install (on Windows, install it inside WSL following the Linux instructions)."
  need_common_cloud_tools
  # gke-gcloud-auth-plugin is a gcloud component — installing it first
  # requires gcloud itself, so only attempt it once gcloud is confirmed
  # present (either found already, or just auto-installed above).
  if command -v gcloud &>/dev/null; then
    need gke-gcloud-auth-plugin "Install it with: gcloud components install gke-gcloud-auth-plugin"
  fi

  offer_auto_install_missing_tools

  # gke-gcloud-auth-plugin couldn't even be checked above if gcloud was
  # missing at that point — check it now if gcloud just got auto-installed.
  if command -v gcloud &>/dev/null && ! command -v gke-gcloud-auth-plugin &>/dev/null; then
    need gke-gcloud-auth-plugin "Install it with: gcloud components install gke-gcloud-auth-plugin"
    offer_auto_install_missing_tools
  fi
}

check_gcp_requirements() {
  check_gcp_tools
  fail_if_missing_tools
}

# Runs every independent GCP prerequisite check (tools, gcloud auth) in one
# pass and reports all failures together, instead of stopping at whichever
# check happens to run first.
check_gcp_prereqs() {
  local ok=1

  check_gcp_tools
  [ -z "$_missing_tools" ] || ok=0

  if command -v gcloud &>/dev/null; then
    success "gcloud CLI found: $(gcloud --version 2>/dev/null | head -1)"
    info "Checking GCP credentials…"
    if gcloud auth print-access-token &>/dev/null; then
      success "GCP credentials valid"
      gcloud config list account --format 'value(core.account)' 2>/dev/null
    else
      warn "gcloud found but not authenticated. Run: gcloud auth login"
      ok=0
    fi
  fi

  [ "$ok" -eq 1 ]
}

check_gcp_permissions() {
  local project_id="$1"
  # Permissions PERMISSIONS.md's 5 bootstrapping-identity roles resolve to
  # (self-deploy.sh runs API enables/SA creation/IAM grants/state bucket
  # setup under this identity, before ever touching Terraform):
  #   serviceusage.serviceUsageAdmin  -> serviceusage.services.enable
  #   iam.serviceAccountAdmin         -> iam.serviceAccounts.create
  #   iam.serviceAccountKeyAdmin      -> iam.serviceAccountKeys.create
  #   resourcemanager.projectIamAdmin -> resourcemanager.projects.setIamPolicy
  #   storage.admin                   -> storage.buckets.create
  #
  # `gcloud projects test-iam-permissions` isn't a real CLI command — only
  # the underlying testIamPermissions REST API is. Call it directly with
  # curl (already required) using a gcloud-minted access token, rather than
  # matching role names via get-iam-policy — that only sees direct role
  # bindings, while this reports the actual effective permission regardless
  # of whether it came from a direct role, a custom role, or a group/org
  # -level grant. Doesn't need jq itself (the response is simple enough to
  # parse with grep) even though jq is checked as a prereq elsewhere for
  # self-deploy.sh, which needs it once it's actually running.
  local access_token
  access_token=$(gcloud auth print-access-token 2>/dev/null || true)
  [ -n "$access_token" ] || die "No active gcloud access token. Run: gcloud auth login"

  # || true: a failing curl here would otherwise kill the script right at
  # this assignment under set -e, before the error-message check below ever
  # runs.
  local response
  response=$(curl -s -X POST \
    "https://cloudresourcemanager.googleapis.com/v3/projects/${project_id}:testIamPermissions" \
    -H "Authorization: Bearer ${access_token}" \
    -H "Content-Type: application/json" \
    -d '{"permissions": [
      "serviceusage.services.enable",
      "iam.serviceAccounts.create",
      "iam.serviceAccountKeys.create",
      "resourcemanager.projects.setIamPolicy",
      "storage.buckets.create"
    ]}' || true)

  if echo "$response" | grep -q '"error"'; then
    error "GCP rejected the permission check for project ${project_id}:"
    echo "$response" >&2
    die "Check the project ID is correct and re-run."
  fi

  local granted
  granted=$(echo "$response" | grep -o '"[a-zA-Z0-9_.]*"' | tr -d '"' | grep -v '^permissions$' || true)

  local missing=""
  local have=""
  local perm
  for perm in serviceusage.services.enable iam.serviceAccounts.create \
              iam.serviceAccountKeys.create resourcemanager.projects.setIamPolicy \
              storage.buckets.create; do
    case "$granted" in
      *"$perm"*) have="${have}  ${perm}\n" ;;
      *) missing="${missing}  ${perm}\n" ;;
    esac
  done

  if [ -n "$missing" ]; then
    error "Your GCP identity is missing required permissions on ${project_id}:"
    printf '%b' "$missing" >&2
    if [ -n "$have" ]; then
      echo "Permissions it does have:" >&2
      printf '%b' "$have" >&2
    else
      echo "It has none of the required permissions." >&2
    fi
    die "See https://github.com/ekai-ai/terraform-google-ekai/blob/main/PERMISSIONS.md (\"Bootstrapping identity\") for the roles to grant, then re-run."
  fi
  success "GCP permissions verified on ${project_id}"
}

# Looks for local signs that a deploy was previously started for some env (a
# generated tfvars + an artifact that only shows up once self-deploy.sh is
# partway through -- GCP's deployer-key JSON, AWS's generated-secrets file --
# or a backend config). Catches a self-deploy.sh run that errored, timed out,
# or was interrupted partway, as well as a run that finished cleanly. Prints
# the candidate env name on stdout if found, empty otherwise. Deliberately
# doesn't try to tell those cases apart (e.g. by reading Terraform output) —
# the user already saw that run's logs and knows whether it succeeded better
# than any local-file/state heuristic could; this only surfaces that
# artifacts exist so they can choose to retry or start fresh.
detect_partial_deploy() {
  local deploy_dir="$1"
  local artifact_suffix="$2"  # "-deployer-key.json" (GCP) or "-generated-secrets.txt" (AWS)

  [ -d "$deploy_dir" ] || return 0
  local tfvars_dir="${deploy_dir}/env"
  [ -d "$tfvars_dir" ] || return 0

  # Most-recently-modified non-template tfvars file is our one candidate —
  # good enough for "did a previous run leave something behind", not meant
  # to handle multiple concurrent in-progress envs. Glob + the `-nt` test
  # instead of `ls -t | grep` (shellcheck SC2010) -- `-nt` is a bash/POSIX
  # builtin on both Linux and macOS, unlike `stat`'s flags which differ
  # between them.
  # *.tfvars.json too: terraform-azurerm-ekai's settings are written as JSON
  # (see deploy_azure).
  shopt -s nullglob
  local f candidate=""
  for f in "${tfvars_dir}"/*.tfvars "${tfvars_dir}"/*.tfvars.json; do
    [ "$(basename "$f")" = "customer.tfvars" ] && continue
    if [ -z "$candidate" ] || [ "$f" -nt "$candidate" ]; then
      candidate="$f"
    fi
  done
  shopt -u nullglob
  [ -n "$candidate" ] || return 0

  # <env>.tfvars or <env>.tfvars.json: drop the optional .json, then .tfvars.
  local env_name
  env_name=$(basename "${candidate%.json}" .tfvars)

  local artifact_file="${deploy_dir}/.self-deploy/${env_name}${artifact_suffix}"
  local backend_file="${tfvars_dir}/backend-${env_name}.tfbackend"

  # Artifact or backend config existing means self-deploy.sh got at least as
  # far as Step 2/3 — real signal something was attempted, not just a
  # tfvars file the user hand-edited and never ran. Note GCP's deployer key
  # is meant to be deleted after copying it somewhere safe (self-deploy.sh
  # says so at the end), so its absence alone doesn't mean anything — the
  # backend file check covers that case.
  [ -f "$artifact_file" ] || [ -f "$backend_file" ] || return 0

  echo "$env_name"
}

# Transactional email (invites, notifications sent by the app) is a separate,
# optional choice from whichever cloud hosts the deployment -- byte-identical
# across all three cloud paths, so asked once here instead of three times.
# Sets email_provider ("licensing" | "sendgrid" | "ses") and, depending on
# that, sendgrid_api_key/sendgrid_from_email or
# ses_aws_region/ses_access_key_id/ses_secret_access_key/ses_from_email.
# Deliberately not `local` to this function -- the caller declares those
# `local` to itself first (so they don't leak past its own return) and this
# assigns into that same instance, the same dynamic-scoping idiom
# ask_required already relies on for a single output variable, used here for
# several at once instead of threading seven separate nameref-style params.
ask_email_provider() {
  echo "" >/dev/tty
  echo "${bold}Transactional email (invites, notifications sent by the app)${reset}" >/dev/tty
  info "This is a separate, optional choice about which service delivers app emails — unrelated to which cloud hosts the deployment. By default, Ekai's own licensing portal sends these for you, no setup needed." >/dev/tty
  printf "Provide your own SendGrid or AWS SES credentials for this? [y/N]: " >/dev/tty
  local use_own_email
  read_answer use_own_email "Provide your own SendGrid or AWS SES credentials?" n
  email_provider="licensing"
  sendgrid_api_key="" sendgrid_from_email=""
  ses_aws_region="" ses_access_key_id="" ses_secret_access_key="" ses_from_email=""
  case "$use_own_email" in
    y|Y|yes|Yes)
      printf "  1) SendGrid\n  2) AWS SES\n" >/dev/tty
      printf "Which provider? [1/2]: " >/dev/tty
      local email_choice
      read_answer email_choice "Which email provider?"
      case "$email_choice" in
        1|sendgrid|SendGrid)
          email_provider="sendgrid"
          ask_required sendgrid_api_key "SendGrid API key" -s
          ask_required sendgrid_from_email "SendGrid from-email"
          ;;
        2|ses|SES)
          email_provider="ses"
          printf "AWS SES region [us-east-1]: " >/dev/tty
          read_answer ses_aws_region "AWS SES region" ""
          ses_aws_region="${ses_aws_region:-us-east-1}"
          ask_required ses_access_key_id "AWS access key ID"
          ask_required ses_secret_access_key "AWS secret access key" -s
          ask_required ses_from_email "SES from-email"
          ;;
        *) die "Invalid choice: $email_choice" ;;
      esac
      ;;
    *) : ;;
  esac
}

deploy_gcp() {
  local token="$1"

  echo "" >/dev/tty
  local gcp_project_id
  ask_required gcp_project_id "GCP project ID"

  check_gcp_permissions "$gcp_project_id"
  ask_next_step

  printf "GCP region [us-east1]: " >/dev/tty
  local gcp_region
  read_answer gcp_region "GCP region" ""
  gcp_region="${gcp_region:-us-east1}"

  echo "" >/dev/tty
  warn "The environment name becomes part of every GCP resource this creates — it must be unique per deployment, and 13 characters or fewer (GCP service account IDs cap the room this leaves)." >/dev/tty
  local gcp_env
  while :; do
    printf "Environment name: " >/dev/tty
    read_answer gcp_env "Environment name"
    if [ -z "$gcp_env" ]; then
      printf "Environment name is required: " >/dev/tty
    elif [ "$gcp_env" = "customer" ]; then
      warn "\"customer\" is reserved (it's the template file itself) — pick a different environment name." >/dev/tty
    elif [ "${#gcp_env}" -gt 13 ]; then
      printf "Environment name must be 13 characters or fewer (got %d): " "${#gcp_env}" >/dev/tty
    else
      break
    fi
  done

  echo "" >/dev/tty
  info "dns_zone is the domain (or subdomain) you control DNS for — Ekai creates a Cloud DNS zone under it, which you'll delegate to Google's nameservers at your registrar afterward." >/dev/tty
  local gcp_dns_zone
  ask_required gcp_dns_zone "DNS zone (e.g. example.com)"

  echo "" >/dev/tty
  info "acme_email is used by cert-manager to register a Let's Encrypt ACME account and issue the wildcard TLS certificate for your domain — registration fails without a real address." >/dev/tty
  local gcp_acme_email
  ask_required gcp_acme_email "ACME email"

  local email_provider sendgrid_api_key sendgrid_from_email
  local ses_aws_region ses_access_key_id ses_secret_access_key ses_from_email
  ask_email_provider

  download_cloud_repo gcp "$GCP_DEPLOY_DIR"

  local tfvars_dir="${GCP_DEPLOY_DIR}/env"
  local tfvars_file="${tfvars_dir}/${gcp_env}.tfvars"

  check_tfvars_overwrite "$tfvars_file" deploy_gcp_run "$gcp_project_id" "$gcp_env" "$gcp_dns_zone" || return

  # Anchored, literal substitutions only — no \b word-boundary (BSD/macOS
  # sed doesn't support it; it silently no-ops instead of erroring, which
  # would leave every "customer" placeholder in place with no warning).
  sed \
    -e "s/^project_id = \"REPLACE_ME\".*/project_id = \"${gcp_project_id}\"/" \
    -e "s/^region     = \"us-east1\"/region     = \"${gcp_region}\"/" \
    -e "s/^env        = \"customer\"/env        = \"${gcp_env}\"/" \
    -e "s/^dns_zone        = \"customer.ekai.ai\".*/dns_zone        = \"${gcp_dns_zone}\"/" \
    -e "s/^acme_email      = \"REPLACE_ME\"/acme_email      = \"${gcp_acme_email}\"/" \
    -e "s/^tls_secret_name = \"customer-wildcard-tls\"/tls_secret_name = \"${gcp_env}-wildcard-tls\"/" \
    "${tfvars_dir}/customer.tfvars" > "$tfvars_file"

  {
    echo ""
    echo "# Added by install.sh — deploy token + licensing portal, same values"
    echo "# written to .env for the local Docker path."
    echo "secret_value_overrides = {"
    echo "  EKAI_DEPLOY_TOKEN         = \"${token}\""
    echo "  EKAI_LICENSING_PORTAL_URL = \"${PORTAL_URL}\""
    echo "  SKIP_CLOUDWATCH           = \"true\""
    echo "  EMAIL_PROVIDER            = \"${email_provider}\""
    case "$email_provider" in
      sendgrid)
        echo "  SENDGRID_API_KEY          = \"${sendgrid_api_key}\""
        echo "  SENDGRID_FROM_EMAIL       = \"${sendgrid_from_email}\""
        ;;
      ses)
        echo "  SES_AWS_REGION            = \"${ses_aws_region}\""
        echo "  AWS_ACCESS_KEY_ID         = \"${ses_access_key_id}\""
        echo "  AWS_SECRET_ACCESS_KEY     = \"${ses_secret_access_key}\""
        echo "  AWS_SES_FROM_EMAIL        = \"${ses_from_email}\""
        ;;
    esac
    echo "}"
  } >> "$tfvars_file"
  success "${tfvars_file} written"

  deploy_gcp_run "$gcp_project_id" "$gcp_env" "$gcp_dns_zone"
}

deploy_gcp_run() {
  local gcp_project_id="$1"
  local gcp_env="$2"
  local gcp_dns_zone="$3"

  preflight_gate "$GCP_DEPLOY_DIR" "$gcp_env"

  echo ""
  info "Ready to deploy to GCP project ${gcp_project_id} (env=${gcp_env})."
  info "This runs terraform-google-ekai/scripts/self-deploy.sh, which will:"
  echo "  - enable required GCP APIs"
  echo "  - create a scoped deployer service account"
  echo "  - run 2 terraform applies (creates real, billable GCP resources)"
  ( cd "$GCP_DEPLOY_DIR" && ./scripts/self-deploy.sh --skip-dns-wait "$gcp_env" )

  # Read back from Terraform state rather than reconstructing the URL
  # ourselves — this is exactly what got deployed (works the same whether
  # this run just applied it or is re-picking-up an existing deployment),
  # and matches self-deploy.sh's own cicd_provider == "none" conditional
  # without duplicating that logic here. A non-empty raw portal_url is also
  # the signal that the cicd apply actually completed (it only exists once
  # that state has been applied).
  #
  # The state backend is a GCS bucket, so reading it needs GCP credentials.
  # self-deploy.sh only exports GOOGLE_APPLICATION_CREDENTIALS for its own
  # process (the deployer SA key it mints) — that doesn't survive past the
  # subshell above, so `terraform output` here would otherwise silently fail
  # (swallowed by `2>/dev/null || true`) using our own gcloud user auth,
  # which was never granted access to that bucket. Reuse the same deployer
  # key file self-deploy.sh already wrote to disk.
  local deployer_key
  deployer_key="$(cd "$(dirname "${GCP_DEPLOY_DIR}/.self-deploy/${gcp_env}-deployer-key.json")" && pwd)/${gcp_env}-deployer-key.json"

  # Captures stderr instead of discarding it (previously `2>/dev/null`) so
  # that when an output comes back empty, the actual Terraform error (wrong
  # backend/state, auth failure, apply that didn't run, ...) is visible below
  # instead of silently falling through to "nothing was deployed this run".
  local tf_err_file
  tf_err_file=$(mktemp)

  local portal_url_raw portal_url_err
  portal_url_raw=$( (cd "${GCP_DEPLOY_DIR}/examples/self-deploy/cicd" && GOOGLE_APPLICATION_CREDENTIALS="$deployer_key" terraform output -raw portal_url) 2>"$tf_err_file" || true)
  portal_url_err=$(cat "$tf_err_file")
  local portal_url="${portal_url_raw:-https://portal.${gcp_dns_zone}}"

  local ingress_ip_raw ingress_ip_err
  ingress_ip_raw=$( (cd "${GCP_DEPLOY_DIR}/examples/self-deploy/root" && GOOGLE_APPLICATION_CREDENTIALS="$deployer_key" terraform output -raw nginx_ingress_ip) 2>"$tf_err_file" || true)
  ingress_ip_err=$(cat "$tf_err_file")
  local ingress_ip="$ingress_ip_raw"

  rm -f "$tf_err_file"

  local name_servers
  name_servers=$(cd "${GCP_DEPLOY_DIR}/examples/self-deploy/root" && GOOGLE_APPLICATION_CREDENTIALS="$deployer_key" terraform output -json name_servers 2>/dev/null | grep -o '"[^"]*"' | tr -d '"' || true)

  # self-deploy.sh exits 0 whether the user actually ran the Terraform apply
  # or answered "N" to its confirmation and skipped it entirely — an empty
  # portal_url_raw AND no ingress_ip means nothing was actually deployed
  # this run (either skipped outright, or it failed before either apply
  # produced an output), so don't claim success.
  if [ -z "$portal_url_raw" ] && [ -z "$ingress_ip" ]; then
    echo ""
    warn "Terraform wasn't applied — nothing was deployed this run."
    if [ -n "$portal_url_err" ]; then
      error "portal_url lookup failed:"
      echo "$portal_url_err" >&2
    fi
    if [ -n "$ingress_ip_err" ]; then
      error "nginx_ingress_ip lookup failed:"
      echo "$ingress_ip_err" >&2
    fi
    info "Re-run install.sh and choose retry for env '${gcp_env}' to continue, answering yes when self-deploy.sh asks to run the Terraform deploy."
    return
  fi

  echo ""
  success "Ekai is running!"
  echo ""
  if [ -n "$ingress_ip" ]; then
    echo "  ${bold}Ekai:${reset}   ${portal_url}   (${ingress_ip})"
    echo ""
    echo "  Note: ${ingress_ip} is the ingress's IP, shown for reference (e.g. to sanity-check DNS once it propagates) —"
    echo "  it isn't verified reachable from outside GCP, since that depends on firewall rules this doesn't configure."
  else
    echo "  ${bold}Ekai:${reset}   ${portal_url}"
  fi

  if [ -n "$name_servers" ]; then
    echo ""
    echo "  ${bold}Before ${gcp_dns_zone} works:${reset} delegate it to these nameservers at your domain registrar"
    echo "  (or parent DNS zone) — add an NS record for ${gcp_dns_zone} pointing at each:"
    echo "$name_servers" | sed 's/^/    /'
    echo "  (shown with GCP's trailing dot — your registrar may not want it in the NS record;"
    echo "  check its own docs/UI to confirm whether to include or drop it.)"
    echo "  DNS propagation can take anywhere from a few minutes to a few hours. Until it's"
    echo "  done, the wildcard TLS cert can't be issued either — the URL above will fail or"
    echo "  show a certificate warning in the meantime."
  fi

  if [ -n "$portal_url_raw" ]; then
    local argocd_url
    argocd_url=$(cd "${GCP_DEPLOY_DIR}/examples/self-deploy/root" && GOOGLE_APPLICATION_CREDENTIALS="$deployer_key" terraform output -raw argocd_url 2>/dev/null || true)
    if [ -n "$argocd_url" ]; then
      echo ""
      if [ -n "$ingress_ip" ]; then
        echo "  ${bold}ArgoCD:${reset} ${argocd_url}   (${ingress_ip})"
      else
        echo "  ${bold}ArgoCD:${reset} ${argocd_url}"
      fi
      echo "  (user: admin, password:"
      echo "    cd ${GCP_DEPLOY_DIR}/examples/self-deploy/root"
      echo "    GOOGLE_APPLICATION_CREDENTIALS=${deployer_key} terraform output -raw argocd_admin_password_plaintext)"
    fi
  fi
  echo ""
}

# Shared final-report logic for AWS's and Azure's deploy_*_run: once
# self-deploy.sh returns, read portal_url/name_servers/argocd_url from the
# already-applied Terraform state and print either "nothing was deployed" or
# the success summary. Their structure is byte-identical once
# dir/env/dns_zone/output-name/show-dns-on-success are factored out.
#
# GCP stays separate, not folded into this -- it needs a
# GOOGLE_APPLICATION_CREDENTIALS wrapper on every `terraform output` call
# (its state bucket's IAM is scoped to the deployer key, not the installing
# user's own gcloud auth), reports an extra ingress IP, and falls back to a
# constructed portal URL when the real one can't be read. Forcing those into
# this function would need several more parameters for behavior only GCP
# has, trading today's duplication for a harder-to-read shared function.
#
# Args: $1 deploy_dir  $2 env_name  $3 dns_zone
#       $4 name_servers_output -- the Terraform output name for the zone's
#          nameservers (differs per cloud: route53_name_servers for AWS,
#          dns_zone_name_servers for Azure)
#       $5 show_dns_on_success -- "1" to repeat the DNS-delegation reminder
#          even when the deploy succeeded (Azure's wildcard cert issuance is
#          async like GCP's, so delegation can still be outstanding after a
#          "successful" apply); "0" for AWS, whose synchronous ACM
#          validation means a successful apply already implies DNS was fine
report_aws_azure_style_result() {
  local deploy_dir="$1" env_name="$2" dns_zone="$3"
  local name_servers_output="$4" show_dns_on_success="$5"

  local tf_err_file
  tf_err_file=$(mktemp)

  local portal_url_raw portal_url_err
  portal_url_raw=$( (cd "${deploy_dir}/examples/self-deploy/cicd" && terraform output -raw portal_url) 2>"$tf_err_file" || true)
  portal_url_err=$(cat "$tf_err_file")
  rm -f "$tf_err_file"

  local name_servers
  name_servers=$(cd "${deploy_dir}/examples/self-deploy/root" && terraform output -json "$name_servers_output" 2>/dev/null | grep -o '"[^"]*"' | tr -d '"' || true)

  if [ -z "$portal_url_raw" ]; then
    echo ""
    warn "Terraform wasn't fully applied — nothing was deployed this run."
    if [ -n "$portal_url_err" ] && ! echo "$portal_url_err" | grep -q "Output \"portal_url\" not found\|No state file\|Backend initialization required"; then
      error "portal_url lookup failed:"
      echo "$portal_url_err" >&2
    fi
    if [ -n "$name_servers" ]; then
      echo ""
      echo "  ${bold}Before ${dns_zone} works:${reset} delegate it to these nameservers at your domain"
      echo "  registrar (or parent DNS zone) — add an NS record for ${dns_zone} pointing at each:"
      echo "$name_servers" | sed 's/^/    /'
      echo "  DNS propagation can take anywhere from a few minutes to a few hours."
    fi
    info "Re-run install.sh and choose retry for env '${env_name}' to continue, answering yes when self-deploy.sh asks to run the Terraform deploy."
    return 1
  fi

  echo ""
  success "Ekai is running!"
  echo ""
  echo "  ${bold}Ekai:${reset}   ${portal_url_raw}"

  if [ "$show_dns_on_success" = "1" ] && [ -n "$name_servers" ]; then
    echo ""
    echo "  ${bold}Before ${dns_zone} works:${reset} delegate it to these nameservers at your domain registrar"
    echo "  (or parent DNS zone) — add an NS record for ${dns_zone} pointing at each:"
    echo "$name_servers" | sed 's/^/    /'
    echo "  DNS propagation can take anywhere from a few minutes to a few hours. Until it's"
    echo "  done, the URL above won't work — and with Let's Encrypt, the wildcard TLS cert"
    echo "  can't be issued either, so it may show a certificate warning for a while after."
  fi

  local argocd_url
  argocd_url=$(cd "${deploy_dir}/examples/self-deploy/root" && terraform output -raw argocd_url 2>/dev/null || true)
  if [ -n "$argocd_url" ]; then
    echo ""
    echo "  ${bold}ArgoCD:${reset} ${argocd_url}"
    echo "  (user: admin, password:"
    echo "    cd ${deploy_dir}/examples/self-deploy/root"
    echo "    terraform output -raw argocd_admin_password_plaintext)"
  fi
  echo ""
}

# ── Preflight before the deploy ───────────────────────────────────────────────
# What to do once the settings are written: "preflight" (run the Terraform
# repo's read-only checks, then offer the deploy) or "deploy" (straight to
# self-deploy.sh, as before; it runs the same checks first and stops if they
# fail). Asked right after the subscription or project is chosen; acted on by
# preflight_gate in deploy_<cloud>_run. The resume paths in main never ask,
# so they deploy as before.
NEXT_STEP="deploy"
PREFLIGHT_DONE_ENV="" # set by preflight_gate once preflight ran and the user chose to deploy
ask_next_step() {
  local choice
  # --yes, --preflight, or no terminal on stdin: check first, no question.
  if [ "$PREFLIGHT_ONLY" -eq 1 ] || [ "$ASSUME_YES" -eq 1 ] || [ ! -t 0 ]; then
    NEXT_STEP="preflight"
    return 0
  fi
  echo "" >/dev/tty
  echo "${bold}What next?${reset}" >/dev/tty
  echo "  1) Run preflight check first (verify quota, zones, permissions, names; creates nothing)" >/dev/tty
  echo "  2) Deploy now" >/dev/tty
  while :; do
    printf "Choice [1]: " >/dev/tty
    read -r choice </dev/tty
    case "${choice:-1}" in
      1) NEXT_STEP="preflight"; return 0 ;;
      2) NEXT_STEP="deploy"; return 0 ;;
    esac
  done
}

# preflight_gate <deploy dir> <env> [<extra check>]: with NEXT_STEP=preflight,
# runs the repo's scripts/preflight.sh <env> and <extra check> <env> (a
# function returning 1 on a problem), then:
#   --preflight            exits with the result
#   --yes / no terminal    goes on to the deploy only if everything passed
#   otherwise              asks: deploy now (passed), or re-run / deploy
#                          anyway / quit (failed)
preflight_gate() {
  local dir="$1" env="$2" extra="${3:-}" rc answer fix_file fix what settings tmp
  [ "$NEXT_STEP" = "preflight" ] || return 0
  # Azure's preflight writes settings that would work here (VM sizes, zones)
  # to PREFLIGHT_FIX_FILE; on a failure they're offered below.
  settings="${dir}/env/${env}.tfvars.json"
  while :; do
    rc=0
    fix_file=$(mktemp)
    echo ""
    if [ -f "${dir}/scripts/preflight.sh" ]; then
      (cd "$dir" && PREFLIGHT_FIX_FILE="$fix_file" ./scripts/preflight.sh "$env") || rc=$?
    else
      error "${dir} has no scripts/preflight.sh, so it's an older copy. Move it somewhere else and re-run to download a current one."
      rc=1
    fi
    if [ -n "$extra" ]; then
      echo ""
      "$extra" "$env" || { [ "$rc" -ne 0 ] || rc=1; }
    fi
    echo ""
    fix=""
    [ -s "$fix_file" ] && fix=$(cat "$fix_file")
    rm -f "$fix_file"
    if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
      if [ "$rc" -eq 0 ]; then
        success "All checks passed. Nothing was created."
      else
        error "Preflight failed: fix what's marked ✗ above. Nothing was created."
      fi
      exit "$rc"
    fi
    if [ "$ASSUME_YES" -eq 1 ] || [ ! -t 0 ]; then
      [ "$rc" -eq 0 ] || die "Preflight failed: fix what's marked ✗ above and re-run. Nothing was deployed."
      success "All checks passed."
      PREFLIGHT_DONE_ENV="$env"
      return 0
    fi
    if [ "$rc" -eq 0 ]; then
      if ask_yes_no "Preflight passed. Deploy now?" y; then
        PREFLIGHT_DONE_ENV="$env"
        return 0
      fi
      info "Not deploying. The settings are in ${dir}/env/; re-run install.sh when you're ready."
      exit 0
    fi
    if [ -n "$fix" ] && [ -f "$settings" ]; then
      what=$(printf '%s' "$fix" | jq -r 'to_entries | map("\(.key) = \(.value | tojson)") | join(" and ")')
      if ask_yes_no "Update ${settings} to ${what}?" y; then
        tmp=$(mktemp "${settings}.XXXXXX")
        chmod 600 "$tmp"
        if jq --argjson fix "$fix" '. + $fix' "$settings" >"$tmp"; then
          mv "$tmp" "$settings"
          success "Updated ${settings}: ${what}"
          continue
        fi
        rm -f "$tmp"
        error "Couldn't write ${settings}."
      fi
    fi
    while :; do
      printf "Fix and re-run preflight [r], deploy anyway [d], or quit [q]? [q]: " >/dev/tty
      read -r answer </dev/tty
      case "${answer:-q}" in
        r | R) continue 2 ;;
        d | D)
          warn "Deploying although preflight failed."
          PREFLIGHT_DONE_ENV="$env"
          return 0
          ;;
        q | Q) exit 1 ;;
      esac
    done
  done
}

# Shared across all three deploy_<cloud> functions: if tfvars_file already
# exists, ask whether to keep it (calling the cloud's own *_run resume
# function with the given args and signaling the caller to `return`) or
# overwrite it (signaling the caller to fall through and regenerate it as
# usual). Identical everywhere except which resume function to call and
# what arguments it takes -- GCP's deploy_gcp_run takes 3
# (project_id/env/dns_zone), AWS/Azure's take 2 (env/dns_zone) -- so the
# resume function's name and args are passed through rather than hardcoded.
#
# Args: $1 tfvars_file  $2 resume_fn_name  $3.. args to pass resume_fn_name
# Usage: check_tfvars_overwrite "$tfvars_file" deploy_aws_run "$aws_env" "$aws_dns_zone" || return
check_tfvars_overwrite() {
  local tfvars_file="$1" resume_fn="$2"
  shift 2
  [ -f "$tfvars_file" ] || return 0
  warn "${tfvars_file} already exists."
  printf "Overwrite it with the values just entered? [Y/n]: " >/dev/tty
  local overwrite
  read_answer overwrite "Overwrite ${tfvars_file}?" ""
  case "$overwrite" in
    n|N|no|No)
      info "Keeping existing ${tfvars_file}."
      "$resume_fn" "$@"
      return 1
      ;;
    *) return 0 ;;
  esac
}

# ── AWS deployment ────────────────────────────────────────────────────────────
# Checks every tool terraform-aws-ekai's self-deploy.sh needs (terraform,
# kubectl, jq, dig — no gcloud/gke-gcloud-auth-plugin equivalent: EKS auth
# goes through the aws CLI directly), offers to auto-install whatever's
# missing (install_cmd_for already has entries for all of these, shared with
# the GCP path), and reports anything still missing — all before asking any
# of deploy_aws's region/env/dns_zone questions.
check_aws_tools() {
  reset_missing_tools
  need_common_cloud_tools
  offer_auto_install_missing_tools
}

check_aws_prereqs() {
  check_aws_tools
  [ -z "$_missing_tools" ]
}

# Confirms the identity `aws configure` (or SSO, or a named profile) has
# active right now can actually bootstrap a deployment -- self-deploy.sh
# creates one IAM user + two IAM policies under THIS identity before
# Terraform ever runs (see terraform-aws-ekai/PERMISSIONS.md — "the
# bootstrapping identity"). Uses iam:SimulatePrincipalPolicy against the
# caller's own ARN rather than checking attached role names — that only sees
# direct bindings, this reports the real effective permission regardless of
# whether it came from a direct policy, a group, or an org-level grant. Same
# tool (and same reasoning) used to actually diagnose this project's own
# real permission gaps earlier, not a new approach invented just for this
# check.
check_aws_permissions() {
  # || true throughout this function: under set -e, a failing command
  # inside a bare var=$(...) assignment kills the script right there --
  # every die/warn below would silently never run otherwise (verified:
  # even the `if [ $? -ne 0 ]` pattern further down doesn't save you, since
  # set -e fires on the assignment itself, before that check is ever
  # reached).
  local caller_arn
  caller_arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || true)
  [ -n "$caller_arn" ] || die "Could not determine the current AWS identity. Run: aws configure"

  # simulate-principal-policy rejects an assumed-role ARN outright (SSO
  # logins and anything else that goes through AssumeRole all show up as
  # one) -- it only takes a real user/group/role ARN. Can't just prepend
  # role/<name> to rebuild it either: an assumed-role ARN never carries the
  # role's path, and SSO permission-set roles live under
  # /aws-reserved/sso.amazonaws.com/<region>/ -- guessing "no path" there
  # builds an ARN that doesn't exist. Look the role up by name instead (AWS
  # resolves role names uniquely account-wide, path or not, so this doesn't
  # need to know or guess the path) and use whatever ARN it actually hands
  # back. keep caller_arn as-is for the messages below either way, since
  # that's the identity the person actually knows.
  local policy_arn="$caller_arn"
  if [[ "$caller_arn" == *:assumed-role/* ]]; then
    local role_name real_role_arn
    role_name=$(echo "$caller_arn" | cut -d/ -f2)
    real_role_arn=$(aws iam get-role --role-name "$role_name" --query 'Role.Arn' --output text 2>/dev/null || true)
    if [ -n "$real_role_arn" ] && [ "$real_role_arn" != "None" ]; then
      policy_arn="$real_role_arn"
    else
      warn "Could not look up the real ARN for role '${role_name}' (needs iam:GetRole) -- skipping the permission pre-check. self-deploy.sh will still fail clearly later if something's actually missing."
      success "Continuing without a permission pre-check for ${caller_arn}"
      return 0
    fi
  fi

  # `cmd && rc=$? || rc=$?` instead of a bare assignment + `if [ $? -ne 0 ]`
  # afterward -- that pattern looks like it handles failure but doesn't
  # under set -e: the assignment's own failure exits the script before the
  # separate `if` line is ever reached. This form never lets the failure
  # propagate as the statement's own exit status, so set -e stays quiet and
  # $rc reliably holds the real code either way.
  local response rc
  response=$(aws iam simulate-principal-policy \
    --policy-source-arn "$policy_arn" \
    --action-names \
      iam:GetUser iam:CreateUser iam:DeleteUser \
      iam:AttachUserPolicy iam:DetachUserPolicy \
      iam:ListAccessKeys iam:CreateAccessKey iam:DeleteAccessKey iam:UpdateAccessKey \
      iam:GetPolicy iam:GetPolicyVersion iam:ListPolicyVersions \
      iam:CreatePolicy iam:CreatePolicyVersion iam:DeletePolicyVersion \
    --output json 2>&1) && rc=$? || rc=$?
  if [ "$rc" -ne 0 ]; then
    error "Could not run the IAM permission check for ${caller_arn}:"
    echo "$response" >&2
    die "Check AWS credentials are valid (aws sts get-caller-identity) and re-run."
  fi

  local missing
  missing=$(echo "$response" | jq -r '.EvaluationResults[] | select(.EvalDecision != "allowed") | .EvalActionName')

  if [ -n "$missing" ]; then
    error "${caller_arn} is missing required IAM permissions to bootstrap a deployment:"
    echo "$missing" | sed 's/^/  /' >&2
    die "See https://github.com/ekai-ai/terraform-aws-ekai/blob/main/PERMISSIONS.md (\"bootstrapping identity\") for the exact policy to grant, then re-run."
  fi
  success "AWS permissions verified for ${caller_arn}"
}

deploy_aws() {
  local token="$1"

  echo "" >/dev/tty
  info "Checking AWS credentials/permissions…" >/dev/tty
  check_aws_permissions
  ask_next_step

  printf "AWS region [us-east-1]: " >/dev/tty
  local aws_region
  read_answer aws_region "AWS region" ""
  aws_region="${aws_region:-us-east-1}"

  echo "" >/dev/tty
  warn "The environment name becomes part of every AWS resource this creates (the EKS cluster, the IAM deployer user, the S3 state bucket, ...) — it must be unique per deployment." >/dev/tty
  local aws_env=""
  while [ -z "$aws_env" ]; do
    printf "Environment name: " >/dev/tty
    read_answer aws_env "Environment name"
    if [ -z "$aws_env" ]; then
      printf "Environment name is required: " >/dev/tty
    elif [ "$aws_env" = "customer" ]; then
      warn "\"customer\" is reserved (it's the template file itself) — pick a different environment name." >/dev/tty
      aws_env=""
    elif [ ${#aws_env} -gt 20 ]; then
      printf "Environment name must be 20 characters or fewer (got %d) — the S3 state bucket name is \"ekai-terraform-state-<env>-<region>\", capped at 63 chars total: " "${#aws_env}" >/dev/tty
      aws_env=""
    fi
  done

  echo "" >/dev/tty
  info "dns_zone is the domain (or subdomain) you control DNS for — Ekai creates a Route53 zone under it, which you'll delegate to AWS's nameservers at your registrar afterward." >/dev/tty
  local aws_dns_zone
  ask_required aws_dns_zone "DNS zone (e.g. example.com)"

  local email_provider sendgrid_api_key sendgrid_from_email
  local ses_aws_region ses_access_key_id ses_secret_access_key ses_from_email
  ask_email_provider

  download_cloud_repo aws "$AWS_DEPLOY_DIR"

  local tfvars_dir="${AWS_DEPLOY_DIR}/env"
  local tfvars_file="${tfvars_dir}/${aws_env}.tfvars"

  check_tfvars_overwrite "$tfvars_file" deploy_aws_run "$aws_env" "$aws_dns_zone" || return

  # Anchored, literal substitutions only — no \b word-boundary (BSD/macOS
  # sed doesn't support it; it silently no-ops instead of erroring, which
  # would leave every "customer" placeholder in place with no warning).
  sed \
    -e "s/^region[[:space:]]*=[[:space:]]*\"us-east-1\"/region = \"${aws_region}\"/" \
    -e "s/^env[[:space:]]*=[[:space:]]*\"customer\"/env = \"${aws_env}\"/" \
    -e "s/^dns_zone[[:space:]]*=[[:space:]]*\"customer.ekai.ai\".*/dns_zone        = \"${aws_dns_zone}\"/" \
    "${tfvars_dir}/customer.tfvars" > "$tfvars_file"

  {
    echo ""
    echo "# Added by install.sh — deploy token + licensing portal, same values"
    echo "# written to .env for the local Docker path."
    echo "secret_value_overrides = {"
    echo "  EKAI_DEPLOY_TOKEN         = \"${token}\""
    echo "  EKAI_LICENSING_PORTAL_URL = \"${PORTAL_URL}\""
    echo "  EMAIL_PROVIDER            = \"${email_provider}\""
    case "$email_provider" in
      sendgrid)
        echo "  SENDGRID_API_KEY          = \"${sendgrid_api_key}\""
        echo "  SENDGRID_FROM_EMAIL       = \"${sendgrid_from_email}\""
        ;;
      ses)
        echo "  SES_AWS_REGION            = \"${ses_aws_region}\""
        echo "  AWS_ACCESS_KEY_ID         = \"${ses_access_key_id}\""
        echo "  AWS_SECRET_ACCESS_KEY     = \"${ses_secret_access_key}\""
        echo "  AWS_SES_FROM_EMAIL        = \"${ses_from_email}\""
        ;;
    esac
    echo "}"
  } >> "$tfvars_file"
  success "${tfvars_file} written"

  deploy_aws_run "$aws_env" "$aws_dns_zone"
}

deploy_aws_run() {
  local aws_env="$1"
  local aws_dns_zone="$2"

  preflight_gate "$AWS_DEPLOY_DIR" "$aws_env"

  echo ""
  info "Ready to deploy to AWS (env=${aws_env})."
  info "This runs terraform-aws-ekai/scripts/self-deploy.sh, which will:"
  echo "  - create a scoped IAM deployer user (see PERMISSIONS.md)"
  echo "  - run 2 terraform applies (creates real, billable AWS resources)"
  # No --skip-dns-wait here -- self-deploy.sh runs its normal, full
  # interactive flow (waits for Enter, polls for DNS propagation, then both
  # applies) in this one call, exactly like a direct run would. Only
  # install.sh's own invocation changed; the flag itself is untouched in
  # self-deploy.sh for anyone who still wants it directly.
  #
  # >/dev/tty: self-deploy.sh has no tty redirects of its own (it's meant to
  # also be run directly, where plain stdout is correct). Nested this deep
  # under the curl|bash re-exec, plain stdout doesn't reliably reach the
  # screen even though fd 1 nominally still points at the terminal -- same
  # class of issue the re-exec above exists for. Forcing it onto /dev/tty
  # here, at the call site, fixes it for this invocation without changing
  # self-deploy.sh's own behavior for anyone running it directly.
  ( cd "$AWS_DEPLOY_DIR" && ./scripts/self-deploy.sh "$aws_env" ) >/dev/tty

  report_aws_azure_style_result "$AWS_DEPLOY_DIR" "$aws_env" "$aws_dns_zone" "route53_name_servers" "0"
}

# ── Azure deployment ──────────────────────────────────────────────────────────
# Checks every tool terraform-azurerm-ekai's self-deploy.sh needs (terraform,
# kubectl, jq, dig, openssl -- no gcloud/gke-gcloud-auth-plugin equivalent:
# AKS auth goes through the az CLI directly via `az aks get-credentials`,
# same as the AWS path's own `aws`-direct EKS auth; openssl because
# self-deploy.sh checks the TLS certificate, and because a .pfx certificate
# gets converted here). No dedicated check_azure_permissions
# pre-check exists yet (unlike AWS's iam:SimulatePrincipalPolicy / GCP's
# testIamPermissions) -- terraform-azurerm-ekai's PERMISSIONS.md documents
# the requirement, but nothing here surfaces it on a failure. self-deploy.sh
# still fails clearly on its own if the authenticated identity lacks
# subscription-level rights (it
# retries the Owner role-assignment grant 5 times, then dies with a specific
# error naming the resource group and principal).
check_azure_tools() {
  reset_missing_tools
  need_common_cloud_tools
  need openssl "Install it with: brew install openssl (macOS) or sudo apt install openssl / sudo yum install openssl (Linux) — on Windows, install it inside WSL following the Linux instructions."
  offer_auto_install_missing_tools
}

check_azure_prereqs() {
  check_azure_tools
  [ -z "$_missing_tools" ]
}

# Where the wildcard certificate for *.<dns_zone> comes from -- the `tls`
# setting in terraform-azurerm-ekai. Same idiom as ask_email_provider: sets
# the caller's own locals (declared there) rather than taking output params:
#   azure_tls_source         letsencrypt | key_vault | file
#   azure_acme_email         letsencrypt
#   azure_tls_kv_id          key_vault: the vault's resource ID
#   azure_tls_kv_cert        key_vault: the certificate's name
#   azure_tls_cert_file      file (PEM): the certificate (and chain)
#   azure_tls_key_file       file (PEM): its private key
#   azure_tls_key_password   file (PEM): the key's passphrase, if it has one
#   azure_tls_pfx_file       file (.pfx/.p12)
#   azure_tls_pfx_password   file (.pfx/.p12): its password (may be empty)
# The files themselves are written by write_azure_tls_files, once the
# terraform-azurerm-ekai checkout they go into exists.
ask_azure_tls() {
  local dns_zone="$1" tls_choice
  echo "" >/dev/tty
  echo "${bold}TLS certificate for *.${dns_zone}${reset}" >/dev/tty
  echo "  1) Let's Encrypt — free, issued and renewed automatically" >/dev/tty
  echo "  2) Your certificate in Azure Key Vault — when you renew it there, the cluster picks it up" >/dev/tty
  echo "  3) Your certificate file (.pem/.crt and its key, or .pfx) — you replace it before it expires" >/dev/tty
  printf "Choice [1]: " >/dev/tty
  read_answer tls_choice "TLS certificate" ""
  case "${tls_choice:-1}" in
    1)
      azure_tls_source="letsencrypt"
      info "Let's Encrypt registers the certificate to an email address and sends expiry notices there." >/dev/tty
      while :; do
        ask_required azure_acme_email "Email for Let's Encrypt"
        [[ "$azure_acme_email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] && break
        warn "\"${azure_acme_email}\" doesn't look like an email address." >/dev/tty
        azure_acme_email=""
      done
      ;;
    2)
      azure_tls_source="key_vault"
      ask_azure_tls_key_vault
      ;;
    3)
      azure_tls_source="file"
      ask_azure_tls_file
      ;;
    *) die "Invalid choice: $tls_choice" ;;
  esac
}

ask_azure_tls_key_vault() {
  local url="" vault="" id="" tenant sub
  info "In the Azure Portal: your Key Vault → Certificates → the certificate → its current version → Certificate Identifier." >/dev/tty
  while :; do
    ask_required url "Key Vault certificate URL (https://<vault>.vault.azure.net/certificates/<name>)"
    if [[ "$url" =~ ^https://([A-Za-z0-9-]{3,24})\.vault\.azure\.net/(certificates|secrets)/([A-Za-z0-9-]{1,127})(/[A-Za-z0-9]*)?/?$ ]]; then
      vault="${BASH_REMATCH[1]}"
      azure_tls_kv_cert="${BASH_REMATCH[3]}"
      break
    fi
    warn "That isn't a Key Vault certificate URL — expected https://<vault>.vault.azure.net/certificates/<name>." >/dev/tty
    url=""
  done

  # Terraform needs the vault's resource ID, not its URL (ESO's role
  # assignment is scoped to it). Look in the deployment's own subscription
  # first, then in the other subscriptions this login can see in the same
  # tenant -- `az account list` without --refresh, which only reads the
  # local cache and can't change which tenant az is logged in to.
  id=$(az keyvault show --name "$vault" --subscription "$azure_subscription_id" --query id -o tsv 2>/dev/null || true)
  if [ -z "$id" ]; then
    tenant=$(az account show --subscription "$azure_subscription_id" --query tenantId -o tsv 2>/dev/null || true)
    for sub in $(az account list --query "[?tenantId=='${tenant}'].id" -o tsv 2>/dev/null || true); do
      [ "$sub" = "$azure_subscription_id" ] && continue
      id=$(az keyvault show --name "$vault" --subscription "$sub" --query id -o tsv 2>/dev/null || true)
      [ -n "$id" ] && break
    done
  fi
  if [ -z "$id" ]; then
    warn "Couldn't find Key Vault ${vault} in any subscription this login can see." >/dev/tty
    while :; do
      ask_required id "Its resource ID (Key Vault → Properties → Resource ID)"
      [[ "$id" =~ ^/subscriptions/[0-9a-fA-F-]{36}/resource[Gg]roups/[^/]+/providers/Microsoft\.KeyVault/vaults/${vault}$ ]] && break
      warn "Expected /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/${vault}." >/dev/tty
      id=""
    done
  fi
  azure_tls_kv_id="$id"
  success "Key Vault ${vault}, certificate ${azure_tls_kv_cert}" >/dev/tty
}

ask_azure_tls_file() {
  local cert="" key="" pass=""
  info "Only have the certificate or key as text (from an email or a portal)? Paste each into its own file first, e.g. nano ~/ekai-cert.pem, then give those paths." >/dev/tty
  while :; do
    ask_required cert "Certificate file (.pem/.crt, or .pfx/.p12)"
    cert="${cert/#\~/$HOME}"
    [ -r "$cert" ] && break
    warn "Can't read ${cert}." >/dev/tty
    cert=""
  done

  if grep -q -- '-----BEGIN CERTIFICATE-----' "$cert"; then
    azure_tls_cert_file="$cert"
    info "The certificate file should hold your certificate followed by its intermediate certificate(s)." >/dev/tty
    while :; do
      ask_required key "Its private key file (.key/.pem)"
      key="${key/#\~/$HOME}"
      [ -r "$key" ] && grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$key" && break
      warn "${key} isn't a readable PEM private key." >/dev/tty
      key=""
    done
    azure_tls_key_file="$key"
    # nginx can't use a key with a passphrase: take it now, the key is
    # written out without one.
    if ! openssl pkey -in "$key" -noout -passin pass: </dev/null >/dev/null 2>&1; then
      while :; do
        printf "The private key has a passphrase — enter it: " >/dev/tty
        read -rs pass </dev/tty
        echo "" >/dev/tty
        AZURE_TLS_PASS="$pass" openssl pkey -in "$key" -noout -passin env:AZURE_TLS_PASS >/dev/null 2>&1 && break
        warn "Wrong passphrase." >/dev/tty
      done
      azure_tls_key_password="$pass"
    fi
  else
    # Anything that isn't PEM is taken to be PKCS#12. Checked now, password
    # included, so a mistake surfaces before the deploy starts. Older .pfx
    # files need OpenSSL 3's -legacy.
    azure_tls_pfx_file="$cert"
    while :; do
      printf "Password for %s (Enter if it has none): " "$cert" >/dev/tty
      read -rs pass </dev/tty
      echo "" >/dev/tty
      if AZURE_TLS_PASS="$pass" openssl pkcs12 -in "$cert" -noout -passin env:AZURE_TLS_PASS >/dev/null 2>&1 ||
        AZURE_TLS_PASS="$pass" openssl pkcs12 -legacy -in "$cert" -noout -passin env:AZURE_TLS_PASS >/dev/null 2>&1; then
        break
      fi
      warn "Wrong password, or ${cert} isn't a .pfx/.p12 or PEM certificate file." >/dev/tty
    done
    azure_tls_pfx_password="$pass"
  fi
}

# Writes the certificate answered in ask_azure_tls_file into $1 as
# fullchain.pem (the certificate, then its chain) and privkey.pem
# (unencrypted) -- the files the `tls` setting points at. PEM blocks only:
# openssl pkcs12 puts "Bag Attributes" text around each one. The body is a
# subshell so the umask covers every file it creates; the directory and files
# hold a private key.
write_azure_tls_files() (
  umask 077
  local dir="$1" legacy=""
  mkdir -p "$dir"
  if [ -n "$azure_tls_pfx_file" ]; then
    export AZURE_TLS_PASS="$azure_tls_pfx_password"
    openssl pkcs12 -in "$azure_tls_pfx_file" -noout -passin env:AZURE_TLS_PASS >/dev/null 2>&1 || legacy="-legacy"
    {
      openssl pkcs12 ${legacy:+"$legacy"} -in "$azure_tls_pfx_file" -clcerts -nokeys -passin env:AZURE_TLS_PASS
      openssl pkcs12 ${legacy:+"$legacy"} -in "$azure_tls_pfx_file" -cacerts -nokeys -passin env:AZURE_TLS_PASS
    } 2>/dev/null | awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' >"${dir}/fullchain.pem"
    openssl pkcs12 ${legacy:+"$legacy"} -in "$azure_tls_pfx_file" -nocerts -nodes -passin env:AZURE_TLS_PASS 2>/dev/null | openssl pkey -out "${dir}/privkey.pem"
  else
    awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$azure_tls_cert_file" >"${dir}/fullchain.pem"
    export AZURE_TLS_PASS="$azure_tls_key_password"
    openssl pkey -in "$azure_tls_key_file" -passin env:AZURE_TLS_PASS -out "${dir}/privkey.pem"
  fi
  # Checked explicitly: called as `write_azure_tls_files ... || die`, so set -e
  # doesn't stop it partway through.
  [ -s "${dir}/fullchain.pem" ] && [ -s "${dir}/privkey.pem" ] && chmod 600 "${dir}/fullchain.pem" "${dir}/privkey.pem"
)

# The files write_azure_tls_files saved in $1 on an earlier run of this env,
# once its settings no longer use them -- the private key in there is
# unencrypted. Only those two files: the directory goes too if nothing else
# is in it.
remove_azure_tls_files() {
  local dir="$1"
  [ -e "${dir}/fullchain.pem" ] || [ -e "${dir}/privkey.pem" ] || return 0
  rm -f -- "${dir}/fullchain.pem" "${dir}/privkey.pem"
  rmdir -- "$dir" 2>/dev/null || true
  info "Removed the certificate files an earlier run saved in ${dir}/ — this deploy doesn't use them."
}

# ask_number <prompt> <max> [<what 0 means>]: reads a number from 1 to <max>
# on the tty -- or 0, when there's a third argument -- re-asking until it
# gets one, and prints it. No leading zeros: $((...)) would read 010 as
# octal. Called as $(ask_number ...), where set -e doesn't reach, so the
# exit on end of input (Ctrl-D) is explicit.
ask_number() {
  local n="" low=1
  [ -n "${3:-}" ] && low=0
  while :; do
    printf "%s [%s-%s]: " "$1" "$low" "$2" >/dev/tty
    read_answer n "$1" || exit 1
    if [[ "$n" =~ ^(0|[1-9][0-9]*)$ ]] && [ "$n" -ge "$low" ] && [ "$n" -le "$2" ]; then
      echo "$n"
      return 0
    fi
  done
}

# IPv4 ranges, for the network questions: the same overlap test as
# terraform-azurerm-ekai's scripts/lib/net.sh, which isn't downloaded yet
# when they're asked. Inputs are canonical (from Azure, or checked by
# ask_azure_cidr), so no octet has a leading zero for $((...)) to misread.
ipv4_to_int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(((a << 24) | (b << 16) | (c << 8) | d))
}
int_to_ipv4() {
  echo "$((($1 >> 24) & 255)).$((($1 >> 16) & 255)).$((($1 >> 8) & 255)).$(($1 & 255))"
}
cidr_mask() {
  echo $(((0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF))
}
# cidr_overlap A B: succeeds when the IPv4 ranges A and B share an address
# (the same network at the shorter of the two prefix lengths). IPv6 never
# overlaps here.
cidr_overlap() {
  local a_ip=${1%/*} a_len=${1#*/} b_ip=${2%/*} b_len=${2#*/} len mask
  [[ "$a_ip" == *:* || "$b_ip" == *:* ]] && return 1
  len=$((a_len < b_len ? a_len : b_len))
  mask=$(cidr_mask "$len")
  [ $(($(ipv4_to_int "$a_ip") & mask)) -eq $(($(ipv4_to_int "$b_ip") & mask)) ]
}
# What AKS refuses for its own ranges and the VNet's.
AKS_RESERVED_RANGES="169.254.0.0/16 172.30.0.0/16 172.31.0.0/16 192.0.2.0/24"
# Subnet names Azure keeps for its own gateways and appliances.
AZURE_RESERVED_SUBNETS="GatewaySubnet AzureFirewallSubnet AzureFirewallManagementSubnet AzureBastionSubnet RouteServerSubnet"

# cidr_clash <range> <ranges...>: prints the first of the ranges that <range>
# overlaps; fails if none.
cidr_clash() {
  local cidr="$1" r
  shift
  for r in "$@"; do
    if cidr_overlap "$cidr" "$r"; then
      echo "$r"
      return 0
    fi
  done
  return 1
}

# ask_azure_cidr <prompt> <ranges in use, space-separated> <smallest prefix>
# <largest prefix> <candidate>...: asks for an IPv4 range of that size that
# overlaps none of the ranges in use nor AKS's reserved ones, offering the
# first candidate that fits. Prints it as a network address (10.1.5.0/16
# comes back as 10.1.0.0/16). Like ask_number, called in $(...).
ask_azure_cidr() {
  local prompt="$1" taken="$2" min_len="$3" max_len="$4" suggestion="" cidr="" clash len octet='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])'
  shift 4
  for cidr in "$@"; do
    # Word-split on purpose: both are space-separated lists of ranges.
    # shellcheck disable=SC2086
    if ! cidr_clash "$cidr" $taken $AKS_RESERVED_RANGES >/dev/null; then
      suggestion="$cidr"
      break
    fi
  done
  while :; do
    printf "%s [%s]: " "$prompt" "$suggestion" >/dev/tty
    read_answer cidr "$prompt" "$suggestion" || exit 1
    cidr="${cidr:-$suggestion}"
    if [[ ! "$cidr" =~ ^${octet}\.${octet}\.${octet}\.${octet}/(0|[1-9][0-9]?)$ ]]; then
      warn "\"${cidr}\" isn't an IPv4 range like 10.1.0.0/16." >/dev/tty
      continue
    fi
    len=${cidr#*/}
    if [ "$len" -lt "$min_len" ] || [ "$len" -gt "$max_len" ]; then
      warn "${cidr} is a /${len}; this range has to be between a /${min_len} and a /${max_len}." >/dev/tty
      continue
    fi
    # shellcheck disable=SC2086
    if clash=$(cidr_clash "$cidr" $taken $AKS_RESERVED_RANGES); then
      warn "${cidr} overlaps ${clash}, which is in use or reserved by AKS." >/dev/tty
      continue
    fi
    echo "$(int_to_ipv4 $(($(ipv4_to_int "${cidr%/*}") & $(cidr_mask "$len"))))/${len}"
    return 0
  done
}

# azure_env_group <env>: prints the resource group that already holds Ekai env
# <env> from an earlier run, wherever it is -- the one with its Terraform state
# (storage account ekaiterraform<env>), or one self-deploy.sh created and
# tagged for it. Prints nothing if there's none; returns 1 if az fails.
# az resource list rather than az storage account list: it works before
# Microsoft.Storage is registered in the subscription.
azure_env_group() {
  local rg
  rg=$(az resource list --subscription "$azure_subscription_id" --resource-type Microsoft.Storage/storageAccounts --name "ekaiterraform${1}" --query '[0].resourceGroup' -o tsv 2>/dev/null) || return 1
  [ -n "$rg" ] || rg=$(az group list --subscription "$azure_subscription_id" --tag "ekai-managed=${1}" --query '[0].name' -o tsv 2>/dev/null) || return 1
  echo "$rg"
}

# Which resource group the env goes in: the resource_group_name and
# shared_resource_group settings. Sets the caller's locals (declared there):
#   azure_resource_group          the group's name
#   azure_shared_resource_group   true when it already holds other resources
# $2 = n: take ekai-saas-<env> without asking, unless it's already in use.
ask_azure_resource_group() {
  local env="$1" ask="${2:-y}" rg="" exists resources count names
  if [ "$ask" = y ]; then
    echo "" >/dev/tty
    info "Everything Ekai deploys goes in one resource group. Press Enter to have a new one created, or give the name of one you already have." >/dev/tty
  fi
  while :; do
    if [ "$ask" = y ]; then
      printf "Resource group [ekai-saas-%s]: " "$env" >/dev/tty
      read_answer rg "Resource group" ""
    fi
    ask=y
    rg="${rg:-ekai-saas-${env}}"
    if [[ ! "$rg" =~ ^[-A-Za-z0-9._()]{0,89}[-A-Za-z0-9_()]$ ]]; then
      warn "\"${rg}\" isn't a resource group name: letters, digits and - _ . ( ), up to 90, not ending in a period." >/dev/tty
      continue
    fi
    # -o tsv: without it the answer comes in the user's own az output
    # format, e.g. a table.
    exists=$(az group exists --name "$rg" --subscription "$azure_subscription_id" -o tsv 2>/dev/null) ||
      die "Couldn't check resource group ${rg} — is az logged in to subscription ${azure_subscription_id}?"
    if [ "$exists" != "true" ]; then
      azure_shared_resource_group=false
      break
    fi
    resources=$(az resource list --resource-group "$rg" --subscription "$azure_subscription_id" -o json 2>/dev/null) ||
      die "Couldn't list what's in resource group ${rg}."
    count=$(jq 'length' <<<"$resources")
    if [ "$count" = "0" ]; then
      info "${rg} exists and is empty: Ekai uses it as its own." >/dev/tty
      azure_shared_resource_group=false
      break
    fi
    names=$(jq -r '[.[:3][].name] | join(", ")' <<<"$resources")
    [ "$count" -gt 3 ] && names="${names}, ..."
    warn "${rg} already holds ${count} resources (${names}). Ekai can share it, but its deployer then gets a role limited to the resource types Ekai creates instead of Owner, and Azure can't narrow that to Ekai's own resources: it could also change other Key Vaults, databases, VNets or AKS clusters in the group. The checks before the deploy list any it finds. A resource group of its own avoids that." >/dev/tty
    if ask_yes_no "Deploy into ${rg} anyway?" n; then
      azure_shared_resource_group=true
      break
    fi
    [ "$ASSUME_YES" -eq 1 ] && no_default "Resource group (${rg} is in use)"
  done
  azure_resource_group="$rg"
}

# free_subnet_range <VNet ranges> <ranges in use> <prefix>...: prints the first
# block of the first prefix length that fits in the VNet without overlapping a
# range in use (both space-separated); nothing if none does. Looks at the
# first 4096 blocks of each VNet range.
free_subnet_range() {
  local spaces="$1" taken="$2" len space base size count i cand
  shift 2
  for len in "$@"; do
    for space in $spaces; do
      [[ "$space" == *:* ]] && continue
      [ "${space#*/}" -le "$len" ] || continue
      base=$(($(ipv4_to_int "${space%/*}") & $(cidr_mask "${space#*/}")))
      size=$((1 << (32 - len)))
      count=$((1 << (len - ${space#*/})))
      [ "$count" -gt 4096 ] && count=4096
      for ((i = 0; i < count; i++)); do
        cand="$(int_to_ipv4 $((base + i * size)))/${len}"
        # shellcheck disable=SC2086
        if ! cidr_clash "$cand" $taken $AKS_RESERVED_RANGES >/dev/null; then
          echo "$cand"
          return 0
        fi
      done
    done
  done
}

# ask_subnet_range <prompt> <VNet ranges> <ranges in use> <smallest prefix>
# <largest prefix> <preferred prefix>...: asks for a range inside the VNet
# for a new subnet, overlapping none in use, offering the first free block
# of the preferred sizes. Prints it as a network address. Called in $(...).
ask_subnet_range() {
  local prompt="$1" spaces="$2" taken="$3" min_len="$4" max_len="$5" suggestion cidr clash len inside space
  local octet='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])'
  shift 5
  suggestion=$(free_subnet_range "$spaces" "$taken" "$@")
  while :; do
    printf "%s [%s]: " "$prompt" "$suggestion" >/dev/tty
    read_answer cidr "$prompt" "$suggestion" || exit 1
    cidr="${cidr:-$suggestion}"
    if [[ ! "$cidr" =~ ^${octet}\.${octet}\.${octet}\.${octet}/(0|[1-9][0-9]?)$ ]]; then
      warn "\"${cidr}\" isn't an IPv4 range like 10.1.0.0/24." >/dev/tty
      continue
    fi
    len=${cidr#*/}
    if [ "$len" -lt "$min_len" ] || [ "$len" -gt "$max_len" ]; then
      warn "${cidr} is a /${len}; this subnet has to be between a /${min_len} and a /${max_len}." >/dev/tty
      continue
    fi
    cidr="$(int_to_ipv4 $(($(ipv4_to_int "${cidr%/*}") & $(cidr_mask "$len"))))/${len}"
    inside=0
    for space in $spaces; do
      if [[ "$space" != *:* ]] && [ "$len" -ge "${space#*/}" ] && cidr_overlap "$cidr" "$space"; then
        inside=1
      fi
    done
    if [ "$inside" -eq 0 ]; then
      warn "${cidr} isn't inside the VNet's address space (${spaces// /, })." >/dev/tty
      continue
    fi
    # shellcheck disable=SC2086
    if clash=$(cidr_clash "$cidr" $taken $AKS_RESERVED_RANGES); then
      warn "${cidr} overlaps ${clash}, which a subnet already uses or AKS reserves." >/dev/tty
      continue
    fi
    echo "$cidr"
    return 0
  done
}

# offer_own_vnet <what to do instead>: for a VNet that can't be used, offers
# one of Ekai's own; dies with the advice if the client says no.
offer_own_vnet() {
  ask_yes_no "Let Ekai create its own VNet instead?" y || die "$1"
}

# Where AKS and PostgreSQL go: the `network` setting. Sets the caller's local
# azure_network_json (declared there): empty for a VNet of Ekai's own (the
# default), or the setting for a VNet the client already has -- with two of
# its subnets, or ranges for two new ones in it. 0 at any of its number
# prompts goes back to a VNet of Ekai's own.
ask_azure_network() {
  local region="$1" vnets count choice vnet_json vnet_name vnet_id vnet_rg usage subnets n sub name free delegation prefix
  local aks_id="" pg_id="" sub_id plugin_mode="" service_cidr dns_ip pod_cidr="" taken reserved
  local new_subnets=0 spaces in_use aks_cidr="" pg_cidr="" usable
  local own="let Ekai create its own VNet instead"
  # The default node pools (3 system + 6 apps at most) plus upgrade surge come
  # to 14 nodes: one address each with overlay, 31 with classic Azure CNI
  # (30 pods per node plus the node).
  local needed_classic=434 needed_overlay=14
  azure_network_json=""
  echo "" >/dev/tty
  info "Ekai creates its own VNet (10.0.0.0/16) unless you'd rather use one you already have, e.g. one peered with your other networks. It needs two subnets there, one for AKS and one for PostgreSQL: two you already have, or two Ekai creates in it." >/dev/tty
  ask_yes_no "Use a VNet you already have?" n || return 0

  vnets=$(az network vnet list --subscription "$azure_subscription_id" -o json 2>/dev/null) ||
    die "Couldn't list the VNets in subscription ${azure_subscription_id}."
  vnets=$(jq --arg r "$region" '[.[] | select((.location | ascii_downcase | gsub(" "; "")) == ($r | ascii_downcase | gsub(" "; "")))]' <<<"$vnets")
  count=$(jq 'length' <<<"$vnets")
  if [ "$count" -eq 0 ]; then
    warn "This subscription has no VNet in ${region}; the VNet has to be in the same subscription and region as the deployment." >/dev/tty
    offer_own_vnet "Create the VNet first, then re-run install.sh."
    return 0
  fi
  echo "VNets in ${region}:" >/dev/tty
  jq -r 'to_entries[] | "  \(.key + 1)) \(.value.name) (resource group \(.value.resourceGroup)): \(.value.addressSpace.addressPrefixes | join(", "))"' <<<"$vnets" >/dev/tty
  echo "  0) ${own}" >/dev/tty
  while :; do
    choice=$(ask_number "VNet" "$count" "$own")
    [ "$choice" -eq 0 ] && return 0
    vnet_json=$(jq --argjson i "$((choice - 1))" '.[$i]' <<<"$vnets")
    vnet_name=$(jq -r '.name' <<<"$vnet_json")
    reserved=""
    for prefix in $(jq -r '.addressSpace.addressPrefixes[]' <<<"$vnet_json"); do
      # shellcheck disable=SC2086
      reserved=$(cidr_clash "$prefix" $AKS_RESERVED_RANGES) && break
    done
    if [ -n "$reserved" ]; then
      warn "${vnet_name}'s address space overlaps ${reserved}, which AKS reserves, so AKS can't use it." >/dev/tty
      continue
    fi
    break
  done
  vnet_id=$(jq -r '.id' <<<"$vnet_json")
  vnet_rg=$(jq -r '.resourceGroup' <<<"$vnet_json")

  # Both documents go to jq on stdin: a VNet with hundreds of subnets makes
  # a usage list longer than one command-line argument may be.
  # The VNet's usages API: az has no command for it.
  usage=$(az rest --method get --url "https://management.azure.com${vnet_id}/usages?api-version=2024-05-01" \
    --query value -o json 2>/dev/null || echo '[]')
  subnets=$(printf '%s\n%s\n' "$vnet_json" "$usage" | jq -s '.[0] as $v | .[1] as $usage | [$v.subnets[]? | . as $s | {
      id, name,
      prefix: (.addressPrefix // .addressPrefixes[0]),
      delegation: ([.delegations[]?.serviceName] | join(", ")),
      free: ([$usage[] | select((.id | ascii_downcase) == ($s.id | ascii_downcase)) | .limit - .currentValue] | first)
    }]')
  n=$(jq 'length' <<<"$subnets")
  if [ "$n" -gt 0 ]; then
    echo "Subnets of ${vnet_name}:" >/dev/tty
    jq -r 'to_entries[] | "  \(.key + 1)) \(.value.name)  \(.value.prefix)  \(.value.free // "?") free\(if .value.delegation != "" then ", delegated to \(.value.delegation)" else "" end)"' <<<"$subnets" >/dev/tty
  fi
  # Creating the subnets needs a terraform-azurerm-ekai that has
  # aks_subnet_cidr (a release from before it doesn't).
  if ! grep -q 'aks_subnet_cidr' "${AZURE_DEPLOY_DIR}/examples/self-deploy/root/variables.tf" 2>/dev/null; then
    if [ "$n" -lt 2 ]; then
      warn "${vnet_name} has fewer than two subnets, and the downloaded terraform-azurerm-ekai can't create them." >/dev/tty
      offer_own_vnet "Create an AKS subnet and a PostgreSQL subnet in ${vnet_name} first, then re-run install.sh."
      return 0
    fi
  elif [ "$n" -lt 2 ]; then
    info "${vnet_name} has fewer than two subnets, so Ekai creates its two there." >/dev/tty
    new_subnets=1
  else
    echo "AKS and PostgreSQL subnets:" >/dev/tty
    echo "  1) Two of the subnets above" >/dev/tty
    echo "  2) Two new subnets in ${vnet_name}, created by Ekai (and deleted with it)" >/dev/tty
    echo "  0) ${own}" >/dev/tty
    choice=$(ask_number "Subnets" 2 "$own")
    [ "$choice" -eq 0 ] && return 0
    [ "$choice" -eq 2 ] && new_subnets=1
  fi

  if [ "$new_subnets" -eq 1 ]; then
    spaces=$(jq -r '.addressSpace.addressPrefixes | join(" ")' <<<"$vnet_json")
    in_use=$(jq -r '[.[].prefix] | join(" ")' <<<"$subnets")
    info "Ranges for the two new subnets: inside ${vnet_name} (${spaces// /, }) and apart from its subnets. AKS's takes an address per node and, with classic Azure CNI, per pod (${needed_classic} for the default node pools, a /23); PostgreSQL's at least a /28." >/dev/tty
    while :; do
      aks_cidr=$(ask_subnet_range "Range for the AKS subnet" "$spaces" "$in_use" 16 28 22 23 24 25 26 27 28)
      usable=$(((1 << (32 - ${aks_cidr#*/})) - 5))
      plugin_mode=""
      if [ "$usable" -lt "$needed_classic" ]; then
        if [ "$usable" -lt "$needed_overlay" ]; then
          warn "${aks_cidr} has ${usable} usable addresses; even with Azure CNI Overlay the cluster needs ${needed_overlay}." >/dev/tty
          continue
        fi
        warn "${aks_cidr} has ${usable} usable addresses. With classic Azure CNI every pod takes one, so the default node pools need ${needed_classic}." >/dev/tty
        if ! ask_yes_no "Use Azure CNI Overlay instead (pods get addresses outside your VNet, the subnet needs one per node)?" y; then
          continue
        fi
        # Overlay uses these names as Kubernetes labels, which stop at 63.
        if [ ${#vnet_name} -gt 63 ] || [ ${#vnet_rg} -gt 63 ]; then
          warn "With Azure CNI Overlay the names of the VNet and its resource group have to be 63 characters or fewer." >/dev/tty
          continue
        fi
        plugin_mode="overlay"
      fi
      break
    done
    pg_cidr=$(ask_subnet_range "Range for the PostgreSQL subnet" "$spaces" "$in_use $aks_cidr" 16 28 24 26 28)
  fi

  while [ "$new_subnets" -eq 0 ]; do
    choice=$(ask_number "Subnet for AKS" "$n" "$own")
    [ "$choice" -eq 0 ] && return 0
    sub=$(jq --argjson i "$((choice - 1))" '.[$i]' <<<"$subnets")
    name=$(jq -r '.name' <<<"$sub")
    delegation=$(jq -r '.delegation' <<<"$sub")
    free=$(jq -r '.free // empty' <<<"$sub")
    if [[ " ${AZURE_RESERVED_SUBNETS} " == *" ${name} "* ]]; then
      warn "${name} is a name Azure keeps for its own appliances; AKS can't go in it." >/dev/tty
      continue
    fi
    if [ -n "$delegation" ]; then
      warn "${name} is delegated to ${delegation}; AKS needs a subnet without a delegation." >/dev/tty
      continue
    fi
    plugin_mode=""
    if [ -n "$free" ] && [ "$free" -lt "$needed_classic" ]; then
      if [ "$free" -lt "$needed_overlay" ]; then
        warn "${name} has ${free} free addresses; even with Azure CNI Overlay the cluster needs ${needed_overlay}." >/dev/tty
        continue
      fi
      warn "${name} has ${free} free addresses. With classic Azure CNI every pod takes one, so the default node pools need ${needed_classic}." >/dev/tty
      if ! ask_yes_no "Use Azure CNI Overlay instead (pods get addresses outside your VNet, the subnet needs one per node)?" y; then
        continue
      fi
      # Overlay uses these names as Kubernetes labels, which stop at 63.
      if [ ${#name} -gt 63 ] || [ ${#vnet_name} -gt 63 ] || [ ${#vnet_rg} -gt 63 ]; then
        warn "With Azure CNI Overlay the names of the subnet, the VNet and its resource group have to be 63 characters or fewer." >/dev/tty
        continue
      fi
      plugin_mode="overlay"
    fi
    aks_id=$(jq -r '.id' <<<"$sub")
    break
  done

  while [ "$new_subnets" -eq 0 ]; do
    choice=$(ask_number "Subnet for PostgreSQL" "$n" "$own")
    [ "$choice" -eq 0 ] && return 0
    sub=$(jq --argjson i "$((choice - 1))" '.[$i]' <<<"$subnets")
    name=$(jq -r '.name' <<<"$sub")
    prefix=$(jq -r '.prefix' <<<"$sub")
    sub_id=$(jq -r '.id' <<<"$sub")
    if [ "$sub_id" = "$aks_id" ]; then
      warn "PostgreSQL needs its own subnet, not the AKS one." >/dev/tty
      continue
    fi
    if [[ " ${AZURE_RESERVED_SUBNETS} " == *" ${name} "* ]]; then
      warn "${name} is a name Azure keeps for its own appliances; PostgreSQL can't go in it." >/dev/tty
      continue
    fi
    # Asked again each time: the client may have just delegated it.
    delegation=$(az network vnet subnet show --ids "$sub_id" --query 'delegations[].serviceName' -o tsv 2>/dev/null | paste -sd, - || true)
    if [ -n "$delegation" ] && [ "$delegation" != "Microsoft.DBforPostgreSQL/flexibleServers" ]; then
      warn "${name} is delegated to ${delegation}. PostgreSQL needs a subnet of its own, delegated to Microsoft.DBforPostgreSQL/flexibleServers." >/dev/tty
      continue
    fi
    if [ -z "$delegation" ]; then
      warn "${name} isn't delegated. PostgreSQL needs a subnet delegated to it, which then can't hold anything else. To delegate this one, run this in another terminal and pick it again:" >/dev/tty
      echo "    az network vnet subnet update --ids ${sub_id} --delegations Microsoft.DBforPostgreSQL/flexibleServers" >/dev/tty
      continue
    fi
    if [ "${prefix#*/}" -gt 28 ]; then
      warn "${name} is a /${prefix#*/}; PostgreSQL needs at least a /28." >/dev/tty
      continue
    fi
    pg_id="$sub_id"
    break
  done

  # The cluster's internal ranges can't overlap the VNet or the networks
  # it's peered with (nor anything reached over VPN, which Azure can't show).
  # Kubernetes' service range has to be smaller than a /12, and hold the DNS
  # address (.10); overlay gives every node a /24 of the pod range, so that
  # needs a /20 for the default 14 nodes.
  taken=$(jq -r '[.addressSpace.addressPrefixes[], (.virtualNetworkPeerings[]?.remoteAddressSpace.addressPrefixes[]?)] | unique | join(" ")' <<<"$vnet_json")
  info "The cluster gives its services addresses from a range of its own. It can't overlap ${vnet_name} (${taken// /, }), or any other network the cluster has to reach." >/dev/tty
  service_cidr=$(ask_azure_cidr "Service range" "$taken" 13 28 10.1.0.0/16 172.20.0.0/16 192.168.0.0/16)
  dns_ip=$(int_to_ipv4 $(($(ipv4_to_int "${service_cidr%/*}") + 10)))
  if [ "$plugin_mode" = "overlay" ]; then
    pod_cidr=$(ask_azure_cidr "Pod range" "$taken $service_cidr" 8 20 10.244.0.0/16 172.24.0.0/16 100.64.0.0/16)
  fi

  azure_network_json=$(jq -n --arg vnet "$vnet_id" --arg aks "$aks_id" --arg pg "$pg_id" --arg mode "$plugin_mode" \
    --arg aks_cidr "$aks_cidr" --arg pg_cidr "$pg_cidr" \
    --arg svc "$service_cidr" --arg dns "$dns_ip" --arg pod "$pod_cidr" '
    {vnet_id: $vnet}
    + (if $aks_cidr != "" then {aks_subnet_cidr: $aks_cidr, postgres_subnet_cidr: $pg_cidr}
       else {aks_subnet_id: $aks, postgres_subnet_id: $pg} end)
    + (if $mode == "" then {} else {plugin_mode: $mode, pod_cidr: $pod} end)
    + {service_cidr: $svc, dns_service_ip: $dns}')
  success "VNet ${vnet_name}${aks_cidr:+, new subnets ${aks_cidr} (AKS) and ${pg_cidr} (PostgreSQL)}${plugin_mode:+, Azure CNI Overlay}" >/dev/tty
}

# A path from the settings file, resolved the way terraform-azurerm-ekai
# resolves it: absolute, under ~, or relative to the repo root.
azure_settings_path() {
  case "$1" in
    "") ;;
    /*) echo "$1" ;;
    \~/*) echo "${HOME}/${1#\~/}" ;;
    *) echo "${AZURE_DEPLOY_DIR}/$1" ;;
  esac
}

# ── Azure: settings file (--config) ──────────────────────────────────────────
# Quick setup asks the questions; a settings file already has the answers.
# Prints quick or config.
ask_azure_setup_mode() {
  local choice
  echo "" >/dev/tty
  echo "${bold}How do you want to set up the deployment?${reset}" >/dev/tty
  echo "  1) Quick setup — answer a few questions" >/dev/tty
  echo "  2) Use a settings file you already have (the JSON in terraform-azurerm-ekai's env/<env>.tfvars.json)" >/dev/tty
  printf "Choice [1]: " >/dev/tty
  read_answer choice "Setup" ""
  case "${choice:-1}" in
    1) echo "quick" ;;
    2) echo "config" ;;
    *) die "Invalid choice: $choice" ;;
  esac
}

# azure_config_check_json <file>: the file is readable JSON holding an object.
# Before the download, so a typo in the path or the JSON fails fast.
azure_config_check_json() {
  local file="$1" err
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    die "Settings file ${file} doesn't exist or can't be read."
  fi
  if ! err=$(jq -e 'type == "object"' "$file" 2>&1 >/dev/null); then
    [ -n "$err" ] && die "Settings file ${file} isn't valid JSON: ${err}"
    die "Settings file ${file} has to hold one JSON object: { \"subscription_id\": ..., ... }"
  fi
}

# azure_variable_types <variables.tf>: "<name> <kind> <element>" per variable,
# from its type: kind is string, bool, number, array, object or any; element
# is "string" for list(string)/set(string)/map(string), "-" otherwise.
# Relies on terraform fmt's two-space indent for a variable's own attributes.
azure_variable_types() {
  awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); next }
    n != "" && /^  type[ \t]*=/ {
      t = $0; sub(/^  type[ \t]*=[ \t]*/, "", t); gsub(/[ \t]/, "", t)
      kind = "any"; el = "-"
      if (t == "string" || t == "bool" || t == "number") kind = t
      else if (t ~ /^(list|set|tuple)\(/) kind = "array"
      else if (t ~ /^(map|object)\(/) kind = "object"
      if (t ~ /^(list|set|map)\(string\)$/) el = "string"
      print n, kind, el
      n = ""
    }
  ' "$1"
}

# azure_config_validate <file> <variables.tf>: the checks Terraform would
# make on types, plus the required settings and placeholders, with errors
# that name the setting. Terraform's own validations run in preflight.sh.
azure_config_validate() {
  local file="$1" vars_tf="$2" types required problems unknown line
  # The variables without a default: the same rule as the Terraform repo's
  # scripts/lib/config.sh (cfg_required).
  required=$(awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*default[ \t]*=/ { def[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!def[i]) print names[i] }
  ' "$vars_tf" | jq -R . | jq -s .)
  types=$(azure_variable_types "$vars_tf" | jq -R 'split(" ") | {key: .[0], value: {kind: .[1], el: .[2]}}' | jq -s from_entries)
  problems=$(jq -r --argjson required "$required" --argjson types "$types" '
    def kind: if type == "boolean" then "bool" elif type == "string" or type == "number" or type == "array" or type == "object" or type == "null" then type else "?" end;
    def want($k): {string: "a string", bool: "true or false (no quotes)", number: "a number (no quotes)", array: "a list [ ... ]", object: "an object { ... }"}[$k];
    . as $cfg
    | ($required[] | select(($cfg[.] // null) == null) | "missing \"\(.)\", which has no default")
    , ($types | to_entries[] | .key as $k | .value as $t | select($cfg | has($k)) | $cfg[$k] as $v
        | if ($v | kind) == "null" or $t.kind == "any" then empty
          elif ($v | kind) != $t.kind then "\"\($k)\" has to be \(want($t.kind)), not \($v | tojson)"
          elif $t.el == "string" and ([$v[] | select(type != "string")] | length) > 0 then
            "every value in \"\($k)\" has to be a string in quotes, e.g. \(if $t.kind == "array" then "[\"1\", \"2\", \"3\"]" else "{\"KEY\": \"value\"}" end)"
          else empty end)
    , (.env_name | strings | select(test("^[a-z0-9]{1,11}$") | not)
        | "\"env_name\" has to be lowercase letters and digits, 11 at most (it names the state storage account ekaiterraform<env_name>), not \(tojson)")
    , (.env_name | select(. == "customer") | "\"env_name\" can'"'"'t be \"customer\": that'"'"'s the name of the template")
    , (if (.tls.source // "letsencrypt") == "letsencrypt" and ((.acme_email // "") == "") then
        "missing \"acme_email\": Let'"'"'s Encrypt (tls.source \"letsencrypt\", the default) needs an email address" else empty end)
    , ([paths(type == "string" and contains("REPLACE_ME"))] | map(map(tostring) | join(".")) | select(length > 0)
        | "still a REPLACE_ME placeholder: \(join(", "))")
  ' "$file")
  if [ -n "$problems" ]; then
    error "Settings file ${file} can't be used:"
    while IFS= read -r line; do echo "  - ${line}" >&2; done <<<"$problems"
    exit 1
  fi
  unknown=$(jq -r --argjson types "$types" 'keys[] | . as $k | select($types | has($k) | not)' "$file" | paste -sd, - | sed 's/,/, /g')
  [ -z "$unknown" ] || warn "Settings Terraform doesn't know, ignored (typos?): ${unknown}"
  return 0
}

# azure_install_settings <file> <env>: copies a checked settings file to
# env/<env>.tfvars.json, mode 600, through a temp file so a half-written copy
# never sits there. A different file already there is kept as .replaced.
azure_install_settings() {
  local src="$1" env="$2" dir="${AZURE_DEPLOY_DIR}/env" dest tmp
  dest="${dir}/${env}.tfvars.json"
  mkdir -p "$dir"
  tmp=$(umask 077 && mktemp "${dir}/.${env}.tfvars.json.XXXXXX")
  if ! jq . "$src" >"$tmp"; then
    rm -f "$tmp"
    die "Couldn't copy ${src} to ${dest}."
  fi
  chmod 600 "$tmp"
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    info "${dest} already has these settings."
    return 0
  fi
  if [ -f "$dest" ]; then
    warn "${dest} already exists with other settings."
    if ! ask_yes_no "Replace it with ${src}? (The old one is kept as ${dest}.replaced.)" y; then
      rm -f "$tmp"
      die "Kept ${dest}; nothing was changed."
    fi
    mv -f "$dest" "${dest}.replaced"
  fi
  # Terraform's scripts refuse to run with both formats for one env.
  if [ -f "${dir}/${env}.tfvars" ]; then
    mv -f "${dir}/${env}.tfvars" "${dir}/${env}.tfvars.replaced"
    info "Moved the older ${dir}/${env}.tfvars to ${dir}/${env}.tfvars.replaced."
  fi
  mv -f "$tmp" "$dest"
  success "${dest} written"
}

# azure_settings_add_token <env>: settings written by --preflight, or a
# settings file, may lack the deploy token and the licensing portal settings
# quick setup writes. Adds what's missing (values already there win), logging
# in through the browser for the token if this run hasn't yet.
azure_settings_add_token() {
  local file="${AZURE_DEPLOY_DIR}/env/$1.tfvars.json" tmp token_output
  [ -f "$file" ] || return 0
  if [ -z "$(jq -r '.secret_value_overrides.EKAI_DEPLOY_TOKEN // empty' "$file")" ] && [ -z "$DEPLOY_TOKEN" ]; then
    info "The settings have no Ekai deploy token yet: log in to get one."
    token_output=$(get_token_via_browser)
    DEPLOY_TOKEN=$(printf '%s' "$token_output" | head -1)
    success "Deploy token received"
  fi
  tmp=$(umask 077 && mktemp "${file%/*}/.$1.tfvars.json.XXXXXX")
  # The token goes to jq through the environment, not its command line.
  if ! EKAI_TOKEN="$DEPLOY_TOKEN" jq --arg portal "$PORTAL_URL" '
      (.secret_value_overrides // {}) as $o
      | .secret_value_overrides = (
        {EKAI_LICENSING_PORTAL_URL: $portal, SKIP_CLOUDWATCH: "true"}
        + (if $o | has("EMAIL_PROVIDER") or has("SENDGRID_API_KEY") or has("AWS_SES_FROM_EMAIL")
           then {} else {EMAIL_PROVIDER: "licensing"} end)
        + $o
        + (if ($o.EKAI_DEPLOY_TOKEN // "") == "" then {EKAI_DEPLOY_TOKEN: env.EKAI_TOKEN} else {} end))' "$file" >"$tmp"; then
    rm -f "$tmp"
    die "Couldn't add the deploy token to ${file}."
  fi
  chmod 600 "$tmp"
  if cmp -s "$tmp" "$file"; then
    rm -f "$tmp"
  else
    mv -f "$tmp" "$file"
  fi
}

# Entra directory roles that may create app registrations, and (all but
# Application Developer) reset the credential of one they don't own.
ENTRA_APP_ROLES="9b895d92-2cd3-44c7-9d02-a6ac2d5ea5c3 158c047a-c907-4556-b7ef-446551a6b5f7 62e90394-69f5-4237-9190-012177145e10"
ENTRA_APP_DEVELOPER="cf1c38e5-3621-4004-a7cb-879624dced7c"

# azure_allows <permissions JSON> <action>: whether the permissions, as the
# Microsoft.Authorization/permissions API lists them (one entry per role
# assignment, wildcards in both lists), allow <action>.
azure_allows() {
  jq -e --arg a "$2" '
    def pat: ascii_downcase | gsub("\\."; "\\.") | gsub("\\*"; ".*") | "^" + . + "$";
    def hit($x): . as $p | $x | test($p | pat);
    ($a | ascii_downcase) as $x
    | any(.[]; any(.actions[]; hit($x)) and all(.notActions[]; hit($x) | not))' <<<"$1" >/dev/null
}

# check_azure_permissions <env>: what the az login that runs self-deploy.sh
# needs and doesn't have -- the Azure counterpart of check_gcp_permissions,
# for what preflight.sh doesn't check: rights on the subscription and the
# resource group (effective ones, from groups too, not just direct role
# assignments), resource provider registration, and creating the deployer's
# app registration. Prints each gap with the command that closes it; returns
# 1 if there is one.
check_azure_permissions() {
  local settings="${AZURE_DEPLOY_DIR}/env/$1.tfvars.json"
  local sub rg env shared purge account me_type me_name me_id sub_scope rg_scope
  local sub_perms rg_perms rg_exists ns providers registered sp_name app_id create_apps roles role
  local missing=() fixes=() sub_wide=0 needs_owner=0 action what scope line
  if [ ! -f "$settings" ]; then
    warn "No ${settings} (an older settings format); skipping the permission check."
    return 0
  fi
  sub=$(jq -r '.subscription_id' "$settings")
  rg=$(jq -r '.resource_group_name' "$settings")
  env=$(jq -r '.env_name' "$settings")
  shared=$(jq -r '.shared_resource_group // false' "$settings")
  purge=$(jq -r '.purge_vault_on_destroy // false' "$settings")
  sub_scope="/subscriptions/${sub}"
  rg_scope="${sub_scope}/resourceGroups/${rg}"

  if ! account=$(az account show --subscription "$sub" --query '{type: user.type, name: user.name}' -o json 2>/dev/null); then
    error "az isn't logged in to subscription ${sub}. Run: az login (then re-run)."
    return 1
  fi
  me_type=$(jq -r '.type' <<<"$account")
  me_name=$(jq -r '.name' <<<"$account")
  if [ "$me_type" = "servicePrincipal" ]; then
    me_id=$(az ad sp show --id "$me_name" --query id -o tsv 2>/dev/null || true)
  else
    me_id=$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)
  fi
  me_id="${me_id:-<your object ID>}"

  # Rights in Azure RBAC. The resource group's list includes what's inherited
  # from the subscription, and works before the group exists.
  if sub_perms=$(az rest --method get --url "https://management.azure.com${sub_scope}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" --query value -o json 2>/dev/null) &&
    rg_perms=$(az rest --method get --url "https://management.azure.com${rg_scope}/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" --query value -o json 2>/dev/null); then
    rg_exists=$(az group exists --name "$rg" --subscription "$sub" -o tsv 2>/dev/null || echo unknown)
    # <scope> <action> <what it's for>
    while IFS='|' read -r scope action what; do
      [ -n "$action" ] || continue
      if [ "$scope" = "sub" ]; then
        azure_allows "$sub_perms" "$action" && continue
        sub_wide=1
      else
        azure_allows "$rg_perms" "$action" && continue
      fi
      [[ "$action" == Microsoft.Authorization/* ]] || needs_owner=1
      missing+=("${action} -- to ${what}")
    done <<EOT
$([ "$rg_exists" != "true" ] && echo "sub|Microsoft.Resources/subscriptions/resourceGroups/write|create resource group ${rg}")
rg|Microsoft.Storage/storageAccounts/write|create the Terraform state storage account in ${rg}
rg|Microsoft.Authorization/roleAssignments/write|give the deployer service principal its role on ${rg}
$([ "$shared" = "true" ] && echo "rg|Microsoft.Authorization/roleDefinitions/write|create the deployer's custom role (shared_resource_group)")
$([ "$purge" = "true" ] && echo "sub|Microsoft.Authorization/roleDefinitions/write|create the Key Vault purge role (purge_vault_on_destroy)")
$([ "$purge" = "true" ] && echo "sub|Microsoft.Authorization/roleAssignments/write|give the deployer the Key Vault purge role (purge_vault_on_destroy)")
EOT
    if [ ${#missing[@]} -gt 0 ]; then
      role="Owner"
      [ "$needs_owner" -eq 0 ] && role="User Access Administrator"
      scope="$rg_scope"
      if [ "$sub_wide" -eq 1 ] || [ "$rg_exists" != "true" ]; then
        scope="$sub_scope"
      fi
      fixes+=("Have an Owner of ${scope} give you ${role} there (PERMISSIONS.md, \"Bootstrapping identity\"):
    az role assignment create --assignee-object-id ${me_id} --assignee-principal-type $([ "$me_type" = "servicePrincipal" ] && echo ServicePrincipal || echo User) --role \"${role}\" --scope ${scope}")
    fi

    # Resource providers self-deploy.sh registers, read from it so the list
    # can't drift. Only an unregistered one needs the right to register it.
    providers=$(sed -n '/^REQUIRED_PROVIDERS=(/,/^)/p' "${AZURE_DEPLOY_DIR}/scripts/self-deploy.sh" 2>/dev/null | grep -o '^ *Microsoft\.[A-Za-z]*' | tr -d ' ' || true)
    if registered=$(az provider list --subscription "$sub" --query "[?registrationState=='Registered'].namespace" -o tsv 2>/dev/null); then
      for ns in $providers; do
        grep -qixF "$ns" <<<"$registered" && continue
        azure_allows "$sub_perms" "${ns}/register/action" && continue
        missing+=("${ns}/register/action -- ${ns} isn't registered in the subscription yet")
        fixes+=("Have an Owner or Contributor of the subscription register ${ns}:
    az provider register --namespace ${ns} --subscription ${sub}")
      done
    else
      warn "Couldn't list the subscription's resource providers; skipping that check."
    fi
  else
    warn "Couldn't read your Azure role assignments on ${sub}; skipping the role checks."
  fi

  # The deployer's app registration (az ad sp create-for-rbac), or resetting
  # the credential of the one an earlier run created.
  sp_name="ekai-terraform-${env}"
  if [ "$me_type" = "servicePrincipal" ]; then
    warn "Can't check from here whether ${me_name} may create app registrations: a service principal needs the Microsoft Graph application permission Application.ReadWrite.OwnedBy (or .All)."
  elif ! app_id=$(az ad sp list --display-name "$sp_name" --query "[?displayName=='${sp_name}'] | [0].appId" -o tsv 2>/dev/null); then
    warn "Couldn't look up ${sp_name} in Entra ID; skipping the app registration check."
  else
    roles=$(az rest --method get --url "https://graph.microsoft.com/v1.0/me/transitiveMemberOf/microsoft.graph.directoryRole?\$select=roleTemplateId" --query 'value[].roleTemplateId' -o tsv 2>/dev/null || true)
    role=""
    for line in $ENTRA_APP_ROLES; do grep -qixF "$line" <<<"$roles" && role="admin"; done
    if [ -z "$app_id" ]; then
      create_apps=$(az rest --method get --url "https://graph.microsoft.com/v1.0/policies/authorizationPolicy" --query 'defaultUserRolePermissions.allowedToCreateApps' -o tsv 2>/dev/null || true)
      if [ "$create_apps" = "false" ] && [ -z "$role" ] && ! grep -qixF "$ENTRA_APP_DEVELOPER" <<<"$roles"; then
        missing+=("creating app registrations -- self-deploy.sh creates ${sp_name}, and this tenant doesn't let users register applications")
        fixes+=("Have an Entra ID admin give you the Application Developer role (Entra admin center > Roles and administrators), or allow users to register applications (User settings).")
      elif [ -z "$create_apps" ] && [ -z "$role" ]; then
        warn "Couldn't read whether this tenant lets users register applications. If it doesn't, creating ${sp_name} needs the Application Developer role."
      fi
    elif [ -z "$role" ] && ! az ad app owner list --id "$app_id" --query '[].id' -o tsv 2>/dev/null | grep -qixF "$me_id"; then
      missing+=("resetting the credential of ${sp_name} -- an earlier run created it, and you aren't one of its owners")
      fixes+=("Have one of its owners or an Application Administrator add you:
    az ad app owner add --id ${app_id} --owner-object-id ${me_id}")
    fi
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    error "Your Azure login (${me_name}) is missing what self-deploy.sh needs:"
    for line in "${missing[@]}"; do echo "  ✗ ${line}" >&2; done
    echo "To fix:" >&2
    for line in "${fixes[@]}"; do echo "  - ${line}" >&2; done
    return 1
  fi
  # Silent when nothing is missing: preflight already reported the login.
  return 0
}

# deploy_azure_from_config <file>: --config, or quick setup's "settings file"
# choice. The file stands in for every question deploy_azure asks.
deploy_azure_from_config() {
  local file="$1" env dns_zone
  azure_config_check_json "$file"
  download_cloud_repo azure "$AZURE_DEPLOY_DIR"
  if [ ! -f "${AZURE_DEPLOY_DIR}/scripts/lib/config.sh" ]; then
    die "${AZURE_DEPLOY_DIR} is an older copy of terraform-azurerm-ekai than this installer needs. Move it somewhere else (keep it if it holds an earlier deployment: settings in env/, credentials in .self-deploy/) and re-run to download a current one."
  fi
  azure_config_validate "$file" "${AZURE_DEPLOY_DIR}/examples/self-deploy/root/variables.tf"
  success "Settings file ${file} looks right"
  env=$(jq -r '.env_name' "$file")
  dns_zone=$(jq -r '.dns_zone' "$file")
  ask_next_step
  azure_install_settings "$file" "$env"
  deploy_azure_run "$env" "$dns_zone"
}

deploy_azure() {
  local token="$1"

  echo "" >/dev/tty
  info "Your Azure subscription ID -- everything this creates (resource group, AKS, Postgres, ...) lives inside this one subscription." >/dev/tty
  local azure_subscription_id=""
  while :; do
    ask_required azure_subscription_id "Azure subscription ID"
    [[ "$azure_subscription_id" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] && break
    warn "\"${azure_subscription_id}\" doesn't look like a subscription ID (expected a GUID, e.g. 00000000-0000-0000-0000-000000000000) — check for typos." >/dev/tty
    azure_subscription_id=""
  done
  ask_next_step

  printf "Azure region [northeurope]: " >/dev/tty
  local azure_region
  read_answer azure_region "Azure region" ""
  azure_region="${azure_region:-northeurope}"

  echo "" >/dev/tty
  warn "The environment name becomes part of every Azure resource this creates — it must be unique per deployment, lowercase letters/numbers only, and 11 characters or fewer. The tightest constraint is the Terraform state storage account, named \"ekaiterraform<env>\": Azure storage account names allow only lowercase letters and digits (no hyphens/underscores/uppercase) and cap at 24 chars total, and \"ekaiterraform\" alone is already 13 of those." >/dev/tty
  local azure_env="" env_rg
  while [ -z "$azure_env" ]; do
    printf "Environment name: " >/dev/tty
    read_answer azure_env "Environment name"
    if [ -z "$azure_env" ]; then
      printf "Environment name is required: " >/dev/tty
      azure_env=""
    elif [ "$azure_env" = "customer" ]; then
      warn "\"customer\" is reserved (it's the template file itself) — pick a different environment name." >/dev/tty
      azure_env=""
    elif [ ${#azure_env} -gt 11 ]; then
      printf "Environment name must be 11 characters or fewer (got %d): " "${#azure_env}" >/dev/tty
      azure_env=""
    elif [[ ! "$azure_env" =~ ^[a-z0-9]+$ ]]; then
      printf "Environment name must be lowercase letters and numbers only (the state storage account name can't contain anything else): " >/dev/tty
      azure_env=""
    elif ! env_rg=$(azure_env_group "$azure_env"); then
      die "Couldn't look for an earlier deploy of \"${azure_env}\" in subscription ${azure_subscription_id} — is az logged in to it?"
    elif [ -n "$env_rg" ]; then
      warn "Resource group \"${env_rg}\" already holds Ekai env \"${azure_env}\" from an earlier run. If it's yours, Ctrl-C and re-run install.sh to pick up the \"retry that deploy\" prompt instead; otherwise pick a different name." >/dev/tty
      azure_env=""
    elif [ "$(az storage account check-name --name "ekaiterraform${azure_env}" --subscription "$azure_subscription_id" --query nameAvailable -o tsv 2>/dev/null)" = "false" ]; then
      warn "The Terraform state storage account name \"ekaiterraform${azure_env}\" is already taken outside this subscription (storage account names are unique across all of Azure), so the deploy would fail — pick a different name." >/dev/tty
      azure_env=""
    fi
  done

  # Before the network questions: they offer only what this copy of
  # terraform-azurerm-ekai supports.
  download_cloud_repo azure "$AZURE_DEPLOY_DIR"

  # The resource group and VNet questions only for those who want them: the
  # default is a new resource group ekai-saas-<env> and a VNet of Ekai's own.
  local azure_resource_group="" azure_shared_resource_group=false azure_network_json="" advanced=n
  echo "" >/dev/tty
  ask_yes_no "Advanced network options (your own resource group or VNet)?" n && advanced=y
  ask_azure_resource_group "$azure_env" "$advanced"
  if [ "$advanced" = y ]; then
    ask_azure_network "$azure_region"
  fi

  echo "" >/dev/tty
  info "dns_zone is the domain (or subdomain) you control DNS for — Ekai creates an Azure DNS zone under it, which you'll delegate to Azure's nameservers at your registrar afterward." >/dev/tty
  local azure_dns_zone=""
  while :; do
    ask_required azure_dns_zone "DNS zone (e.g. ekai.example.com)"
    [[ "$azure_dns_zone" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] && break
    warn "\"${azure_dns_zone}\" isn't a domain name — every app hostname (portal.<zone>, ...) and the TLS certificate are built on it." >/dev/tty
    azure_dns_zone=""
  done

  local azure_tls_source="" azure_acme_email="" azure_tls_kv_id="" azure_tls_kv_cert=""
  local azure_tls_cert_file="" azure_tls_key_file="" azure_tls_key_password=""
  local azure_tls_pfx_file="" azure_tls_pfx_password=""
  ask_azure_tls "$azure_dns_zone"

  local email_provider sendgrid_api_key sendgrid_from_email
  local ses_aws_region ses_access_key_id ses_secret_access_key ses_from_email
  ask_email_provider

  # The settings below are JSON with a `tls` setting, which a checkout from
  # before both were supported can't read.
  # A VNet or shared resource group answered above needs a checkout that
  # knows those settings; an older one would quietly deploy without them.
  local azure_settings_vars="${AZURE_DEPLOY_DIR}/examples/self-deploy/root/variables.tf"
  if [ ! -f "${AZURE_DEPLOY_DIR}/scripts/lib/config.sh" ] ||
    { { [ -n "$azure_network_json" ] || [ "$azure_shared_resource_group" = true ]; } &&
      ! grep -q '^variable "shared_resource_group"' "$azure_settings_vars"; } ||
    { [[ "$azure_network_json" == *aks_subnet_cidr* ]] && ! grep -q 'aks_subnet_cidr' "$azure_settings_vars"; }; then
    die "${AZURE_DEPLOY_DIR} is an older copy of terraform-azurerm-ekai than this installer needs. Move it somewhere else (keep it if it holds an earlier deployment: settings in env/, credentials in .self-deploy/) and re-run to download a current one."
  fi

  # Settings go in env/<env>.tfvars.json -- JSON, so jq escapes every value
  # properly, and only what this deployment sets: everything else has a
  # default in terraform-azurerm-ekai's variables. An env from an older
  # installer run may still have env/<env>.tfvars (HCL) instead; whichever
  # exists is the one to keep or overwrite, and the scripts refuse to run
  # with both.
  local tfvars_dir="${AZURE_DEPLOY_DIR}/env"
  local settings_file="${tfvars_dir}/${azure_env}.tfvars.json"
  local legacy_settings_file="${tfvars_dir}/${azure_env}.tfvars"
  local existing_settings="$settings_file"
  [ ! -f "$settings_file" ] && [ -f "$legacy_settings_file" ] && existing_settings="$legacy_settings_file"

  check_tfvars_overwrite "$existing_settings" deploy_azure_run "$azure_env" "$azure_dns_zone" || return
  if [ -f "$legacy_settings_file" ]; then
    mv "$legacy_settings_file" "${legacy_settings_file}.replaced"
    info "Moved the older ${legacy_settings_file} to ${legacy_settings_file}.replaced."
  fi

  [ "$azure_tls_source" = "file" ] || remove_azure_tls_files "${tfvars_dir}/${azure_env}-tls"

  local tls_json
  case "$azure_tls_source" in
    letsencrypt)
      tls_json='{"source": "letsencrypt"}'
      ;;
    key_vault)
      tls_json=$(jq -n --arg id "$azure_tls_kv_id" --arg name "$azure_tls_kv_cert" \
        '{source: "key_vault", key_vault_id: $id, key_vault_certificate_name: $name}')
      ;;
    file)
      # Replaces the files an earlier file-certificate run of this env saved.
      write_azure_tls_files "${tfvars_dir}/${azure_env}-tls" ||
        die "Couldn't write the certificate files to ${tfvars_dir}/${azure_env}-tls/ — check the files you gave and re-run."
      success "Certificate saved to ${tfvars_dir}/${azure_env}-tls/"
      tls_json=$(jq -n --arg env "$azure_env" \
        '{source: "file", cert_file: "env/\($env)-tls/fullchain.pem", key_file: "env/\($env)-tls/privkey.pem"}')
      ;;
  esac

  # Deploy token + licensing portal, same values written to .env for the
  # local Docker path. SKIP_CLOUDWATCH: Azure isn't AWS -- same reason the
  # GCP path sets it -- so the ai-core CloudWatch loader doesn't try (and
  # fail) to init against a real AWS account this deployment has no
  # relationship with. Secrets go to jq through the environment, not its
  # command line, which other users on the machine can read (ps).
  local overrides
  overrides=$(EKAI_TOKEN="$token" jq -n --arg portal "$PORTAL_URL" --arg provider "$email_provider" \
    '(if env.EKAI_TOKEN == "" then {} else {EKAI_DEPLOY_TOKEN: env.EKAI_TOKEN} end)
     + {EKAI_LICENSING_PORTAL_URL: $portal, SKIP_CLOUDWATCH: "true", EMAIL_PROVIDER: $provider}')
  case "$email_provider" in
    sendgrid)
      overrides=$(SENDGRID_KEY="$sendgrid_api_key" jq --arg from "$sendgrid_from_email" \
        '. + {SENDGRID_API_KEY: env.SENDGRID_KEY, SENDGRID_FROM_EMAIL: $from}' <<<"$overrides")
      ;;
    ses)
      overrides=$(SES_SECRET="$ses_secret_access_key" jq --arg region "$ses_aws_region" --arg key_id "$ses_access_key_id" --arg from "$ses_from_email" \
        '. + {SES_AWS_REGION: $region, AWS_ACCESS_KEY_ID: $key_id, AWS_SECRET_ACCESS_KEY: env.SES_SECRET, AWS_SES_FROM_EMAIL: $from}' <<<"$overrides")
      ;;
  esac

  (
    umask 077
    OVERRIDES="$overrides" jq -n \
      --arg subscription_id "$azure_subscription_id" \
      --arg region "$azure_region" \
      --arg env_name "$azure_env" \
      --arg resource_group "$azure_resource_group" \
      --argjson shared "$azure_shared_resource_group" \
      --argjson network "${azure_network_json:-null}" \
      --arg dns_zone "$azure_dns_zone" \
      --arg acme_email "$azure_acme_email" \
      --argjson tls "$tls_json" \
      '{
        subscription_id: $subscription_id,
        region: $region,
        env_name: $env_name,
        resource_group_name: $resource_group,
        dns_zone: $dns_zone,
        tls: $tls
      }
      + (if $shared then {shared_resource_group: true} else {} end)
      + (if $network == null then {} else {network: $network} end)
      + (if $acme_email == "" then {} else {acme_email: $acme_email} end)
      + {secret_value_overrides: (env.OVERRIDES | fromjson)}' >"$settings_file"
  )
  chmod 600 "$settings_file"
  success "${settings_file} written"

  deploy_azure_run "$azure_env" "$azure_dns_zone"
}

deploy_azure_run() {
  local azure_env="$1"
  local azure_dns_zone="$2"

  preflight_gate "$AZURE_DEPLOY_DIR" "$azure_env" check_azure_permissions
  azure_settings_add_token "$azure_env"

  echo ""
  info "Ready to deploy to Azure (env=${azure_env})."
  info "This runs terraform-azurerm-ekai/scripts/self-deploy.sh, which will:"
  local settings_file="${AZURE_DEPLOY_DIR}/env/${azure_env}.tfvars.json" deployer_role="Owner, scoped to one resource group"
  if [ -f "$settings_file" ] && [ "$(jq -r '.shared_resource_group // false' "$settings_file")" = "true" ]; then
    deployer_role="limited to the resource types Ekai creates, in your shared resource group"
  fi
  echo "  - check your settings (and your own TLS certificate and VNet, if you gave them)"
  echo "  - register required Azure resource providers"
  echo "  - create a scoped deployer Service Principal (${deployer_role})"
  echo "  - run 2 terraform applies (creates real, billable Azure resources)"
  # --skip-dns-wait: Azure's wildcard cert issuance is async (DNS-01 via
  # cert-manager against the zone self-deploy.sh just created, not a
  # synchronous ACM-style validation blocking the apply itself -- same as
  # GCP, unlike AWS). Don't block this call on self-deploy.sh's interactive
  # "press Enter once you've delegated DNS" prompt; the name servers are
  # printed below instead, same place the GCP path surfaces them.
  #
  # >/dev/tty: self-deploy.sh has no tty redirects of its own -- same reason
  # as the AWS path's call below.
  ( cd "$AZURE_DEPLOY_DIR" && EKAI_PREFLIGHT_DONE="$PREFLIGHT_DONE_ENV" ./scripts/self-deploy.sh --skip-dns-wait "$azure_env" ) >/dev/tty

  report_aws_azure_style_result "$AZURE_DEPLOY_DIR" "$azure_env" "$azure_dns_zone" "dns_zone_name_servers" "1" || return 1

  # Nothing renews a certificate given as files. Asked of the settings, not
  # of whatever certificate files happen to be on disk.
  local cert_file="" key_file=""
  if [ -f "$settings_file" ] && [ "$(jq -r '.tls.source // empty' "$settings_file")" = "file" ]; then
    cert_file=$(azure_settings_path "$(jq -r '.tls.cert_file // empty' "$settings_file")")
    key_file=$(azure_settings_path "$(jq -r '.tls.key_file // empty' "$settings_file")")
  fi
  if [ -n "$cert_file" ] && [ -f "$cert_file" ]; then
    echo "  ${bold}Your TLS certificate${reset} expires $(openssl x509 -in "$cert_file" -noout -enddate | cut -d= -f2). Before then,"
    echo "  replace ${cert_file} and ${key_file} with the renewed"
    echo "  certificate and key, and re-run install.sh, choosing retry for env '${azure_env}'."
    echo ""
  fi
}

deploy_cloud() {
  local token="$1"
  local provider="$2"

  need helm "Install it from https://helm.sh/docs/intro/install/."

  # Write token to env file regardless
  local tmp
  tmp=$(mktemp)
  if [ -f "$ENV_FILE" ]; then
    grep -v "^EKAI_DEPLOY_TOKEN=" "$ENV_FILE" > "$tmp" || true
  fi
  echo "EKAI_DEPLOY_TOKEN=${token}" >> "$tmp"
  mv "$tmp" "$ENV_FILE"
  success "${ENV_FILE} updated with EKAI_DEPLOY_TOKEN"

  echo ""
  warn "Cloud deployment via Helm is not yet fully automated."
  echo ""
  echo "  ${bold}Your deploy token has been saved to ${ENV_FILE}.${reset}"
  echo ""
  echo "  When your Helm chart is ready, run:"
  echo ""
  echo "  ${bold}helm upgrade --install ekai <CHART_REPO>/ekai \\"
  echo "    --set ekai.deployToken=${token} \\"
  echo "    --set ekai.licensingUrl=https://app.ekai.ai${reset}"
  echo ""
  echo "  Contact hello@ekai.ai for the Helm chart details."
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  echo ""
  echo "${bold}${cyan}Ekai deployer${reset}"
  echo "────────────────────"
  echo ""

  # A settings file answers every question: straight to the Azure deploy.
  if [ -n "$CONFIG_FILE" ]; then
    if check_cloud_cli azure && check_azure_prereqs; then
      deploy_azure_from_config "$CONFIG_FILE"
      return
    fi
    echo ""
    die "One or more Azure prerequisites are missing. Fix the issues above and re-run."
  fi

  # Check for leftover artifacts from a previous GCP deploy run before asking
  # anything else — resuming skips straight past the docker/cloud choice and
  # every prompt in deploy_gcp, since all of that is already answered in the
  # env's existing tfvars. Deliberately doesn't try to guess whether that
  # prior run succeeded, failed, or is still stuck — the user already saw its
  # logs and knows better than any local-file heuristic could.
  local partial_env
  partial_env=$(detect_partial_deploy "$GCP_DEPLOY_DIR" "-deployer-key.json")
  if [ -n "$partial_env" ] && [ "$PREFLIGHT_ONLY" -eq 0 ]; then
    echo "" >/dev/tty
    warn "Found previous run artifacts for GCP env '${partial_env}'." >/dev/tty
    printf "Retry that deploy instead of starting a new one? [y/N] " >/dev/tty
    local resume_choice
    read_answer resume_choice "Retry that deploy?" n
    case "$resume_choice" in
      y|Y|yes|Yes)
        check_gcp_requirements
        local tfvars_dir="${GCP_DEPLOY_DIR}/env"
        local tfvars_file="${tfvars_dir}/${partial_env}.tfvars"
        local resume_project_id
        local resume_dns_zone
        # || true: pipefail means a no-match grep fails the whole pipeline
        # even though head/sed after it succeed -- same silent-death risk
        # under set -e as every other var=$(...) in this file.
        resume_project_id=$(grep -E '^project_id[[:space:]]*=' "$tfvars_file" | head -1 | sed 's/.*=[[:space:]]*"\(.*\)".*/\1/' || true)
        resume_dns_zone=$(grep -E '^dns_zone[[:space:]]*=' "$tfvars_file" | head -1 | sed 's/.*=[[:space:]]*"\(.*\)".*/\1/' || true)
        [ -n "$resume_project_id" ] || die "Could not read project_id back from ${tfvars_file} — fix or delete it and start a new deployment."
        deploy_gcp_run "$resume_project_id" "$partial_env" "$resume_dns_zone"
        return
        ;;
      *) info "Starting a new deployment." ;;
    esac
  fi

  # Same check for a previous AWS run, same detect_partial_deploy helper —
  # this one's still handled as its own separate block rather than a loop
  # over providers, since everything past the detect call (resume prompt,
  # which tfvars fields to read back, which *_run function to call) is
  # still provider-specific.
  local partial_aws_env
  partial_aws_env=$(detect_partial_deploy "$AWS_DEPLOY_DIR" "-generated-secrets.txt")
  if [ -n "$partial_aws_env" ] && [ "$PREFLIGHT_ONLY" -eq 0 ]; then
    echo "" >/dev/tty
    warn "Found previous run artifacts for AWS env '${partial_aws_env}'." >/dev/tty
    printf "Retry that deploy instead of starting a new one? [y/N] " >/dev/tty
    local aws_resume_choice
    read_answer aws_resume_choice "Retry that deploy?" n
    case "$aws_resume_choice" in
      y|Y|yes|Yes)
        if check_aws_prereqs; then
          local tfvars_dir="${AWS_DEPLOY_DIR}/env"
          local tfvars_file="${tfvars_dir}/${partial_aws_env}.tfvars"
          local resume_dns_zone
          # || true: pipefail means a no-match grep fails the whole pipeline
          # even though head/sed after it succeed -- same silent-death risk
          # under set -e as every other var=$(...) in this file.
          resume_dns_zone=$(grep -E '^dns_zone[[:space:]]*=' "$tfvars_file" | head -1 | sed 's/.*=[[:space:]]*"\(.*\)".*/\1/' || true)
          deploy_aws_run "$partial_aws_env" "$resume_dns_zone"
          return
        else
          echo ""
          die "One or more AWS prerequisites are missing. Fix the issues above and re-run."
        fi
        ;;
      *) info "Starting a new deployment." ;;
    esac
  fi

  # Same check for a previous Azure run -- self-deploy.sh writes its
  # generated-secrets artifact with the identical "-generated-secrets.txt"
  # suffix AWS uses (both OUT_DIR/${ENV}-generated-secrets.txt), so
  # detect_partial_deploy's AWS-shaped call works unchanged here too.
  local partial_azure_env
  partial_azure_env=$(detect_partial_deploy "$AZURE_DEPLOY_DIR" "-generated-secrets.txt")
  if [ -n "$partial_azure_env" ] && [ "$PREFLIGHT_ONLY" -eq 0 ]; then
    echo "" >/dev/tty
    warn "Found previous run artifacts for Azure env '${partial_azure_env}'." >/dev/tty
    printf "Retry that deploy instead of starting a new one? [y/N] " >/dev/tty
    local azure_resume_choice
    read_answer azure_resume_choice "Retry that deploy?" n
    case "$azure_resume_choice" in
      y|Y|yes|Yes)
        if check_azure_prereqs; then
          local tfvars_dir="${AZURE_DEPLOY_DIR}/env"
          local resume_dns_zone
          if [ -f "${tfvars_dir}/${partial_azure_env}.tfvars.json" ]; then
            resume_dns_zone=$(jq -r '.dns_zone // empty' "${tfvars_dir}/${partial_azure_env}.tfvars.json" || true)
          else
            resume_dns_zone=$(grep -E '^dns_zone[[:space:]]*=' "${tfvars_dir}/${partial_azure_env}.tfvars" | head -1 | sed 's/.*=[[:space:]]*"\(.*\)".*/\1/' || true)
          fi
          # The earlier run only got past self-deploy.sh's preflight if it
          # passed, so a retry doesn't run it again.
          PREFLIGHT_DONE_ENV="$partial_azure_env"
          deploy_azure_run "$partial_azure_env" "$resume_dns_zone"
          return
        else
          echo ""
          die "One or more Azure prerequisites are missing. Fix the issues above and re-run."
        fi
        ;;
      *) info "Starting a new deployment." ;;
    esac
  fi

  # Deployment type
  local deploy_type
  deploy_type=$(ask_deployment_type)

  local token_output token="" user_email
  if [ "$deploy_type" = "local" ]; then
    [ "$PREFLIGHT_ONLY" -eq 0 ] || die "--preflight checks a cloud deployment; there's nothing to check for a local one."
    local is_rerun=0
    if local_install_exists; then
      warn "A local Ekai deployment already exists on this machine."
      if ask_yes_no "Redeploy it?" n; then
        is_rerun=1
      else
        # No redeploy, no token needed: just offer the sample data.
        maybe_load_northwind ask
        print_northwind_info
        return
      fi
    fi

    # Get deploy token + user email via browser login
    token_output=$(get_token_via_browser)
    token=$(printf '%s' "$token_output" | head -1)
    user_email=$(printf '%s' "$token_output" | tail -1)
    success "Deploy token received"
    deploy_local "$token" "$user_email" "$is_rerun"
  else
    # --preflight needs no token for Azure, whose settings get it at deploy
    # time (azure_settings_add_token); the AWS and GCP settings need it.
    local provider=""
    if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
      provider=$(ask_cloud_provider) || exit 1
    fi
    if [ "$provider" != "azure" ]; then
      token_output=$(get_token_via_browser)
      token=$(printf '%s' "$token_output" | head -1)
      user_email=$(printf '%s' "$token_output" | tail -1)
      DEPLOY_TOKEN="$token"
      success "Deploy token received"
    fi

    if [ -z "$provider" ]; then
      provider=$(ask_cloud_provider) || exit 1
    fi
    if [ "$PREFLIGHT_ONLY" -eq 1 ] && [ "$provider" = "other" ]; then
      die "--preflight checks an AWS, Azure or GCP deployment."
    fi

    if [ "$provider" = "other" ]; then
      deploy_cloud "$token" "other"
    elif [ "$provider" = "gcp" ]; then
      # Run every independent GCP prereq (gcloud CLI/auth, terraform,
      # kubectl, gke-gcloud-auth-plugin, jq, dig) in one batch so a single
      # missing tool doesn't stop the rest from being checked and reported.
      if check_gcp_prereqs; then
        deploy_gcp "$token"
      else
        echo ""
        die "One or more GCP prerequisites are missing. Fix the issues above and re-run."
      fi
    elif [ "$provider" = "aws" ]; then
      if check_cloud_cli "$provider" && check_aws_prereqs; then
        deploy_aws "$token"
      else
        echo ""
        die "One or more AWS prerequisites are missing. Fix the issues above and re-run."
      fi
    elif [ "$provider" = "azure" ]; then
      if check_cloud_cli "$provider" && check_azure_prereqs; then
        local setup_mode config_file
        setup_mode=$(ask_azure_setup_mode) || exit 1
        if [ "$setup_mode" = "config" ]; then
          printf "Settings file: " >/dev/tty
          read_answer config_file "Settings file"
          deploy_azure_from_config "$config_file"
        else
          deploy_azure "$token"
        fi
      else
        echo ""
        die "One or more Azure prerequisites are missing. Fix the issues above and re-run."
      fi
    else
      if check_cloud_cli "$provider"; then
        deploy_cloud "$token" "$provider"
      else
        echo ""
        die "CLI check failed. Fix your CLI auth and re-run the installer."
      fi
    fi
  fi
}

main "$@"
