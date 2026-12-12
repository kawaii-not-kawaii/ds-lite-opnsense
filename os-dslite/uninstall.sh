#!/bin/sh

# OPNsense DS-Lite Plugin Uninstaller

set -e

echo "=== OPNsense DS-Lite Plugin Uninstaller ==="
echo ""

# Stop tunnel if running
echo "Stopping DS-Lite tunnel..."
configctl dslite stop 2>/dev/null || true

# Remove files
# Stop the tunnel while the script that knows what belongs to us still exists.
# It leaves any other gif interface and default route alone.
if [ -x /usr/local/opnsense/scripts/OPNsense/dslite/teardown.sh ]; then
    echo "Stopping the tunnel..."
    /usr/local/opnsense/scripts/OPNsense/dslite/teardown.sh stop || true
fi
rm -f /var/run/dslite_*

if pkg info -e os-dslite 2>/dev/null; then
    echo "Removing the os-dslite package..."
    pkg delete -y os-dslite
fi

echo "Removing plugin files..."
rm -rf /usr/local/opnsense/mvc/app/models/OPNsense/DSLite
rm -rf /usr/local/opnsense/mvc/app/controllers/OPNsense/DSLite
rm -rf /usr/local/opnsense/mvc/app/views/OPNsense/DSLite
rm -rf /usr/local/opnsense/scripts/OPNsense/dslite
rm -f /usr/local/opnsense/service/conf/actions.d/actions_dslite.conf
rm -f /usr/local/etc/inc/plugins.inc.d/dslite.inc
rm -f /usr/local/opnsense/www/js/widgets/DSLite.js
rm -f /usr/local/opnsense/www/js/widgets/Metadata/DSLite.xml

# Restart configd
echo "Restarting configd..."
service configd restart

# Flush caches
rm -rf /tmp/opnsense_*cache* 2>/dev/null
rm -f /tmp/dslite_*.conf 2>/dev/null

echo ""
echo "=== Uninstall complete ==="
echo "Log out and back into the web UI for menu changes to take effect."
echo "Note: DS-Lite config in /conf/config.xml was not removed."
echo ""
