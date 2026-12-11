#!/usr/bin/env bash
# PLATFORM setup on a freshly cloned repo. Idempotent — run it as often as you like.
#
# Steps: tools (just) → platform secrets → distributing them.
#
# Only what is shared by the whole cluster. Project secrets (emails of people with access,
# application passwords) have their own scripts in scripts/projects/<project>/[<env>/]setup.sh —
# this script does not touch them.
#
#   .secrets/platform.env ──┬──>  terraform/cluster/secrets.auto.tfvars   (Proxmox, SSH, state passphrase)
#                           ├──>  terraform/edge/secrets.auto.tfvars      (Cloudflare token, state passphrase)
#                           ├──>  terraform/platform/secrets.auto.tfvars  (state passphrase)
#                           ├──>  terraform/edge/access/admin.json        (group "admin": you)
#                           ├──>  Secret offsite-backup + GATUS_OFFSITE_TOKEN in gatus-discord (offsite backup)
#                           └──>  Secret cloudflared-token in the cluster*
#
#   * the tunnel token does not come from .secrets/ but from the terraform/edge output — it is
#     created by `just edge apply`. That is why you run this script again after the first edge apply.
#
# ⚠ Temporary. Eventually the secrets should live in git, encrypted — see docs/pomysly.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/.internal/lib.sh"

# ── tools ─────────────────────────────────────────────────────────────────────
# First, because everything after setup goes through `just`. Missing just does not block
# the secrets — we distribute them anyway, and the warning stays on screen.
echo "== Tools =="
"$ROOT/scripts/.internal/install-just.sh" ||
    echo "  warning: without just no \`just ...\` will work — distributing the secrets anyway" >&2

# Hooks versioned in .githooks/ (gitleaks before every commit — the repo is public).
git -C "$ROOT" config core.hooksPath .githooks
echo "  git hooks: .githooks/ (gitleaks before every commit)"

# ── platform secrets ──────────────────────────────────────────────────────────
echo
echo "== Platform secrets =="
load_source platform
echo "  source: ${SOURCE#"$ROOT"/}"

ask PROXMOX_API_TOKEN \
    "Proxmox API token (root@pam!name=UUID). Create it with: ssh pve 'pveum user token add root@pam terraform --privsep 0'" \
    "" silent

_key=""
[ -f "$HOME/.ssh/id_ed25519.pub" ] && _key="$(cat "$HOME/.ssh/id_ed25519.pub")"
ask SSH_PUBLIC_KEY \
    "Public key allowed onto the k3s machine" \
    "$_key"

ask CLOUDFLARE_API_TOKEN \
    "Cloudflare API token for terraform/edge. Permissions: docs/edge/guide/edge-4-sekrety.md" \
    "" silent

ask ACCESS_ADMIN \
    "Your email — the 'admin' group in Cloudflare Access (things only for you, e.g. dev environments)" \
    ""

# Encrypts the Terraform state of every layer (terraform/*/encryption.tf). Generated once,
# never typed: Enter accepts the random one. Losing it makes the encrypted state unreadable.
ask STATE_PASSPHRASE \
    "Passphrase encrypting the Terraform state. KEEP A COPY in a password manager — the state in git is useless without it" \
    "$(openssl rand -base64 33 | tr -d '\n')" silent

# Alerts go to Discord, one channel per concern. The platform owns two; every project
# environment owns its own (its setup.sh). Discord: channel settings → Integrations → Webhooks →
# New Webhook → Copy Webhook URL. Whoever has a URL can post to the channel, so it is a secret.
ask DISCORD_SUW_PLATF_NOTIF \
    "Discord webhook of #suw-platf-notif — the platform is down (tunnel, database, platform apps). Enter = off" \
    "off" silent
ask DISCORD_SUW_PLATF_DEPLOYMENTS_NOTIF \
    "Discord webhook of #suw-platf-deployments-notif — '✅ deployed' from every environment. Enter = off" \
    "off" silent

# The cluster's node on the tailnet (argocd/manifests/tailscale/), to reach machines that are only
# there. Tailscale admin → Settings → Keys → Generate auth key (not reusable, pre-approved); used
# once — the node keeps its identity afterwards, so an expired key does not matter.
ask TS_AUTHKEY "Tailscale auth key for the k3s node (tskey-auth-…). Enter = keep / off" "off" silent

# Start page widgets (argocd/manifests/homepage/). AdGuard has no API tokens — its widget logs
# in with the web login. Enter = no AdGuard widget.
ask ADGUARD_USER "AdGuard web login (Homepage's DNS widget). Enter = off" "off"
ask ADGUARD_PASSWORD "AdGuard web password. Enter = off" "off" silent

