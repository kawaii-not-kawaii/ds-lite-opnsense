#!/bin/sh
# Integration test for the tunnel scripts on a real FreeBSD kernel.
#
# DISPOSABLE MACHINE ONLY: replaces /conf/config.xml, the pf ruleset and the
# IPv4 default route. Never run it on a firewall.
#
# Needs FreeBSD 15 and: pkg install libxml2 python3 curl iperf3 ldns
#
#   host (the firewall)                      jail aftr (the provider)
#     epair0a  WAN, prefix only  <------->     epair0b, gif0, 1.1.1.1, 9.9.9.9,
#     gif0     built by the plugin             registration server
#     epair1a  LAN               <------->   jail lan   192.168.50.2
#     epair2a  VPN VLAN          <------->   jail vpn   10.30.0.2
set -u
[ "${DSLITE_TEST_DESTROYS_THIS_MACHINE:-}" = "yes" ] && [ ! -e /usr/local/opnsense/version/core ] || {
    echo "Disposable FreeBSD machine only. Set DSLITE_TEST_DESTROYS_THIS_MACHINE=yes to run."; exit 2; }

TESTS=$(cd "$(dirname "$0")" && pwd)
S="${TESTS}/../src/opnsense/scripts/OPNsense/dslite"
V4=203.0.113.74
AFTR=2404:9200:225:100::65
P1=2001:db8:1:df00; P2=2001:db8:2:aa00
REG=/tmp/dslite_reg.log
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi; }
yes_no() { if "$@" >/dev/null 2>&1; then echo yes; else echo no; fi; }

cleanup() {
    pkill -f fake_provider.py; pkill -f /usr/local/bin/dpinger; pkill iperf3
    for j in aftr lan vpn; do jail -R $j 2>/dev/null; done
    for i in gif0 epair0a epair1a epair2a; do ifconfig $i destroy 2>/dev/null; done
    rm -f /var/run/dslite_* /var/db/dslite_last_ce /tmp/epair0a_prefixv6 ${REG}
    route delete default; route delete -host 1.1.1.1; route delete -host 9.9.9.9
}
cleanup >/dev/null 2>&1
sleep 1

