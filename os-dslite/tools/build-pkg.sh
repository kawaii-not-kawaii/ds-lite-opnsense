#!/bin/sh

# Build a FreeBSD pkg for the DS-Lite / Fixed IP plugin from the local source tree.
# Intended to run on OPNsense / FreeBSD.
# (packaging ported from unchained-llc/os-ocnfixedip, BSD-2-Clause)

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_ROOT=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)
SRC_DIR="${PROJECT_ROOT}/src"

PKG_NAME="${PKG_NAME:-os-dslite}"
PKG_VERSION="${PKG_VERSION:-$(date +%Y.%m.%d.%H%M)}"
PKG_MAINTAINER="${PKG_MAINTAINER:-kawaii-not-kawaii@users.noreply.github.com}"
PKG_WWW="${PKG_WWW:-https://github.com/kawaii-not-kawaii/ds-lite-opnsense}"
PKG_ORIGIN="${PKG_ORIGIN:-net/os-dslite}"

# Metadata for /usr/local/opnsense/version/<bare>, see below.
PKG_BARE="${PKG_NAME#os-}"
PKG_TIER="${PKG_TIER:-4}"
PKG_ARCH="${PKG_ARCH:-$(uname -m)}"
# ABI follows the OPNsense release the package is built against. Read it from
# core's own metadata so a build on the target box is always self-consistent.
PKG_ABI="${PKG_ABI:-$(sed -n 's/.*"product_abi": *"\([^"]*\)".*/\1/p' \
    /usr/local/opnsense/version/core 2>/dev/null | head -1)}"
PKG_HASH="${PKG_HASH:-$(git -C "${PROJECT_ROOT}" rev-parse --short=9 HEAD 2>/dev/null || true)}"
PKG_HASH="${PKG_HASH:-undefined}"

if [ -z "${PKG_ABI}" ]; then
    echo "ERROR: could not determine product_abi. Set PKG_ABI explicitly." >&2
    exit 1
fi

WORK_DIR="${WORK_DIR:-${PROJECT_ROOT}/.pkgbuild}"
STAGE_DIR="${WORK_DIR}/stage"
META_DIR="${WORK_DIR}/meta"
OUT_DIR="${OUT_DIR:-${PROJECT_ROOT}/dist}"

if ! command -v pkg >/dev/null 2>&1; then
    echo "ERROR: pkg command not found. Run this on OPNsense/FreeBSD." >&2
    exit 1
fi

if [ ! -d "${SRC_DIR}/opnsense" ] || [ ! -d "${SRC_DIR}/etc" ]; then
    echo "ERROR: src tree not found at ${SRC_DIR}" >&2
    exit 1
fi

rm -rf "${WORK_DIR}"
mkdir -p "${STAGE_DIR}/usr/local/opnsense" "${STAGE_DIR}/usr/local/etc" "${META_DIR}" "${OUT_DIR}"

# Stage files exactly like install.sh destinations.
tar -C "${SRC_DIR}/opnsense" -cf - . | tar -C "${STAGE_DIR}/usr/local/opnsense" -xf -
tar -C "${SRC_DIR}/etc" -cf - . | tar -C "${STAGE_DIR}/usr/local/etc" -xf -

if [ -d "${STAGE_DIR}/usr/local/opnsense/scripts/OPNsense/dslite" ]; then
    find "${STAGE_DIR}/usr/local/opnsense/scripts/OPNsense/dslite" -type f -name "*.sh" -exec chmod 0555 {} \;
fi

# Plugin metadata. OPNsense does not discover plugins from the package database:
# firmware/register.php globs /usr/local/opnsense/version/* and reads each file as
# JSON, keying on product_id. Without this file the plugin is invisible to
# System > Firmware > Plugins, "Resolve plugin conflicts" will not register it,
# and a firmware upgrade has no record that it should be reinstalled -- which is
# exactly what happens to a plain file-copy install.
mkdir -p "${STAGE_DIR}/usr/local/opnsense/version"
cat > "${STAGE_DIR}/usr/local/opnsense/version/${PKG_BARE}" <<VERSION
{
    "product_abi": "${PKG_ABI}",
    "product_arch": "${PKG_ARCH}",
    "product_conflicts": "${PKG_NAME}-devel",
    "product_email": "${PKG_MAINTAINER}",
    "product_hash": "${PKG_HASH}",
    "product_id": "${PKG_NAME}",
    "product_name": "${PKG_BARE}",
    "product_tier": "${PKG_TIER}",
    "product_version": "${PKG_VERSION}",
    "product_website": "${PKG_WWW}"
}
VERSION

# Build plist from staged files/links. The parentheses are load-bearing: without
# them the implicit -print binds only to the last term on some find(1)s.
(
    cd "${STAGE_DIR}"
    find usr/local \( -type f -o -type l \) -print | sort
) > "${META_DIR}/plist"

cat > "${META_DIR}/manifest.ucl" <<UCL
name: "${PKG_NAME}"
version: "${PKG_VERSION}"
origin: "${PKG_ORIGIN}"
comment: "DS-Lite / Fixed IP (IPv4-over-IPv6) plugin for OPNsense"
maintainer: "${PKG_MAINTAINER}"
www: "${PKG_WWW}"
prefix: "/"
licenses: [ "BSD2CLAUSE" ]
desc: <<EOD
DS-Lite and Fixed IP (IPIP) IPv4-over-IPv6 plugin for OPNsense.
Provides tunnel configuration, health status, diagnostics, API, and dashboard widget
for Japanese IPoE ISPs (transix, xpass, v6 connect, and Fixed IP services).
EOD
categories: [ "net" ]
scripts: {
  post-install: <<EOD
#!/bin/sh
service configd restart >/dev/null 2>&1 || true
rm -rf /tmp/opnsense_*cache* >/dev/null 2>&1 || true

# No gif0 is pre-created here. Creating one on a box where the plugin is
# disabled would claim an interface name that may belong to another consumer,
# and would make it impossible to tell our tunnel apart from theirs later.

# Apply the configuration when the plugin is enabled. Versions before 2026.12
# stop the tunnel while they are being replaced, so after upgrading from one of
# those this is also what brings it back. A disabled plugin is left
# alone: configure.sh tears down instead of starting.
if /usr/local/bin/xmllint --xpath "string(//OPNsense/dslite/enabled)" /conf/config.xml 2>/dev/null | grep -q '^1\$'; then
  attempt=0
  while [ \$attempt -lt 15 ]; do
    if /usr/local/sbin/configctl -d dslite configure >/dev/null 2>&1; then
      break
    fi
    attempt=\$((attempt + 1))
    sleep 2
  done
fi
EOD

  pre-deinstall: <<EOD
#!/bin/sh
# pkg sets PKG_UPGRADE when this version is being replaced by another. The new
# one picks the running tunnel up where it is, so an upgrade costs no downtime.
[ -n "\${PKG_UPGRADE:-}" ] && exit 0

# teardown.sh only removes a default route and a gif interface it can prove it
# created, so this is safe on a box where DS-Lite was never configured.
configctl dslite stop >/dev/null 2>&1 || true

# Drop runtime state.
rm -f /var/run/dslite_* >/dev/null 2>&1 || true
EOD
  post-deinstall: <<EOD
#!/bin/sh
service configd restart >/dev/null 2>&1 || true
rm -rf /tmp/opnsense_*cache* >/dev/null 2>&1 || true
EOD
}
UCL

pkg create \
    -M "${META_DIR}/manifest.ucl" \
    -r "${STAGE_DIR}" \
    -p "${META_DIR}/plist" \
    -o "${OUT_DIR}"

echo ""
echo "Package output directory: ${OUT_DIR}"
ls -1 "${OUT_DIR}" | sed 's/^/  - /'