# A read-only Proxmox token for the same page, made once through the API (Proxmox shows its
# secret only at creation). Delete the line from .secrets/platform.env to make a new one.
if [ -z "${CURRENT[HOMEPAGE_PROXMOX_TOKEN]:-}" ]; then
    if CURRENT[HOMEPAGE_PROXMOX_TOKEN]="$(proxmox_readonly_token homepage)"; then
        echo "  Proxmox token root@pam!homepage (PVEAuditor): created"
    else
        CURRENT[HOMEPAGE_PROXMOX_TOKEN]=""
        echo "  Proxmox token for Homepage: could not create (Proxmox unreachable?) — run again later"
    fi
fi

# Offsite backup (argocd/manifests/offsite-backup/): restic to Backblaze B2. The key is limited to
# the one bucket: B2 → Application Keys → Add a New Application Key, bucket
# suwalski-nas-offsite-c3eaa9, Read and Write. B2 shows the secret half only once — a lost key is
# simply made again.
ask B2_KEY_ID "Backblaze B2 keyID of the offsite backup key. Enter = off" "off" silent
ask B2_APPLICATION_KEY "Backblaze B2 applicationKey of the same key. Enter = off" "off" silent
# Encrypts the backup before it leaves the house. LOSING IT LOSES THE BACKUP: nobody, Backblaze
# included, can read the copy without it — hence `just secrets backup` right after.
ask RESTIC_PASSWORD \
    "Password of the offsite backup (restic repository). KEEP A COPY — the backup is unreadable without it" \
    "$(openssl rand -base64 33 | tr -d '\n')" silent
# The backup jobs prove to Gatus that they ran (external endpoints in argocd/manifests/gatus/).
ask GATUS_OFFSITE_TOKEN "Token the backup jobs report to Gatus with (generated)" \
    "$(openssl rand -hex 24)" silent

echo
save_source PROXMOX_API_TOKEN SSH_PUBLIC_KEY CLOUDFLARE_API_TOKEN ACCESS_ADMIN STATE_PASSPHRASE \
    DISCORD_SUW_PLATF_NOTIF DISCORD_SUW_PLATF_DEPLOYMENTS_NOTIF TS_AUTHKEY ADGUARD_USER ADGUARD_PASSWORD HOMEPAGE_PROXMOX_TOKEN \
    B2_KEY_ID B2_APPLICATION_KEY RESTIC_PASSWORD GATUS_OFFSITE_TOKEN

# ── distribution: terraform/cluster ───────────────────────────────────────────
echo
echo "== terraform/cluster =="
TFV="$ROOT/terraform/cluster/secrets.auto.tfvars"
(
    umask 077
    {
        echo "# GENERATED by scripts/setup.sh — do not edit by hand."
        echo "# The source is .secrets/platform.env."
        echo
        printf 'proxmox_api_token = "%s"\n\n' "${CURRENT[PROXMOX_API_TOKEN]}"
        printf 'ssh_public_keys = [\n  "%s",\n]\n\n' "${CURRENT[SSH_PUBLIC_KEY]}"
        printf 'state_passphrase = "%s"\n' "${CURRENT[STATE_PASSPHRASE]}"
    } >"$TFV"
)
echo "  saved: ${TFV#"$ROOT"/}"

# ── distribution: terraform/edge ──────────────────────────────────────────────
echo
echo "== terraform/edge =="
TFV="$ROOT/terraform/edge/secrets.auto.tfvars"
(
    umask 077
    {
        echo "# GENERATED by scripts/setup.sh — do not edit by hand."
        echo "# The source is .secrets/platform.env. Access groups are in access/*.json."
        echo
        printf 'cloudflare_api_token = "%s"\n\n' "${CURRENT[CLOUDFLARE_API_TOKEN]}"
        printf 'state_passphrase = "%s"\n' "${CURRENT[STATE_PASSPHRASE]}"
    } >"$TFV"
)
echo "  saved: ${TFV#"$ROOT"/}"
write_group admin "${CURRENT[ACCESS_ADMIN]}"

# ── distribution: terraform/platform ──────────────────────────────────────────
echo
echo "== terraform/platform =="
TFV="$ROOT/terraform/platform/secrets.auto.tfvars"
(
    umask 077
    {
        echo "# GENERATED by scripts/setup.sh — do not edit by hand."
        echo "# The source is .secrets/platform.env. The rest of this layer comes from the kubeconfig."
        echo
        printf 'state_passphrase = "%s"\n' "${CURRENT[STATE_PASSPHRASE]}"
    } >"$TFV"
)
echo "  saved: ${TFV#"$ROOT"/}"

