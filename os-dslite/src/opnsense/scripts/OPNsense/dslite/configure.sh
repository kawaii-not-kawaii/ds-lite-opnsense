#!/bin/sh

# DS-Lite / Fixed IP / MAP-E tunnel configuration script
#
# Converges the running system on the configuration: anything already right is
# left alone. A WAN renewal that changes nothing therefore does not interrupt
# traffic, and running this again is always safe.
#
# Invocation:
#   (none)    hooks: boot, WAN renewal, Apply
#   start     service control
#   restart   service control: tear down first
#   check     periodic self-repair from cron: never waits for an address, logs
#             only what it repairs, and respects a manual stop

SCRIPT_DIR=$(dirname "$0")
. "${SCRIPT_DIR}/lib.sh"

dslite_lock "$0" "$@"

ACTION="$1"

# Anything but the periodic check is a request to run, which ends a manual stop.
if [ "${ACTION}" = "check" ]; then
    [ -f "${STATE_STOPPED}" ] && exit 0
else
    rm -f "${STATE_STOPPED}"
fi

# Log progress; silent during the periodic check, which runs every few minutes.
# Changes, warnings and errors go straight to logger instead.
note() {
    [ "${ACTION}" = "check" ] || logger -t dslite "$*"
}

# Run "$@" until it prints something, for up to 30 seconds: at boot, DHCPv6 and
# the delegated prefix arrive after the interface is up. The check tries once.
wait_for() {
    local what="$1" attempt out
    shift
    out=$("$@")
    for attempt in 1 2 3 4 5 6; do
        [ -z "${out}" ] && [ "${ACTION}" != "check" ] || break
        logger -t dslite "Waiting for ${what} (attempt ${attempt}/6)..."
        sleep 5
        out=$("$@")
    done
    printf '%s' "${out}"
}

# Put the tunnel source address on the WAN. Without it the tunnel cannot work,
# so stop while whatever runs now is still untouched.
require_wan_alias() {
    if ! manage_wan_alias "${LOCAL_V6}" "${WAN_IF}"; then
        logger -t dslite "ERROR: could not establish WAN /128 alias ${LOCAL_V6} on ${WAN_IF}; leaving the existing tunnel untouched"
        exit 1
    fi
}

get_config

if [ "${DSLITE_ENABLED}" != "1" ]; then
    [ "${ACTION}" = "check" ] && exit 0
    logger -t dslite "DS-Lite is disabled, tearing down any existing tunnel"
    "${SCRIPT_DIR}/teardown.sh"
    exit 0
fi

if [ "${ACTION}" = "restart" ]; then
    "${SCRIPT_DIR}/teardown.sh"
fi

# Refuse before touching addresses or the provider when the gif unit belongs to
# something else.
if tunnel_exists && ! tunnel_is_ours "${TUNNEL_IF}"; then
    logger -t dslite "ERROR: ${TUNNEL_IF} exists but was not created by this plugin; refusing to take it over. Pick a free gif unit under Interfaces > DS-Lite (Tunnel Interface), or remove the conflicting tunnel."
    exit 1
fi

# Determine tunnel parameters based on mode
TUNNEL_MODE=$(get_mode)

WAN_IF=$(get_wan_if_device)

