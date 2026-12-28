#!/usr/bin/env bash
# Offline. Use only generated fixtures, replace network/service calls.
set -euo pipefail
umask 077
tmp=$(mktemp -d ./pnm-egress-test.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
sed -n '/^cat > .*PNM_EMBEDDED_V3_END/,/^PNM_EMBEDDED_V3_END$/{ /^cat >/d; /^PNM_EMBEDDED_V3_END$/d; p; }' "${1:-install-v3.sh}" > "$tmp/manager.sh"
export PROXY_WORK_DIR="$tmp/box"
source "$tmp/manager.sh"
ensure_dependencies(){ :; }
ensure_singbox(){ :; }
ensure_service(){ :; }
flock(){ :; }
validate_config(){ jq -e '.outbounds[0].tag=="direct"' "$1" >/dev/null; }
quota_sync(){ :; }
svc_restart(){ if [[ -f $tmp/fail ]]; then rm "$tmp/fail"; return 1; fi; }
refresh_subscriptions(){ :; }
prompt_read(){ IFS= read -r "$2"; }
ip(){ cat "$tmp/addrs"; }
curl(){
    [[ "$*" == *"--noproxy * --interface "* ]] || return 1
    case "$*" in
        *"--interface 10.0.0.1 "*) echo 1.1.1.1 ;;
        *"--interface 10.0.0.2 "*) echo "${P2:-8.8.8.8}" ;;
        *) return 1 ;;
    esac
}
cat > "$tmp/addrs" <<'ADDRESSES'
2: eth0    inet 10.0.0.1/24 brd 10.0.0.255 scope global eth0
2: eth0    inet 10.0.0.2/24 scope global secondary eth0:1
3: eth1    inet 10.0.0.2/24 scope global eth1
4: eth2    inet 10.0.0.3/24 scope global tentative eth2
ADDRESSES
[[ $(egress_addresses) == $'10.0.0.1\n10.0.0.2' ]]
prepare_workspace
a=pnm-vless-1111111111111111
b=pnm-socks-2222222222222222
jq -cn --arg a "$a" --arg b "$b" '{
  inbounds:[{type:"vless",tag:$a,listen_port:4000},{type:"socks",tag:$b,listen_port:4001},{type:"vmess",listen_port:4002}],
  outbounds:[{type:"direct",tag:"direct"},{type:"direct",tag:"unrelated"}],
  route:{rules:[{inbound:[$b],network:"udp",action:"reject"},{inbound:"old",action:"route",outbound:"unrelated"}],final:"direct"}
}' > "$CONFIG_FILE"
jq -cn --arg a "$a" --arg b "$b" '{nodes:{
  ($a):{name:"A",server:"example.com",quota_bytes:0,relays:[{server:"relay.example.com"}]},
  ($b):{name:"B",server:"example.com",quota_bytes:0}
}}' > "$META_FILE"
orig=$(read_current_config); meta=$(read_metadata)
before=$(external_config "$CONFIG_FILE" "$META_FILE")
same(){ [[ "$orig" == "$(read_current_config)" && "$meta" == "$(read_metadata)" ]]; }
reject(){ if "$@"; then echo "FAIL expected rejection: $1" >&2; exit 1; fi; }
patch(){ save_egress "$(read_current_config)" "$(read_metadata)" "$1"; }
reject interactive_egress <<<"3"
reject interactive_egress <<<"1 1"
reject interactive_egress <<<$'1\n99'
reject interactive_egress <<<$'1\n-1'
P2=garbage reject interactive_egress <<<$'2\n2\ny'
reject patch "{\"$a\":\"10.0.0.8\"}"
reject patch "{\"$a\":\"10.0.0.1\\n10.0.0.2\"}"
reject patch '{"old":"10.0.0.1"}'
P2=1.1.1.1 interactive_egress <<<$'1\n1\nn' 2>"$tmp/log"
grep -q '共用公网' "$tmp/log"
same
echo 'PASS local addresses, private NAT, duplicate exits, read-only, invalid inputs and cancellation'
interactive_egress <<<$'1 2\n1\n2\ny'
jq -e --arg a "$a" --arg b "$b" '
    (.outbounds|map(.inet4_bind_address))==[null,null,"10.0.0.2","10.0.0.1"] and
    (.route.rules|length)==8 and .route.rules[0].network=="udp" and
    .route.rules[2].ip_version==6 and .route.rules[3].strategy=="ipv4_only" and
    .route.rules[4].outbound==.outbounds[2].tag and .route.rules[7].outbound==.outbounds[3].tag and
    .route.rules[4].inbound==[$b] and .route.rules[7].inbound==[$a]' "$CONFIG_FILE" >/dev/null
