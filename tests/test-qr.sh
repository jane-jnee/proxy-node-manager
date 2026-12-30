#!/usr/bin/env bash
# Offline fixtures only. Never execute the installer or a real QR renderer.
set -euo pipefail
umask 077
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/pnm-qr-test.XXXXXXXX")
trap 'rm -rf -- "$test_dir"' EXIT
installer=${1:-"$(dirname -- "$0")/install-v3.sh"}
sed -n '/^cat > .*PNM_EMBEDDED_V3_END/,/^PNM_EMBEDDED_V3_END$/{ /^cat >/d; /^PNM_EMBEDDED_V3_END$/d; p; }' "$installer" > "$test_dir/manager.sh"
export PROXY_WORK_DIR="$test_dir/box"
# shellcheck source=/dev/null
source "$test_dir/manager.sh"

fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
for fn in qr_payload qr_draw qr_nodes qr_terminal qr_render; do
    declare -F "$fn" >/dev/null || fail "missing $fn"
done

uuid=00000000-0000-4000-8000-000000000001
vless="vless://$uuid@node.example:443?encryption=none&security=reality&sni=example.org&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=0123456789abcdef&type=tcp&flow=xtls-rprx-vision#A%20B"
hy2='hysteria2://test%40pw@node.example:8443/?insecure=1&pinSHA256=AB%3ACD&sni=example.org#Test%20HY2'
vmess="vmess://$(printf '{"v":"2","ps":"test","add":"node.example","port":"8080","id":"%s","net":"ws","path":"/test"}' "$uuid" | base64 | tr -d '\r\n')"
ss='ss://YWVzLTEyOC1nY206dGVzdC1wYXNzd29yZA@node.example:8388#test'
socks='socks5://u:p@host:1080#A%20B'
socks_qr='socks://dTpwQGhvc3Q6MTA4MA==?remarks=A%20B'
socks6='socks5://demo:pw@[2001:db8::1]:1080#%E6%B5%8B%E8%AF%95'
socks6_qr='socks://ZGVtbzpwd0BbMjAwMTpkYjg6OjFdOjEwODA=?remarks=%E6%B5%8B%E8%AF%95'

check_payload() {
    # Compare files because command substitution strips trailing newlines.
    printf '%s' "$2" > "$test_dir/expected"
    qr_payload "$1" > "$test_dir/actual"
    cmp -s "$test_dir/expected" "$test_dir/actual" || fail "qr_payload ${1%%:*}"
}
for uri in "$vless" "$hy2" "$vmess" "$ss"; do
    check_payload "$uri" "$uri"
done
check_payload "$socks" "$socks_qr"
check_payload "$socks6" "$socks6_qr"
echo 'PASS node payloads, SOCKS credentials, padded Base64, encoded names and IPv6'

qr_terminal() { :; }
qr_render() {
    # A NUL marks each call, including calls with an empty input.
    if (( $# != 0 )); then printf 'unexpected argv\0'; fi
    cat
    printf '\0'
} >> "$test_dir/rendered"

sub='https://node.example/sub/fixture?format=base64&test=1'
printf '%s\0' "$sub" > "$test_dir/expected"
qr_draw 'Subscription' "$sub" > "$test_dir/display" 2>&1
cmp -s "$test_dir/expected" "$test_dir/rendered" || fail 'qr_draw must send exact bytes over stdin only'
echo 'PASS subscription URL passed to renderer on stdin with no trailing newline'

: > "$test_dir/rendered"
printf '%s\n' "$vless" "$socks" "$hy2" "$vmess" "$ss" "$socks6" > "$test_dir/nodes"
printf '%s\0' "$vless" "$socks_qr" "$hy2" "$vmess" "$ss" "$socks6_qr" > "$test_dir/expected"
qr_nodes < "$test_dir/nodes" > "$test_dir/display" 2>&1
cmp -s "$test_dir/expected" "$test_dir/rendered" || fail 'qr_nodes must render each line once in order'
echo 'PASS mixed node list, one render per node in input order'

qr_terminal() { return 1; }
: > "$test_dir/rendered"
{
    qr_draw 'Subscription' "$sub" || :
    qr_nodes < "$test_dir/nodes" || :
} > "$test_dir/display" 2>&1
[[ ! -s $test_dir/rendered && ! -s $test_dir/display ]] || fail 'non-terminal output or render attempted'
echo 'PASS silent when no terminal is available'