if [ "${TUNNEL_MODE}" = "fixedip" ]; then
    # Fixed IP mode: use member-specific parameters from the provisioning mail
    FIXEDIP_INTERFACE_ID=$(config_get "//OPNsense/dslite/fixedip_interface_id")
    FIXEDIP_V4=$(config_get "//OPNsense/dslite/fixedip_v4")

    if [ -z "${FIXEDIP_AFTR}" ] || [ -z "${FIXEDIP_V4}" ]; then
        logger -t dslite "ERROR: Fixed IP mode requires the AFTR endpoint and the fixed IPv4 address"
        exit 1
    fi

    AFTR_ADDRESS="${FIXEDIP_AFTR}"
    B4_ADDRESS="${FIXEDIP_V4}"
    AFTR_V4_ADDRESS=""

    if [ "$(fixedip_provider)" = "xpass" ]; then
        # Xpass has no Interface ID: the tunnel source is the address the WAN
        # already has, which the provider learns through registration.
        LOCAL_V6=$(wait_for "a global IPv6 address on ${WAN_IF}" \
            python3 "${SCRIPT_DIR}/xpass.py" source "${WAN_IF}" 2>/dev/null)
        if [ -z "${LOCAL_V6}" ]; then
            [ "${ACTION}" = "check" ] ||
                logger -t dslite "ERROR: Xpass needs exactly one usable global IPv6 address on ${WAN_IF}, or the one to use set under Xpass WAN Source IPv6"
            exit 1
        fi
        # Leaving another mode or provider: its alias is not needed any more.
        remove_wan_alias "${WAN_IF}"
    else
        if [ -z "${FIXEDIP_INTERFACE_ID}" ]; then
            logger -t dslite "ERROR: Fixed IP mode requires the Interface ID"
            exit 1
        fi

        # Combine the provider's Interface ID with our prefix to form the
        # routable tunnel source. How the ID maps in is provider-specific; see
        # fixedip_iid_placement() in lib.sh for why this cannot be inferred.
        LOCAL_V6=$(wait_for "IPv6 prefix delegation" fixedip_local_v6 "${FIXEDIP_INTERFACE_ID}")

        if [ -z "${LOCAL_V6}" ]; then
            # No prefix. Only usable when the operator entered a full address
            # rather than an ID. A bare ID is not routable: building a tunnel
            # on it would replace a working one with a silent blackhole.
            case "${FIXEDIP_INTERFACE_ID}" in
                [23][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:*)
                    LOCAL_V6="${FIXEDIP_INTERFACE_ID}"
                    ;;
                *)
                    [ "${ACTION}" = "check" ] ||
                        logger -t dslite "ERROR: no IPv6 prefix to derive the CE address from; leaving the tunnel as it is until one arrives"
                    exit 1
                    ;;
            esac
        fi
        require_wan_alias
    fi

    # Tell the provider, but only if the CE actually moved. Every half hour
    # prefix_update.sh looks after the rest. A failure here must not keep the
    # tunnel down: the previous registration may still be good.
    "${SCRIPT_DIR}/prefix_update.sh" configure "${LOCAL_V6}"

    note "Fixed IP mode ($(fixedip_provider)): local=${LOCAL_V6} aftr=${AFTR_ADDRESS} ipv4=${B4_ADDRESS}"