# --- topology
sysctl -q net.inet.ip.forwarding=1 net.inet6.ip6.forwarding=1 >/dev/null
for n in 0 1 2; do ifconfig epair$n create >/dev/null; done
for j in aftr lan vpn; do jail -c name=$j vnet persist path=/ allow.raw_sockets; done
ifconfig epair0b vnet aftr; ifconfig epair1b vnet lan; ifconfig epair2b vnet vpn
ifconfig epair0a inet6 fe80::1/64 -ifdisabled up
ifconfig epair1a inet 192.168.50.1/24 up; ifconfig epair2a inet 10.30.0.1/24 up
A="jexec aftr"
$A ifconfig lo0 up; $A ifconfig epair0b inet6 fe80::2/64 -ifdisabled up
$A ifconfig lo0 inet6 ${AFTR}/128 alias; $A ifconfig lo0 inet 1.1.1.1/32 alias; $A ifconfig lo0 inet 9.9.9.9/32 alias
$A sysctl -q net.inet6.ip6.forwarding=1 net.inet.ip.forwarding=1 >/dev/null
# On-link prefixes: FreeBSD ignores neighbour solicitations from anyone else.
$A ifconfig epair0b inet6 ${P1}::ffff/56 alias; $A ifconfig epair0b inet6 ${P2}::ffff/56 alias
$A ifconfig gif0 create; $A ifconfig gif0 mtu 1460; $A ifconfig gif0 noclamp
# Not a default route: router advertisements on the real network would replace it.
route -6 delete 2404:9200:225:100::/64 >/dev/null 2>&1; route -6 add 2404:9200:225:100::/64 fe80::2%epair0a >/dev/null
sleep 2   # duplicate address detection
for j in lan:192.168.50 vpn:10.30.0; do
    jexec ${j%%:*} ifconfig lo0 up
    n=1; [ ${j%%:*} = vpn ] && n=2
    jexec ${j%%:*} ifconfig epair${n}b inet ${j#*:}.2/24 up
    jexec ${j%%:*} route add default ${j#*:}.1 >/dev/null
done
# The provider sends our IPv4 to whichever CE is registered.
provider_ce() {
    $A ifconfig gif0 inet6 tunnel ${AFTR} "$1"
    $A ifconfig gif0 inet 198.51.100.1 ${V4} netmask 255.255.255.255 up
}
kldstat -qm pf || kldload pf
pfctl -q -e 2>/dev/null
pfctl -q -f - <<PF
nat-anchor "dslite/*"
block drop out quick on gif0 from 10.30.0.0/24 label "killswitch"
anchor "dslite/*"
pass
PF

# --- OPNsense stand-ins
mkdir -p /conf /usr/local/bin /usr/local/sbin
printf '#!/bin/sh\nwhile :; do sleep 60; done\n' > /usr/local/bin/dpinger
printf '#!/bin/sh\necho "$*" >> /tmp/dslite_pluginctl.log\n[ "$2" = monitor ] && /usr/sbin/daemon /usr/local/bin/dpinger -i TUNNEL_GW -B x\n' > /usr/local/sbin/pluginctl
chmod +x /usr/local/bin/dpinger /usr/local/sbin/pluginctl
conf() { # extra dslite settings; later ones win over the defaults
    cat > /conf/config.xml <<XML
<opnsense><interfaces><wan><if>epair0a</if></wan></interfaces><OPNsense>
<Gateways><gateway_item><interface>dslite</interface><ipprotocol>inet</ipprotocol><disabled>${GW_DISABLED:-0}</disabled>
<name>TUNNEL_GW</name><gateway>${V4}</gateway><monitor>9.9.9.9</monitor></gateway_item></Gateways>
<dslite><enabled>1</enabled><wan_interface>wan</wan_interface><tunnel_interface>gif0</tunnel_interface>
<mtu>1460</mtu><mss_clamp>1420</mss_clamp>$1</dslite></OPNsense></opnsense>
XML
}
URL="http://[${AFTR}]:8080/update"
FIXED="<mode>fixedip</mode><isp_profile>auto</isp_profile><fixedip_aftr>${AFTR}</fixedip_aftr><fixedip_v4>${V4}</fixedip_v4>
<fixedip_interface_id>00cb:0071:4a00:0000</fixedip_interface_id><fixedip_update_url>${URL}</fixedip_update_url>
<fixedip_auth_user>me</fixedip_auth_user><fixedip_auth_pass>p&amp;=&quot;\\x</fixedip_auth_pass><fixedip_allow_insecure>1</fixedip_allow_insecure>"
daemon -f -o /tmp/dslite_provider.out $A python3 "${TESTS}/fake_provider.py" ${AFTR} 8080 ${REG}
sleep 1
ifindex() { ifconfig -v gif0 >/dev/null 2>&1 && python3 -c 'import socket; print(socket.if_nametoindex("gif0"))'; }
regs() { wc -l < ${REG} 2>/dev/null | tr -d ' '; }
frags() { netstat -s -p ip6 | awk '/output datagrams fragmented/ {print $1}'; }
ping_lan() { jexec lan ping -c 1 -W 1000 "$@"; }

echo "== no prefix yet: fail without building anything"
conf "${FIXED}"
"$S/configure.sh" check; check "check without a prefix exits 1" $? 1
check "no tunnel built" "$(yes_no ifconfig gif0)" no

echo "== first start"
echo "${P1}::/56" > /tmp/epair0a_prefixv6
CE1=${P1}:cb:71:4a00:0; provider_ce ${CE1}
"$S/configure.sh"; check "configure exits 0" $? 0
check "CE address" "$(ifconfig gif0 | awk '/tunnel inet6/ {print $3}')" ${CE1}
check "registered once" "$(regs)" 1
check "registered from the CE" "$(awk '{print $1}' ${REG})" ${CE1}
check "credentials encoded" "$(awk '{print $2}' ${REG})" '/update?user=me&pass=p%26%3D%22%5Cx'
check "default route" "$(route -n get default | awk '/interface/ {print $2}')" gif0
check "monitor route" "$(route -n get 9.9.9.9 | awk '/destination|interface/ {printf "%s ", $2}')" "9.9.9.9 gif0 "
check "LAN reaches the internet" "$(yes_no ping_lan 1.1.1.1)" yes
check "dpinger started" "$(yes_no pgrep -f 'dpinger -i TUNNEL_GW ')" yes

echo "== a renewal that changes nothing does not touch traffic"
I1=$(ifindex); jexec lan ping -i 0.05 -c 200 1.1.1.1 > /tmp/dslite_ping.log & 
sleep 1; "$S/configure.sh"; "$S/configure.sh" check; "$S/prefix_update.sh"; wait
check "same interface" "$(ifindex)" "${I1}"
check "no ping lost" "$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' /tmp/dslite_ping.log)" 0.0
check "not registered again" "$(regs)" 1

echo "== upload is not fragmented"
$A iperf3 -s -D >/dev/null 2>&1; sleep 1
F=$(frags); jexec lan iperf3 -c 1.1.1.1 -t 3 | awk '/sender|receiver/ {print "     " $0}'
check "fragments with full-size packets" $(( $(frags) - F )) 0
conf "${FIXED}<full_size>0</full_size>"; "$S/configure.sh"; F=$(frags)
jexec lan iperf3 -c 1.1.1.1 -t 1 >/dev/null
check "setting off restores fragmentation" "$( [ $(( $(frags) - F )) -gt 100 ] && echo yes || echo no)" yes
check "same interface after toggling" "$(ifindex)" "${I1}"
conf "${FIXED}"; "$S/configure.sh"

echo "== NAT exclusion lets a kill switch see the VLAN"
check "VLAN leaks without it" "$(yes_no jexec vpn ping -c 1 -W 1000 1.1.1.1)" yes
conf "${FIXED}<nat_exclude>10.30.0.0/24,172.16.5.0/24</nat_exclude>"; "$S/configure.sh"
pfctl -q -F states
check "VLAN is blocked with it" "$(yes_no jexec vpn ping -c 1 -W 1000 1.1.1.1)" no
check "kill switch rule matched" "$(pfctl -sl | awk '/killswitch/ {print ($3 > 0)}')" 1
check "LAN still works" "$(yes_no ping_lan 1.1.1.1)" yes

echo "== new prefix from the provider"
echo "${P2}::/56" > /tmp/epair0a_prefixv6; CE2=${P2}:cb:71:4a00:0; provider_ce ${CE2}
"$S/configure.sh" check
check "tunnel moved" "$(ifconfig gif0 | awk '/tunnel inet6/ {print $3}')" ${CE2}
check "old alias gone" "$(ifconfig epair0a | grep -c ${CE1})" 0
check "registered the new address" "$(tail -1 ${REG} | awk '{print $1}')" ${CE2}
check "moved in place" "$(ifindex)" "${I1}"
check "LAN works again" "$(yes_no ping_lan 1.1.1.1)" yes

echo "== prefix disappears: keep the working tunnel"
mv /tmp/epair0a_prefixv6 /tmp/dslite_saved_prefix; rm -f /tmp/epair0a_prefixv6
"$S/configure.sh" check
check "tunnel kept" "$(ifconfig gif0 | awk '/tunnel inet6/ {print $3}')" ${CE2}
mv /tmp/dslite_saved_prefix /tmp/epair0a_prefixv6

echo "== self-repair"
ifconfig epair0a inet6 ${CE2} -alias; "$S/configure.sh" check
check "alias restored" "$(ifconfig epair0a | grep -c ${CE2})" 1
ifconfig gif0 destroy; "$S/configure.sh" check
check "destroyed tunnel rebuilt" "$(yes_no ping_lan 1.1.1.1)" yes
N=$(regs); $A ifconfig gif0 down; "$S/prefix_update.sh"; $A ifconfig gif0 up
check "dead tunnel registers again" "$(regs)" $((N + 1))

echo "== second WAN: do not steal its route, do not test it"
route delete default >/dev/null; route add default 10.30.0.2 >/dev/null
route add -host 1.1.1.1 10.30.0.2 >/dev/null
"$S/configure.sh"
check "failover route kept" "$(route -n get default | awk '/interface/ {print $2}')" epair2a
check "probe uses the tunnel's monitor" "$("$S/diagnostics.sh" | python3 -c 'import json,sys; c=json.load(sys.stdin)["checks"]["internet_v4"]; print(c["target"], c["status"])')" "9.9.9.9 ok"
route delete default >/dev/null; route delete -host 1.1.1.1 >/dev/null; "$S/configure.sh"

echo "== status"
"$S/status.sh" | python3 -c 'import json,sys; t=json.load(sys.stdin)["tunnel"]; print("    ", t["connectivity"], t["health_failures"], t["reason"])'
check "connected" "$("$S/status.sh" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tunnel"]["connectivity"])')" connected