# ── distribution: cluster ─────────────────────────────────────────────────────
echo
echo "== cluster =="
if cluster_available; then
    # Tunnel token: from the terraform/edge output, not from .secrets/ — created by edge apply.
    # We check via -json: with an empty state `output -raw` prints a warning to stdout
    # and exits zero, so the warning text would end up in the Secret.
    EDGE="$ROOT/terraform/edge"
    if [ -d "$EDGE/.terraform" ] && (cd "$EDGE" && tofu output -json tunnel_token >/dev/null 2>&1); then
        secret cloudflared cloudflared-token "token=$(cd "$EDGE" && tofu output -raw tunnel_token)"
    else
        echo "  skipped: tunnel token (no tunnel yet — first: just edge apply)"
    fi

    # Alerts (terraform/platform/notifications.tf, argocd/manifests/gatus/). WHICH events go to
    # which channel is decided in git; this only says where each channel is.
    discord_channel suw-platf-notif "${CURRENT[DISCORD_SUW_PLATF_NOTIF]}"
    discord_channel suw-platf-deployments-notif "${CURRENT[DISCORD_SUW_PLATF_DEPLOYMENTS_NOTIF]}"

    # Immich (argocd/manifests/immich/): its role and database are in argocd/manifests/postgres/.
    database_access immich immich

    # Offsite backup: the jobs' Secret, and the same token in Gatus (it refuses to start without it).
    secret_key gatus gatus-discord GATUS_OFFSITE_TOKEN "${CURRENT[GATUS_OFFSITE_TOKEN]}"
    kubectl -n gatus rollout restart deployment/gatus >/dev/null 2>&1 || true
    if [ "${CURRENT[B2_KEY_ID]}" != off ] && [ "${CURRENT[B2_APPLICATION_KEY]}" != off ]; then
        secret offsite-backup offsite-backup \
            "AWS_ACCESS_KEY_ID=${CURRENT[B2_KEY_ID]}" \
            "AWS_SECRET_ACCESS_KEY=${CURRENT[B2_APPLICATION_KEY]}" \
            "RESTIC_PASSWORD=${CURRENT[RESTIC_PASSWORD]}" \
            "GATUS_TOKEN=${CURRENT[GATUS_OFFSITE_TOKEN]}"
    else
        echo "  skipped: offsite backup (no B2 key)"
    fi

    if [ "${CURRENT[TS_AUTHKEY]}" != off ]; then
        secret tailscale tailscale-auth "TS_AUTHKEY=${CURRENT[TS_AUTHKEY]}"
    else
        echo "  skipped: Tailscale auth key (off)"
    fi

    # Start page widgets: homepage-secrets, HOMEPAGE_VAR_* (argocd/manifests/homepage/config.yaml).
    if [ -n "${CURRENT[HOMEPAGE_PROXMOX_TOKEN]:-}" ]; then
        secret_key homepage homepage-secrets HOMEPAGE_VAR_PROXMOX_TOKEN_ID "${CURRENT[HOMEPAGE_PROXMOX_TOKEN]%%=*}"
        secret_key homepage homepage-secrets HOMEPAGE_VAR_PROXMOX_TOKEN_SECRET "${CURRENT[HOMEPAGE_PROXMOX_TOKEN]#*=}"
    fi
    if [ "${CURRENT[ADGUARD_USER]}" != off ] && [ "${CURRENT[ADGUARD_PASSWORD]}" != off ]; then
        secret_key homepage homepage-secrets HOMEPAGE_VAR_ADGUARD_USER "${CURRENT[ADGUARD_USER]}"
        secret_key homepage homepage-secrets HOMEPAGE_VAR_ADGUARD_PASSWORD "${CURRENT[ADGUARD_PASSWORD]}"
    fi
    # The Argo token lives only in the cluster: a lost one is simply made again.
    if ! kubectl -n homepage get secret homepage-secrets -o jsonpath='{.data.HOMEPAGE_VAR_ARGOCD_TOKEN}' 2>/dev/null | grep -q .; then
        _token="$(argocd_account_token homepage)"
        if [ -n "$_token" ]; then
            secret_key homepage homepage-secrets HOMEPAGE_VAR_ARGOCD_TOKEN "$_token"
        else
            echo "  skipped: Argo CD token for Homepage (no admin login — run again once Argo is up)"
        fi
    fi
    kubectl -n homepage rollout restart deployment/homepage >/dev/null 2>&1 || true
fi

echo
echo "== Next =="
echo "  projects:  scripts/projects/<project>/[<env>/]setup.sh — each with its own secrets"
echo "  init:      (cd terraform/<cluster|platform|edge> && tofu init)   # if not done yet"
echo "  then:      just"
