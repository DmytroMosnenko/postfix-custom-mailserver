#!/bin/bash
# add-alias.sh — safely add a Postfix alias (for the main domain or any other domain)
# Part of postfix-custom-mailserver RPM.
#
# Usage: add-alias.sh [--new-domain] LOCAL_USER[@DOMAIN] DESTINATION_EMAIL [DOMAIN]
#
#   LOCAL_USER        Alias name (e.g. root, noreply, webapp). With a domain, '*' means catch-all.
#   DESTINATION_EMAIL Where to forward (e.g. you@gmail.com)
#   DOMAIN            Optional. The domain the alias belongs to; may also be written
#                     as LOCAL_USER@DOMAIN. Without it the alias goes to /etc/aliases,
#                     which Postfix applies to every domain in mydestination (the main domain).
#   --new-domain      Register DOMAIN in virtual_alias_domains if Postfix does not host it yet.
#
# Examples:
#   add-alias.sh webapp you@gmail.com                      # /etc/aliases (main domain)
#   add-alias.sh info@emailval.net you@gmail.com           # virtual map, domain already hosted
#   add-alias.sh info you@gmail.com emailval.net           # same thing
#   add-alias.sh '*@emailval.net' you@gmail.com            # catch-all for the domain
#   add-alias.sh --new-domain hello@example.org you@gmail.com   # also starts hosting example.org
#
# Never silently replaces existing aliases — edit the file manually for that.
set -uo pipefail

ALIASES_FILE="/etc/aliases"
DEFAULT_VIRTUAL_FILE="/etc/postfix/virtual"

log()  { printf '[add-alias] %s\n' "$*"; }
warn() { printf '[add-alias] WARNING: %s\n' "$*" >&2; }
die()  { printf '[add-alias] ERROR: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d'; }

# ── arguments ────────────────────────────────────────────────────────────────
NEW_DOMAIN=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --new-domain) NEW_DOMAIN=1 ;;
        -h|--help)    usage; exit 0 ;;
        --*)          die "unknown option: $arg (try --help)" ;;
        *)            POSITIONAL+=("$arg") ;;
    esac
done
[ "${#POSITIONAL[@]}" -le 3 ] || die "too many arguments (try --help)"

LOCAL_USER="${POSITIONAL[0]:-}"
TARGET_EMAIL="${POSITIONAL[1]:-}"
DOMAIN="${POSITIONAL[2]:-}"

[ "$(id -u)" -eq 0 ] || die "must be run as root"

[ -n "$LOCAL_USER" ] && [ -n "$TARGET_EMAIL" ] || {
    echo "Usage: $0 [--new-domain] LOCAL_USER[@DOMAIN] DESTINATION_EMAIL [DOMAIN]"
    echo "  Example: $0 webapp you@gmail.com"
    echo "  Example: $0 info@emailval.net you@gmail.com"
    exit 1
}

# LOCAL_USER may carry the domain: info@example.com
if [[ "$LOCAL_USER" == *@* ]]; then
    addr_domain="${LOCAL_USER#*@}"
    LOCAL_USER="${LOCAL_USER%@*}"
    if [ -n "$DOMAIN" ] && [ "${DOMAIN,,}" != "${addr_domain,,}" ]; then
        die "conflicting domains: '$addr_domain' (in the address) vs '$DOMAIN' (3rd argument)"
    fi
    DOMAIN="$addr_domain"
fi
DOMAIN="${DOMAIN,,}"

# Input validation
if [ -n "$DOMAIN" ]; then
    [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] \
        || die "invalid domain: '$DOMAIN'"
    [[ "$LOCAL_USER" =~ ^([A-Za-z0-9._%+-]+|\*)$ ]] \
        || die "invalid local alias name: '$LOCAL_USER' (alphanumeric, dots, underscores, hyphens, or * for catch-all)"
else
    [[ "$LOCAL_USER" =~ ^[A-Za-z0-9._%+-]+$ ]] \
        || die "invalid local alias name: '$LOCAL_USER' (alphanumeric, dots, underscores, hyphens only)"
    [ "$NEW_DOMAIN" -eq 0 ] || die "--new-domain needs a domain (use LOCAL_USER@DOMAIN)"
fi