elif [ "${TUNNEL_MODE}" = "mape" ]; then
    # MAP-E (RFC 7597) -- EXPERIMENTAL.
    MAPE_PROFILE=$(config_get "//OPNsense/dslite/mape_profile")
    MAPE_BR=$(config_get "//OPNsense/dslite/mape_br")
    MAPE_RULE_IPV6=$(config_get "//OPNsense/dslite/mape_rule_ipv6")
    MAPE_RULE_IPV4=$(config_get "//OPNsense/dslite/mape_rule_ipv4")
    MAPE_EA_LENGTH=$(config_get "//OPNsense/dslite/mape_ea_length")
    MAPE_PSID_OFFSET=$(config_get "//OPNsense/dslite/mape_psid_offset")
    MAPE_CE_FORMAT=$(config_get "//OPNsense/dslite/mape_ce_format")

    # A profile supplies only the service-wide constants; the rule prefixes and
    # EA length are per-subscriber and must come from the operator.
    if [ -n "${MAPE_PROFILE}" ] && [ "${MAPE_PROFILE}" != "custom" ]; then
        if mape_profile_lookup "${MAPE_PROFILE}"; then
            [ -n "${MAPE_BR}" ] || MAPE_BR="${MAPE_P_BR}"
            [ -n "${MAPE_PSID_OFFSET}" ] || MAPE_PSID_OFFSET="${MAPE_P_OFFSET}"
            [ -n "${MAPE_CE_FORMAT}" ] || MAPE_CE_FORMAT="${MAPE_P_CEFMT}"
        else
            logger -t dslite "WARNING: unknown MAP-E profile '${MAPE_PROFILE}'"
        fi
    fi
    MAPE_PSID_OFFSET="${MAPE_PSID_OFFSET:-6}"
    MAPE_CE_FORMAT="${MAPE_CE_FORMAT:-rfc}"

    if [ -z "${MAPE_BR}" ] || [ -z "${MAPE_RULE_IPV6}" ] || [ -z "${MAPE_RULE_IPV4}" ] ||
       [ -z "${MAPE_EA_LENGTH}" ]; then
        logger -t dslite "ERROR: MAP-E mode requires BR address, rule IPv6 prefix, rule IPv4 prefix and EA-bits length"
        exit 1
    fi

    # Without map-e-portset, pf would translate to source ports outside our
    # assigned set and the BR would silently drop the traffic. Refuse rather
    # than bring up a tunnel that looks fine and does not pass packets.
    if ! mape_pf_supported; then
        logger -t dslite "ERROR: this pf does not support map-e-portset; MAP-E requires a FreeBSD base with RFC 7597 NAT port selection"
        exit 1
    fi

    PD_PREFIX=$(wait_for "IPv6 prefix delegation" get_pd_prefix)
    if [ -z "${PD_PREFIX}" ]; then
        logger -t dslite "ERROR: MAP-E needs the delegated IPv6 prefix to derive the IPv4 address and PSID"
        exit 1
    fi

    # Derivation refuses when the delegated prefix does not fall inside the
    # rule, so a wrong rule fails here instead of producing a plausible but
    # incorrect port set.
    MAPE_DERIVED=$(mape_derive "${PD_PREFIX}" "${MAPE_RULE_IPV6}" "${MAPE_RULE_IPV4}" \
        "${MAPE_EA_LENGTH}" "${MAPE_PSID_OFFSET}" "${MAPE_CE_FORMAT}")
    if [ -z "${MAPE_DERIVED}" ]; then
        logger -t dslite "ERROR: MAP-E rule does not match the delegated prefix ${PD_PREFIX} (rule ${MAPE_RULE_IPV6} ea=${MAPE_EA_LENGTH} offset=${MAPE_PSID_OFFSET} ce_format=${MAPE_CE_FORMAT})"
        exit 1
    fi

    set -- ${MAPE_DERIVED}
    MAPE_IPV4="$1"
    MAPE_PSID="$2"
    MAPE_PSID_LEN="$3"
    MAPE_CE="$4"
    MAPE_RANGES="$5"
    MAPE_PORTS="$6"

    AFTR_ADDRESS="${MAPE_BR}"
    B4_ADDRESS="${MAPE_IPV4}"
    AFTR_V4_ADDRESS=""
    LOCAL_V6="${MAPE_CE}"

    require_wan_alias

    note "MAP-E mode: ce=${MAPE_CE} br=${MAPE_BR} ipv4=${MAPE_IPV4} psid=${MAPE_PSID}/${MAPE_PSID_LEN} offset=${MAPE_PSID_OFFSET} ce_format=${MAPE_CE_FORMAT} (${MAPE_PORTS} ports in ${MAPE_RANGES} ranges)"
else
    # Standard DS-Lite mode
    if [ -z "${AFTR_ADDRESS}" ]; then
        logger -t dslite "ERROR: No AFTR address configured or resolved"
        exit 1
    fi

    # A native global address on the WAN is preferred; without one, use <prefix>::1.
    LOCAL_V6=$(get_wan_ipv6)
    if [ -n "${LOCAL_V6}" ]; then
        if ! remove_wan_alias "${WAN_IF}"; then
            logger -t dslite "ERROR: could not remove the managed WAN /128 alias; aborting"
            exit 1
        fi
    else
        PD_PREFIX=$(wait_for "IPv6 prefix delegation" get_pd_prefix)
        if [ -z "${PD_PREFIX}" ]; then
            [ "${ACTION}" = "check" ] ||
                logger -t dslite "ERROR: No global IPv6 address or delegated prefix on the WAN interface (${WAN_INTERFACE})"
            exit 1
        fi
        LOCAL_V6="$(echo "${PD_PREFIX}" | sed 's|/.*||; s/::$//')::1"
        require_wan_alias
    fi

    note "DS-Lite mode: local=${LOCAL_V6} aftr=${AFTR_ADDRESS} (from ${AFTR_SOURCE})"
fi

# Fixed IP and MAP-E both put a single public IPv4 on the tunnel and route via
# the interface; DS-Lite uses the RFC 6333 B4/AFTR point-to-point pair.
case "${TUNNEL_MODE}" in
    fixedip|mape) TUNNEL_P2P=1 ;;
    *) TUNNEL_P2P=0 ;;
esac

if [ "${TUNNEL_P2P}" = "1" ]; then
    # Fixed IP / MAP-E: the public IPv4 as point-to-point on the tunnel
    set -- "${B4_ADDRESS}" "${B4_ADDRESS}" 255.255.255.255 0xffffffff
else
    # DS-Lite: standard B4/AFTR point-to-point (RFC 6333)
    set -- "${B4_ADDRESS}" "${AFTR_V4_ADDRESS}" 255.255.255.248 0xfffffff8