echo "== NAT off clears the NAT rule, keeps the MSS clamp"
conf "${FIXED}<nat_enabled>0</nat_enabled>"; "$S/configure.sh"
check "NAT anchor" "$(pfctl -a dslite/nat -sn 2>/dev/null | wc -l | tr -d ' ')" 0
check "MSS anchor" "$(pfctl -a dslite/fw -sr 2>/dev/null | wc -l | tr -d ' ')" 2

echo "== manual stop is respected"
"$S/teardown.sh" stop; "$S/configure.sh" check; "$S/prefix_update.sh"
check "stays down" "$(yes_no ifconfig gif0)" no
check "alias removed" "$(ifconfig epair0a | grep -c ${CE2})" 0

echo "== somebody else's gif0 is left alone"
ifconfig gif0 create; ifconfig gif0 inet6 tunnel fe80::1%epair0a fe80::9%epair0a 2>/dev/null
conf "${FIXED}"; "$S/configure.sh"; check "refused" $? 1
check "not destroyed" "$(yes_no ifconfig gif0)" yes
ifconfig gif0 destroy

echo "== without an OPNsense gateway"
GW_DISABLED=1; route delete default >/dev/null 2>&1; conf "${FIXED}"; "$S/configure.sh"; "$S/configure.sh"
check "own default route" "$(route -n get default | awk '/interface/ {print $2}')" gif0
"$S/teardown.sh"; check "removed on teardown" "$(yes_no route -n get default)" no
GW_DISABLED=0