[[ "$TARGET_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] \
    || die "invalid destination email address: '$TARGET_EMAIL'"

command -v postconf >/dev/null 2>&1 || die "postconf not found; is postfix installed?"

reload_postfix() {
    if systemctl is-active --quiet postfix.service; then
        systemctl reload postfix.service \
            && log "postfix reloaded" \
            || warn "postfix reload failed — alias is registered but postfix may need a manual restart"
    fi
}

# ═════════════════════════════════════════════════════════════════════════════
# A) No domain: classic /etc/aliases entry (applies to all domains in mydestination)
# ═════════════════════════════════════════════════════════════════════════════
if [ -z "$DOMAIN" ]; then
    [ -f "$ALIASES_FILE" ] || die "$ALIASES_FILE not found; is postfix installed?"
    command -v newaliases >/dev/null 2>&1 || die "newaliases command not found"

    # Check for existing alias (case-insensitive match because aliases are case-insensitive)
    if grep -iEq "^${LOCAL_USER}[[:space:]]*:" "$ALIASES_FILE" 2>/dev/null; then
        existing=$(grep -iE "^${LOCAL_USER}[[:space:]]*:" "$ALIASES_FILE")
        log "alias '${LOCAL_USER}' already exists:"
        log "  $existing"
        log "Edit $ALIASES_FILE manually to change it, then run: newaliases"
        exit 0
    fi

    printf '%s: %s\n' "$LOCAL_USER" "$TARGET_EMAIL" >> "$ALIASES_FILE"
    newaliases || die "newaliases failed after adding alias"
    reload_postfix
    log "alias added: ${LOCAL_USER} -> ${TARGET_EMAIL}  (/etc/aliases, applies to the main domain(s))"
    exit 0
fi

# ═════════════════════════════════════════════════════════════════════════════
# B) With domain: entry in the Postfix virtual alias map
# ═════════════════════════════════════════════════════════════════════════════
command -v postmap >/dev/null 2>&1 || die "postmap not found; is postfix installed?"

# in_domain_list PARAM DOMAIN — is DOMAIN matched by the (expanded) Postfix domain list PARAM?
# Handles plain domains, '.suffix' patterns, 'type:table' lookups and /file lists.
in_domain_list() {
    local param="$1" dom="$2" value tok
    value="$(postconf -hx "$param" 2>/dev/null | tr ',' ' ')"
    for tok in $value; do
        tok="${tok,,}"
        case "$tok" in
            "$dom")        return 0 ;;
            .*)            [[ "$dom" == *"$tok" ]] && return 0 ;;
            /*)            grep -qiFx "$dom" "$tok" 2>/dev/null && return 0 ;;
            *:*)           [ -n "$(postmap -q "$dom" "$tok" 2>/dev/null)" ] && return 0 ;;
        esac
    done
    return 1
}

# 1. Which virtual alias file/map does this Postfix use?
VMAP_TYPE=""; VMAP_FILE=""
current_vmaps="$(postconf -h virtual_alias_maps 2>/dev/null | tr ',' ' ')"
for tok in $current_vmaps; do
    if [[ "$tok" =~ ^(lmdb|hash|btree|cdb|sdbm):(/.+)$ ]]; then
        VMAP_TYPE="${BASH_REMATCH[1]}"; VMAP_FILE="${BASH_REMATCH[2]}"
        break
    fi
done

if [ -z "$VMAP_FILE" ]; then
    [ -z "${current_vmaps// /}" ] \
        || die "virtual_alias_maps is set to '$current_vmaps' but contains no lmdb:/hash: file map; add one manually"
    # Not configured yet: set it up. AlmaLinux 10 has no 'hash' — prefer lmdb.
    if   postconf -m 2>/dev/null | grep -qx lmdb; then VMAP_TYPE=lmdb
    elif postconf -m 2>/dev/null | grep -qx hash; then VMAP_TYPE=hash
    else die "neither lmdb nor hash map type is available in this Postfix build"; fi
    VMAP_FILE="$DEFAULT_VIRTUAL_FILE"
    [ -e "$VMAP_FILE" ] || install -m 0644 /dev/null "$VMAP_FILE" || die "cannot create $VMAP_FILE"
    postconf -e "virtual_alias_maps = ${VMAP_TYPE}:${VMAP_FILE}" || die "postconf -e virtual_alias_maps failed"
    log "virtual_alias_maps was empty — set to ${VMAP_TYPE}:${VMAP_FILE}"
fi
[ -f "$VMAP_FILE" ] || die "$VMAP_FILE not found (virtual_alias_maps points to it)"

# 2. Does Postfix host this domain?
if in_domain_list mydestination "$DOMAIN"; then
    log "domain ${DOMAIN} is a local domain (mydestination) — virtual map entries apply to it too"
elif in_domain_list virtual_alias_domains "$DOMAIN"; then
    log "domain ${DOMAIN} is already in virtual_alias_domains"
elif [ "$NEW_DOMAIN" -eq 1 ]; then
    cur_vad="$(postconf -nh virtual_alias_domains 2>/dev/null)"   # only if set explicitly
    if [ -n "${cur_vad// /}" ]; then new_vad="${cur_vad}, ${DOMAIN}"; else new_vad="${DOMAIN}"; fi
    postconf -e "virtual_alias_domains = ${new_vad}" || die "postconf -e virtual_alias_domains failed"
    log "domain ${DOMAIN} added to virtual_alias_domains"
    echo "[add-alias] DNS: make sure ${DOMAIN} has an MX record pointing to this server."
else
    die "Postfix does not host '${DOMAIN}' (not in mydestination / virtual_alias_domains).
       Re-run with --new-domain to start accepting mail for it."
fi

# 3. Build the key and refuse to overwrite
if [ "$LOCAL_USER" = "*" ]; then KEY="@${DOMAIN}"; else KEY="${LOCAL_USER,,}@${DOMAIN}"; fi

existing="$(awk -v k="$KEY" '!/^[[:space:]]*#/ && NF && tolower($1) == k { print; exit }' "$VMAP_FILE")"
if [ -n "$existing" ]; then
    log "alias '${KEY}' already exists:"
    log "  $existing"
    log "Edit $VMAP_FILE manually to change it, then run: postmap ${VMAP_TYPE}:${VMAP_FILE}"
    exit 0
fi

# 4. Append, rebuild the map, roll back on failure
backup="$(mktemp)" || die "mktemp failed"
cp -p -- "$VMAP_FILE" "$backup" || { rm -f "$backup"; die "cannot back up $VMAP_FILE"; }
[ -z "$(tail -c1 "$VMAP_FILE")" ] || printf '\n' >> "$VMAP_FILE"     # ensure trailing newline
printf '%s\t%s\n' "$KEY" "$TARGET_EMAIL" >> "$VMAP_FILE"
if ! postmap "${VMAP_TYPE}:${VMAP_FILE}"; then
    cat "$backup" > "$VMAP_FILE"
    postmap "${VMAP_TYPE}:${VMAP_FILE}" 2>/dev/null || true
    rm -f "$backup"
    die "postmap failed — $VMAP_FILE restored to its previous content"
fi
rm -f "$backup"

postfix check 2>/dev/null || warn "postfix check reported problems (run: postfix check)"
reload_postfix
log "alias added: ${KEY} -> ${TARGET_EMAIL}  (${VMAP_FILE})"

# 5. Reminders for a domain this package does not know yet
if [ -r /etc/pcm-reply.conf ] && ! grep -iE '^[[:space:]]*own_domains[[:space:]]*=' /etc/pcm-reply.conf | tr ',=' '  ' | grep -qiw -- "$DOMAIN"; then
    warn "${DOMAIN} is not in pcm-reply's own_domains: mail to it is not archived and 'pcm-reply' cannot reply from it."
    warn "  Add it to PCM_REPLY_DOMAINS in /etc/postfix-custom-mailserver.conf, then run:"
    warn "  /usr/libexec/postfix-custom-mailserver/pcm-reply-setup.sh --from-conf"
fi
if [ -d /etc/opendkim ] && [ ! -d "/etc/opendkim/keys/${DOMAIN}" ]; then
    warn "no DKIM key for ${DOMAIN} (replies sent from it will be unsigned). Run:"
    warn "  /usr/libexec/postfix-custom-mailserver/generate-dkim-key.sh ${DOMAIN}"
fi
exit 0