fi

# Compare and record addresses in the kernel's own spelling.
AFTR_ADDRESS=$(v6_normalize "${AFTR_ADDRESS}")
LOCAL_V6=$(v6_normalize "${LOCAL_V6}")
if [ -z "${AFTR_ADDRESS}" ] || [ -z "${LOCAL_V6}" ]; then
    logger -t dslite "ERROR: the AFTR or the tunnel source is not a valid IPv6 address"
    exit 1
fi

# Keep the existing interface whenever its IPv4 address is right. Destroying a
# gif drops every route through it, dpinger's monitor route included, and every
# connection using it, WireGuard tunnels included. The endpoints, MTU and flags
# can all be changed in place.
CREATED=0
if tunnel_exists && ! ifconfig "${TUNNEL_IF}" |
        grep -q "inet $1 --> $2 netmask $4\([[:space:]]\|\$\)"; then
    logger -t dslite "IPv4 address changed, rebuilding ${TUNNEL_IF}"
    ifconfig "${TUNNEL_IF}" destroy
fi

if ! tunnel_exists; then
    CREATED=1
    rm -f "${STATE_OWNED_IF}"
    if ! ifconfig "${TUNNEL_IF}" create; then
        logger -t dslite "ERROR: Failed to create ${TUNNEL_IF}"
        exit 1
    fi
fi

read_tunnel_endpoints "${TUNNEL_IF}"
if [ "${TUN_LOCAL}" != "${LOCAL_V6}" ] || [ "${TUN_REMOTE}" != "${AFTR_ADDRESS}" ]; then
    if ! ifconfig "${TUNNEL_IF}" inet6 tunnel "${LOCAL_V6}" "${AFTR_ADDRESS}"; then
        logger -t dslite "ERROR: Failed to set tunnel endpoints ${LOCAL_V6} -> ${AFTR_ADDRESS}"
        [ "${CREATED}" = "1" ] && ifconfig "${TUNNEL_IF}" destroy 2>/dev/null
        exit 1
    fi
    read_tunnel_endpoints "${TUNNEL_IF}"
    logger -t dslite "Tunnel ${TUNNEL_IF} endpoints set: ${TUN_LOCAL} -> ${TUN_REMOTE}"
fi

# Claim ownership as soon as the endpoints are in place, so that a teardown
# after a partial failure still knows this interface is ours to remove.
record_owned_tunnel "${TUNNEL_IF}" "${TUN_LOCAL}" "${TUN_REMOTE}"

if [ "${CREATED}" = "1" ]; then
    ifconfig "${TUNNEL_IF}" inet "$1" "$2" netmask "$3"
    logger -t dslite "IPv4 ${B4_ADDRESS} assigned to ${TUNNEL_IF}"
fi

# Full-size tunnel packets. By default gif splits every outgoing IPv6 packet
# into fragments of at most 1280 bytes whatever the path allows, so each
# full-size upload packet is sent as two and must be put back together by the
# AFTR. "noclamp" makes it use the real path MTU, and the kernel still fragments
# if a router on the way reports a smaller one. Older kernels lack the flag.
if [ "${FULL_SIZE}" = "1" ]; then
    ifconfig "${TUNNEL_IF}" noclamp 2>/dev/null ||
        note "This kernel has no gif noclamp flag; large upload packets will be fragmented"
else
    ifconfig "${TUNNEL_IF}" -noclamp 2>/dev/null
fi

ifconfig "${TUNNEL_IF}" mtu "${MTU}"
ifconfig "${TUNNEL_IF}" up