echo "== an address that was there first is never removed"
ifconfig epair0a inet6 ${CE2}/64; "$S/configure.sh"; "$S/teardown.sh"
check "kept" "$(ifconfig epair0a | grep -c ${CE2})" 1

echo "== Xpass: WAN address as source, pinned self-signed server"
openssl req -x509 -newkey rsa:2048 -nodes -keyout /tmp/x.key -out /tmp/x.pem -days 1 -subj /CN=wrong.name 2>/dev/null
PIN=sha256//$(openssl x509 -in /tmp/x.pem -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl base64)
daemon -f -o /tmp/dslite_provider.out $A python3 "${TESTS}/fake_provider.py" ${AFTR} 8443 ${REG} /tmp/x.pem /tmp/x.key; sleep 1
xpass() { conf "<mode>fixedip</mode><isp_profile>xpass</isp_profile><fixedip_aftr>${AFTR}</fixedip_aftr><fixedip_v4>${V4}</fixedip_v4>
<fixedip_update_url>https://[${AFTR}]:8443/u</fixedip_update_url><fixedip_auth_user>basic</fixedip_auth_user><fixedip_auth_pass>pw</fixedip_auth_pass>
<xpass_fqdn>a.example</xpass_fqdn><xpass_ddns_id>id</xpass_ddns_id><xpass_ddns_password>s&amp;t</xpass_ddns_password>$1"; }
N=$(regs); xpass ""; "$S/configure.sh"
check "unverifiable server gets nothing" "$(regs)" "${N}"
check "tunnel comes up anyway" "$(yes_no ping_lan 1.1.1.1)" yes
xpass "<xpass_server_pin>sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=</xpass_server_pin>"; "$S/configure.sh"
check "wrong pin gets nothing" "$(regs)" "${N}"
xpass "<xpass_server_pin>${PIN}</xpass_server_pin>"; "$S/configure.sh"
check "right pin registers" "$(tail -1 ${REG})" "${CE2} /u?d=a.example&p=s%26t&a=$(echo ${CE2} | sed 's/:/%3A/g')&u=id Basic $(printf basic:pw | openssl base64)"
"$S/prefix_update.sh"; check "cron refreshes it" "$(regs)" $((N + 2))

echo "== DS-Lite mode after Fixed IP"
ifconfig epair0a inet6 ${CE2} -alias
conf "<mode>dslite</mode><aftr_address>${AFTR}</aftr_address>"; "$S/configure.sh"
check "source is prefix::1" "$(ifconfig gif0 | awk '/tunnel inet6/ {print $3}')" ${P2}::1
check "RFC 6333 addresses" "$(ifconfig gif0 | awk '/inet / {print $2, $4}')" "192.0.0.2 192.0.0.1"
I=$(ifindex); "$S/configure.sh"; check "second run keeps it" "$(ifindex)" "${I}"

echo "== MAP-E loads its port set"
conf "<mode>mape</mode><mape_profile>ocn</mape_profile><mape_br>${AFTR}</mape_br><mape_rule_ipv6>2001:db8::/36</mape_rule_ipv6>
<mape_rule_ipv4>198.18.0.0/18</mape_rule_ipv4><mape_ea_length>20</mape_ea_length>"
"$S/configure.sh"; check "configure exits 0" $? 0
check "port set" "$(pfctl -a dslite/nat -sn 2>/dev/null | grep -o 'map-e-portset .*')" "map-e-portset 6/6/42"

cleanup >/dev/null 2>&1
[ ${fail} = 0 ] && echo "ALL OK" || echo "SOME TESTS FAILED"
exit ${fail}
