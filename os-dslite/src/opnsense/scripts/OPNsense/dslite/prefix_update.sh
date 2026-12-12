#!/bin/sh

# DS-Lite Fixed IP provider registration.
#
# Keeps the provider's record of our tunnel-local IPv6 address correct.
#
# Invocation:
#   (none)           cron, through the configd action "dslite prefix_update"
#   configure <ce>   from configure.sh, with the address it is about to use
#   force            an administrator asked for a live update now
#
# Shipped as a real file in the package: nothing generates it at runtime, so
# pkg owns it and removes it on uninstall.

SCRIPT_DIR=$(dirname "$0")
. "${SCRIPT_DIR}/lib.sh"

dslite_lock "$0" "$@"

get_config

[ "${DSLITE_ENABLED}" = "1" ] && [ "$(get_mode)" = "fixedip" ] || exit 0

UPDATE_URL=$(config_get "//OPNsense/dslite/fixedip_update_url")
AUTH_USER=$(config_get "//OPNsense/dslite/fixedip_auth_user")
AUTH_PASS=$(config_get "//OPNsense/dslite/fixedip_auth_pass")

if [ -z "${UPDATE_URL}" ] || [ -z "${AUTH_USER}" ]; then
    exit 0
fi

PROVIDER=$(fixedip_provider)
WAN_IF=$(get_wan_if_device)

if [ "$1" = "configure" ]; then
    CE_ADDR="$2"
else
    [ -f "${STATE_STOPPED}" ] && exit 0

    if [ "${PROVIDER}" = "xpass" ]; then
        CE_ADDR=$(python3 "${SCRIPT_DIR}/xpass.py" source "${WAN_IF}" 2>/dev/null)
    else
        CE_ADDR=$(fixedip_local_v6 "$(config_get "//OPNsense/dslite/fixedip_interface_id")")
    fi

    # Registration and tunnel source must move together. When the tunnel is not
    # on the current address, configure.sh fixes both and calls us back.
    read_tunnel_endpoints "${TUNNEL_IF}"
    if [ -n "${CE_ADDR}" ] && [ "${TUN_LOCAL}" != "${CE_ADDR}" ]; then
        exec "${SCRIPT_DIR}/configure.sh" check
    fi
fi

# True when IPv4 demonstrably does not get through the tunnel. Says no when
# nothing is routed through it, for instance after a failover without a monitor
# address: that proves nothing about the tunnel.
tunnel_is_dead() {
    local target source i
    target=$(tunnel_probe_target) || return 1
    source=$(ifconfig "${TUNNEL_IF}" 2>/dev/null | awk '$1 == "inet" {print $2; exit}')
    [ -n "${source}" ] || return 1
    for i in 1 2 3; do
        tunnel_ipv4_probe "${source}" "${target}" && return 1
    done
    return 0
}

if [ "${PROVIDER}" = "xpass" ]; then
    # Xpass registrations are refreshed periodically even when nothing changed,
    # as Yamaha's reference script does. A WAN renewal alone is no reason to.
    if [ "$1" = "configure" ] && already_registered "${CE_ADDR}" "${UPDATE_URL}" "${AUTH_USER}"; then
        exit 0
    fi
    if python3 "${SCRIPT_DIR}/xpass.py" update "${WAN_IF}" --source "${CE_ADDR}" 2>/dev/null; then
        already_registered "${CE_ADDR}" "${UPDATE_URL}" "${AUTH_USER}" ||
            logger -t dslite "Xpass registration accepted for ${CE_ADDR}"
        remember_registration "${CE_ADDR}" "${UPDATE_URL}" "${AUTH_USER}"
    else
        logger -t dslite "WARNING: Xpass registration for ${CE_ADDR} failed; check the credentials, the update URL and the server key pin"
    fi
    exit 0
fi

# No-op while the CE is unchanged, which is the overwhelmingly common case for a
# job that runs every 30 minutes. The exception is a provider that has lost our
# registration: the address never changes, so without this it would never be
# sent again and the tunnel would stay dead until someone noticed.
FORCE=0
if [ "$1" = "force" ]; then
    FORCE=1
elif [ "$1" != "configure" ] && tunnel_is_dead; then
    logger -t dslite "No IPv4 through the tunnel; registering again in case the provider lost our address"
    FORCE=1
fi

fixedip_register_if_changed "${UPDATE_URL}" "${AUTH_USER}" "${AUTH_PASS}" \
    "${FIXEDIP_ALLOW_INSECURE}" "${CE_ADDR}" "${FORCE}"

exit 0