# Install the default IPv4 route through the tunnel.
#
# When OPNsense has a gateway on the tunnel it maintains the default route too,
# and the only job left here is to make sure one exists at all: rebuilding the
# tunnel drops every route through it, and at boot OPNsense configures routing
# before the tunnel exists. So fill a vacuum, using the gateway's own address so
# that the route matches what OPNsense would install and survives its next pass.
#
# Never overwrite a default route that is already there. It is either the one
# OPNsense installed, or -- after a failover -- the second WAN's, and stealing
# that one back would undo the failover this gateway exists to enable.
OPNSENSE_GW=$(opnsense_gateway_address)
if [ -n "${OPNSENSE_GW}" ]; then
    if [ -n "$(route -n get default 2>/dev/null)" ]; then
        rm -f "${STATE_OWNED_ROUTE}"
        note "A default IPv4 route is already present; leaving it to OPNsense"
    elif route add default "${OPNSENSE_GW}" >/dev/null 2>&1; then
        record_owned_route "gw" "${OPNSENSE_GW}" "${TUNNEL_IF}"
        logger -t dslite "Default IPv4 route set via ${OPNSENSE_GW} to match the OPNsense gateway on ${TUNNEL_IF}"
    else
        logger -t dslite "WARNING: Failed to add default route via ${OPNSENSE_GW}"
    fi

    # dpinger's monitor route goes down with a destroyed tunnel. Put it back, or
    # its probes follow the default route and report on whichever WAN owns it.
    OPNSENSE_MON=$(opnsense_gateway_monitor)
    if [ -n "${OPNSENSE_MON}" ] && ! host_route_on_tunnel "${OPNSENSE_MON}"; then
        route delete -host -inet "${OPNSENSE_MON}" >/dev/null 2>&1
        if route add -host -inet "${OPNSENSE_MON}" "${OPNSENSE_GW}" >/dev/null 2>&1; then
            logger -t dslite "Monitor host route ${OPNSENSE_MON} via ${OPNSENSE_GW} restored"
        else
            logger -t dslite "WARNING: Failed to restore monitor host route ${OPNSENSE_MON}"
        fi
    fi

    # Start the monitor daemon if it is not already probing this gateway.
    #
    # At boot OPNsense configures gateway monitoring before the 'vpn' hook builds
    # the tunnel, so dpinger finds no usable interface for a gateway that lives on
    # it and skips that gateway entirely -- and nothing revisits the decision once
    # the tunnel appears. The result is a gateway with correct routes, a working
    # path and no dpinger at all, which the GUI reports as Offline with "~" for
    # loss and delay. Failover cannot trigger, exactly as if the gateway had been
    # disabled.
    #
    # Restoring the host route above is not enough on its own: that route is what
    # keeps the probes pinned to this tunnel, but something has to be probing.
    OPNSENSE_GW_NAME=$(config_get "${OPNSENSE_GW_XPATH}/name")
    if [ -n "${OPNSENSE_GW_NAME}" ] &&
       ! pgrep -qf "dpinger .*-i ${OPNSENSE_GW_NAME} " 2>/dev/null; then
        if [ -x /usr/local/sbin/pluginctl ]; then
            logger -t dslite "No dpinger instance for gateway ${OPNSENSE_GW_NAME}; reconfiguring monitors"
            /usr/local/sbin/pluginctl -c monitor >/dev/null 2>&1 &
        else
            logger -t dslite "WARNING: gateway ${OPNSENSE_GW_NAME} has no dpinger instance and pluginctl is missing; failover will NOT trigger"
        fi
    fi
else
    # No enabled gateway is configured for this interface, so OPNsense is not
    # managing the default route and dpinger is not probing anything here. Say so
    # loudly: the route installed below looks healthy in the routing table but
    # nothing monitors it, so WAN failover cannot trigger. That silence is what
    # made a disabled gateway look like a working tunnel until the link died.
    note "WARNING: no enabled OPNsense gateway on ${TUNNEL_IF}; installing an unmonitored default route -- dpinger cannot probe it and WAN failover will NOT trigger for this tunnel"
    if owned_default_route_live; then
        :
    elif [ -n "$(route -n get default 2>/dev/null)" ]; then
        # Same contract as the gateway branch above: whatever is there is either
        # the system's or the second WAN's after a failover, and taking it back
        # would undo that failover.
        rm -f "${STATE_OWNED_ROUTE}"
        note "A default IPv4 route is already present and is not ours; leaving it alone"
    elif [ "${TUNNEL_P2P}" = "1" ]; then
        # For IPIP tunnel, route via the tunnel interface directly
        if route add default -interface "${TUNNEL_IF}" >/dev/null 2>&1 ||
           route change default -interface "${TUNNEL_IF}" >/dev/null 2>&1; then
            record_owned_route "iface" "-" "${TUNNEL_IF}"
            logger -t dslite "Default IPv4 route set via ${TUNNEL_IF}"
        else
            logger -t dslite "WARNING: Failed to add default route via ${TUNNEL_IF}"
        fi
    else
        if route add default "${AFTR_V4_ADDRESS}" >/dev/null 2>&1 ||
           route change default "${AFTR_V4_ADDRESS}" >/dev/null 2>&1; then
            record_owned_route "gw" "${AFTR_V4_ADDRESS}" "${TUNNEL_IF}"
            logger -t dslite "Default IPv4 route set via ${AFTR_V4_ADDRESS}"
        else
            logger -t dslite "WARNING: Failed to add default route via ${AFTR_V4_ADDRESS}"
        fi
    fi
