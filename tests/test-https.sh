#!/usr/bin/env bash
# Linux & Git Bash. Offline only. All system files live in this test's temp dir.
set -euo pipefail
umask 077
file=${1:-install-v3.sh}
fixture=$(mktemp -d ./pnm-https-test.XXXXXXXX)
trap 'rm -rf -- "$fixture"' EXIT
sed -n '/^cat > .*PNM_EMBEDDED_V3_END/,/^PNM_EMBEDDED_V3_END$/{ /^cat >/d; /^PNM_EMBEDDED_V3_END$/d; p; }' "$file" |
  sed -e "s|/etc/|$fixture/etc/|g" -e "s|/var/|$fixture/var/|g" -e "s|/usr/local/|$fixture/local/|g" > "$fixture/manager.sh"
unset PROXY_WORK_DIR PROXY_MANAGER_PATH PROXY_SB_BIN PROXY_SHORTCUT_PATH
source "$fixture/manager.sh"
[[ "$IP_CA" == "$fixture/"* && "$IP_CONF" == "$fixture/"* && "$IP_UNIT" == "$fixture/"* && "$FEED_ROOT" == "$fixture/"* ]]
mkdir -p "$STATE_DIR" "${IP_CONF%/*}" "${IP_UNIT%/*}" "${MANAGER_PATH%/*}" "${IP_CA%/*}" "${IP_WEB%/*}"
cp "$fixture/manager.sh" "$MANAGER_PATH"
# Use an absolute cert path, without MSYS changing a JSON --arg to C:/...
IP_CA=$(cd "${IP_CA%/*}" && pwd)/pnm-ip-cert
export MSYS2_ARG_CONV_EXCL="$IP_CA"
cat > "$CONFIG_FILE" <<'CFG'
{"inbounds":[{"tag":"pnm-socks-1111111111111111","type":"socks","listen_port":31888,"users":[{"username":"demo","password":"fake"}]}]}
CFG
printf '%s\n' '{"nodes":{"pnm-socks-1111111111111111":{"server":"8.8.8.8","name":"test"}}}' > "$META_FILE"
ip=8.8.8.8
live="$IP_CA/config/live/pnm-$ip"
trace="$fixture/events"; : > "$trace"
reject(){ if "$@"; then echo "Unexpected success: $1" >&2; exit 1; fi; }
service_backend(){ echo systemd; }
egress_addresses(){ echo 8.8.8.8; }
detect_public_address(){ echo 1.1.1.1; }
feed_default_title(){ echo 'Lab'; }
acquire_lock(){ LOCK_HELD=1; }
port_in_use(){ [[ $1 == 18443 ]]; }
flock(){ :; }
sleep(){ :; }
# MSYS uses synthetic directory modes. Linux tests use the real stat.
case "$(uname -s)" in MINGW*|MSYS*) stat(){ if [[ $1 == -c && $2 == %a && $3 == "$IP_WEB"* ]]; then echo 755; else command stat "$@"; fi; } ;; esac
prompt_read(){ IFS= read -r "$2"; }
qr_prepare(){ :; }
qr_terminal(){ return 1; }
id(){ echo www-data; }
nginx(){ printf 'user www-data;\n%s\n' "${SITE:-}"; }
ipcert_install(){ :; }
systemctl(){
    case "$1" in
        cat) return 1 ;;
        daemon-reload) : ;;
        is-active|is-enabled) [[ "${!#}" == "$IP_TIMER" && -f $fixture/enabled ]] ;;
        enable) [[ "${FAIL:-}" != timer ]] || return 1; touch "$fixture/enabled" ;;
        disable) [[ "${FAIL:-}" != disable ]] || return 1; rm -f -- "$fixture/enabled" ;;
        show) if [[ "$4" == FragmentPath ]]; then printf '%s/%s\n' "${IP_UNIT%/*}" "$2"; fi ;;
        *) return 2 ;;
    esac
}
reload_feed(){
    echo reload >> "$trace"
    [[ "${FAIL:-}" != reload ]] || return 1
    if [[ -e $live/fullchain.pem && "${FAIL:-}" != stale ]]; then cp "$live/fullchain.pem" "$fixture/served"; fi
}
ipcert_served(){ cmp -s "$feed_cert" "$fixture/served"; }
curl(){
    [[ "${FAIL:-}" != challenge && "${!#}" == http://8.8.8.8/.well-known/acme-challenge/* ]] || return 1
    local u="${!#}"; cat "$IP_WEB/.well-known/acme-challenge/${u##*/}"
}
switch_release(){ mkdir -p "$1/current" && render_subscriptions "$CONFIG_FILE" "$META_FILE" "$1/current"; }
feed_clear_files(){ [[ "$FEED_ROOT" == "$fixture/"* ]] && rm -rf -- "$FEED_ROOT"; }
feed_probe(){ [[ "${FAIL:-}" != feed && -s "$FEED_ROOT/current/clash.yaml" && -s "$FEED_ROOT/current/sub.txt" ]] && ipcert_served; }
ipcert_verify(){ [[ -s "$2/fullchain.pem" ]]; }
ipcert_cb(){
    echo "$1" >> "$trace"
    case "$1" in
      certonly)
        [[ "$*" == *"--preferred-profile shortlived --ip-address 8.8.8.8 --cert-name pnm-8.8.8.8"* ]] || return 1
        [[ "${FAIL:-}" != sign ]] || return 1
        mkdir -p "$live"; echo original > "$live/fullchain.pem" ;;
      renew)
        [[ "$*" == *"--cert-name pnm-8.8.8.8"* ]] || return 1
        if [[ "${CHANGE:-}" == yes ]]; then echo new > "$live/fullchain.pem"; fi ;;
      *) return 1 ;;
    esac
}
# Local-only and invalid target cases must not issue a certificate.
reject ipcert_activate "10.0.0.1" 18444
reject ipcert_activate "8.8.8.8;echo bad" 18444
reject feed_quick 8.8.4.4 "" explicit </dev/null
feed_quick "$ip" '' ask <<<'n'
[[ ! -s "$trace" ]]
echo 'PASS private, malformed, changed and cancelled targets'
echo private > "$IP_CONF"
reject feed_quick "$ip" '' auto
[[ $(cat "$IP_CONF") == private ]]
rm "$IP_CONF"
SITE='server_name 8.8.8.8;' reject feed_quick "$ip" '' auto
[[ ! -e "$IP_CONF" ]]
for failure in challenge sign timer feed; do
    FAIL="$failure" reject feed_quick "$ip" '' auto 2> "$fixture/failure"
    case "$failure" in
        challenge) grep -q 'HTTP-01' "$fixture/failure" ;;
        sign) grep -q '签发或校验失败' "$fixture/failure" ;;
        timer) grep -q '定时器未就绪' "$fixture/failure" ;;
        feed) grep -q '未能全部通过本机检查' "$fixture/failure" ;;
    esac
    [[ ! -e "$IP_CONF" && ! -e "$IP_UNIT.timer" && ! -e "$IP_UNIT.service" && ! -e "$fixture/enabled" ]]
    if feed_present; then exit 1; fi