[[ $meta == "$(jq 'del(.nodes[].egress_ipv4)' "$META_FILE")" ]]
[[ $before == "$(external_config "$CONFIG_FILE" "$META_FILE")" ]]
list_nodes | grep -q '10.0.0.2'
reject save_egress "$orig" "$meta" "{\"$a\":null}"
echo 'PASS per-node bind, rule order, stable metadata, stale edit and backup comparison'
cp "$CONFIG_FILE" "$tmp/both"
cp "$META_FILE" "$tmp/both-meta"
touch "$tmp/fail"
reject patch "{\"$a\":\"10.0.0.2\"}"
cmp "$CONFIG_FILE" "$tmp/both"
cmp "$META_FILE" "$tmp/both-meta"
echo 'PASS failed restart rolls back both files'
patch "{\"$a\":\"10.0.0.2\"}"
jq -e '(.route.rules|length)==8 and [.outbounds[]|.inet4_bind_address // empty]==["10.0.0.2","10.0.0.2"]' "$CONFIG_FILE" >/dev/null
delete_node_data "$b"
jq -e --arg b "$b" '(.outbounds|length)==3 and (.route.rules|length)==4 and all(..|strings;contains($b)|not)' "$CONFIG_FILE" >/dev/null
echo 'PASS switch and delete leave other outbound and rules intact'
cp "$tmp/both" "$CONFIG_FILE"
cp "$tmp/both-meta" "$META_FILE"
jq '.outbounds[2].bind_interface="special"' "$tmp/both" > "$CONFIG_FILE"
reject patch "{\"$b\":null}"
reject delete_node_data "$b"
reject external_config "$CONFIG_FILE" "$META_FILE"
cp "$tmp/both" "$CONFIG_FILE"
: > "$tmp/addrs"
interactive_egress <<<$'1 2\n0\n0\ny'
same
echo 'PASS refuse foreign edits and restore defaults even if addresses vanished'
jq '.route.rules += [{action:"route",outbound:"unrelated"}]' <<<"$orig" > "$CONFIG_FILE"
reject egress_config "$CONFIG_FILE" "$META_FILE" "{\"$a\":\"10.0.0.1\"}"
jq '.route.rules += [{inbound:["other"],invert:true,action:"route",outbound:"unrelated"}]' <<<"$orig" > "$CONFIG_FILE"
reject egress_config "$CONFIG_FILE" "$META_FILE" "{\"$a\":\"10.0.0.1\"}"
jq --arg a "$a" '.route.rules += [{inbound:[$a],ip_version:6,action:"reject"}]' <<<"$orig" > "$CONFIG_FILE"
reject egress_config "$CONFIG_FILE" "$META_FILE" "{\"$a\":\"10.0.0.1\"}"
jq '.outbounds=[]' <<<"$orig" > "$CONFIG_FILE"
reject egress_config "$CONFIG_FILE" "$META_FILE" "{\"$a\":\"10.0.0.1\"}"
jq --arg a "$a" '.outbounds+=[{type:"direct",tag:("pnm-out-"+$a)}]' <<<"$orig" > "$CONFIG_FILE"
reject egress_config "$CONFIG_FILE" "$META_FILE" "{\"$a\":\"10.0.0.1\"}"
echo 'PASS existing broad route, missing default and tag collision are protected'

if [[ -n "${2:-}" ]]; then
    first=pnm-socks-1111111111111111
    second=pnm-socks-2222222222222222
    jq -cn --arg a "$first" --arg b "$second" '{
      inbounds:([$a,$b] | map({type:"socks",tag:.,listen:"127.0.0.1",listen_port:1090})),
      outbounds:[{type:"direct",tag:"direct"}],
      route:{rules:([$a,$b] | map({inbound:[.],network:"udp",action:"reject"}))}}' > "$tmp/socks"
    jq -cn --arg a "$first" --arg b "$second" '{nodes:{($a):{},($b):{}}}' > "$tmp/meta"
    egress_config "$tmp/socks" "$tmp/meta" \
        "{\"$first\":\"127.0.0.1\",\"$second\":\"127.0.0.2\"}" > "$tmp/pair.json"
    "${PYTHON:-python3}" "$(dirname -- "$0")/test-loopback.py" "$2" "$tmp/pair.json"
fi