fi

# Load the NAT and MSS rules into the anchors registered by dslite_firewall().
load_anchor() {
    pfctl -a "dslite/$1" -f - 2>/dev/null
}

nat_rules() {
    local net
    [ "${NAT_ENABLED}" = "1" ] || return 0

    # Networks that must never leave through the tunnel translated, such as a
    # VLAN that belongs to a VPN. Filter rules run after NAT, so once the source
    # is rewritten a rule blocking that network on the tunnel can no longer
    # recognise it.
    for net in $(echo "${NAT_EXCLUDE}" | tr ',' ' '); do
        case "${net}" in
            *[!0-9./]*) logger -t dslite "WARNING: ignoring invalid NAT exclusion ${net}" ;;
            *) echo "no nat on ${TUNNEL_IF} inet from ${net} to any" ;;
        esac
    done

    case "${TUNNEL_MODE}" in
        mape)
            # The BR identifies this CE by the source port, so translation must
            # stay inside our assigned port set. map-e-portset makes pf pick
            # ports from exactly the set RFC 7597 derives from offset/len/PSID.
            # Without PSID bits the address is not shared and all ports are ours.
            local ports=""
            [ "${MAPE_PSID_LEN}" = "0" ] ||
                ports=" map-e-portset ${MAPE_PSID_OFFSET}/${MAPE_PSID_LEN}/${MAPE_PSID}"
            echo "nat on ${TUNNEL_IF} inet from any to any -> ${B4_ADDRESS}${ports}"
            ;;
        fixedip)
            echo "nat on ${TUNNEL_IF} inet from any to any -> ${B4_ADDRESS}"
            ;;
        *)
            echo "nat on ${TUNNEL_IF} inet from any to any -> (${TUNNEL_IF})"
            ;;
    esac
}

mss_rules() {
    # Clamp TCP MSS to what the tunnel can actually carry.
    #
    # Without this, a LAN client on a 1500-byte link advertises MSS 1460, the
    # far end sends 1500-byte segments, and they do not fit the tunnel. Recovery
    # depends on PMTUD, which fails whenever the path filters ICMP -- and enough
    # large providers do that the failure is common rather than exotic. The
    # symptom is the confusing one: handshakes succeed and connections then
    # stall, so the host looks reachable while nothing transfers.
    #
    # Clamping on the tunnel fixes it for every client without touching them.
    #
    # "match", never "pass". match applies the scrub and lets evaluation carry on
    # to the real ruleset; pass makes a filtering decision, and with "quick" it
    # short-circuits everything after it. This anchor previously used
    # "pass in quick ... all", which passed every inbound packet arriving on the
    # tunnel and silently disabled WAN filtering altogether: the firewall's
    # default deny never ran, port forwards worked without any accompanying
    # filter rule, and every service bound to 0.0.0.0 -- sshd, the web GUI,
    # AdGuard on :53, ntpd -- was reachable from the internet on the public
    # address. Observed in the wild as established inbound SSH sessions from
    # unknown hosts, and as the GUI insisting the interface had no rules while
    # traffic flowed through it regardless.
    echo "match out on ${TUNNEL_IF} all scrub (max-mss ${MSS_CLAMP})"
    echo "match in on ${TUNNEL_IF} all scrub (max-mss ${MSS_CLAMP})"
}

# Loaded on every run, also when NAT is off: an empty rule set clears whatever
# an earlier configuration left in the anchor.
if ! nat_rules | load_anchor nat; then
    logger -t dslite "WARNING: Failed to load NAT anchor, trying filter reload"
    configctl filter reload >/dev/null 2>&1
    sleep 1
    nat_rules | load_anchor nat || logger -t dslite "ERROR: NAT rules could not be loaded"
fi
mss_rules | load_anchor fw || logger -t dslite "ERROR: MSS rules could not be loaded"

# Drop any cached health result so the next status poll reflects the new tunnel.
[ "${ACTION}" = "check" ] || rm -f /var/run/dslite_health_cache

note "Tunnel configuration complete (mode: ${TUNNEL_MODE})"
exit 0