done
echo 'PASS foreign site protected and failed HTTP-01, CA, timer and file checks roll back'
feed_quick "$ip" '' auto
feed_owned
[[ "$feed_scheme" == https && "$feed_host" == "$ip" && "$feed_port" == 18444 && -e "$fixture/enabled" ]]
token=$feed_token
grep -q -- '--renew-ip-cert' "$IP_UNIT.service"
grep -q '00,06,12,18' "$IP_UNIT.timer"
prior=$(grep -c certonly "$trace")
feed_quick 1.1.1.1 '' auto
feed_owned
[[ "$feed_token" == "$token" && $(grep -c certonly "$trace") == "$prior" ]]
echo 'PASS default HTTPS, port fallback, enabled timer and stable token'
count=$(grep -c reload "$trace")
ipcert_renew
[[ $(grep -c reload "$trace") == "$count" ]]
old=$(cat "$IP_CA/loaded.sha256")
CHANGE=yes FAIL=stale reject ipcert_renew
[[ $(cat "$IP_CA/loaded.sha256") == "$old" ]]
ipcert_renew
[[ $(cat "$IP_CA/loaded.sha256") != "$old" && $(cat "$fixture/served") == new ]]
echo 'PASS unchanged renewal skips reload, stale server certificate retried'
FAIL=disable reject feed_disable
[[ -e "$IP_CA/cleanup" && ! -e "$FEED_STATE" ]]
feed_disable
[[ ! -e "$IP_CA/cleanup" && ! -e "$IP_UNIT.timer" && ! -e "$IP_CONF" && ! -e "$fixture/enabled" ]]
echo 'PASS interrupted shutdown retried without foreign file deletion'

# Verify explicit consent and the default create flow (no network or services).
(
 ensure_dependencies(){ :; }
 ask_server(){ SERVER_ADDRESS=8.8.8.8; }
 geo_target(){ echo 8.8.8.8; }
 geo_country(){ echo Lab; }
 find_free_port(){ echo 30999; }
 ensure_singbox(){ :; }
 ensure_service(){ :; }
 quota_enabled(){ return 1; }
 create_batch(){ echo CREATED >> "$trace"; }
 feed_quick(){ echo "PUBLISH $1 $3" >> "$trace"; }
 interactive_add triple <<<$'\n\n\n\n\n\n\n' >/dev/null
 grep -q '^PUBLISH 8.8.8.8 auto$' "$trace"
 interactive_add triple <<<$'\n\n\n\n\n\nl' >/dev/null
 interactive_add triple <<<$'\n\n\n\n\n\nn' >/dev/null
 [[ $(grep -c '^CREATED' "$trace") == 2 && $(grep -c '^PUBLISH ' "$trace") == 1 ]]
)
echo 'PASS create-batch HTTPS by default, local-only L and cancellation'
