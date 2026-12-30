#!/usr/bin/env bash
# Standalone Linux installer and update entry. Works from a file or bash <(...).
# Based on jane-jnee/proxy-node-manager and dabadabader/install.
set -uo pipefail
umask 077
temp=$(mktemp -d "${TMPDIR:-/tmp}/pnm.XXXXXXXX") || exit 1
trap 'rm -f -- "$temp/manager.sh"; rmdir -- "$temp" 2>/dev/null || true' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cat > "$temp/manager.sh" <<'PNM_EMBEDDED_V3_END' || exit 1
#!/usr/bin/env bash
# Customized from dabadabader/install: advertising removed; independent nodes.
# Run on your own Linux server. Sourcing this file performs no installation.

MANAGER_VERSION='3.4.0'
WORK_DIR="${PROXY_WORK_DIR:-/etc/sing-box}"
CONFIG_FILE="${WORK_DIR}/config.json"
STATE_DIR="${WORK_DIR}/node-manager"
META_FILE="${STATE_DIR}/nodes.json"
BACKUP_DIR="${STATE_DIR}/backups"
SB_BIN="${PROXY_SB_BIN:-${WORK_DIR}/sing-box}"
DEFAULT_SB_VERSION='1.14.9'
DEFAULT_SNI='addons.mozilla.org'
MANAGER_PATH="${PROXY_MANAGER_PATH:-/usr/local/lib/proxy-node-manager/manager.sh}"
SHORTCUT_PATH="${PROXY_SHORTCUT_PATH:-/usr/local/bin/menu}"
LOCK_HELD=0

ok() { printf '%s\n' "$*" >&2; }
warn() { printf '提示：%s\n' "$*" >&2; }
err() { printf '错误：%s\n' "$*" >&2; }
# read is passed the caller's variable name, intentionally by reference.
# shellcheck disable=SC2229
prompt_read() {
    local prompt="$1" destination="$2"
    if [[ -t 0 ]]; then
        IFS= read -r -p "$prompt" "$destination"
    elif { : </dev/tty; } 2>/dev/null; then
        IFS= read -r -p "$prompt" "$destination" </dev/tty
    else
        IFS= read -r "$destination"
    fi

}

prepare_workspace() {
    umask 077
    local checked
    for checked in "$WORK_DIR" "$STATE_DIR" "$BACKUP_DIR" "$CONFIG_FILE" "$META_FILE" "$STATE_DIR/manager.lock" "$TRAFFIC_FILE" "$TRAFFIC_ENABLED"; do
        [[ ! -L "$checked" ]] || { err "拒绝通过符号链接写入 $checked"; return 1; }
    done
    mkdir -p -- "$WORK_DIR" "$STATE_DIR" "$BACKUP_DIR" || return 1
    chmod 700 -- "$STATE_DIR" "$BACKUP_DIR" || return 1
    if [[ ! -e "$META_FILE" ]]; then
        if [[ -e "$CONFIG_FILE" ]] && ! jq -e '
          all(.inbounds[]?; ((.tag // "")|test("^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[0-9a-f]{16}$")|not))' "$CONFIG_FILE" >/dev/null; then
            err '配置仍有本工具节点，但节点记录丢失或配置不可读。请从备份恢复配套记录。'
            return 1
        fi
        ( set -C; printf '{"nodes":{}}\n' > "$META_FILE" ) 2>/dev/null || [[ -f "$META_FILE" ]] || return 1
    fi
    jq -e 'type == "object" and (.nodes | type == "object")' "$META_FILE" >/dev/null || {
        err "节点名称记录无效，保留原文件：$META_FILE"; return 1;
    }
}

# Check only while locked. Config and metadata are committed by separate renames.
managed_pairs_valid() {
    local cfg=${1:-$CONFIG_FILE} meta=${2:-$META_FILE}
    if [[ ! -e "$cfg" ]]; then
        jq -e '.nodes=={}' "$meta" >/dev/null || { err '已有节点记录，主配置却丢失。请恢复备份。'; return 1; }
        return 0
    fi
    jq -e --slurpfile m "$meta" '
        ($m|length)==1 and ($m[0].nodes|type=="object") and
        ([.inbounds[]? | select((.tag // "")|test("^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[0-9a-f]{16}$"))] as $managed |
        ([$managed[].tag]|sort)==($m[0].nodes|keys) and
        all($managed[]; . as $i |
            (.tag|startswith("pnm-"+$i.type+"-")) and
            ($m[0].nodes[$i.tag]|type=="object") and
            (($m[0].nodes[$i.tag].quota_bytes // 0)|type=="number" and .>=0 and .==floor and .<=1000000000000000)))' "$cfg" >/dev/null || {
        err '配置与节点记录不匹配，停止修改以保护流量规则。请核对 config.json 和 nodes.json。'; return 1;
    }
}

acquire_lock() {
    [[ "$LOCK_HELD" == 1 ]] && return 0
    prepare_workspace || return 1
    command -v flock >/dev/null || { err '缺少 flock，请先安装依赖。'; return 1; }
    exec 9>"$STATE_DIR/manager.lock" || return 1
    # Foreground operations wait out the quota daemon's short snapshots.
    # The daemon keeps its separate nonblocking lock and skips busy ticks.
    flock -w 15 9 || { err '等待配置锁超时（15 秒）；其他操作仍在修改配置，请稍后重试。'; return 1; }
    LOCK_HELD=1
    managed_pairs_valid
}

read_current_config() {
    if [[ -e "$CONFIG_FILE" ]]; then
        jq -e 'if type == "object" and ((.inbounds // []) | type == "array") then . else error("invalid config") end' "$CONFIG_FILE"
        return
    fi
    local fragments=()
    shopt -s nullglob
    fragments=("$WORK_DIR"/conf/*.json)
    shopt -u nullglob
    if ((${#fragments[@]})); then
        err '发现旧配置分片，但 config.json 不存在。请先恢复完整配置；本工具不会猜测合并或删除旧分片。'
        return 1
    fi
    printf '%s\n' '{"log":{"level":"info"},"outbounds":[{"type":"direct","tag":"direct"}],"inbounds":[]}'
}

read_metadata() {
    if [[ -e "$META_FILE" ]]; then jq -e . "$META_FILE"; else printf '{"nodes":{}}\n'; fi
}

random_hex() { openssl rand -hex "${1:-8}"; }
new_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        local r; r=$(random_hex 16) || return 1
        printf '%s-%s-4%s-a%s-%s\n' "${r:0:8}" "${r:8:4}" "${r:13:3}" "${r:17:3}" "${r:20:12}"
    fi
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{3,4}$ ]] && ((10#$1 >= 1024 && 10#$1 <= 65535)); }
valid_server() {
    # Defined in the link module; use identical validation before committing.
    _links_server "$1" >/dev/null 2>&1
}
valid_sni() { _links_valid_hostname "$1" && [[ ! "$1" =~ ^[0-9.]+$ ]]; }
valid_uuid() { [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; }

port_in_use() {
    local port="$1" ignore_tag="${2:-}" config
    config=$(read_current_config) || return 0
    if jq -e --argjson p "$port" --arg tag "$ignore_tag" \
        'any(.inbounds[]?; .listen_port == $p and (($tag == "") or .tag != $tag))' <<<"$config" >/dev/null; then
        return 0
    fi
    if command -v ss >/dev/null; then
        # Test both TCP/UDP listeners, not a substring such as 1080 matching 11080.
        ss -H -lntu 2>/dev/null | awk -v p="$port" '{n=split($5,a,":"); if(a[n]==p) found=1} END {exit !found}' && return 0
    fi
    return 1
}

find_free_port() {
    local port="${1:-$((RANDOM + 10000))}" attempts=0
    while ((attempts < 64512)); do
        if valid_port "$port" && ! port_in_use "$port"; then printf '%s\n' "$port"; return 0; fi
        port=$((port + 1)); ((port > 65535)) && port=1024
        attempts=$((attempts + 1))
    done
    err '未找到空闲端口。'; return 1
}

validate_config() {
    local candidate="$1"
    jq -e 'type == "object" and ((.inbounds // []) | type == "array")' "$candidate" >/dev/null || return 1
    [[ -x "$SB_BIN" ]] || { err "缺少 sing-box 主程序：$SB_BIN"; return 1; }
    if [[ ${PNM_PACKAGE:-0} == 1 ]]; then
        # Validate just the candidate under the package's real working directory.
        "$SB_BIN" -D /var/lib/sing-box -c "$candidate" check
    else
        (cd "$WORK_DIR" && "$SB_BIN" check -c "$candidate")
    fi
}

restore_transaction() {
    local backup="$1" had_config="$2" config_temp='' meta_temp
    meta_temp=$(mktemp "$STATE_DIR/restore-meta.XXXXXX") || return 1
    if ! cp -p -- "$backup/nodes.json" "$meta_temp"; then rm -f -- "$meta_temp"; return 1; fi
    if ((had_config)); then
        config_temp=$(mktemp "$WORK_DIR/.restore-config.XXXXXX") || { rm -f -- "$meta_temp"; return 1; }
        if ! cp -p -- "$backup/config.json" "$config_temp"; then rm -f -- "$meta_temp" "$config_temp"; return 1; fi
        if ! mv -f -- "$config_temp" "$CONFIG_FILE"; then rm -f -- "$meta_temp" "$config_temp"; return 1; fi
    elif ! rm -f -- "$CONFIG_FILE"; then
        rm -f -- "$meta_temp"; return 1
    fi
    if ! mv -f -- "$meta_temp" "$META_FILE"; then rm -f -- "$meta_temp"; return 1; fi
}

recover_candidate() {
    local backup="$1" had_config="$2"
    if ! restore_transaction "$backup" "$had_config"; then
        svc_stop || true
        err "无法完整恢复配置，已尝试停止服务；请从备份恢复：$backup"
        return 1
    fi
    if quota_enabled && ! quota_sync; then
        svc_stop || true
        err "原配置已恢复，但流量规则恢复失败，已尝试停止代理；备份：$backup"
        return 1
    fi
    if ((had_config)); then
        svc_restart || { warn "原配置已恢复，但服务未启动；备份：$backup"; return 1; }
    else
        svc_stop || true
    fi
}

apply_candidate() {
    local candidate="$1" meta_candidate="$2" backup had_config=0
    prepare_workspace || return 1
    jq -e 'type == "object" and (.nodes | type == "object")' "$meta_candidate" >/dev/null || return 1
    managed_pairs_valid "$candidate" "$meta_candidate" && validate_config "$candidate" || { err '候选配置校验失败，原配置未改动。'; return 1; }
    if ! quota_enabled && ! jq -e 'all(.nodes[]; (.quota_bytes // 0)==0)' "$meta_candidate" >/dev/null; then
        err '配置包含限额但流量服务尚未启用，请从流量管理恢复。'; return 1
    fi
    if quota_enabled; then
        quota_service_ready && quota_snapshot || { err '流量服务未就绪，原配置未改动。'; return 1; }
    fi
    backup=$(mktemp -d "$BACKUP_DIR/transaction-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
    if [[ -e "$CONFIG_FILE" ]]; then
        cp -p -- "$CONFIG_FILE" "$backup/config.json" || return 1
        had_config=1
    fi
    cp -p -- "$META_FILE" "$backup/nodes.json" || return 1
    chmod 600 -- "$candidate" "$meta_candidate" || return 1
    # Do not leave the old listener serving on a port whose quota rules changed.
    if quota_enabled; then
        svc_stop || return 1
        local kernel
        if ! kernel=$(quota_read_kernel) || ! quota_guard "$kernel" || ! quota_snapshot; then
            recover_candidate "$backup" "$had_config" || true
            return 1
        fi
    fi
    if ! mv -f -- "$candidate" "$CONFIG_FILE" || ! mv -f -- "$meta_candidate" "$META_FILE"; then
        recover_candidate "$backup" "$had_config" || true
        return 1
    fi
    if quota_sync && svc_restart && refresh_subscriptions; then
        ok "配置已生效。回滚备份：$backup"
        return 0
    fi
    err '配置或流量规则未成功生效，正在恢复本次修改前的配置。'
    recover_candidate "$backup" "$had_config" || true
    return 1
}

build_inbound() {
    local protocol="$1" tag="$2" port="$3" credential="$4" sni="${5:-}" private="${6:-}" shortid="${7:-}"
    valid_port "$port" || { err '端口应在 1024–65535。'; return 1; }
    case "$protocol" in
        vless)
            valid_uuid "$credential" && valid_sni "$sni" && [[ "$private" =~ ^[A-Za-z0-9_-]{43}$ && "$shortid" =~ ^[0-9a-fA-F]{16}$ ]] || {
                err 'VLESS UUID、SNI 或 Reality 密钥参数无效。'; return 1;
            }
            printf '%s\n' "$credential" "$private" "$shortid" | jq -Rcn --arg tag "$tag" --argjson port "$port" --arg sni "$sni" \
              'input as $uuid | input as $private | input as $sid | {type:"vless",tag:$tag,listen:"::",listen_port:$port,users:[{uuid:$uuid}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$private,short_id:[$sid]}}}'
            ;;
        vmess)
            valid_uuid "$credential" || { err 'VMess UUID 无效。'; return 1; }
            printf '%s\n' "$credential" | jq -Rc --arg tag "$tag" --argjson port "$port" \
              '. as $uuid | {type:"vmess",tag:$tag,listen:"::",listen_port:$port,users:[{uuid:$uuid}],transport:{type:"ws",path:("/"+$uuid+"-vmess")}}'
            ;;
        shadowsocks)
            [[ ${#credential} -ge 12 ]] || { err 'Shadowsocks 密码至少 12 位。'; return 1; }
            printf '%s\n' "$credential" | jq -Rc --arg tag "$tag" --argjson port "$port" \
              '. as $password | {type:"shadowsocks",tag:$tag,listen:"::",listen_port:$port,method:"aes-128-gcm",password:$password}'
            ;;
        hysteria2)
            [[ ${#credential} -ge 16 ]] || return 1
            make_hy2_inbound "$tag" "$port" "$credential" "$8"
            ;;
        socks)
            [[ ${#credential} -ge 16 ]] || return 1
            printf '%s\n' "$credential" | jq -Rc --arg tag "$tag" --argjson port "$port" --arg user "u${tag##*-}" \
              '{type:"socks",tag:$tag,listen:"::",listen_port:$port,users:[{username:$user,password:.}]}'
            ;;
        *) err '不支持的节点协议。'; return 1 ;;
    esac
}

# Each managed inbound owns its credentials and listening port.
hy2_fingerprint() {
    local fingerprint
    fingerprint=$(openssl x509 -in "$1" -noout -fingerprint -sha256) || return 1
    fingerprint=${fingerprint#*=}
    fingerprint=${fingerprint%$'\r'}
    [[ "$fingerprint" =~ ^([0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}$ ]] || return 1
    printf '%s\n' "${fingerprint^^}"
}

make_hy2_inbound() {
    local tag="$1" port="$2" password="$3" server="$4" san dir
    server=$(_links_server "$server") || return 1
    if [[ "$server" == *:* ]] || _links_valid_ipv4 "$server"; then san="IP:$server"; else san="DNS:$server"; fi
    # Immutable paths keep transaction backups usable after credential rotation or deletion.
    dir="$STATE_DIR/tls/$tag"
    [[ "$tag" =~ ^pnm-hysteria2-[0-9a-f]{16}$ && ! -L "$STATE_DIR/tls" ]] || return 1
    mkdir -p "$STATE_DIR/tls" && mkdir -m 700 "$dir" || return 1
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -days 3650 -sha256 -keyout "$dir/key.pem" -out "$dir/cert.pem" \
        -subj '/CN=pnm-hysteria2' -addext "subjectAltName=$san" || return 1
    chmod 600 "$dir/key.pem" "$dir/cert.pem" && hy2_fingerprint "$dir/cert.pem" >/dev/null || return 1
    printf '%s\n' "$password" | jq -Rc --arg tag "$tag" --argjson port "$port" --arg server "$server" --arg dir "$dir" \
       '{type:"hysteria2",tag:$tag,listen:"::",listen_port:$port,users:[{name:$tag,password:.}],
         tls:{enabled:true,server_name:$server,certificate_path:($dir+"/cert.pem"),key_path:($dir+"/key.pem")}}'
}

# Send only a validated public literal to Country.is. Never send a DNS name,
# subscription, UUID or credentials, and never contact a user-supplied endpoint.
geo_public_ip() {
    local ip=$1 a b c d
    if _links_valid_ipv4 "$ip"; then
        IFS=. read -r a b c d <<<"$ip"
        ((a > 0 && a < 224 && a != 10 && a != 127 &&
          !(a == 100 && b >= 64 && b <= 127) && !(a == 169 && b == 254) &&
          !(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168) &&
          !(a == 192 && b == 0 && (c == 0 || c == 2)) &&
          !(a == 192 && b == 88 && c == 99) && !(a == 198 && (b == 18 || b == 19)) &&
          !(a == 198 && b == 51 && c == 100) && !(a == 203 && b == 0 && c == 113)))
    else
        _links_valid_ipv6 "$ip" && [[ $ip =~ ^[23][a-fA-F0-9]{3}: &&
            ! ${ip,,} =~ ^(2001:0?db8:|3fff:0{0,3}[0-9a-f]?:) ]]
    fi
}

# Use the address confirmed for this node. A domain may resolve to a CDN;
# use this server's detected egress IP in that case, without disclosing the domain.
geo_target() {
    local host fallback=${2:-}
    host=$(_links_server "$1") || return 1
    if ! _links_valid_ipv4 "$host" && [[ $host != *:* ]]; then
        [[ -n "$fallback" ]] || return 1
        host=$fallback
        warn "使用本机公网出口 IP $host 识别域名节点。"
    fi
    geo_public_ip "$host" || return 1
    printf '%s\n' "$host"
}

geo_country() (
    set -o pipefail
    local ip=$1
    geo_public_ip "$ip" || return 1
    # Region names are local (zh-CN). Only a known two-letter code can become
    # a label. jq constructs the flag directly, even with LC_ALL=C.
    curl -q -gfsS --proto '=https' --connect-timeout 2 --max-time 4 --max-filesize 4096 \
        "https://api.country.is/$ip" 2>/dev/null |
    jq -ers --arg ip "$ip" '
        def regions: {
          "AD":"安道尔", "AE":"阿拉伯联合酋长国", "AF":"阿富汗", "AG":"安提瓜和巴布达", "AI":"安圭拉",
          "AL":"阿尔巴尼亚", "AM":"亚美尼亚", "AO":"安哥拉", "AQ":"南极洲", "AR":"阿根廷",
          "AS":"美属萨摩亚", "AT":"奥地利", "AU":"澳大利亚", "AW":"阿鲁巴", "AX":"奥兰群岛",
          "AZ":"阿塞拜疆", "BA":"波斯尼亚和黑塞哥维那", "BB":"巴巴多斯", "BD":"孟加拉国", "BE":"比利时",
          "BF":"布基纳法索", "BG":"保加利亚", "BH":"巴林", "BI":"布隆迪", "BJ":"贝宁",
          "BL":"圣巴泰勒米", "BM":"百慕大", "BN":"文莱", "BO":"玻利维亚", "BQ":"荷属加勒比区",
          "BR":"巴西", "BS":"巴哈马", "BT":"不丹", "BV":"布韦岛", "BW":"博茨瓦纳",
          "BY":"白俄罗斯", "BZ":"伯利兹", "CA":"加拿大", "CC":"科科斯（基林）群岛", "CD":"刚果（金）",
          "CF":"中非共和国", "CG":"刚果（布）", "CH":"瑞士", "CI":"科特迪瓦", "CK":"库克群岛",
          "CL":"智利", "CM":"喀麦隆", "CN":"中国", "CO":"哥伦比亚", "CR":"哥斯达黎加",
          "CU":"古巴", "CV":"佛得角", "CW":"库拉索", "CX":"圣诞岛", "CY":"塞浦路斯",
          "CZ":"捷克", "DE":"德国", "DJ":"吉布提", "DK":"丹麦", "DM":"多米尼克",
          "DO":"多米尼加共和国", "DZ":"阿尔及利亚", "EC":"厄瓜多尔", "EE":"爱沙尼亚", "EG":"埃及",
          "EH":"西撒哈拉", "ER":"厄立特里亚", "ES":"西班牙", "ET":"埃塞俄比亚", "FI":"芬兰",
          "FJ":"斐济", "FK":"福克兰群岛（马尔维纳斯群岛）", "FM":"密克罗尼西亚", "FO":"法罗群岛", "FR":"法国",
          "GA":"加蓬", "GB":"英国", "GD":"格林纳达", "GE":"格鲁吉亚", "GF":"法属圭亚那",
          "GG":"根西岛", "GH":"加纳", "GI":"直布罗陀", "GL":"格陵兰", "GM":"冈比亚",
          "GN":"几内亚", "GP":"瓜德罗普", "GQ":"赤道几内亚", "GR":"希腊", "GS":"南乔治亚和南桑威奇群岛",
          "GT":"危地马拉", "GU":"关岛", "GW":"几内亚比绍", "GY":"圭亚那", "HK":"香港",
          "HM":"赫德岛和麦克唐纳群岛", "HN":"洪都拉斯", "HR":"克罗地亚", "HT":"海地", "HU":"匈牙利",
          "ID":"印度尼西亚", "IE":"爱尔兰", "IL":"以色列", "IM":"马恩岛", "IN":"印度",
          "IO":"英属印度洋领地", "IQ":"伊拉克", "IR":"伊朗", "IS":"冰岛", "IT":"意大利",
          "JE":"泽西岛", "JM":"牙买加", "JO":"约旦", "JP":"日本", "KE":"肯尼亚",
          "KG":"吉尔吉斯斯坦", "KH":"柬埔寨", "KI":"基里巴斯", "KM":"科摩罗", "KN":"圣基茨和尼维斯",
          "KP":"朝鲜", "KR":"韩国", "KW":"科威特", "KY":"开曼群岛", "KZ":"哈萨克斯坦",
          "LA":"老挝", "LB":"黎巴嫩", "LC":"圣卢西亚", "LI":"列支敦士登", "LK":"斯里兰卡",
          "LR":"利比里亚", "LS":"莱索托", "LT":"立陶宛", "LU":"卢森堡", "LV":"拉脱维亚",
          "LY":"利比亚", "MA":"摩洛哥", "MC":"摩纳哥", "MD":"摩尔多瓦", "ME":"黑山",
          "MF":"法属圣马丁", "MG":"马达加斯加", "MH":"马绍尔群岛", "MK":"北马其顿", "ML":"马里",
          "MM":"缅甸", "MN":"蒙古", "MO":"澳门", "MP":"北马里亚纳群岛", "MQ":"马提尼克",
          "MR":"毛里塔尼亚", "MS":"蒙特塞拉特", "MT":"马耳他", "MU":"毛里求斯", "MV":"马尔代夫",
          "MW":"马拉维", "MX":"墨西哥", "MY":"马来西亚", "MZ":"莫桑比克", "NA":"纳米比亚",
          "NC":"新喀里多尼亚", "NE":"尼日尔", "NF":"诺福克岛", "NG":"尼日利亚", "NI":"尼加拉瓜",
          "NL":"荷兰", "NO":"挪威", "NP":"尼泊尔", "NR":"瑙鲁", "NU":"纽埃",
          "NZ":"新西兰", "OM":"阿曼", "PA":"巴拿马", "PE":"秘鲁", "PF":"法属波利尼西亚",
          "PG":"巴布亚新几内亚", "PH":"菲律宾", "PK":"巴基斯坦", "PL":"波兰", "PM":"圣皮埃尔和密克隆群岛",
          "PN":"皮特凯恩群岛", "PR":"波多黎各", "PS":"巴勒斯坦", "PT":"葡萄牙", "PW":"帕劳",
          "PY":"巴拉圭", "QA":"卡塔尔", "RE":"留尼汪", "RO":"罗马尼亚", "RS":"塞尔维亚",
          "RU":"俄罗斯", "RW":"卢旺达", "SA":"沙特阿拉伯", "SB":"所罗门群岛", "SC":"塞舌尔",
          "SD":"苏丹", "SE":"瑞典", "SG":"新加坡", "SH":"圣赫勒拿", "SI":"斯洛文尼亚",
          "SJ":"斯瓦尔巴和扬马延", "SK":"斯洛伐克", "SL":"塞拉利昂", "SM":"圣马力诺", "SN":"塞内加尔",
          "SO":"索马里", "SR":"苏里南", "SS":"南苏丹", "ST":"圣多美和普林西比", "SV":"萨尔瓦多",
          "SX":"荷属圣马丁", "SY":"叙利亚", "SZ":"斯威士兰", "TC":"特克斯和凯科斯群岛", "TD":"乍得",
          "TF":"法属南部领地", "TG":"多哥", "TH":"泰国", "TJ":"塔吉克斯坦", "TK":"托克劳",
          "TL":"东帝汶", "TM":"土库曼斯坦", "TN":"突尼斯", "TO":"汤加", "TR":"土耳其",
          "TT":"特立尼达和多巴哥", "TV":"图瓦卢", "TW":"台湾", "TZ":"坦桑尼亚", "UA":"乌克兰",
          "UG":"乌干达", "UM":"美国本土外小岛屿", "US":"美国", "UY":"乌拉圭", "UZ":"乌兹别克斯坦",
          "VA":"梵蒂冈", "VC":"圣文森特和格林纳丁斯", "VE":"委内瑞拉", "VG":"英属维尔京群岛", "VI":"美属维尔京群岛",
          "VN":"越南", "VU":"瓦努阿图", "WF":"瓦利斯和富图纳", "WS":"萨摩亚", "XK":"科索沃",
          "YE":"也门", "YT":"马约特", "ZA":"南非", "ZM":"赞比亚", "ZW":"津巴布韦"
        };
        select(length == 1) | .[0] | select(type == "object") |
        select((.ip | ascii_downcase) == ($ip | ascii_downcase)) |
        .country | strings | select(test("^[A-Za-z]{2}$")) | ascii_upcase as $cc |
        regions[$cc] | strings | . as $name |
        ($cc | explode | map(. + 127397) | implode) + " " + $name
    ' 2>/dev/null
)

node_protocol_name() {
    case "$1" in
        vless) printf 'VLESS' ;;
        vmess) printf 'VMess' ;;
        shadowsocks) printf 'Shadowsocks' ;;
        hysteria2) printf 'Hysteria2' ;;
        socks) printf 'SOCKS5' ;;
        *) return 1 ;;
    esac
}

automatic_node_name() {
    local protocol
    protocol=$(node_protocol_name "$2") || return 1
    # Use the in-progress metadata so names are unique across a whole batch.
    jq -er --arg base "$1-$protocol" --arg exclude "${3:-}" '
        [.nodes | to_entries[] | select(.key != $exclude) | .value.name | strings | ascii_downcase] as $used |
        def next_name($i):
            (if $i == 1 then $base else "\($base)-\($i)" end) as $name |
            if ($used | index($name | ascii_downcase)) != null then next_name($i+1) else $name end;
        next_name(1)'
}

# Input: name prefix, server, SNI, first port, optional --auto-name, then protocol/limit pairs.
# Validate and commit the whole batch in one restart. No partial batch on failure.
# Secrets are read via stdin. Never put a node or bearer URL in an external
# program's arguments, an online QR service, a web directory or a log file.
qr_terminal() { [[ -t 1 ]]; }

qr_prepare() {
    qr_terminal || return 0
    [[ ${QR_PREPARED:-0} == 0 ]] || return 0
    QR_PREPARED=1
    if command -v qrencode >/dev/null || /usr/bin/python3 -I -c 'import qrcode' 2>/dev/null; then return 0; fi
    ok '正在安装本机二维码生成工具…'
    (
        umask 022
        export DEBIAN_FRONTEND=noninteractive
        if command -v apt-get >/dev/null; then
            apt-get install -y --no-install-recommends python3-qrcode ||
                { apt-get update && apt-get install -y --no-install-recommends qrencode; }
        elif command -v dnf >/dev/null; then dnf install -y qrencode
        elif command -v yum >/dev/null; then yum install -y qrencode
        elif command -v apk >/dev/null; then apk add --no-cache libqrencode-tools
        elif command -v pacman >/dev/null; then pacman -S --needed --noconfirm qrencode
        else exit 1; fi
    ) >&2 || warn '二维码工具未能安装。链接仍然可用，安装 qrencode 后重开 menu 即可。'
    return 0
}

qr_render() {
    if command -v qrencode >/dev/null; then
        qrencode -t ANSIUTF8 -l L -m 4 -o -
    else
        /usr/bin/python3 -I -c '
import sys, qrcode
q=qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L,border=4)
q.add_data(sys.stdin.buffer.read(), optimize=0)
q.make(fit=True)
m=q.get_matrix()
m.append([False]*len(m))
for a,b in zip(m[::2],m[1::2]):
    s="".join(" \u2580\u2584\u2588"[int(t)+2*int(u)] for t,u in zip(a,b))
    sys.stdout.buffer.write(("\033[30;47m"+s+"\033[0m\n").encode("utf8"))
' 2>/dev/null
    fi
}

qr_draw() {
    local label=$1 payload=$2
    qr_terminal || return 0
    [[ -n "$payload" && "$payload" != *[[:cntrl:]]* ]] || return 1
    printf '\n%s\n' "$label"
    if ! printf '%s' "$payload" | qr_render; then
        warn '生成二维码失败，可直接复制链接，或安装 qrencode 后在主菜单 11 重试。'
        return 1
    fi
    printf '\n'
}

# Keep v2rayN's textual socks5:// unchanged. Shadowrocket's socks:// format
# wraps the complete user:password@server:port and carries the label separately.
qr_payload() {
    local uri=$1 body tag=''
    case "$uri" in
        socks5://*)
            body=${uri#socks5://}
            if [[ $body == *'#'* ]]; then tag=${body#*#}; body=${body%%#*}; fi
            [[ $body == *:*@*:* && $body != *%* ]] || { printf '%s' "$uri"; return; }
            body=$(printf '%s' "$body" | _links_base64) || return 1
            printf 'socks://%s?remarks=%s' "$body" "$tag" ;;
        vless://*|vmess://*|ss://*|hysteria2://*) printf '%s' "$uri" ;;
        *) return 1 ;;
    esac
}

qr_nodes() {
    local uri payload kind index=0
    qr_terminal || return 0
    ok '小火箭单节点码（含凭据，请勿分享）。在应用内扫码导入，选中节点后开启连接。若图案折行，请加宽终端后在主菜单 11 重看。'
    while IFS= read -r uri || [[ -n $uri ]]; do
        [[ -n "$uri" ]] || continue
        payload=$(qr_payload "$uri") || return 1
        index=$((index+1)); kind=${uri%%:*}
        qr_draw "单节点 $index · $kind" "$payload" || return 1
    done
    ((index>0))
}

qr_menu() (
    local choice dir
    ensure_dependencies || return 1
    printf '\n%s\n' '小火箭扫码（二维码含凭据）' '1) 选一条节点（含中转）' \
       '2) 当前订阅内的每条节点（离线生成）' '3) 整组 HTTPS 订阅码' '0) 返回'
    prompt_read '请选择 [1]：' choice || return 0
    case "${choice:-1}" in
      1) interactive_show_link ;;
      2)
        feed_has_nodes || { warn '请先创建节点。'; return 1; }
        qr_prepare
        dir=$(mktemp -d "$STATE_DIR/qr.XXXXXXXX") || return 1
        trap 'rm -f -- "$dir/sub.txt" "$dir/clash.yaml"; rmdir -- "$dir" 2>/dev/null || true' EXIT
        ( acquire_lock && render_subscriptions "$CONFIG_FILE" "$META_FILE" "$dir" ) || return 1
        jq -r '.proxies|to_entries[]|[.key+1,.value.name,.value.type,.value.port]|@tsv' "$dir/clash.yaml" || return 1
        base64 -d < "$dir/sub.txt" | qr_nodes ;;
      3)
        if feed_present && feed_owned && [[ "$feed_scheme" == http ]]; then
            warn '已保留旧 HTTP 站点。要使用 HTTPS，请先在 7 → 5 关闭旧发布，再按 9 重新发布。地址会改变。'; return 0
        fi
        feed_quick ;;
      0) return 0 ;;
      *) warn '未选择有效编号。' ;;
    esac
)

create_batch() (
    local prefix=$1 server=$2 sni=$3 port=$4 name_mode=manual; shift 4
    if [[ ${1:-} == --auto-name ]]; then name_mode=auto; shift; fi
    local config meta i=0 total=$(($#/2)) proto limit tag name credential pair private public sid inbound
    local stage file links created
    local -a tags=() ports=()
    (( $# % 2 == 0 && total >= 1 && total <= 20 )) || return 1
    server=$(_links_server "$server") || return 1
    [[ ${#prefix} -le 60 && "$prefix" != *[[:cntrl:]]* && -n "${prefix//[[:space:]]/}" ]] || { err '名称需为 1–60 个字符，不能全为空白或含控制字符。'; return 1; }
    valid_port "$port" && acquire_lock || return 1
    config=$(read_current_config) && meta=$(read_metadata) || return 1
    stage=$(mktemp -d "$STATE_DIR/batch.XXXXXXXX") || return 1
    trap 'rm -f -- "$stage/config.json" "$stage/meta.json" "$stage/inbound" "$stage/links"; rmdir -- "$stage" 2>/dev/null || true' EXIT
    while (( $# )); do
        proto=$1; limit=$2; shift 2; i=$((i+1))
        case "$proto" in vless|vmess|shadowsocks|hysteria2|socks) ;; *) return 1 ;; esac
        quota_valid_bytes "$limit" || return 1
        if ((limit > 0)); then quota_enabled && quota_service_ready || { err '请先启用流量服务。'; return 1; }; fi
        if (( i == 1 )); then
            port_in_use "$port" && { err "端口 $port 已占用。"; return 1; }
        else
            port=$(find_free_port "$((port + 1))") || return 1
        fi
        [[ " ${ports[*]} " != *" $port "* ]] || { err '没有足够的空闲端口。'; return 1; }
        ports+=("$port")
        tag="pnm-${proto}-$(random_hex 8)" || return 1
        if jq -e --arg t "$tag" 'any(.inbounds[]?; .tag==$t)' <<<"$config" >/dev/null ||
           jq -e --arg t "$tag" '.nodes|has($t)' <<<"$meta" >/dev/null; then err '节点 ID 冲突。'; return 1; fi
        if [[ $name_mode == auto ]]; then
            name=$(automatic_node_name "$prefix" "$proto" <<<"$meta") || return 1
        elif (( total > 1 )); then name="$prefix-$i-$proto"
        else name=$prefix; fi
        public=''; private=''; sid=''
        case "$proto" in
            vless|vmess) credential=$(new_uuid) || return 1 ;;
            *) credential=$(random_hex 18) || return 1 ;;
        esac
        if [[ "$proto" == vless ]]; then
            pair=$("$SB_BIN" generate reality-keypair) || return 1
            private=$(awk 'tolower($0)~/private *key/{print $NF; exit}' <<<"$pair" | tr -d '\r')
            public=$(awk 'tolower($0)~/public *key/{print $NF; exit}' <<<"$pair" | tr -d '\r')
            [[ $public =~ ^[A-Za-z0-9_-]{43}$ && $(derive_reality_public_key "$private") == "$public" ]] || { err 'Reality 密钥无效。'; return 1; }
            sid=$(random_hex 8) || return 1
        fi
        inbound=$(build_inbound "$proto" "$tag" "$port" "$credential" "$sni" "$private" "$sid" "$server") || return 1
        printf '%s\n' "$inbound" > "$stage/inbound" || return 1
        config=$(jq -c --slurpfile item "$stage/inbound" '
          .inbounds = ((.inbounds // []) + $item) |
          if $item[0].type=="socks" then
            .route.rules = ([{inbound:[$item[0].tag],network:"udp",action:"reject"}] + (.route.rules // []))
          else . end' <<<"$config") || return 1
        created=$(date -u +%FT%TZ)
        meta=$(jq -c --arg tag "$tag" --arg name "$name" --arg mode "$name_mode" --arg server "$server" --arg public "$public" --argjson limit "$limit" --arg created "$created" \
            '.nodes[$tag]={name:$name,name_mode:$mode,server:$server,public_key:$public,created_at:$created,quota_bytes:$limit}' <<<"$meta") || return 1
        tags+=("$tag")
    done
    printf '%s\n' "$config" > "$stage/config.json" && printf '%s\n' "$meta" > "$stage/meta.json" || return 1
    for tag in "${tags[@]}"; do
        links=$(CONFIG_FILE="$stage/config.json" META_FILE="$stage/meta.json" generate_links "$tag") || return 1
        printf '%s\n' "$links" >> "$stage/links" || return 1
    done
    file=$(mktemp "$STATE_DIR/created-links-$(date -u +%Y%m%dT%H%M%SZ).XXXXXXXX") || return 1
    if ! apply_candidate "$stage/config.json" "$stage/meta.json"; then rm -f -- "$file"; return 1; fi
    ok "已创建 $total 条节点，下面的链接含密码，请妥善保存。"
    cat "$stage/links"
    qr_nodes < "$stage/links" || warn '节点已创建，二维码可从主菜单 11 重看。'
    if mv -f -- "$stage/links" "$file"; then ok "本批链接保存在 $file"; else warn '链接已显示，保存失败。'; fi
    jq -r --argjson tags "$(printf '%s\n' "${tags[@]}" | jq -R . | jq -s .)" '
        .inbounds[] | select(.tag as $t | $tags|index($t)) |
        "端口 \(.listen_port) \(if .type=="hysteria2" then "UDP" elif .type=="shadowsocks" then "TCP + UDP" else "TCP" end)" +
        (if .type=="socks" then "   SOCKS5 用户名 \(.users[0].username)   密码 \(.users[0].password)" else "" end)' <<<"$config" || warn '请从菜单查看节点端口。'
    warn '请在云安全组和本机防火墙放行所需端口。公网连通性需从客户端验证。'
)

interactive_add() {
    local kind=$1 count prefix sni='' port first i quota input confirm need_quota=0
    local -a protocols=() args=()
    ensure_dependencies create || return 1
    case "$kind" in
        dual) protocols=(vless hysteria2) ;;
        triple) protocols=(vless hysteria2 socks) ;;
        *)
            prompt_read '数量 [1，最多 20]：' count || return 1
            count=${count:-1}
            [[ "$count" =~ ^([1-9]|1[0-9]|20)$ ]] || { err '数量需为 1–20。'; return 1; }
            for ((i=0; i<count; i++)); do protocols+=("$kind"); done ;;
    esac
    if [[ " ${protocols[*]} " == *' socks '* ]]; then
        warn 'SOCKS5 仅转发 TCP，用户名和密码在网络上以明文传输。仅在可信网络或加密隧道内使用，建议按来源 IP 限制访问。'
    fi
    ask_server || return 1
    local ip country='' suggestion
    if ip=$(geo_target "$SERVER_ADDRESS" "${DETECTED_PUBLIC_IP:-}"); then
        ok "正在通过 Country.is 查询公网 IP $ip 的国家或地区…"
        country=$(geo_country "$ip") || country=''
    fi
    if [[ -z "$country" ]]; then
        warn '没有可用的公网 IP 或国家查询失败。可手动填写名称，回车使用 VPS 加协议名。'
        country=VPS
    fi
    if (( ${#protocols[@]} == 1 )); then
        suggestion="$country-$(node_protocol_name "${protocols[0]}")"
    else
        suggestion="$country-协议名"
    fi
    prompt_read "节点名称或前缀（回车自动命名，输入文字可自定义）[$suggestion]：" prefix || return 1
    if [[ -z "$prefix" ]]; then
        prefix=$country
        args+=(--auto-name)
    fi
    if [[ " ${protocols[*]} " == *' vless '* ]]; then
        prompt_read "Reality SNI 域名 [$DEFAULT_SNI]：" sni || return 1
        sni=${sni:-$DEFAULT_SNI}
        valid_sni "$sni" || { err 'SNI 格式无效。'; return 1; }
    fi
    port=$(find_free_port "$((20000 + RANDOM % 30001))") || return 1
    prompt_read "首个端口（后续自动分配）[$port]：" first || return 1
    port=${first:-$port}
    valid_port "$port" && ! port_in_use "$port" || { err '端口无效或已占用。'; return 1; }
    for i in "${!protocols[@]}"; do
        prompt_read "第 $((i+1)) 条 ${protocols[i]} 累计额度 GB [0=不限]：" input || return 1
        quota=$(quota_parse_gb "${input:-0}") || return 1
        ((quota==0)) || need_quota=1
        args+=("${protocols[i]}" "$quota")
    done
    printf '\n%s  %s  首端口 %s\n协议 %s\n' "$prefix" "$SERVER_ADDRESS" "$port" "${protocols[*]}"
    local publish=existing
    if feed_present; then
        prompt_read '确认创建并重启 sing-box？[Y/n]：' confirm || return 1
        case "${confirm,,}" in ''|y|yes) ;; *) ok '已取消。'; return 0 ;; esac
    else
        ipcert_offer
        prompt_read '创建并重启 sing-box？[Y 创建并发布 HTTPS / L 只创建节点 / n 取消]：' confirm || return 1
        case "${confirm,,}" in
            ''|y|yes) publish=auto ;;
            l) publish=local ;;
            *) ok '已取消。'; return 0 ;;
        esac
    fi
    qr_prepare
    ( acquire_lock && ensure_singbox ) && ensure_service || return 1
    if ((need_quota)) || quota_enabled; then quota_enable_runtime || return 1; fi
    create_batch "$prefix" "$SERVER_ADDRESS" "$sni" "$port" "${args[@]}" || return 1
    if [[ $(egress_addresses 2>/dev/null | wc -l) -ge 2 ]]; then ok '检测到多个 IPv4。主菜单 10 可分别指定每个节点的出口。'; fi
    if [[ "$publish" == local ]]; then ok '未开启在线发布。单节点二维码可用，按 9 可发布 HTTPS。' ; return 0; fi
    feed_quick "$SERVER_ADDRESS" "$country" "$publish" || warn '节点已创建。订阅未能完成，请在主菜单按 9 重试，无需重复创建节点。'
    return 0
}

require_managed_node() {
    local tag="$1" config metadata
    config=$(read_current_config) || return 1
    metadata=$(read_metadata) || return 1
    jq -e --arg tag "$tag" '.nodes[$tag] != null' <<<"$metadata" >/dev/null &&
      jq -e --arg tag "$tag" '([.inbounds[]? | select(.tag == $tag)] | length) == 1' <<<"$config" >/dev/null || {
        err '此节点不属于本工具创建的节点，保留原设置；旧节点可查看和导出。'; return 1;
    }
}

update_node_port() (
    local tag="$1" port="$2" candidate meta_candidate config current_port
    acquire_lock && require_managed_node "$tag" || return 1
    valid_port "$port" || { err '端口应在 1024–65535。'; return 1; }
    config=$(read_current_config) || return 1
    current_port=$(jq -r --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .listen_port' <<<"$config")
    [[ "$current_port" == "$port" ]] && { ok '端口未变化。'; return 0; }
    port_in_use "$port" && { err "端口 $port 已被配置或占用。"; return 1; }
    candidate=$(mktemp "$STATE_DIR/config.XXXXXX") || return 1
    meta_candidate=$(mktemp "$STATE_DIR/meta.XXXXXX") || { rm -f -- "$candidate"; return 1; }
    jq --arg tag "$tag" --argjson port "$port" '(.inbounds[] | select(.tag == $tag) | .listen_port) = $port' <<<"$config" > "$candidate" &&
       cp -- "$META_FILE" "$meta_candidate" && apply_candidate "$candidate" "$meta_candidate"
    local result=$?; rm -f -- "$candidate" "$meta_candidate"; return "$result"
)

rotate_node_credential() (
    local tag="$1" credential="$2" candidate meta_candidate config protocol
    acquire_lock && require_managed_node "$tag" || return 1
    config=$(read_current_config) || return 1
    protocol=$(jq -r --arg tag "$tag" '.inbounds[] | select(.tag == $tag) | .type' <<<"$config")
    case "$protocol" in
        vless|vmess) valid_uuid "$credential" || { err 'UUID 格式不正确。'; return 1; } ;;
        shadowsocks|socks|hysteria2) [[ ${#credential} -ge 12 ]] || { err '密码至少 12 位。'; return 1; } ;;
        *) err '此协议不支持修改凭据。'; return 1 ;;
    esac
    candidate=$(mktemp "$STATE_DIR/config.XXXXXX") || return 1
    meta_candidate=$(mktemp "$STATE_DIR/meta.XXXXXX") || { rm -f -- "$candidate"; return 1; }
    printf '%s\n%s\n' "$credential" "$config" | jq -Rn --arg tag "$tag" '
        input as $secret | ([inputs]|join("\n")|fromjson) |
        (.inbounds[] | select(.tag==$tag)) |= (
          if .type=="shadowsocks" then .password=$secret
          elif .type=="hysteria2" or .type=="socks" then .users[0].password=$secret
          elif .type=="vmess" then .users[0].uuid=$secret | .transport.path=("/"+$secret+"-vmess")
          else .users[0].uuid=$secret end)' > "$candidate"
    local result=$?
    if ((result == 0)); then cp -- "$META_FILE" "$meta_candidate" && apply_candidate "$candidate" "$meta_candidate"; result=$?; fi
    rm -f -- "$candidate" "$meta_candidate"; return "$result"
)

# A binding belongs to an inbound tag, never to a display name or port.
# Only detach the exact triplet + outbound recorded for that node. "null"
# as the patch strips all managed bindings for the backup comparison.
egress_config() {
    jq -ce --slurpfile meta "$2" --argjson patch "$3" '
      def outbound($out;$ip): {type:"direct",tag:$out,inet4_bind_address:$ip};
      def rules($t;$out): [
        {inbound:[$t],ip_version:6,action:"reject"},
        {inbound:[$t],action:"resolve",strategy:"ipv4_only"},
        {inbound:[$t],action:"route",outbound:$out}];
      def potentially_matches($t):
        (.invert==true) or ((.inbound // []) | (if type=="array" then . else [.] end) |
          (length==0 or index($t)!=null));
      $meta[0].nodes as $nodes |
      (if $patch==null then
         ($nodes | with_entries(select(.value.egress_ipv4!=null) | .value=null))
       else $patch end) as $changes |
      reduce ($changes|keys[]) as $t (.;
        if ($t|test("^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[0-9a-f]{16}$")) and
           ($nodes[$t]|type=="object") and ([.inbounds[]? | select(.tag==$t)]|length)==1
        then . else error("只能设置本工具创建的节点") end |
        ("pnm-out-"+$t) as $out | $nodes[$t].egress_ipv4 as $old |
        rules($t;$out) as $rules |
        if $old!=null then
          if ([.outbounds[]? | select(.tag==$out)] != [outbound($out;$old)]) or
             ([.route.rules[]? | select(. as $r | $rules|index($r)!=null)] != $rules) or
             .outbounds[0].tag==$out
          then error("节点的出口配置被外部修改，已保留原配置") else . end |
          .outbounds |= map(select(.tag!=$out)) | .route.rules -= $rules |
          if .route.rules==[] then del(.route.rules) else . end |
          if .route=={} then del(.route) else . end
        else . end |
        if any(..|strings; .==$out) then error("出口标识已被其他配置使用") else . end |
        if $changes[$t]==null then .
        elif (.outbounds // [] | length)==0 then error("缺少原默认出口，未改动其他节点的路由")
        elif any(.route.rules[]?; . as $r | ($rules|index($r))!=null)
          then error("检测到同名路由规则，已保留原配置")
        elif any(.route.rules[]?; .action!="reject" and potentially_matches($t))
          then error("该节点可能匹配已有的自定义路由，请先核对规则")
        else .outbounds += [outbound($out;$changes[$t])] |
             .route.rules = ((.route.rules // []) + $rules)
        end)' "$1"
}

# Include cloud private IPs: the provider may map them 1:1 to public IPs.
egress_addresses() {
    ip -o -4 address show scope global | awk '
      $3=="inet" && $2!="lo" && $0!~/ (tentative|dadfailed)( |$)/ {
        split($4,a,"/"); if (!seen[a[1]]++) print a[1]
      }'
}

egress_probe() {
    local result
    _links_valid_ipv4 "$1" || return 1
    result=$(curl -q -4fsS --noproxy '*' --interface "$1" --connect-timeout 3 --max-time 5 \
        --max-filesize 64 https://api.ipify.org 2>/dev/null) || return 1
    _links_valid_ipv4 "$result" && geo_public_ip "$result" || return 1
    printf '%s\n' "$result"
}

# Never depend on a network request for removing a stale binding.
egress_check_local() {
    local requested=$1 addresses addr
    [[ -n "$requested" ]] || return 0
    addresses=$(egress_addresses) || { err '读取网卡地址失败。'; return 1; }
    while IFS= read -r addr; do
        _links_valid_ipv4 "$addr" && grep -Fxq -- "$addr" <<<"$addresses" || {
            err "本机没有可用地址 $addr，请检查云平台和网卡配置。"; return 1;
        }
    done <<<"$requested"
}

save_egress() (
    local original=$1 metadata=$2 patch=$3 current meta requested stage
    acquire_lock || return 1
    current=$(read_current_config) && meta=$(read_metadata) || return 1
    [[ "$current" == "$original" && "$meta" == "$metadata" ]] || {
        err '选择期间节点或配置已变化，请重新选择。'; return 1;
    }
    requested=$(jq -er 'if type=="object" and length>0 and all(.[]; .==null or (type=="string" and test("^[0-9.]+$")))
        then [.[] | strings] | unique | join("\n") else error("出口选择无效") end' <<<"$patch") || return 1
    egress_check_local "$requested" || return 1
    stage=$(mktemp -d "$STATE_DIR/egress.XXXXXXXX") || return 1
    trap 'rm -f -- "$stage/config" "$stage/meta"; rmdir -- "$stage" 2>/dev/null || true' EXIT
    egress_config "$CONFIG_FILE" "$META_FILE" "$patch" > "$stage/config" || return 1
    jq -e --argjson patch "$patch" '
        reduce ($patch|keys[]) as $t (.;
          if $patch[$t]==null then del(.nodes[$t].egress_ipv4)
          else .nodes[$t].egress_ipv4=$patch[$t] end)' "$META_FILE" > "$stage/meta" || return 1
    apply_candidate "$stage/config" "$stage/meta"
)

interactive_egress() (
    local config meta patch='{}' numbers index tag old addr answer target i list='' public seen=' ' confirm
    local -a selected=() addresses=() results=()
    ensure_dependencies || return 1
    config=$(read_current_config) && meta=$(read_metadata) || return 1
    show_node_rows "$config" "$meta" || return 1
    if ! jq -e '.nodes|length>0' <<<"$meta" >/dev/null; then
        warn '请先用主菜单 1 或 8 新增节点。'; return 0
    fi
    ok '同一节点的直连和中转共用出口。切换不改入口、名称、端口、密码或订阅地址。'
    prompt_read '输入节点编号（可用空格分隔，例如 1 2，回车返回）：' numbers || return 0
    [[ -n "$numbers" ]] || return 0
    read -ra selected <<<"$numbers" || return 1
    (( ${#selected[@]} )) || return 0
    for index in "${selected[@]}"; do
        [[ "$index" =~ ^[1-9][0-9]{0,7}$ && "$seen" != *" $index "* ]] &&
            jq -e --argjson n "$index" --argjson meta "$meta" '
              .inbounds[$n-1].tag as $t | ($t!=null and $meta.nodes[$t]!=null)' <<<"$config" >/dev/null || {
            err '请填写不重复的本工具节点编号，旧节点只读。'; return 1;
        }
        seen+="$index "
    done
    list=$(egress_addresses) || warn '读取网卡失败，仍可恢复默认出口。'
    ok '正在用各本机 IPv4 向 api.ipify.org 查询公网出口…'
    printf '出口编号\t本机 IPv4 → 测到的公网 IPv4\n0\t系统默认（解除绑定）\n'
    seen=' '
    while IFS= read -r addr; do
        _links_valid_ipv4 "$addr" || continue
        i=${#addresses[@]}
        addresses+=("$addr")
        if ((i>=8)); then public=待选中后检测
        elif public=$(egress_probe "$addr"); then
            if [[ "$seen" == *" $public "* ]]; then
                warn "多个地址共用公网 IP $public。要分开出口，请先检查云平台的公网 IP 映射。"
            fi
            seen+="$public "
        else public=检测失败; fi
        results+=("$public")
        printf '%s\t%s → %s\n' "$((i+1))" "$addr" "$public"
    done <<<"$list"
    if (( ${#addresses[@]}<2 )); then
        warn '检测到的本机 IPv4 不足两个。请先在云平台和网卡配置第二个地址。'
    fi
    ok '指定出口后只访问 IPv4 目标。仅支持 IPv6 的网站将无法访问。'
    for index in "${selected[@]}"; do
        tag=$(jq -er --argjson n "$index" '.inbounds[$n-1].tag' <<<"$config") || return 1
        old=$(jq -r --arg t "$tag" '.nodes[$t].egress_ipv4 // ""' <<<"$meta") || return 1
        prompt_read "节点 $index（当前 ${old:-默认}）的出口编号 [回车保持]：" answer || return 1
        [[ -n "$answer" ]] || continue
        [[ "$answer" =~ ^(0|[1-9][0-9]{0,7})$ ]] && ((answer<=${#addresses[@]})) || {
            err '出口编号无效，本次未修改。'; return 1;
        }
        target=''; public='系统默认'
        if ((answer)); then
            i=$((answer-1)); target=${addresses[i]}; public=${results[i]}
            if [[ "$public" == 待选中后检测 ]]; then
                if public=$(egress_probe "$target"); then
                    if [[ "$seen" == *" $public "* ]]; then
                        warn "多个地址共用公网 IP $public。要分开出口，请先检查云平台的公网 IP 映射。"
                    fi
                    seen+="$public "
                else public=检测失败; fi
                results[i]=$public
            fi
            [[ "$public" != 检测失败 ]] || { err "未能从 $target 检测公网出口，请检查该地址的路由和 DNS 后重试。"; return 1; }
        fi
        [[ "$target" != "$old" ]] || continue
        ok "节点 $index → ${target:-默认}（$public）"
        patch=$(jq -c --arg t "$tag" --arg ip "$target" '.[$t]=(if $ip=="" then null else $ip end)' <<<"$patch") || return 1
    done
    [[ "$patch" != '{}' ]] || { ok '出口保持原样。'; return 0; }
    prompt_read '确认应用以上出口并重启 sing-box？[y/N]：' confirm || return 1
    case "${confirm,,}" in y|yes) ;; *) ok '已取消。'; return 0 ;; esac
    ensure_singbox && ensure_service || return 1
    if quota_enabled; then quota_enable_runtime || return 1; fi
    save_egress "$config" "$meta" "$patch" || return 1
    ok '出口已更新。客户端重新连接后可分别访问 https://api.ipify.org 核对，无需重新导入。'
)

delete_node_data() (
    local tag="$1" candidate meta_candidate config metadata
    acquire_lock && require_managed_node "$tag" || return 1
    metadata=$(read_metadata) || return 1
    config=$(egress_config "$CONFIG_FILE" "$META_FILE" "$(jq -cn --arg t "$tag" '{($t):null}')") || return 1
    candidate=$(mktemp "$STATE_DIR/config.XXXXXX") || return 1
    meta_candidate=$(mktemp "$STATE_DIR/meta.XXXXXX") || { rm -f -- "$candidate"; return 1; }
    jq --arg tag "$tag" '
       if any(.inbounds[]?; .tag==$tag and .type=="socks") then
         .route.rules |= map(select(. != {inbound:[$tag],network:"udp",action:"reject"}))
       else . end | .inbounds = [.inbounds[]? | select(.tag != $tag)]' <<<"$config" > "$candidate" &&
       jq --arg tag "$tag" 'del(.nodes[$tag])' <<<"$metadata" > "$meta_candidate" &&
       apply_candidate "$candidate" "$meta_candidate"
    local result=$?; rm -f -- "$candidate" "$meta_candidate"; return "$result"
)

# List and select against the same snapshot. A menu number is never a node ID.
show_node_rows() {
    printf '编号\t名称\t协议\t端口\t来源\t本机出口 IPv4\n'
    jq -r --argjson meta "$2" '(.inbounds // []) | to_entries[] | .key as $i | .value as $n |
      ($n.tag // "") as $tag |
      (if $tag=="" then null else $meta.nodes[$tag] end) as $m |
      [($i+1),($m.name // (if $tag!="" then $tag else "旧节点-\($n.listen_port // ($i+1))" end)),
       $n.type,($n.listen_port // "—"),(if $m==null then "原有配置/只读"
         elif (($m.relays // [])|length)>0 then "本工具 / 中转 " + (($m.relays|length)|tostring) +
             (if $m.hide_direct then " / 订阅隐藏直连" else "" end)
         else "本工具" end), (if $m==null then "—" else ($m.egress_ipv4 // "默认") end)] | @tsv' <<<"$1"
}

list_nodes() {
    local config metadata
    config=$(read_current_config) && metadata=$(read_metadata) || return 1
    show_node_rows "$config" "$metadata"
}

pick_node_row() {
    local index
    show_node_rows "$1" "$2" || return 1
    prompt_read '输入节点编号（回车取消）：' index || return 1
    [[ -n "$index" ]] || return 1
    [[ "$index" =~ ^[1-9][0-9]{0,7}$ ]] || { err '节点编号无效。'; return 1; }
    SELECTED_ROW=$((10#$index - 1))
    jq -e --argjson i "$SELECTED_ROW" '.inbounds[$i] | type=="object"' <<<"$1" >/dev/null || {
        err '该编号不存在，请按列表编号重新选择。'; return 1;
    }
}

# Only the read-only export below can select an inbound without a tag.
choose_node() {
    local config metadata tag
    SELECTED_TAG=''
    config=$(read_current_config) && metadata=$(read_metadata) || return 1
    pick_node_row "$config" "$metadata" || return 1
    tag=$(jq -r --argjson i "$SELECTED_ROW" '.inbounds[$i].tag // empty' <<<"$config") || return 1
    [[ -n "$tag" ]] || { err '旧节点仅供查看和导出，请用主菜单 3。'; return 1; }
    SELECTED_TAG="$tag"
}

# Official downloads, dependency installation and service control.
valid_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; }
get_latest_version() {
    local version="${PROXY_SINGBOX_VERSION:-$DEFAULT_SB_VERSION}"
    version=${version#v}
    valid_version "$version" || { err '指定的 sing-box 版本格式无效。'; return 1; }
    printf '%s\n' "$version"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) SB_ARCH=amd64 ;;
        aarch64|arm64) SB_ARCH=arm64 ;;
        armv7l) SB_ARCH=armv7 ;;
        *) err "暂不支持的架构：$(uname -m)"; return 1 ;;
    esac
}

# DNS probes must work on minimal Debian before curl/jq or the packages exist.
# A single blocked hostname does not justify rewriting the system resolver.
dns_check() {
    local host hits=0
    if ! command -v getent >/dev/null || ! command -v timeout >/dev/null; then
        warn '缺少 getent 或 timeout，无法检测 DNS，保留原设置。'
        return 3
    fi
    for host in raw.githubusercontent.com deb.debian.org "$DEFAULT_SNI"; do
        if timeout 5 getent ahosts "$host" >/dev/null 2>&1; then
            hits=$((hits+1))
        else
            warn "未能解析 $host"
        fi
    done
    if ((hits == 3)); then ok 'DNS 检查通过。'; return 0; fi
    if ((hits)); then warn '部分域名无法解析，请检查相关服务是否可用。DNS 设置保持不变。'; return 2; fi
    return 1
}

# Stage next to resolv.conf, keep a private backup and preserve resolver options.
# Restore only our own replacement on failed verification or interruption.
dns_replace_file() (
    local file=$1 dir=$2 backup stage committed=0
    umask 077
    [[ -f "$file" && ! -L "$file" && -d "$dir" && ! -L "$dir" ]] || return 1
    backup="$dir/resolv.conf"
    [[ ! -e "$backup" && ! -L "$backup" ]] || return 1
    cp -p -- "$file" "$backup" || return 1
    stage=$(mktemp "${file%/*}/.pnm-resolver.XXXXXXXX") || return 1
    trap 'if (( !committed )) && [[ ! -L "$file" && "$dir/candidate" -ef "$file" ]]; then
              if cp -p -- "$backup" "$stage" && mv -fT -- "$stage" "$file"; then
                  warn "验证未通过，已恢复原 DNS。"
              else
                  err "自动恢复失败，请用备份 $backup 恢复。"
              fi
          fi
          rm -f -- "$stage" "$dir/candidate"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cp -p -- "$backup" "$stage" && {
        printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" &&
            sed "/^[[:space:]]*nameserver[[:space:]]/d" "$backup"
    } > "$stage" || return 1
    [[ ! -L "$file" ]] && cmp -s -- "$file" "$backup" || { err 'DNS 文件已变化，取消修复。'; return 1; }
    ln -- "$stage" "$dir/candidate" && mv -fT -- "$stage" "$file" || return 1
    dns_check || return 1
    committed=1
    ok "DNS 已修复。原文件备份在 $backup。若由 DHCP 或云平台管理，续租或重启可能重置设置。"
)

# Never replace a systemd-resolved stub. Touch just the selected link's DNS
# servers, leaving search domains and all other interface settings intact.
dns_resolved_link() (
    local dev=$1 dir=$2 line saved committed=0
    local -a old=()
    export LC_ALL=C
    line=$(resolvectl --no-pager dns "$dev") || return 1
    [[ "$line" == "Link "*" ($dev):"* && "$line" != *$'\n'* ]] || { err '无法确认网卡原有 DNS。'; return 1; }
    saved=${line#*:}
    read -ra old <<<"$saved" || return 1
    (( ${#old[@]} )) || old=('')
    printf '%s\n' "$line" > "$dir/link.txt" || return 1
    trap 'if (( !committed )); then
              if resolvectl dns "$dev" "${old[@]}"; then
                  warn "已恢复 $dev 原来的 DNS 设置。"
              else
                  err "恢复失败，请核对 $dir/link.txt"
              fi
          fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    resolvectl dns "$dev" 1.1.1.1 8.8.8.8 && dns_check || return 1
    committed=1
    ok "已临时修复 $dev 的 DNS，原设置保存在 $dir/link.txt。网络重连或重启可能重置设置。"
)

dns_tool() (
    local rc=0 file=/etc/resolv.conf target reply dir dev method
    umask 077
    ok '正在检查 DNS…'
    dns_check || rc=$?
    case $rc in
        0|2) return 0 ;;
        3) [[ "${1:-}" == preflight ]]; return $? ;;
    esac
    err '三个域名均解析失败。可能是 DNS 不可用，也可能是服务器网络异常。'
    [[ ! -r "$file" ]] || awk '$1=="nameserver" {print "当前 DNS " $2}' "$file" >&2
    if command -v ip >/dev/null; then
        dev=$(ip -4 route get 1.1.1.1 2>/dev/null | awk 'NR==1{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}') || dev=''
    else
        dev=$(awk '$2=="00000000" && $8=="00000000"{print $1; exit}' /proc/net/route 2>/dev/null) || dev=''
    fi
    [[ -n "$dev" ]] || { err '找不到可用的 IPv4 路由，请先检查网络。DNS 未更改。'; return 1; }
    target=$(readlink -f -- "$file") || return 1
    if [[ -f "$file" && ! -L "$file" ]]; then
        method=file
        warn '将备份 /etc/resolv.conf 并更换 DNS。若由 DHCP 管理，重连时可能被重置。'
    elif [[ "$target" == /run/systemd/resolve/stub-resolv.conf || "$target" == /run/systemd/resolve/resolv.conf ||
            "$target" == /usr/lib/systemd/resolv.conf ]] && command -v resolvectl >/dev/null; then
        method=resolved
        [[ "$dev" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.:-]*$ ]] || return 1
        warn "将备份并临时修改 $dev 的 systemd-resolved DNS，保留系统文件链接。"
    else
        err 'DNS 文件由其他程序管理或不存在。请检查网络配置，本次未覆盖。'; return 1
    fi
    warn '将用 Cloudflare 1.1.1.1 和 Google 8.8.8.8 解析域名，可能影响内网域名。验证失败会回退。'
    prompt_read '确认修复这台服务器的 DNS？[y/N]：' reply || return 1
    case "${reply,,}" in y|yes) ;; *) ok '已取消，未修改 DNS。'; return 1 ;; esac
    dir=$(mktemp -d /etc/.pnm-dns-backup.XXXXXXXX) || return 1
    if [[ "$method" == file ]]; then dns_replace_file "$file" "$dir"
    else dns_resolved_link "$dev" "$dir"; fi
)

dns_preflight() {
    dns_tool preflight || { err '操作暂停。请检查网络后在主菜单 6 → 7 重新检测。'; return 1; }
}

ensure_dependencies() {
    local missing=0 command_name
    for command_name in curl jq tar openssl ip ss flock sha256sum base64; do
        command -v "$command_name" >/dev/null || missing=1
    done
    if ((missing)) || [[ "${1:-}" == create ]]; then dns_preflight || return 1; fi
    ((missing == 0)) && return 0
    ok '安装本工具所需的系统依赖。'
    if command -v apt-get >/dev/null; then
        apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y \
            ca-certificates curl jq tar openssl iproute2 util-linux coreutils || return 1
    elif command -v dnf >/dev/null; then
        dnf install -y ca-certificates curl jq tar openssl iproute util-linux coreutils || return 1
    elif command -v yum >/dev/null; then
        yum install -y ca-certificates curl jq tar openssl iproute util-linux coreutils || return 1
    elif command -v apk >/dev/null; then
        apk add --no-cache ca-certificates curl jq tar openssl iproute2 util-linux coreutils || return 1
    elif command -v pacman >/dev/null; then
        pacman -S --needed --noconfirm ca-certificates curl jq tar openssl iproute2 util-linux coreutils || return 1
    else
        err '请先手动安装 curl jq tar openssl iproute2 util-linux coreutils。'; return 1
    fi
    for command_name in curl jq tar openssl ip ss flock sha256sum base64; do
        command -v "$command_name" >/dev/null || { err "依赖仍缺失：$command_name"; return 1; }
    done
}

ensure_singbox() {
    [[ -x "$SB_BIN" ]] && return 0
    prepare_workspace && detect_arch || return 1
    local version stage archive asset url metadata digest binary
    version=$(get_latest_version) || return 1
    stage=$(mktemp -d "$STATE_DIR/download.XXXXXX") || return 1
    asset="sing-box-${version}-linux-${SB_ARCH}.tar.gz"
    archive="$stage/archive.tar.gz"
    url="https://github.com/SagerNet/sing-box/releases/download/v${version}/${asset}"
    ok "下载官方 sing-box v${version} (${SB_ARCH}) ..."
    if ! curl -fL --retry 2 --connect-timeout 15 --max-time 180 -o "$archive" "$url"; then
        err "下载失败：$url"; rm -rf -- "$stage"; return 1
    fi
    case "$version/$SB_ARCH" in
        1.14.9/amd64) digest=sha256:24cadd90f6907ea0c5786a7dd61a3bfc1aa6b6fd0c4455fcf8737b57f6018f33 ;;
        1.14.9/arm64) digest=sha256:4b5430e10694163a03abe0781213a4e1d9120394c21b65edcd6337d1b3a0d505 ;;
        1.14.9/armv7) digest=sha256:10c9e594182f92185281fd7c860d50541ccbff7c2b95bfb141e7c006ab8a3cba ;;
        *)
    metadata=$(curl -fsSL --retry 1 --connect-timeout 10 --max-time 30 \
        "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${version}" 2>/dev/null) || metadata='{}'
    digest=$(jq -r --arg name "$asset" '.assets[]? | select(.name == $name) | .digest // empty' <<<"$metadata" 2>/dev/null) || digest=''
        ;;
    esac
    if [[ "$digest" =~ ^sha256:([0-9a-fA-F]{64})$ ]]; then
        if [[ "$(sha256sum "$archive" | awk '{print $1}')" != "${BASH_REMATCH[1],,}" ]]; then
            err '下载文件 SHA256 与官方发布记录不一致。'; rm -rf -- "$stage"; return 1
        fi
    else
        err '没有可验证的官方 SHA256，停止安装。'; rm -rf -- "$stage"; return 1
    fi
    if ! tar -xzf "$archive" -C "$stage" "sing-box-${version}-linux-${SB_ARCH}/sing-box"; then
        err '官方压缩包解压失败。'; rm -rf -- "$stage"; return 1
    fi
    binary="$stage/sing-box-${version}-linux-${SB_ARCH}/sing-box"
    if [[ ! -f "$binary" || -L "$binary" ]] || ! chmod 700 "$binary" || ! "$binary" version; then
        err '下载的主程序无法运行。'; rm -rf -- "$stage"; return 1
    fi
    if [[ -e "$CONFIG_FILE" ]] && ! (cd "$WORK_DIR" && "$binary" check -c "$CONFIG_FILE"); then
        err '该版本无法通过现有配置检查，保留现有文件。'; rm -rf -- "$stage"; return 1
    fi
    if [[ -e "$SB_BIN" ]]; then
        err "目标程序已存在，拒绝覆盖：$SB_BIN"; rm -rf -- "$stage"; return 1
    fi
    if ! install -m 755 "$binary" "$SB_BIN"; then rm -rf -- "$stage"; return 1; fi
    rm -rf -- "$stage"
}

service_backend() {
    if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then printf systemd
    elif command -v rc-service >/dev/null; then printf openrc
    else err '需要 systemd 或 OpenRC 服务管理器。'; return 1; fi
}

# Accept the system package only if it reads exactly the config we manage.
pnm_package_layout() (
    local prop caps
    local -a files
    [[ $1 == '/usr/bin/sing-box -D /var/lib/sing-box -C /etc/sing-box run' &&
       $2 == sing-box && "$SB_BIN" == /usr/bin/sing-box && -x $SB_BIN &&
       "$WORK_DIR" == /etc/sing-box && ! -L "$WORK_DIR" &&
       "$CONFIG_FILE" == /etc/sing-box/config.json && -f "$CONFIG_FILE" &&
       ! -L "$CONFIG_FILE" && -d /var/lib/sing-box ]] || {
        err '启动命令、服务账号、程序或配置路径不匹配，未接管。'; return 1;
    }
    [[ $(systemctl show sing-box.service -p NeedDaemonReload --value) == no ]] || {
        err '服务文件可能已变化，请先核对 systemd 配置。'; return 1;
    }
    # A directory run merges all its top-level JSON files, including hidden ones.
    unset GLOBIGNORE
    shopt -s nullglob dotglob
    files=("$WORK_DIR"/*.json)
    [[ ${#files[@]} == 1 && ${files[0]} == "$CONFIG_FILE" ]] || {
        err '发现多个 JSON 文件或缺少主配置，保留原服务。'; return 1;
    }
    # The package already supplies this capability. Never grant it here.
    for prop in AmbientCapabilities CapabilityBoundingSet; do
        caps=$(systemctl show sing-box.service -p "$prop" --value) || return 1
        [[ " ${caps,,} " == *' cap_dac_read_search '* && $caps != '~'* ]] || {
            err "无法确认原服务有权读取私有配置和证书（$prop），未调整权限。"; return 1;
        }
    done
)

ensure_service() {
    local backend unit existing user argv
    PNM_PACKAGE=0
    backend=$(service_backend) || return 1
    if [[ "$backend" == systemd ]]; then
        existing=$(systemctl show sing-box.service -p LoadState --value) || return 1
        case "$existing" in
            loaded)
                existing=$(systemctl show sing-box.service -p ExecStart --value) || return 1
                user=$(systemctl show sing-box.service -p User --value) || return 1
                argv="${existing#*argv\[\]=}"
                [[ "$argv" != "$existing" && $argv != *'argv[]='* ]] || {
                    err '无法确认现有服务的唯一启动命令，保留原服务。'; return 1;
                }
                argv="${argv%%;*}"
                argv=$(printf '%s' "$argv" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                if [[ $argv == "$SB_BIN run -c $CONFIG_FILE" && ( -z "$user" || "$user" == root ) ]]; then
                    return 0
                fi
                [[ $existing == *'path=/usr/bin/sing-box ;'* || $existing == *'path=/usr/bin/sing-box;'* ]] || {
                    err '现有程序路径不匹配，保留原服务。'; return 1;
                }
                pnm_package_layout "$argv" "$user" || return 1
                PNM_PACKAGE=1
                return 0 ;;
            not-found) ;;
            *) err '现有服务未正常加载，保留原服务。'; return 1 ;;
        esac
        unit=/etc/systemd/system/sing-box.service
        [[ ! -e "$unit" ]] || { err "存在未加载的服务文件，保留：$unit"; return 1; }
        [[ "$WORK_DIR" == /etc/sing-box && "$SB_BIN" == /etc/sing-box/sing-box ]] || {
            err '自定义路径请自行配置匹配的服务文件。'; return 1;
        }
        cat > "$unit" <<'UNIT'
[Unit]
Description=sing-box independent proxy nodes
After=network-online.target
Wants=network-online.target

[Service]
User=root
WorkingDirectory=/etc/sing-box
ExecStart=/etc/sing-box/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
        systemctl daemon-reload || return 1
    else
        unit=/etc/init.d/sing-box
        if [[ -e "$unit" ]]; then
            grep -Fxq "command=\"$SB_BIN\"" "$unit" && grep -Fxq "command_args=\"run -c $CONFIG_FILE\"" "$unit" || {
                err '已有 OpenRC 服务不匹配，保留原服务。'; return 1;
            }
            return 0
        fi
        [[ "$WORK_DIR" == /etc/sing-box && "$SB_BIN" == /etc/sing-box/sing-box ]] || return 1
        cat > "$unit" <<'UNIT'
#!/sbin/openrc-run
name="sing-box"
command="/etc/sing-box/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_background="yes"
pidfile="/run/sing-box.pid"
depend() { need net; }
UNIT
        chmod 755 "$unit" || return 1
    fi
}

svc_restart() {
    local backend
    backend=$(service_backend) || return 1
    if [[ "$backend" == systemd ]]; then
        systemctl restart sing-box.service || return 1
        sleep 1
        systemctl is-active --quiet sing-box.service || return 1
        systemctl enable sing-box.service >/dev/null || warn '服务已启动，但开机启动设置未成功。'
    else
        if rc-service sing-box status >/dev/null 2>&1; then rc-service sing-box restart; else rc-service sing-box start; fi || return 1
        sleep 1
        rc-service sing-box status >/dev/null || return 1
        rc-update add sing-box default >/dev/null || warn '开机启动设置未成功。'
    fi
}

svc_stop() {
    local backend; backend=$(service_backend) || return 1
    if [[ "$backend" == systemd ]]; then systemctl stop sing-box.service; else rc-service sing-box stop; fi
}

install_local_shortcut() {
    local self directory shortcut_directory temp='' shortcut_temp='' backup
    self=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    [[ -f "$self" ]] || { err '请先将本脚本保存为文件再安装本地快捷命令。'; return 1; }
    [[ "$MANAGER_PATH" == /* && "$SHORTCUT_PATH" == /* && "$MANAGER_PATH" != "$SHORTCUT_PATH" ]] || {
        err '本地管理脚本与快捷命令必须使用不同的绝对路径。'; return 1;
    }
    directory=$(dirname -- "$MANAGER_PATH") && shortcut_directory=$(dirname -- "$SHORTCUT_PATH") || return 1
    mkdir -p -- "$directory" "$shortcut_directory" || return 1
    if [[ -L "$MANAGER_PATH" || -L "$SHORTCUT_PATH" || -d "$MANAGER_PATH" || -d "$SHORTCUT_PATH" ]]; then
        err '目标位置是链接或目录，拒绝替换。'; return 1
    fi
    shortcut_temp=$(mktemp "$shortcut_directory/.menu-install.XXXXXX") || return 1
    if ! printf '#!/usr/bin/env bash\nexec bash %q "$@"\n' "$MANAGER_PATH" > "$shortcut_temp" || ! chmod 755 "$shortcut_temp"; then
        rm -f -- "$shortcut_temp"; return 1
    fi
    if [[ "$self" != "$MANAGER_PATH" ]] && ! { [[ -f "$MANAGER_PATH" && ! -L "$MANAGER_PATH" ]] && cmp -s -- "$self" "$MANAGER_PATH"; }; then
        temp=$(mktemp "$directory/.manager-install.XXXXXX") || { rm -f -- "$shortcut_temp"; return 1; }
        if ! cp -- "$self" "$temp" || ! chmod 755 "$temp"; then
            rm -f -- "$temp" "$shortcut_temp"; return 1
        fi
        if [[ -e "$MANAGER_PATH" || -L "$MANAGER_PATH" ]]; then
            backup=$(mktemp -d "$directory/.manager-backup-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || {
                rm -f -- "$temp" "$shortcut_temp"; return 1;
            }
            if ! cp -a -- "$MANAGER_PATH" "$backup/original"; then rm -f -- "$temp" "$shortcut_temp"; return 1; fi
            ok "原管理脚本已备份：$backup/original"
        fi
        # -T replaces a symlink itself, including one pointing to a directory.
        if ! mv -fT -- "$temp" "$MANAGER_PATH"; then rm -f -- "$temp" "$shortcut_temp"; return 1; fi
    fi
    if [[ -f "$SHORTCUT_PATH" && ! -L "$SHORTCUT_PATH" ]] && cmp -s -- "$shortcut_temp" "$SHORTCUT_PATH"; then
        rm -f -- "$shortcut_temp" || return 1
    else
        if [[ -e "$SHORTCUT_PATH" || -L "$SHORTCUT_PATH" ]]; then
            backup=$(mktemp -d "$shortcut_directory/.menu-backup-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || {
                rm -f -- "$shortcut_temp"; return 1;
            }
            if ! cp -a -- "$SHORTCUT_PATH" "$backup/original"; then rm -f -- "$shortcut_temp"; return 1; fi
            ok "原快捷命令已备份：$backup/original"
        fi
        if ! mv -fT -- "$shortcut_temp" "$SHORTCUT_PATH"; then rm -f -- "$shortcut_temp"; return 1; fi
    fi
    ok "以后输入 $(basename -- "$SHORTCUT_PATH") 即可打开本地定制版；快捷命令只运行本机文件。"
}
#!/usr/bin/env bash
# Link generation only. Sourcing this module performs no I/O or network access.
# Public API: derive_reality_public_key PRIVATE_KEY
#             generate_links [INBOUND_TAG] [SERVER_OVERRIDE]
# CONFIG_FILE is authoritative; META_FILE optionally supplies node names/servers.

_links_error() { printf 'Link export: %s\n' "$*" >&2; }

_links_uri() { printf '%s' "$1" | jq -Rsr '@uri'; }

_links_base64() { base64 | tr -d '\r\n'; }

_links_base64url() { _links_base64 | tr '/+' '_-' | tr -d '='; }

# X25519 PKCS#8 contains a fixed 16-byte prefix followed by the 32-byte secret.
# Keep all secret material in pipes; never create a private-key temporary file.
derive_reality_public_key() (
  set -o pipefail
  local private_key=${1-} public_key
  if [[ ! $private_key =~ ^[A-Za-z0-9_-]{43}=?$ ]]; then
    _links_error 'REALITY private key must be a base64url-encoded 32-byte key.'
    return 1
  fi
  private_key=${private_key%=}
  if ! command -v openssl >/dev/null 2>&1; then
    _links_error 'OpenSSL is required to derive the REALITY public key.'
    return 1
  fi
  if ! public_key=$(
    {
      printf '\060\056\002\001\000\060\005\006\003\053\145\156\004\042\004\040'
      printf '%s=' "$private_key" | tr '_-' '/+' | base64 --decode
    } | openssl pkey -inform DER -pubout -outform DER 2>/dev/null |
      tail -c 32 | _links_base64url
  ); then
    _links_error 'Unable to derive the REALITY public key from the inbound private key.'
    return 1
  fi
  if [[ ! $public_key =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    _links_error 'OpenSSL returned an invalid REALITY public key.'
    return 1
  fi
  printf '%s\n' "$public_key"
)

_links_valid_ipv4() {
  local address=$1 octet
  local -a octets=()
  [[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<<"$address"
  for octet in "${octets[@]}"; do
    # Reject ambiguous octal-looking addresses as well as out-of-range octets.
    [[ $octet == 0 || $octet != 0* ]] || return 1
    ((10#$octet <= 255)) || return 1
  done
}

_links_valid_ipv6() {
  local address=$1 left right group ipv4
  local -a left_groups=() right_groups=() groups=()
  [[ $address == *:* && $address =~ ^[A-Fa-f0-9:.]+$ && $address != *:::* ]] || return 1
  # read -a silently drops a trailing separator. Only :: may touch an edge.
  [[ ($address != :* || $address == ::*) && ($address != *: || $address == *::) ]] || return 1
  if [[ $address == *.* ]]; then
    ipv4=${address##*:}
    _links_valid_ipv4 "$ipv4" || return 1
    # An embedded IPv4 address occupies two of the eight hextets.
    address="${address%:*}:0:0"
  fi
  if [[ $address == *::* ]]; then
    left=${address%%::*}
    right=${address#*::}
    [[ $right != *::* ]] || return 1
    [[ -z $left ]] || IFS=: read -r -a left_groups <<<"$left"
    [[ -z $right ]] || IFS=: read -r -a right_groups <<<"$right"
    groups=("${left_groups[@]}" "${right_groups[@]}")
    # The compression marker must replace at least one hextet.
    ((${#groups[@]} < 8)) || return 1
  else
    [[ $address != :* && $address != *: ]] || return 1
    IFS=: read -r -a groups <<<"$address"
    ((${#groups[@]} == 8)) || return 1
  fi
  for group in "${groups[@]}"; do
    [[ $group =~ ^[A-Fa-f0-9]{1,4}$ ]] || return 1
  done
}

_links_valid_hostname() {
  local hostname=${1%.} label
  local -a labels=()
  [[ -n $hostname && ${#hostname} -le 253 && $hostname != *..* && $hostname != .* && $hostname != *. ]] || return 1
  IFS=. read -r -a labels <<<"$hostname"
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 && $label =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
}

# URI authorities require brackets around IPv6; VMess JSON retains the bare host.
# Also used by the core's valid_server to reject invalid hosts before committing.
_links_server() {
  local server=${1-} valid=0
  [[ $server != *[[:cntrl:]]* && $server != *[[:space:]]* ]] || return 1
  [[ $server == \[*\] ]] && server=${server:1:${#server}-2}
  if [[ $server == *:* ]]; then
    _links_valid_ipv6 "$server" && valid=1
  elif [[ $server == *.* && $server =~ ^[0-9.]+$ ]]; then
    _links_valid_ipv4 "$server" && valid=1
  else
    _links_valid_hostname "$server" && valid=1
  fi
  if ((valid == 0)); then
    _links_error 'Use a valid IPv4 address, IPv6 address, or hostname without a protocol or port; legacy nodes need a server override.'
    return 1
  fi
  printf '%s\n' "$server"
}

_links_user_name() {
  local node_name=$1 user=$2 index=$3 count=$4 user_name
  if (( count > 1 )); then
    user_name=$(jq -r '.name // empty' <<<"$user") || return 1
    [[ -n $user_name ]] || user_name="user $index"
    printf '%s / %s\n' "$node_name" "$user_name"
  else
    printf '%s\n' "$node_name"
  fi
}

_links_render_inbound() (
  set -o pipefail
  local inbound=$1 metadata=$2 override=${3-}
  local tag protocol port server authority name users user count index=0
  local uuid flow sni short_id private_key public_key recorded_key query label
  local transport host tls_mode json encoded method password server_password
  local -a links=()

  tag=$(jq -r '.tag // "(untagged)"' <<<"$inbound") || return 1
  protocol=$(jq -r '.type' <<<"$inbound") || return 1
  if ! port=$(jq -er '.listen_port | select(type == "number" and . == floor and . >= 1 and . <= 65535) | tostring' <<<"$inbound"); then
    _links_error "Inbound $tag has an invalid listening port."
    return 1
  fi
  if ! jq -e 'type == "object" and all([.name, .server, .public_key][]; . == null or type == "string")' <<<"$metadata" >/dev/null; then
    _links_error "Inbound $tag has invalid link metadata."
    return 1
  fi
  server=$override
  [[ -n $server ]] || server=$(jq -r '.server // empty' <<<"$metadata") || return 1
  server=$(_links_server "$server") || return 1
  authority=$server
  [[ $server != *:* ]] || authority="[$server]"
  name=$(jq -r '.name // empty' <<<"$metadata") || return 1
  [[ -n $name ]] || name=$tag

  if [[ $protocol == socks || $protocol == hysteria2 ]]; then
    local pwd username cert fp
    pwd=$(jq -er 'select(.users|length==1)|.users[0].password | select(type=="string" and length>0) | @uri' <<<"$inbound") || return 1
    label=$(_links_uri "$name") || return 1
    if [[ $protocol == socks ]]; then
        username=$(jq -er '.users[0].username | select(type=="string" and length>0) | @uri' <<<"$inbound") || return 1
        printf 'socks5://%s:%s@%s:%s#%s\n' "$username" "$pwd" "$authority" "$port" "$label"
    else
        cert=$(jq -er 'select(.tls.enabled==true)|.tls.certificate_path|strings' <<<"$inbound") || return 1
        fp=$(hy2_fingerprint "$cert") || return 1
        sni=$(jq -er '.tls.server_name | strings | @uri' <<<"$inbound") || return 1
        printf 'hysteria2://%s@%s:%s/?insecure=1&pinSHA256=%s&sni=%s#%s\n' "$pwd" "$authority" "$port" "${fp//:/%3A}" "$sni" "$label"
    fi
    return
  fi
  case "$protocol" in
    vless|vmess)
      if ! jq -e '.users | type == "array" and length > 0 and all(.[]; type == "object" and (.uuid | type == "string" and length > 0))' <<<"$inbound" >/dev/null; then
        _links_error "Inbound $tag has no valid users."
        return 1
      fi
      users=$(jq -c '.users[]' <<<"$inbound") || return 1
      count=$(jq -r '.users | length' <<<"$inbound") || return 1
      ;;
    shadowsocks)
      method=$(jq -r '.method // empty' <<<"$inbound") || return 1
      server_password=$(jq -r '.password // empty' <<<"$inbound") || return 1
      if [[ -z $method || $method == *:* || $method == *[[:space:]]* ]]; then
        _links_error "Inbound $tag has an invalid Shadowsocks method."
        return 1
      fi
      if jq -e '.users | type == "array" and length > 0' <<<"$inbound" >/dev/null; then
        users=$(jq -c '.users[]' <<<"$inbound") || return 1
        count=$(jq -r '.users | length' <<<"$inbound") || return 1
      else
        users=$(jq -c '{password:.password}' <<<"$inbound") || return 1
        count=1
      fi
      ;;
    *) _links_error "Inbound $tag uses an unsupported protocol: $protocol."; return 1 ;;
  esac

  if [[ $protocol == vless ]]; then
    if ! jq -e '.tls.enabled == true and .tls.reality.enabled == true and ((.transport.type // "tcp") == "tcp")' <<<"$inbound" >/dev/null; then
      _links_error "Inbound $tag is not a supported VLESS TCP REALITY inbound."
      return 1
    fi
    private_key=$(jq -r '.tls.reality.private_key // empty' <<<"$inbound") || return 1
    public_key=$(derive_reality_public_key "$private_key") || return 1
    recorded_key=$(jq -r '.public_key // empty' <<<"$metadata") || return 1
    if [[ -n $recorded_key && ${recorded_key%=} != "$public_key" ]]; then
      _links_error "Inbound $tag metadata public key does not match its configured REALITY private key."
      return 1
    fi
    sni=$(jq -r 'if (.tls.server_name // "") != "" then .tls.server_name else (.tls.reality.handshake.server // "") end' <<<"$inbound") || return 1
    short_id=$(jq -er '(.tls.reality.short_id // [""]) | if type == "array" then (.[0] // "") else error("short_id must be an array") end | select(type == "string")' <<<"$inbound") || {
      _links_error "Inbound $tag has an invalid REALITY short ID."
      return 1
    }
    if [[ -z $sni || ! $short_id =~ ^([A-Fa-f0-9]{2}){0,8}$ ]]; then
      _links_error "Inbound $tag has an invalid REALITY server name or short ID."
      return 1
    fi
    query="encryption=none&security=reality&sni=$(_links_uri "$sni")&fp=chrome&pbk=$public_key&sid=$(_links_uri "$short_id")&type=tcp"
  elif [[ $protocol == vmess ]]; then
    transport=$(jq -r '.transport.type // empty' <<<"$inbound") || return 1
    if [[ $transport != ws ]]; then
      _links_error "Inbound $tag is not a supported VMess WebSocket inbound."
      return 1
    fi
    if jq -e '.tls.reality.enabled == true' <<<"$inbound" >/dev/null; then
      _links_error "Inbound $tag uses unsupported VMess REALITY settings."
      return 1
    fi
    host=$(jq -r '(.transport.headers.Host // .transport.headers.host // "") | if type == "array" then (.[0] // "") else . end' <<<"$inbound") || return 1
    sni=$(jq -r '.tls.server_name // empty' <<<"$inbound") || return 1
    tls_mode=$(jq -r 'if .tls.enabled == true then "tls" else "" end' <<<"$inbound") || return 1
  fi

  while IFS= read -r user; do
    index=$((index + 1))
    label=$(_links_user_name "$name" "$user" "$index" "$count") || return 1
    case "$protocol" in
      vless)
        uuid=$(jq -r '.uuid' <<<"$user") || return 1
        flow=$(jq -r '.flow // empty' <<<"$user") || return 1
        encoded=$query
        [[ -z $flow ]] || encoded+="&flow=$(_links_uri "$flow")"
        links+=("vless://$(_links_uri "$uuid")@$authority:$port?$encoded#$(_links_uri "$label")")
        ;;
      vmess)
        json=$(printf '%s\n' "$user" "$inbound" | jq -cs --arg name "$label" --arg server "$server" --arg port "$port" \
          --arg host "$host" --arg tls "$tls_mode" --arg sni "$sni" \
          '.[0] as $user | {v:"2",ps:$name,add:$server,port:$port,id:$user.uuid,aid:(($user.alterId // $user.alter_id // 0)|tostring),net:"ws",type:"none",host:$host,path:(.[1].transport.path // "/"),tls:$tls,sni:$sni,scy:"auto"}') || return 1
        encoded=$(printf '%s' "$json" | _links_base64) || return 1
        links+=("vmess://$encoded")
        ;;
      shadowsocks)
        password=$(jq -er '.password | select(type == "string" and length > 0)' <<<"$user") || {
          _links_error "Inbound $tag has an invalid Shadowsocks password."
          return 1
        }
        if [[ $method == 2022-* ]] && jq -e '.users | type == "array" and length > 0' <<<"$inbound" >/dev/null; then
          [[ -n $server_password ]] || { _links_error "Inbound $tag has no Shadowsocks server password."; return 1; }
          password="$server_password:$password"
        fi
        encoded=$(printf '%s:%s' "$method" "$password" | _links_base64url) || return 1
        links+=("ss://$encoded@$authority:$port#$(_links_uri "$label")")
        ;;
    esac
  done <<<"$users"
  printf '%s\n' "${links[@]}"
)

generate_links() (
  set -o pipefail
  local tag=${1-} override=${2-} metadata='{}' inbounds inbound inbound_tag node rendered
  local -a links=()
  if [[ -z ${CONFIG_FILE-} || ! -r $CONFIG_FILE ]]; then
    _links_error 'The runtime configuration is not readable.'
    return 1
  fi
  if ! jq -e 'type == "object" and (.inbounds | type == "array")' "$CONFIG_FILE" >/dev/null; then
    _links_error 'The runtime configuration must contain an inbounds array.'
    return 1
  fi
  if [[ -n ${META_FILE-} && -e $META_FILE ]]; then
    if ! metadata=$(jq -ce 'select(type == "object") | (.nodes // {}) | select(type == "object")' "$META_FILE"); then
      _links_error 'Node metadata is invalid or unreadable.'
      return 1
    fi
  fi
  if [[ -n $tag ]]; then
    if ! jq -e --arg tag "$tag" '[.inbounds[] | select(.tag == $tag)] | length == 1' "$CONFIG_FILE" >/dev/null; then
      _links_error "The inbound tag must identify exactly one inbound: $tag."
      return 1
    fi
    inbounds=$(jq -c --arg tag "$tag" '.inbounds[] | select(.tag == $tag)' "$CONFIG_FILE") || return 1
  else
    inbounds=$(jq -c '.inbounds[] | select(.type == "vless" or .type == "vmess" or .type == "shadowsocks" or .type == "socks" or .type == "hysteria2")' "$CONFIG_FILE") || return 1
  fi
  if [[ -z $inbounds ]]; then
    _links_error 'No supported inbound is available for link export.'
    return 1
  fi
  while IFS= read -r inbound; do
    inbound_tag=$(jq -r '.tag // empty' <<<"$inbound") || return 1
    node=$(jq -c --arg tag "$inbound_tag" '.[$tag] // {}' <<<"$metadata") || return 1
    rendered=$(_links_render_inbound "$inbound" "$node" "$override") || return 1
    links+=("$rendered")
  done <<<"$inbounds"
  # Buffer first: an invalid later inbound must not leave partially valid output.
  printf '%s\n' "${links[@]}"
)
# Called with the configuration lock held and a private staging directory.
# The caller publishes this directory only after BOTH files are complete.
render_subscriptions() (
    set -o pipefail
    umask 077
    local config=$1 metadata=$2 out=$3 rows kind inbound node proxy link cert fp
    local -a uris=() proxies=()
    [[ -d "$out" && ! -L "$out" ]] || return 1
    # Use only managed tags. Never fall back to exporting another application's
    # credentials. JSON strings escape all tabs and newlines in the row stream.
    rows=$(jq -rs --slurpfile meta "$metadata" '
      def nonempty: type == "string" and length > 0;
      def unique_label($used; $base; $i):
        (if $i == 1 then $base else "\($base) (\($i))" end) as $name |
        if $used[$name | ascii_downcase] then unique_label($used; $base; $i + 1) else $name end;
      # Project each managed listener into client endpoints only. Relay data
      # never supplies auth, TLS, transport, a quota or a new sing-box tag.
      def endpoints($n; $m):
        ($m | if has("relays") then .relays else [] end) as $via |
        if ($via|type)!="array" or
           (($m|has("hide_direct")) and ($m.hide_direct|type)!="boolean") or
           ($m.hide_direct and ($via|length)==0) then error("invalid relay settings") else . end |
        (if $m.hide_direct then empty else {name:$m.name,server:$m.server,port:$n.listen_port} end),
        ($via[] |
         if type=="object" and
            (.name|type=="string" and length<=128 and test("\\S") and (test("[[:cntrl:]]")|not)) and
            (.server|type=="string" and length>0 and (test("[[:space:][:cntrl:]]")|not)) and
            (.port|type=="number" and .==floor and .>=1 and .<=65535)
         then {name,server,port} else error("invalid relay endpoint") end);
      def clash($m):
        .users[0] as $user |
        {name:$m.name, server:($m.server|ltrimstr("[")|rtrimstr("]")), port:.listen_port} +
        (if .type == "vless" then
           if ($m.public_key|nonempty|not) then error("missing Reality public key") else
             {type:"vless",uuid:$user.uuid,network:"tcp",tls:true,udp:true,
              servername:(.tls.server_name // .tls.reality.handshake.server),"client-fingerprint":"chrome",
              "reality-opts":{"public-key":($m.public_key|rtrimstr("=")),"short-id":.tls.reality.short_id[0]}} +
             (if ($user.flow|nonempty) then {flow:$user.flow} else {} end)
           end
         elif .type == "vmess" then
           {type:"vmess",uuid:$user.uuid,alterId:($user.alterId // $user.alter_id // 0),cipher:"auto",
            network:"ws",tls:(.tls.enabled // false),udp:true,"ws-opts":{path:(.transport.path // "/")}} +
           (if (.tls.server_name|nonempty) then {servername:.tls.server_name} else {} end)
         elif .type == "shadowsocks" then
           {type:"ss",cipher:.method,password:.password,udp:true}
         elif .type == "hysteria2" then
           {type:"hysteria2",password:$user.password,sni:.tls.server_name,"skip-cert-verify":false,alpn:["h3"]}
         elif .type == "socks" and ($user.username|nonempty) and ($user.password|nonempty) then
           {type:"socks5",username:$user.username,password:$user.password,udp:false}
         else error("invalid managed protocol or credentials") end);
      if length != 1 or (.[0]|type) != "object" or ((.[0].inbounds // [])|type) != "array" or
         ($meta|length) != 1 or ($meta[0].nodes|type) != "object"
      then error("invalid subscription input") else .[0] end |
      $meta[0].nodes as $nodes |
      [.inbounds[]? | .tag as $tag | select(($tag|nonempty) and ($nodes|has($tag)))] as $managed |
      if ($managed|map(.tag)|sort) != ($nodes|keys) then error("missing or duplicate managed tag") else . end |
      reduce $managed[] as $n (
        {used:{auto:true,proxy:true,direct:true,reject:true,"reject-drop":true,pass:true,compatible:true,global:true},rows:[]};
        $nodes[$n.tag] as $m |
        if ($m.name|nonempty|not) or ($m.server|nonempty|not) or
           (($n.users // [])|length) != (if $n.type == "shadowsocks" then 0 else 1 end)
        then error("invalid managed node or unexpected extra users") else . end |
        reduce endpoints($n; $m) as $endpoint (.;
          unique_label(.used; $endpoint.name; 1) as $name |
          .used[$name|ascii_downcase] = true |
          {name:$name,server:$endpoint.server,public_key:$m.public_key} as $entry |
          ($n | .listen_port=$endpoint.port) as $client |
          .rows += [[$n.type,($client|tojson),($entry|tojson),($client|clash($entry)|tojson)]|join("\t")]
        )
      ) | .rows[]' "$config") || { err '订阅生成失败，请检查节点标签、凭据、名称和中转记录。'; return 1; }
    while IFS=$'\t' read -r kind inbound node proxy; do
        [[ -n "$kind" ]] || continue
        link=$(_links_render_inbound "$inbound" "$node") || return 1
        [[ -n "$link" && "$link" != *$'\n'* ]] || return 1
        if [[ "$kind" == hysteria2 ]]; then
            cert=$(jq -er '.tls.certificate_path' <<<"$inbound") || return 1
            fp=$(hy2_fingerprint "$cert") || return 1
            [[ $fp =~ ^([a-fA-F0-9]{2}:){31}[a-fA-F0-9]{2}$ ]] || return 1
            proxy=$(jq -c --arg fp "$fp" '.fingerprint=$fp' <<<"$proxy") || return 1
        fi
        uris+=("$link")
        proxies+=("$proxy")
    done <<<"$rows"
    # JSON is valid YAML. Only explicitly selected public fields reach the
    # profile, never the server private keys, file names or quota metadata.
    local sub_tmp='' clash_tmp=''
    trap 'rm -f -- "$sub_tmp" "$clash_tmp"' EXIT
    sub_tmp=$(mktemp "$out/.sub.XXXXXX") || return 1
    clash_tmp=$(mktemp "$out/.clash.XXXXXX") || return 1
    if (( ${#uris[@]} )); then
        printf '%s\n' "${uris[@]}" | _links_base64 > "$sub_tmp" || return 1
    fi
    # Never probe SOCKS5 automatically: its password travels in clear text.
    printf '%s\n' "${proxies[@]}" | jq -s '
      map(.name) as $names |
      map(select(.type != "socks5") | .name) as $auto |
      (if ($auto|length) > 0 then
         [{name:"Auto",type:"url-test",proxies:$auto,url:"https://www.gstatic.com/generate_204",interval:600}]
       else [] end) as $tests |
      {"mixed-port":7890,mode:"rule",proxies:.} +
      (if length == 0 then {"proxy-groups":[],rules:["MATCH,REJECT"]}
       else {"proxy-groups":([{name:"Proxy",type:"select",proxies:(($tests|map(.name)) + $names + ["DIRECT"])}] + $tests),
             rules:["GEOIP,CN,DIRECT","MATCH,Proxy"]} end)' > "$clash_tmp" || return 1
    mv -fT -- "$sub_tmp" "$out/sub.txt" && mv -fT -- "$clash_tmp" "$out/clash.yaml"
)
# Local snapshots remain private. First online publication requires explicit consent.
FEED_STATE="$STATE_DIR/publish.json"
FEED_CONF=/etc/nginx/conf.d/proxy-node-manager.conf
FEED_ROOT=/var/lib/pnm-subscriptions
FEED_LOCAL="$STATE_DIR/subscriptions"

# Publish two files together by switching one relative symlink.
drop_release() {
    local root=$1 release=$2
    [[ "$release" =~ ^release\.[A-Za-z0-9]{8}$ && ! -L "$root/$release" ]] || return 1
    rm -f -- "$root/$release/sub.txt" "$root/$release/clash.yaml" && rmdir -- "$root/$release"
}

switch_release() (
    local root=$1 group=${2-} stage link old=''
    [[ -d "$root" && ! -L "$root" ]] || return 1
    if [[ -L "$root/current" ]]; then
        old=$(readlink "$root/current") || return 1
        [[ "$old" =~ ^release\.[A-Za-z0-9]{8}$ ]] || return 1
    elif [[ -e "$root/current" ]]; then return 1; fi
    stage=$(mktemp -d "$root/release.XXXXXXXX") || return 1
    link="$stage.link"
    trap 'if [[ -n "$stage" ]]; then rm -f -- "$link"; drop_release "$root" "${stage##*/}" || true; fi' EXIT
    render_subscriptions "$CONFIG_FILE" "$META_FILE" "$stage" || return 1
    if [[ -n "$group" ]]; then
        chgrp "$group" "$stage" "$stage/sub.txt" "$stage/clash.yaml" &&
        chmod 750 "$stage" && chmod 640 "$stage/sub.txt" "$stage/clash.yaml" || return 1
    fi
    ln -s "${stage##*/}" "$link" && mv -Tf -- "$link" "$root/current" || return 1
    stage=''
    [[ -z "$old" ]] || drop_release "$root" "$old" || warn '旧订阅文件仍在，请检查目录权限。'
    return 0
)

feed_read() {
    local row file=${1:-$FEED_STATE}
    [[ -f "$file" && ! -L "$file" ]] || return 1
    row=$(jq -er '[.scheme,.host,.port,.token,.group,.cert,.key] | @tsv' "$file") || return 1
    IFS=$'\t' read -r feed_scheme feed_host feed_port feed_token feed_group feed_cert feed_key <<<"$row" || return 1
    valid_port "$feed_port" && valid_server "$feed_host" && [[ "$feed_host" != *:* &&
       "$feed_token" =~ ^[a-f0-9]{48}$ && "$feed_group" =~ ^(www-data|nginx|http)$ ]] || return 1
    if [[ $feed_scheme == https ]]; then
        [[ "$feed_cert" =~ ^/[a-zA-Z0-9_./-]+$ && "$feed_key" =~ ^/[a-zA-Z0-9_./-]+$ ]]
    else
        [[ $feed_scheme == http && $feed_cert == - && $feed_key == - ]]
    fi
}

# A profile title belongs to the subscription host, independent of node labels.
# Reuse the lookup from interactive_add only for that same address.
feed_auto_title() {
    local host=$1 hint=${2:-} ip fallback=''
    if [[ -n "$hint" && "$hint" != VPS ]]; then printf '%s\n' "$hint"; return 0; fi
    if valid_sni "$host"; then fallback=$(detect_public_address) || return 1; fi
    ip=$(geo_target "$host" "$fallback") || return 1
    ok "正在通过 Country.is 查询公网 IP $ip 的 Clash 订阅名称…"
    geo_country "$ip"
}

feed_default_title() {
    local title
    if title=$(feed_auto_title "$@") && [[ -n "$title" ]]; then
        printf '%s\n' "$title"
    else
        warn '国家识别失败，订阅名暂用 VPS。可在 7 → 6 重新识别或自定义。'
        printf 'VPS\n'
    fi
}

# Only canonical, URL-encoded filename bytes enter the Nginx template.
feed_encode_title() {
    printf '%s' "$1" | jq -ersR '
        select(length >= 1 and length <= 60 and test("\\S")) |
        select(test("[\\x00-\\x1f\\x7f-\\x9f/\\\\:*?\"<>|\\x27]") | not) |
        select(. != "." and . != "..") | @uri'
}

feed_nginx() {
    local ssl='' tls='' encoded=${1:-} clash
    # No argument must reproduce v3.0.4 byte for byte, including whitespace.
    clash="    location = /$feed_token/clash.yaml { alias $FEED_ROOT/current/clash.yaml; }"
    if [[ -n "$encoded" ]]; then
        [[ ${#encoded} -le 720 && $encoded =~ ^([a-zA-Z0-9._~-]|%[0-9A-F]{2})+$ ]] || return 1
        # Adding a location header stops inheritance of the server's no-store.
        clash="    location = /$feed_token/clash.yaml {
        alias $FEED_ROOT/current/clash.yaml;
        add_header Cache-Control \"no-store\" always;
        add_header Content-Disposition \"attachment; filename*=UTF-8''$encoded\";
    }"
    fi
    if [[ "$feed_scheme" == https ]]; then
        ssl=' ssl'
        tls="ssl_certificate $feed_cert;
    ssl_certificate_key $feed_key;
    ssl_protocols TLSv1.2 TLSv1.3;"
    fi
    cat <<NGINX
# Managed by proxy-node-manager v3. Dedicated subscription port.
server {
    listen $feed_port$ssl default_server;
    server_name _;
    $tls
    access_log off;
    open_file_cache off;
    if_modified_since off;
    etag off;
    error_log /dev/null crit;
    default_type text/plain;
    add_header Cache-Control "no-store" always;
    location = /$feed_token/sub.txt { alias $FEED_ROOT/current/sub.txt; }
$clash
    location / { return 404; }
}
NGINX
}
feed_owned() {
    local checked
    feed_title='' feed_encoded=''
    feed_read && [[ -f "$FEED_CONF" && ! -L "$FEED_CONF" && -d "$FEED_ROOT" && ! -L "$FEED_ROOT" ]] || return 1
    # Keep the title in just one file so interrupted upgrades cannot desync
    # publish.json. Validate, round-trip, then compare the entire template.
    feed_encoded=$(sed -n "s/^        add_header Content-Disposition \"attachment; filename\\*=UTF-8''\\(.*\\)\";$/\\1/p" "$FEED_CONF") || return 1
    if [[ -n "$feed_encoded" ]]; then
        [[ ${#feed_encoded} -le 720 && $feed_encoded =~ ^([a-zA-Z0-9._~-]|%[0-9A-F]{2})+$ ]] || return 1
        feed_title=$(printf '%b' "${feed_encoded//%/\\x}") || return 1
        checked=$(feed_encode_title "$feed_title") && [[ "$checked" == "$feed_encoded" ]] || return 1
    fi
    cmp -s -- "$FEED_CONF" <(feed_nginx "$feed_encoded")
}

refresh_subscriptions() {
    # Local files are snapshots. The published pair is kept in sync with live credentials.
    if [[ -e "$FEED_STATE" || -L "$FEED_STATE" || -e "$FEED_CONF" || -L "$FEED_CONF" ]]; then
        feed_owned && switch_release "$FEED_ROOT" "$feed_group" || {
            err '在线订阅更新失败，检查 Nginx 站点与发布目录。'; return 1;
        }
    fi
    return 0
}

feed_export() (
    acquire_lock && [[ -f "$CONFIG_FILE" ]] || { err '请先创建节点。'; return 1; }
    jq -e '.nodes | length > 0' "$META_FILE" >/dev/null || {
        err '还没有成功创建的受管节点。旧节点不在此快照中，请先从主菜单 1 新增。'; return 1;
    }
    warn '本地快照不会更新旧版链接。要查看 Clash Verge 和 v2rayN 订阅，请在主菜单按 9。'
    mkdir -p "$FEED_LOCAL" && switch_release "$FEED_LOCAL" || return 1
    ok "本次快照（含凭据，仅 root 可读）"
    printf '%s\n' "$FEED_LOCAL/current/sub.txt" "$FEED_LOCAL/current/clash.yaml"
)

feed_urls() {
    local base
    feed_owned || { err '没有有效的在线订阅。'; return 1; }
    base="$feed_scheme://$feed_host:$feed_port/$feed_token"
    printf '\n===== 在线订阅（自动更新） =====\n'
    printf 'Clash Verge 订阅\n%s/clash.yaml\n\nv2rayN 订阅\n%s/sub.txt\n\n' "$base" "$base"
    if [[ -n "$feed_title" ]]; then
        ok "Clash Verge 首次导入显示「$feed_title」。订阅管理 6 可改名。"
        warn '已导入的卡片会保留旧名，右键卡片 → 编辑信息 → 名称即可修改。'
    fi
    warn "订阅端口 TCP $feed_port。请核对云安全组和本机防火墙。"
    warn '链接包含所有受管节点的凭据，请勿公开。以后新增节点只需刷新客户端订阅。主菜单按 9 可再次查看。'
    if [[ "$feed_scheme" == https && ${suppress_qr:-0} == 0 ]]; then
        qr_draw '小火箭 · 整组 HTTPS 订阅码（应用内扫码，或复制上方 sub.txt 链接）。单节点直连请按 11。' "$base/sub.txt" ||
            warn '订阅链接有效，可复制 sub.txt 导入。'
    elif [[ "$feed_scheme" == http ]]; then
        warn '这是已有 HTTP 订阅，地址保持原样。需改 HTTPS 可在 7 → 5 关闭后按 9 重新发布，旧链接将失效。'
    fi
    return 0
}

reload_feed() {
    nginx -t && systemctl reload nginx || return 1
}

feed_probe() (
    local file base headers expected=${1:-${feed_encoded:-}}
    base="$feed_scheme://$feed_host:$feed_port/$feed_token"
    headers=$(mktemp "$STATE_DIR/headers.XXXXXXXX") || return 1
    trap 'rm -f -- "$headers"' EXIT
    for file in sub.txt clash.yaml; do
        # Keep the secret URL out of ps and do not honor external proxy environment variables.
        printf 'url = "%s/%s"\n' "$base" "$file" |
            curl -q -fsS --max-time 8 --noproxy '*' --connect-to "$feed_host:$feed_port:127.0.0.1:$feed_port" -D "$headers" -K - |
            cmp -s -- - "$FEED_ROOT/current/$file" || return 1
        if [[ "$file" == clash.yaml && -n "$expected" ]]; then
            tr -d '\r' < "$headers" | grep -Fix "Content-Disposition: attachment; filename*=UTF-8''$expected" >/dev/null || return 1
        fi
    done
)

# Change only the owned site, never the token, release symlink or credentials.
# A hard link identifies this transaction's file even if a signal interrupts mv.
feed_set_title() (
    local title=$1 encoded stage committed=0
    [[ $LOCK_HELD == 1 ]] && feed_owned || return 1
    encoded=$(feed_encode_title "$title") || { err '请使用 1–60 个字符，避开引号、斜杠和文件名特殊符号。'; return 1; }
    [[ "$feed_encoded" != "$encoded" ]] || return 0
    stage=$(mktemp -d "${FEED_CONF%/*}/.pnm-title.XXXXXXXX") || return 1
    trap 'if [[ $committed == 0 && "$stage/installed" -ef "$FEED_CONF" ]]; then
              mv -fT -- "$stage/previous" "$FEED_CONF" || { err "原站点配置保存在 $stage/previous，请检查 Nginx。"; exit 1; }
              reload_feed || warn "已恢复原配置文件，请检查 Nginx 重载状态。"
          fi
          rm -f -- "$stage/new" "$stage/installed" "$stage/previous"
          rmdir -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    ln -- "$FEED_CONF" "$stage/previous" && feed_nginx "$encoded" > "$stage/new" &&
        ln -- "$stage/new" "$stage/installed" && [[ "$stage/previous" -ef "$FEED_CONF" ]] &&
        mv -fT -- "$stage/new" "$FEED_CONF" && reload_feed && sleep 1 && feed_probe "$encoded" || return 1
    committed=1
    ok "Clash Verge 新导入的订阅名为「$title」，原链接不变。"
)

interactive_feed_title() (
    local target title expected
    feed_owned || { err '请先用主菜单 9 开启本工具的在线订阅。'; return 1; }
    target=$feed_host expected=$feed_token
    ok "当前 Clash Verge 订阅名为「${feed_title:-clash.yaml}」。只影响新导入的卡片，原链接不变。"
    prompt_read '输入自定义名称，回车按 IP 重新识别，0 取消：' title || return 0
    [[ "$title" != 0 ]] || return 0
    if [[ -z "$title" ]]; then
        title=$(feed_auto_title "$target") || { warn '识别失败，已保留原名。'; return 1; }
    fi
    acquire_lock && feed_owned && [[ "$feed_token" == "$expected" && "$feed_host" == "$target" ]] || {
        err '订阅已变化，请重新打开菜单。'; return 1;
    }
    feed_set_title "$title" && feed_urls
)

feed_clear_files() {
    local target
    [[ -d "$FEED_ROOT" && ! -L "$FEED_ROOT" ]] || return 1
    if [[ -L "$FEED_ROOT/current" ]]; then
        target=$(readlink "$FEED_ROOT/current") || return 1
        [[ "$target" =~ ^release\.[A-Za-z0-9]{8}$ ]] || return 1
        rm -f -- "$FEED_ROOT/current" && drop_release "$FEED_ROOT" "$target" || return 1
    fi
    rmdir -- "$FEED_ROOT" || warn '发布目录非空，已保留。'
}

feed_disable() (
    acquire_lock || return 1
    if ! feed_present && [[ -f "$IP_CA/cleanup" && ! -L "$IP_CA" && ! -L "$IP_CA/cleanup" ]]; then
        exec 8>"$IP_CA/operation.lock" && flock -n 8 || return 1
        ipcert_cleanup && ok '已完成证书任务清理。'
        return $?
    fi
    feed_owned || { err '无法确认发布配置归属，未删除。'; return 1; }
    local saved managed_ip=''
    if ipcert_owned "$feed_host" "$feed_cert" "$feed_key"; then
        managed_ip=$feed_host
        if [[ -d "$IP_CA" && ! -L "$IP_CA" && -f "$IP_CA/managed-v1" && ! -L "$IP_CA/cleanup" ]]; then
            exec 8>"$IP_CA/operation.lock" && flock -n 8 || { err '证书任务运行中，请稍后关闭。' ; return 1; }
            printf '%s\n' "$managed_ip" > "$IP_CA/cleanup" || return 1
        else
            err '证书管理目录缺失或已更改，未关闭。'; return 1
        fi
    fi
    saved=$(mktemp "$STATE_DIR/nginx-saved.XXXXXXXX") || return 1
    cp -- "$FEED_CONF" "$saved" && rm -- "$FEED_CONF" || return 1
    if ! reload_feed; then
        install -m 600 "$saved" "$FEED_CONF" && reload_feed || warn "请检查 Nginx，备份在 $saved"
        return 1
    fi
    rm -f -- "$FEED_STATE" "$saved" && feed_clear_files || return 1
    if [[ -n "$managed_ip" ]]; then
        ipcert_cleanup || { warn '已关闭订阅。请核对续期任务后在 7 → 5 重新清理。'; return 1; }
    fi
    ok '已关闭本工具的订阅站点。已导出的节点凭据仍有效，若泄露请另行改密。'
)

# One dedicated Certbot lineage per subscription IP. Separate paths prevent a
# distro-wide renew job or an older hand-installed pnm-sub site from taking over.
IP_CA=/var/lib/pnm-ip-cert
IP_WEB=/var/www/pnm-ip-cert
IP_CONF=/etc/nginx/conf.d/pnm-ip-cert.conf
IP_UNIT=/etc/systemd/system/pnm-ip-cert
IP_TIMER=pnm-ip-cert.timer
IP_CB="$IP_CA/venv/bin/certbot"

ipcert_valid_ip() { _links_valid_ipv4 "$1" && geo_public_ip "$1"; }

ipcert_choose() {
    local wanted=${1:-} local_ips detected
    local_ips=$(egress_addresses 2>/dev/null) || local_ips=''
    if ipcert_valid_ip "$wanted" && grep -Fxq -- "$wanted" <<<"$local_ips"; then
        printf '%s\n' "$wanted"; return 0
    fi
    detected=$(detect_public_address) && ipcert_valid_ip "$detected" || return 1
    # NAT hosts can publish using the detected public address. A node
    # hostname (possibly behind a CDN) is never used as an IP certificate.
    printf '%s\n' "$detected"
}

ipcert_nginx() {
    cat <<SITE
# Managed by proxy-node-manager: ACME HTTP-01 only.
server {
    listen 80;
    server_name $1;
    access_log off;
    location ^~ /.well-known/acme-challenge/ {
        root $IP_WEB;
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 404; }
}
SITE
}

ipcert_service() {
    cat <<UNIT
[Unit]
Description=Renew the proxy-node-manager subscription IP certificate
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
UMask=0022
ExecStart=/bin/bash $MANAGER_PATH --renew-ip-cert
TimeoutStartSec=900
UNIT
}

ipcert_timer() {
    cat <<'TIMER'
[Unit]
Description=Check the subscription certificate every six hours

[Timer]
OnCalendar=*-*-* 00,06,12,18:15:00
RandomizedDelaySec=900
Persistent=true

[Install]
WantedBy=timers.target
TIMER
}

# Refuse foreign files, including edited units, symlinks and service overrides.
ipcert_same() {
    local path=$1; shift
    [[ -f "$path" && ! -L "$path" ]] && cmp -s -- "$path" <("$@")
}

ipcert_put() (
    local path=$1 stage; shift
    if [[ -e "$path" || -L "$path" ]]; then
        ipcert_same "$path" "$@" || { err "保留已有文件，未覆盖 $path"; return 1; }
        return 0
    fi
    stage=$(mktemp "${path%/*}/.pnm-ip.XXXXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    "$@" > "$stage" && chmod 644 "$stage" && ln -T -- "$stage" "$path"
)

ipcert_owned() {
    ipcert_valid_ip "$1" && [[ "$2" == "$IP_CA/config/live/pnm-$1/fullchain.pem" &&
        "$3" == "$IP_CA/config/live/pnm-$1/privkey.pem" ]]
}

ipcert_paths_safe() {
    local file
    for file in "$IP_CA" "$IP_CA/venv" "$IP_WEB" "$IP_WEB/.well-known" "$IP_WEB/.well-known/acme-challenge" \
            /etc/nginx/conf.d /var/www; do
        [[ ! -L "$file" ]] || { err "拒绝使用符号链接 $file"; return 1; }
    done
    if [[ -e "$IP_CA" ]]; then
        [[ -d "$IP_CA" && -O "$IP_CA" && -f "$IP_CA/managed-v1" && ! -L "$IP_CA/managed-v1" ]] || {
            err "证书目录不属于此工具，已保留 $IP_CA"; return 1;
        }
    else
        mkdir -m 700 -- "$IP_CA" && : > "$IP_CA/managed-v1" || return 1
    fi
    [[ -O "$IP_CA" ]] && chmod 700 "$IP_CA"
}

ipcert_install() (
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    local -a deps=()
    if command -v nginx >/dev/null; then
        systemctl is-active --quiet nginx || { err 'Nginx 已安装但未运行，请先核对原站点。'; return 1; }
        nginx -t || return 1
    else
        if ss -H -lnt 'sport = :80' | grep -q .; then
            err 'TCP 80 已有其他服务，保留原服务。可在 7 → 2 使用自有证书。'; return 1
        fi
        deps+=(nginx)
    fi
    if [[ ! -x "$IP_CB" ]]; then deps+=(python3 python3-venv ca-certificates); fi
    if ((${#deps[@]})); then
        command -v apt-get >/dev/null || { err '自动安装 Certbot 环境支持 Debian / Ubuntu。其他系统可用 7 → 2 的自有证书模式。'; return 1; }
        dns_preflight && apt-get update && apt-get install -y --no-install-recommends "${deps[@]}" || return 1
    fi
    if [[ ! -x "$IP_CB" ]]; then
        python3 -I -m venv "$IP_CA/venv" &&
        "$IP_CA/venv/bin/python" -I -m pip --isolated --disable-pip-version-check install \
             --index-url https://pypi.org/simple --only-binary=:all: 'certbot>=5.4,<7' || return 1
    fi
    "$IP_CB" --version || return 1
    if [[ " ${deps[*]} " == *" nginx "* ]]; then systemctl enable --now nginx.service; fi
)

ipcert_probe() (
    local host=$1 dir="$IP_WEB/.well-known/acme-challenge" f got nonce
    nonce=$(random_hex 16) && f=$(mktemp "$dir/pnm-XXXXXXXX") || return 1
    trap 'rm -f -- "$f"' EXIT
    printf '%s' "$nonce" > "$f" && chmod 644 "$f" || return 1
    got=$(curl -q -4fsS --max-time 6 --max-filesize 128 --noproxy '*' --connect-to "$host:80:127.0.0.1:80" \
        "http://$host/.well-known/acme-challenge/${f##*/}") && [[ "$got" == "$nonce" ]]
)

ipcert_cb() (
    # HTTP-01 tokens must be readable by the Nginx worker. Certbot protects
    # private keys separately, under our root-only directory.
    umask 022
    "$IP_CB" "$@" --config-dir "$IP_CA/config" --work-dir "$IP_CA/work" --logs-dir "$IP_CA/logs" --non-interactive
)

ipcert_verify() {
    local host=$1 live=$2
    [[ -s "$live/privkey.pem" && -s "$live/fullchain.pem" ]] &&
        openssl x509 -noout -checkend 3600 -in "$live/cert.pem" >/dev/null &&
        openssl verify -purpose sslserver -verify_ip "$host" -untrusted "$live/chain.pem" "$live/cert.pem" >/dev/null
}

ipcert_served() {
    local expected actual pem
    expected=$(openssl x509 -noout -fingerprint -sha256 -in "$feed_cert") || return 1
    pem=$(timeout 7 openssl s_client -noservername -connect "127.0.0.1:$feed_port" </dev/null 2>/dev/null) || return 1
    actual=$(openssl x509 -noout -fingerprint -sha256 <<<"$pem") || return 1
    [[ -n "$expected" && "$expected" == "$actual" ]]
}

# Run by the manager's dedicated systemd timer. A failed Nginx reload must be
# retried even if Certbot already advanced the live symlinks last time.
ipcert_renew() (
    umask 077
    [[ -f "$IP_CA/managed-v1" && ! -L "$IP_CA" ]] || return 1
    exec 8>"$IP_CA/operation.lock" && flock -w 60 8 || return 1
    feed_owned && [[ $feed_scheme == https ]] && ipcert_owned "$feed_host" "$feed_cert" "$feed_key" || {
        err '未检测到本工具的自动 HTTPS 订阅，已跳过续期。'; return 1;
    }
    ipcert_same "$IP_CONF" ipcert_nginx "$feed_host" && ipcert_probe "$feed_host" || {
        err '证书验证站点已改变或 TCP 80 不可用，停止续期。'; return 1;
    }
    ipcert_cb renew --cert-name "pnm-$feed_host" --quiet --no-random-sleep-on-renew || return 1
    ipcert_verify "$feed_host" "${feed_cert%/*}" || return 1
    local digest
    digest=$(sha256sum "$feed_cert") || return 1
    if [[ ! -f "$IP_CA/loaded.sha256" || "$(cat "$IP_CA/loaded.sha256")" != "$digest" ]] || ! ipcert_served; then
        reload_feed && sleep 1 && ipcert_served && feed_probe || return 1
        printf '%s\n' "$digest" > "$IP_CA/loaded.sha256" || return 1
    fi
)

# Only retire files which exactly match our own templates. Leave the isolated
# lineage in place for reactivation, so a re-publish does not force issuance.
ipcert_cleanup() {
    local addr
    read -r addr < "$IP_CA/cleanup" && ipcert_valid_ip "$addr" &&
        ipcert_retire "$addr" && rm -f -- "$IP_CA/cleanup"
}

ipcert_unit_owned() {
    local unit=$1 path extra
    path=$(systemctl show "${unit##*/}" -p FragmentPath --value) &&
    extra=$(systemctl show "${unit##*/}" -p DropInPaths --value) &&
    [[ "$path" == "$unit" && -z "$extra" ]]
}

ipcert_retire() {
    local ip=$1
    if ipcert_same "$IP_UNIT.timer" ipcert_timer && ipcert_same "$IP_UNIT.service" ipcert_service; then
        ipcert_unit_owned "$IP_UNIT.timer" && ipcert_unit_owned "$IP_UNIT.service" || {
            err '发现外部 systemd 覆盖设置，保留续期任务。'; return 1;
        }
        systemctl disable --now "$IP_TIMER" || return 1
        rm -f -- "$IP_UNIT.timer" "$IP_UNIT.service" && systemctl daemon-reload || return 1
    elif [[ -e "$IP_UNIT.timer" || -e "$IP_UNIT.service" ]]; then
        warn '续期单元有外部改动，已保留，请核对 pnm-ip-cert.timer。'
        return 1
    fi
    if ipcert_same "$IP_CONF" ipcert_nginx "$ip"; then
        rm -f -- "$IP_CONF" && reload_feed || return 1
    elif [[ -e "$IP_CONF" ]]; then
        warn 'TCP 80 验证站点已经修改，已保留。'
    fi
}

ipcert_activate() (
    local ip=$1 port=$2 hint=${3:-} title live pending=1 new_conf=0 new_service=0 new_timer=0
    local legacy=/etc/letsencrypt/live/pnm-sub
    umask 077
    ipcert_valid_ip "$ip" && valid_port "$port" && feed_has_nodes && ! feed_present && ! port_in_use "$port" || return 1
    [[ "$(service_backend)" == systemd && "$MANAGER_PATH" == /usr/local/lib/proxy-node-manager/manager.sh &&
       "$WORK_DIR" == /etc/sing-box && -f "$MANAGER_PATH" && ! -L "$MANAGER_PATH" ]] || {
        err '自动续期需要标准安装路径和 systemd。自定义路径请在 7 → 2 使用自有证书。'; return 1;
    }
    ipcert_paths_safe || return 1
    exec 8>"$IP_CA/operation.lock" && flock -n 8 || { err '其他证书任务正在运行，请稍后重试。'; return 1; }
    ! feed_present || return 1
    title=$(feed_default_title "$ip" "$hint") || return 1
    if [[ -e "$IP_CA/cleanup" ]]; then err '上次关闭未完成，请先在 7 → 5 重试清理。'; return 1; fi
    if ipcert_verify "$ip" "$legacy" 2>/dev/null && systemctl is-active --quiet pnm-cert-renew.timer; then
        systemctl is-enabled --quiet pnm-cert-renew.timer || { err '原有续期任务未设开机启用，请先核对。'; return 1; }
        ok '复用既有 IP 证书和原续期任务。'
        feed_activate https "$ip" "$port" "$legacy/fullchain.pem" "$legacy/privkey.pem" "$title"
        return $?
    fi
    live="$IP_CA/config/live/pnm-$ip"
    local path
    for path in "$IP_UNIT.timer" "$IP_UNIT.service"; do
        if [[ -e "$path" || -L "$path" || -e "$path.d" ]] ||
           systemctl cat "${path##*/}" >/dev/null 2>&1; then
            err "发现同名系统单元，未覆盖 $path。请先核对。"; return 1
        fi
    done
    [[ ! -e "$IP_CONF" && ! -L "$IP_CONF" ]] || { err "已有 $IP_CONF，未覆盖。"; return 1; }
    ipcert_install || { err '安装 Nginx 或 Certbot 失败。'; return 1; }
    [[ -d /etc/nginx/conf.d && ! -L /etc/nginx/conf.d ]] || return 1
    if ! nginx -T 2>/dev/null | awk -v ip="$ip" '
        $1=="server_name" { for(i=2;i<=NF;i++){sub(/;$/,"",$i);if($i==ip) found=1} }
        END{exit found?1:0}'; then
        err 'Nginx 已配置相同 IP 的站点或无法读取配置，请使用 7 → 2 的自有证书模式。'; return 1
    fi
    ( umask 022; mkdir -p "$IP_WEB/.well-known/acme-challenge" ) || return 1
    for path in "$IP_WEB" "$IP_WEB/.well-known" "$IP_WEB/.well-known/acme-challenge"; do
        [[ -d "$path" && ! -L "$path" && -O "$path" && "$(stat -c %a "$path")" == 755 ]] || {
            err "请核对证书验证目录的归属和 755 权限，保留原设置 $path"; return 1;
        }
    done
    trap 'if ((pending)); then
              if ((new_timer)) && ipcert_same "$IP_UNIT.timer" ipcert_timer; then
                  systemctl disable --now "$IP_TIMER" >/dev/null 2>&1 || true
                  rm -f -- "$IP_UNIT.timer"
              fi
              if ((new_service)) && ipcert_same "$IP_UNIT.service" ipcert_service; then rm -f -- "$IP_UNIT.service"; fi
              if ((new_timer || new_service)); then systemctl daemon-reload || true; fi
              if ((new_conf)) && ipcert_same "$IP_CONF" ipcert_nginx "$ip"; then
                  rm -f -- "$IP_CONF" && reload_feed || warn "请核对 Nginx 验证站点。"
              fi
          fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    ipcert_put "$IP_CONF" ipcert_nginx "$ip" || return 1
    new_conf=1
    reload_feed && sleep 1 && ipcert_probe "$ip" || {
        err '本机 HTTP-01 验证失败，请核对 Nginx 的 80 端口站点。'; return 1;
    }
    ok "正在为 $ip 申请或复用 Let's Encrypt 短期 IP 证书…"
    ipcert_cb certonly --agree-tos --register-unsafely-without-email --webroot --webroot-path "$IP_WEB" \
        --preferred-profile shortlived --ip-address "$ip" --cert-name "pnm-$ip" --key-type ecdsa \
        --keep-until-expiring && ipcert_verify "$ip" "$live" || {
        err 'IP 证书签发或校验失败。请核对公网 IPv4、TCP 80 安全组和系统时间，修复后按 9 重试。'; return 1;
    }
    ipcert_put "$IP_UNIT.service" ipcert_service || return 1
    new_service=1
    ipcert_put "$IP_UNIT.timer" ipcert_timer || return 1
    new_timer=1
    systemctl daemon-reload && ipcert_unit_owned "$IP_UNIT.timer" && ipcert_unit_owned "$IP_UNIT.service" &&
        systemctl enable --now "$IP_TIMER" &&
        systemctl is-enabled --quiet "$IP_TIMER" && systemctl is-active --quiet "$IP_TIMER" || {
        err '续期定时器未就绪，已取消发布。'; return 1;
    }
    feed_activate https "$ip" "$port" "$live/fullchain.pem" "$live/privkey.pem" "$title" || return 1
    pending=0
    sha256sum "$live/fullchain.pem" > "$IP_CA/loaded.sha256" || warn '下次检查会重新加载证书。'
    ok '已启用自动续期，每 6 小时检查一次。请持续开放 TCP 80 和订阅端口。'
)

ipcert_status() (
    local unit
    feed_owned || { warn '没有有效的在线订阅。'; return 1; }
    [[ "$feed_scheme" == https ]] || { warn '当前是旧 HTTP 订阅，无证书。'; return 0; }
    ok "订阅地址  $feed_host  TCP $feed_port"
    openssl x509 -noout -in "$feed_cert" -issuer -dates || return 1
    if ipcert_owned "$feed_host" "$feed_cert" "$feed_key"; then
        unit=$IP_TIMER
    elif [[ "$feed_cert" == /etc/letsencrypt/live/pnm-sub/fullchain.pem ]]; then
        unit=pnm-cert-renew.timer
    else
        ok '使用自备证书，请通过原签发方式续期。'; return 0
    fi
    systemctl list-timers --no-pager "$unit"
    systemctl is-enabled --quiet "$unit" && systemctl is-active --quiet "$unit" ||
        { err '自动续期任务未启动，请核对定时器。'; return 1; }
    ipcert_served && feed_probe && ok 'HTTPS 订阅与本机证书和文件一致。'
)

ipcert_offer() {
    ok "默认开启 HTTPS 订阅，证书由 Let's Encrypt 签发。IP 地址将进入公开证书记录。"
    warn '将安装 Nginx 和 Certbot，接受证书服务条款并自动续期。请开放 TCP 80 和订阅端口（默认 18443）。'
    warn 'TCP 80 按此 IP 访问的请求将由证书验证站点处理。需保留原网站请选 L，随后用 7 → 2 自有证书。'
    warn '链接和二维码包含全部受管节点的访问凭据，后续节点也会加入。请勿公开。'
}

feed_activate() (
    local scheme=$1 host=$2 port=$3 cert=$4 key=$5 group token tmp conf encoded
    encoded=$(feed_encode_title "${6:-VPS}") || return 1
    acquire_lock && feed_has_nodes || { err '订阅需要可读取的受管节点。'; return 1; }
    valid_server "$host" && valid_port "$port" && [[ $host != *:* && $host != *'['* ]] || return 1
    port_in_use "$port" && { err '该端口已使用。'; return 1; }
    for tmp in "$FEED_CONF" "$FEED_ROOT" "$FEED_STATE"; do
        [[ ! -e "$tmp" && ! -L "$tmp" ]] || { err "已存在 $tmp，请先核对或关闭现有发布。"; return 1; }
    done
    [[ -d /etc/nginx/conf.d && ! -L /etc/nginx/conf.d ]] && nginx -t || return 1
    group=$(nginx -T 2>/dev/null | awk '$1=="user"{g=$2;sub(/;.*/,"",g)} END{print g}')
    [[ "$group" =~ ^(www-data|nginx|http)$ ]] && [[ $(id -gn "$group") == "$group" ]] || {
        err 'Nginx 用户或组不是常见默认值，未发布。'; return 1;
    }
    token=$(random_hex 24) || return 1
    tmp=$(mktemp "$STATE_DIR/publish.XXXXXXXX") || return 1
    local created=0 committed=0
    conf=''
    trap 'if [[ "$committed" == 0 ]]; then
              if [[ -n "$conf" && "$conf" -ef "$FEED_CONF" ]]; then
                  rm -f -- "$FEED_CONF" && reload_feed || warn "请检查 Nginx 站点。"
              fi
              if [[ "$tmp" -ef "$FEED_STATE" ]]; then rm -f -- "$FEED_STATE"; fi
              if ((created)); then feed_clear_files || warn "请核对发布目录。"; fi
          fi
          rm -f -- "$tmp" "$conf"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '%s\n' "$token" | jq -R --arg scheme "$scheme" --arg host "$host" --arg port "$port" --arg group "$group" \
       --arg key "$key" --arg cert "$cert" \
       '{scheme:$scheme,host:$host,port:$port,group:$group,key:$key,cert:$cert,token:.}' > "$tmp" || return 1
    feed_read "$tmp" && mkdir -- "$FEED_ROOT" || return 1
    created=1
    chmod 711 -- "$FEED_ROOT" || return 1
    conf=$(mktemp /etc/nginx/conf.d/.pnm-new.XXXXXXXX) || return 1
    if switch_release "$FEED_ROOT" "$group" && feed_nginx "$encoded" > "$conf" && ln -- "$conf" "$FEED_CONF" &&
       ln -- "$tmp" "$FEED_STATE" && reload_feed && sleep 1 && feed_probe "$encoded"; then
        committed=1
        ok "两条订阅已通过本机下载检查。"
        feed_urls
        return $?
    fi
    err '两条订阅未能全部通过本机检查，正在撤销本次发布。请检查 Nginx 和端口。'
    [[ $scheme != https ]] || warn 'HTTPS 需证书链有效且域名匹配。'
    return 1
)

interactive_publish() {
    local scheme host port key=- cert=- answer
    [[ "$(service_backend)" == systemd ]] || { err '在线发布需要 systemd 和 Nginx。'; return 1; }
    feed_has_nodes || { err '请先创建受管节点。'; return 1; }
    if feed_present; then feed_quick; return $?; fi
    prompt_read '发布方式 [1 自动申请 IP 证书（默认），2 HTTP，3 自有 HTTPS 证书，0 取消]：' scheme || return 1
    case "$scheme" in
        ''|1)
            prompt_read '本机订阅 IPv4（回车自动检测公网地址）：' host || return 1
            if [[ -n "$host" ]]; then
                ipcert_valid_ip "$host" && [[ "$(ipcert_choose "$host")" == "$host" ]] || {
                    err '请输入本机已分配或出口检测到的公网 IPv4。'; return 1;
                }
            fi
            feed_quick "$host" '' explicit
            return $? ;;
        3) scheme=https
            prompt_read '已有有效证书的域名或 IPv4：' host && { valid_sni "$host" || ipcert_valid_ip "$host"; } || return 1
            prompt_read '完整证书链文件绝对路径：' cert && prompt_read '证书私钥文件绝对路径：' key || return 1
            [[ -f "$cert" && -f "$key" && $cert =~ ^/[a-zA-Z0-9_./-]+$ && $key =~ ^/[a-zA-Z0-9_./-]+$ ]] &&
              openssl x509 -in "$cert" -checkend 0 -noout || { err '证书或路径无效。'; return 1; } ;;
        2) scheme=http
            warn 'HTTP 会明文发送全部节点密码，建议仅在隔离的可信网络使用。'
            prompt_read '确认承担明文传输风险请输入 HTTP：' answer && [[ $answer == HTTP ]] || return 0
            prompt_read '订阅地址（IPv4 或域名）：' host && valid_server "$host" && [[ $host != *:* ]] || return 1 ;;
        *) return 0 ;;
    esac
    prompt_read '单独的订阅端口 [18443]：' port || return 1
    port=${port:-18443}
    valid_port "$port" && ! port_in_use "$port" || { err '端口无效或已占用。'; return 1; }
    warn '将发布全部受管节点（包括以后新增的节点），并重载 Nginx。首次安装 Nginx 可能启动默认的 80 端口站点。'
    prompt_read '确认发布请输入 PUBLISH：' answer && [[ $answer == PUBLISH ]] || return 0
    qr_prepare
    feed_publish "$scheme" "$host" "$port" "$cert" "$key"
}

feed_publish() {
    local scheme=$1 host=$2 port=$3 cert=$4 key=$5
    if command -v nginx >/dev/null; then
        systemctl is-active --quiet nginx || { err '现有 Nginx 未运行。为保护其他站点，请先核对并启动 Nginx。'; return 1; }
    else
        dns_preflight || return 1
        if command -v apt-get >/dev/null; then apt-get update && apt-get install -y nginx || return 1
        elif command -v dnf >/dev/null; then dnf install -y nginx || return 1
        else err '请先安装 Nginx。'; return 1; fi
        systemctl enable --now nginx || return 1
    fi
    local title
    title=$(feed_default_title "$host" "${6:-}") || return 1
    feed_activate "$scheme" "$host" "$port" "$cert" "$key" "$title"
}

# Keep first publication separate from the completed node transaction.
# An existing site is never replaced during an upgrade or node change.
feed_present() {
    local path
    for path in "$FEED_STATE" "$FEED_CONF" "$FEED_ROOT"; do
        if [[ -e "$path" || -L "$path" ]]; then return 0; fi
    done
    return 1
}

feed_has_nodes() {
    [[ -f "$META_FILE" && ! -L "$META_FILE" && -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" ]] &&
        jq -e '.nodes | type == "object" and length > 0' "$META_FILE" >/dev/null
}

feed_quick() (
    local host=${1:-} port answer hint=${2:-} target='' title='' mode=${3:-ask} ip suppress_qr=0
    qr_prepare
    if feed_present; then
        # Look up a missing title before taking the lock. Verify the site again
        # inside the lock, and never overwrite an existing or custom title.
        if feed_owned && [[ -z "$feed_title" ]]; then
            target=$feed_host
            [[ "$host" == "$target" ]] || hint=''
            title=$(feed_default_title "$target" "$hint") || title=''
        fi
        # apply_candidate already refreshed both files together. No second publish.
        acquire_lock && feed_owned || {
            err '发现已有订阅配置，但未通过归属检查。请在主菜单 7 检查，未覆盖原站点。'; return 1;
        }
        if [[ -z "$feed_title" && -n "$title" && "$target" == "$feed_host" ]]; then
            if feed_set_title "$title"; then feed_urls; return $?; fi
            warn '未能更新订阅名，请检查 Nginx 后在 7 → 6 重试。'
        fi
        if ! feed_probe; then
            suppress_qr=1
            warn '本机下载检查未通过。以下是已保存的地址，请在订阅管理 4 重新检查。'
        fi
        feed_urls
        return $?
    fi
    feed_has_nodes || { warn '请先在主菜单 1 新增节点，旧节点的订阅保持不变。'; return 1; }
    [[ "$(service_backend)" == systemd ]] || { err '在线订阅需要 systemd。可用主菜单 7 → 1 导出文件。'; return 1; }
    if [[ -z "$host" && "$mode" != explicit ]]; then
        host=$(jq -er '[.nodes[].server] | unique | select(length == 1) | .[0] | strings' "$META_FILE") || host=''
    fi
    [[ "$mode" != existing ]] || { warn '原订阅已发生变化，请按 9 核对后重新发布。'; return 1; }
    ip=$(ipcert_choose "$host") || { err '无法确认公网 IPv4，已保留节点。请检查网络或在 7 → 2 使用自有证书。'; return 1; }
    if [[ "$mode" == explicit && -n "$host" && "$ip" != "$host" ]]; then
        err '检测到的公网地址与所选 IPv4 不一致，请重新选择。'; return 1
    fi
    if [[ "$mode" == auto && "$ip" != "$host" ]]; then
        warn '节点入口与证书 IP 不同，请核对订阅地址。'
        mode=ask
    fi
    [[ "$host" == "$ip" ]] || hint=''
    for ((port=18443; port<18543; port++)); do
        if ! port_in_use "$port"; then break; fi
    done
    ((port<18543)) || { err '未找到空闲订阅端口。'; return 1; }
    if [[ "$mode" == explicit ]]; then
        local custom
        prompt_read "订阅端口 [$port]：" custom || return 1
        port=${custom:-$port}
        valid_port "$port" && ! port_in_use "$port" || { err '端口无效或已占用。'; return 1; }
    fi
    ok "HTTPS 订阅使用 $ip，TCP $port。"
    if [[ "$mode" != auto ]]; then
        ipcert_offer
        prompt_read '确认申请 IP 证书并开启 HTTPS 订阅？[Y/n]：' answer || return 0
        case "${answer,,}" in ''|y|yes) ;; *) ok '已取消发布。'; return 0 ;; esac
    fi
    ipcert_activate "$ip" "$port" "$hint" || {
        err '未能开启 HTTPS 订阅，没有改用 HTTP。可在主菜单 11 使用单节点二维码。'
        return 1
    }
)

# On an interactive install/upgrade, include previously created managed nodes.
# Opening the local menu and starting background services must never prompt here.
feed_on_install() {
    [[ -t 0 && "${BASH_SOURCE[0]}" != "$MANAGER_PATH" ]] || return 0
    command -v jq >/dev/null && feed_has_nodes || return 0
    if ! feed_present; then
        ok '检测到既有节点，升级时不会自动公开。按 9 可生成 HTTPS 订阅。'
        return 0
    fi
    feed_quick || warn '原节点已保留。可在主菜单按 9 重试订阅。'
}

subscription_menu() {
    local choice answer
    ensure_dependencies || return 1
    while true; do
        printf '\n%s\n' '订阅管理' '1) 导出本地快照（不联网）' '2) 在线订阅（自动 IP 证书 / 自有证书 / HTTP）' \
            '3) 查看或快速生成 Clash Verge / v2rayN 订阅' '4) 重新生成并检查在线订阅' '5) 关闭发布 / 撤销链接' \
            '6) Clash Verge 订阅卡片改名（自动识别 / 自定义）' '7) HTTPS 证书与续期状态' '0) 返回'
        prompt_read '请选择 [0–7]：' choice || return 0
        case "$choice" in
            1) feed_export || warn '导出失败。' ;;
            2) interactive_publish || warn '发布未完成。' ;;
            3) feed_quick ;;
            4) ( acquire_lock && feed_owned && refresh_subscriptions && feed_probe ) && ok '在线订阅已刷新并通过本机检查。' || warn '重新生成或本机检查失败。' ;;
            5) prompt_read '确认关闭请输入 OFF（重开会生成新地址）：' answer || return 0
               if [[ $answer == OFF ]]; then feed_disable || warn '关闭未完成。'; fi ;;
            6) interactive_feed_title || warn '订阅改名未完成。' ;;
            7) ipcert_status || warn '未通过 HTTPS 订阅检查。' ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}
# Commit a metadata-only edit while holding the existing lock. Keep both feeds in
# sync; leave listener configuration, credentials and running services untouched.
commit_node_metadata() (
    local tmp prev message=${1:-'名称已修改，连接凭据未变化。已开启的在线订阅已同步，请在客户端更新订阅。'}
    [[ $LOCK_HELD == 1 ]] || return 1
    prev=$(mktemp "$BACKUP_DIR/rename.XXXXXXXX") && cp -- "$META_FILE" "$prev" || return 1
    tmp=$(mktemp "$STATE_DIR/rename.XXXXXXXX") || return 1
    if ! jq -e 'select(.nodes | type == "object")' > "$tmp" ||
       ! mv -fT -- "$tmp" "$META_FILE"; then rm -f -- "$tmp"; return 1; fi
    if ! refresh_subscriptions; then
        mv -fT -- "$prev" "$META_FILE" || err "无法回退节点记录，请核对 $prev"
        return 1
    fi
    ok "$message"
)

rename_node() (
    local tag=$1 name=$2 updated
    [[ ${#name} -le 80 && -n "${name//[[:space:]]/}" && "$name" != *[[:cntrl:]]* ]] || { err '名称需为 1–80 个字符。'; return 1; }
    acquire_lock && require_managed_node "$tag" || return 1
    updated=$(jq -ce --arg t "$tag" --arg name "$name" '
        .nodes[$t].name=$name | .nodes[$t].name_mode="manual"' "$META_FILE") || return 1
    commit_node_metadata <<<"$updated"
)

# Upgrade does not rename any node. Preview an explicit selection, without
# holding the config lock across requests or prompts. Recheck before saving.
interactive_geo_rename() (
    local config before proposed choice rows tag proto server ip label old name reply
    local fallback='' attempted=0 changes=0
    local -A cache=()
    ensure_dependencies && feed_has_nodes || { err '没有可重新识别的受管节点。'; return 1; }
    config=$(cat -- "$CONFIG_FILE") && before=$(cat -- "$META_FILE") || return 1
    show_node_rows "$config" "$before" || return 1
    warn 'A 批量识别会跳过只读节点和新版标记的手动名称。旧版名称会先预览，确认后才修改。'
    prompt_read '输入节点编号，或 A 批量识别（回车取消）：' choice || return 0
    [[ -n $choice ]] || return 0
    [[ $choice == [aA] || $choice =~ ^[1-9][0-9]{0,7}$ ]] || { err '请输入编号或 A。'; return 1; }
    rows=$(jq -r --arg choice "${choice^^}" --argjson m "$before" '
        (.inbounds // []) | to_entries[] |
        .value.tag as $t | select(($t|type)=="string" and $m.nodes[$t]!=null) |
        select(if $choice=="A" then $m.nodes[$t].name_mode!="manual"
               else ((.key+1)|tostring)==$choice end) |
        [$t,.value.type,$m.nodes[$t].server] | @tsv' <<<"$config") || return 1
    [[ -n $rows ]] || { warn '没有可处理的节点。可以用编号单独选择已手动改名的受管节点。'; return 0; }
    proposed=$before
    ok '通过 Country.is 查询公网 IP。无法识别的节点保留原名。'
    while IFS=$'\t' read -r tag proto server; do
        [[ $tag =~ ^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[a-f0-9]{16}$ ]] || return 1
        if [[ $server != *:* ]] && ! _links_valid_ipv4 "$server" && (( !attempted )); then
            attempted=1
            fallback=$(detect_public_address) || fallback=''
        fi
        ip=$(geo_target "$server" "$fallback") || { warn '未找到可查询的公网 IP，已跳过。'; continue; }
        if [[ ! -v "cache[$ip]" ]]; then
            label=$(geo_country "$ip") || label=''
            cache[$ip]=$label
        fi
        label=${cache[$ip]}
        [[ -n $label ]] || { warn "$ip 识别失败，已保留原名。"; continue; }
        old=$(jq -er --arg t "$tag" '.nodes[$t].name' <<<"$before") || return 1
        name=$(automatic_node_name "$label" "$proto" "$tag" <<<"$proposed") || return 1
        [[ "$old" != "$name" ]] || continue
        printf '%s  %s → %s\n' "$ip" "$old" "$name"
        proposed=$(jq -ce --arg t "$tag" --arg name "$name" '
            .nodes[$t].name=$name | .nodes[$t].name_mode="auto"' <<<"$proposed") || return 1
        changes=$((changes+1))
    done <<<"$rows"
    ((changes)) || { ok '没有需要变更的名称。'; return 0; }
    prompt_read "确认修改以上 $changes 条名称？[y/N]：" reply || return 0
    case "${reply,,}" in y|yes) ;; *) ok '已取消。'; return 0 ;; esac
    acquire_lock || return 1
    [[ "$(cat -- "$META_FILE")" == "$before" && "$(cat -- "$CONFIG_FILE")" == "$config" ]] || {
        err '预览后节点已有变化。为避免覆盖其他修改，请重新识别。'; return 1;
    }
    commit_node_metadata <<<"$proposed"
)

interactive_rename() {
    local name
    ensure_dependencies && choose_node || return 1
    prompt_read '新的显示名称：' name || return 1
    rename_node "$SELECTED_TAG" "$name"
}

# The relay is configured on a separate server. Keep only the public entry
# and its label here. Nothing is installed remotely or added to the listener.
relay_network() {
    case "$1" in
        hysteria2) printf UDP ;;
        shadowsocks) printf 'TCP + UDP' ;;
        *) printf TCP ;;
    esac
}

relay_address() {
    if [[ $1 == *:* ]]; then printf '[%s]:%s' "$1" "$2"; else printf '%s:%s' "$1" "$2"; fi
}

relay_country() {
    local ip=$1
    if valid_sni "$ip"; then
        # Resolve a remote name locally. Never substitute the landing server's
        # own egress IP for the relay, or send a domain to the country API.
        command -v getent >/dev/null && command -v timeout >/dev/null || return 1
        ip=$(timeout 3 getent ahosts "$ip" 2>/dev/null | awk 'NR==1{print $1}') || return 1
    fi
    geo_public_ip "$ip" && geo_country "$ip"
}

relay_rows() {
    printf '%s\n%s\n' "$1" "$2" | jq -cs '
        .[1].nodes as $nodes |
        [.[0].inbounds[]? | . as $n | $nodes[$n.tag // ""] as $m |
         ($m.relays // []) | to_entries[] |
         {tag:$n.tag,idx:.key,name:.value.name,server:.value.server,port:.value.port,
          origin:$m.server,listen:$n.listen_port,kind:$n.type,landing:$m.name,
          hidden:($m.hide_direct // false),count:($m.relays|length)}]'
}

show_relay_rows() {
    printf '编号\t中转名称\t入口 → 落地\t协议\t订阅显示\n'
    jq -r '
      def addr($s; $p): (if ($s|contains(":")) then "["+$s+"]" else $s end)+":"+($p|tostring);
      to_entries[] | (.key+1) as $i | .value |
      [$i,.name,(addr(.server;.port)+" → "+addr(.origin;.listen)+" ("+.landing+")"),
       .kind,(if .hidden then "仅中转" else "直连和中转" end)] | @tsv' <<<"$1"
}

# Do not hold the manager lock across DNS/GeoIP or questions. Recheck both
# snapshots so a stale menu number can never remove another endpoint.
save_relay_change() (
    local current meta
    acquire_lock || return 1
    current=$(read_current_config) && meta=$(read_metadata) || return 1
    [[ "$current" == "$1" && "$meta" == "$2" ]] || {
        err '选择期间节点已变化，请重新选择。'; return 1;
    }
    commit_node_metadata '中转设置已保存，落地节点和凭据未改动。' <<<"$3" || return 1
    if feed_present; then
        ok '已同步到原来的两条订阅，请在 Clash Verge 和 v2rayN 中更新订阅。'
        feed_urls || warn '请在主菜单按 9 查看订阅地址。'
    else
        ok '尚未开启在线订阅。主菜单按 9 发布，或 7 → 1 导出本地快照。'
    fi
)

interactive_add_relay() (
    local config=$1 before=$2 tag proto origin listen landing host port country name hidden reply proposed
    ok '选择一个本工具创建的落地节点。中转共用该节点的凭据和流量额度。'
    pick_node_row "$config" "$before" || return 1
    tag=$(jq -er --argjson i "$SELECTED_ROW" '.inbounds[$i].tag | strings | select(length>0)' <<<"$config") &&
        require_managed_node "$tag" || { err '只能为受管落地节点添加中转。'; return 1; }
    proto=$(jq -er --argjson i "$SELECTED_ROW" '.inbounds[$i].type' <<<"$config") || return 1
    listen=$(jq -er --argjson i "$SELECTED_ROW" '.inbounds[$i].listen_port' <<<"$config") || return 1
    origin=$(jq -er --arg t "$tag" '.nodes[$t].server' <<<"$before") || return 1
    landing=$(jq -er --arg t "$tag" '.nodes[$t].name' <<<"$before") || return 1
    hidden=$(jq -r --arg t "$tag" '.nodes[$t].hide_direct // false' <<<"$before") || return 1
    warn '请自行在中转机配置 Xray Tunnel / dokodemo-door。本工具只更新订阅，不会登录中转机。'
    [[ $proto != socks ]] || warn 'SOCKS5 明文传输用户名和密码，请仅使用可信网络或加密隧道。'
    prompt_read '中转入口 IP 或域名（不含端口，回车取消）：' host || return 0
    [[ -n "$host" ]] || return 0
    host=$(_links_server "$host") || { err '请输入有效的中转 IP 或域名。'; return 1; }
    prompt_read "中转入口端口 [默认 $listen]：" port || return 0
    port=${port:-$listen}
    [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$port <= 65535)) || { err '入口端口应为 1–65535。'; return 1; }
    # One Tunnel listener cannot forward the same transport to two ports.
    # TCP and UDP listeners may share a numeric port. Shadowsocks uses both.
    if ! printf '%s\n%s\n' "$config" "$before" | jq -es --arg kind "$proto" --arg host "$host" --argjson p "$port" '
        def norm: ascii_downcase | rtrimstr(".");
        def overlaps: .=="shadowsocks" or $kind=="shadowsocks" or ((.=="hysteria2")==($kind=="hysteria2"));
        .[1].nodes as $m |
        [.[0].inbounds[]? | select(.type|overlaps) | . as $n |
         $m[$n.tag // ""] | objects | (.relays[]?, {server:.server,port:$n.listen_port})] |
        all(.[]; (.server|norm)!=($host|norm) or .port!=$p)' >/dev/null; then
        err '该地址和端口已用于相同传输协议的直连或中转，请核对入口。'; return 1
    fi
    ok "请将 $(relay_address "$host" "$port") 按 $(relay_network "$proto") 转发到 $(relay_address "$origin" "$listen")。"
    ok '通过 Country.is 查询中转公网 IP 的国家或地区…'
    country=$(relay_country "$host") || country=''
    [[ -n "$country" ]] || { country=中转; warn '未识别中转地区，可自定义名称。'; }
    prompt_read "中转名称 [$country → $landing]：" name || return 0
    name=${name:-"$country → $landing"}
    jq -en --arg name "$name" '$name|length<=128 and test("\\S") and (test("[[:cntrl:]]")|not)' >/dev/null ||
        { err '中转名称需为 1–128 个字符，不能全为空白或含控制字符。'; return 1; }
    if [[ "$hidden" == true ]]; then reply='y/N'; else reply='Y/n'; fi
    prompt_read "订阅中同时显示该节点的直连入口？[$reply]（0 取消）：" reply || return 0
    case "${reply,,}" in
        y|yes) hidden=false ;; n|no) hidden=true ;; '') ;; 0) return 0 ;;
        *) err '请输入 y、n 或 0。'; return 1 ;;
    esac
    [[ "$hidden" != true ]] || warn '仅隐藏订阅中的直连条目，落地端口仍可访问。'
    proposed=$(jq -ce --arg t "$tag" --arg host "$host" --arg name "$name" --argjson port "$port" --argjson hide "$hidden" '
        .nodes[$t] |= (.relays += [{server:$host,port:$port,name:$name}] | .hide_direct=$hide)' <<<"$before") || return 1
    save_relay_change "$config" "$before" "$proposed"
)

interactive_relay() (
    local action=$1 config before rows choice row tag idx hidden count name proposed reply
    ensure_dependencies && feed_has_nodes || { err '请先在主菜单 1 创建受管节点。'; return 1; }
    config=$(read_current_config) && before=$(read_metadata) || return 1
    if [[ "$action" == add ]]; then interactive_add_relay "$config" "$before"; return $?; fi
    rows=$(relay_rows "$config" "$before") || return 1
    [[ "$rows" != '[]' ]] || { ok '尚无中转，请在节点管理按 6 添加。'; return 0; }
    show_relay_rows "$rows" || return 1
    [[ "$action" != list ]] || return 0
    prompt_read '输入中转编号（回车取消）：' choice || return 0
    [[ -n "$choice" ]] || return 0
    [[ "$choice" =~ ^[1-9][0-9]{0,7}$ ]] &&
        row=$(jq -ce --argjson i "$choice" '.[$i-1] | objects' <<<"$rows") || { err '中转编号无效。'; return 1; }
    tag=$(jq -er .tag <<<"$row") && idx=$(jq -er .idx <<<"$row") && hidden=$(jq -r .hidden <<<"$row") &&
        count=$(jq -er .count <<<"$row") || return 1
    case "$action" in
        remove)
            name=$(jq -er .name <<<"$row") || return 1
            warn '只移除订阅条目，已导出的凭据和中转机的转发规则仍有效。'
            if [[ $hidden == true && $count == 1 ]]; then warn '删除最后一个中转后，订阅会恢复显示该节点的直连入口。'; fi
            prompt_read "确认删除「$name」？[y/N]：" reply || return 0
            case "${reply,,}" in y|yes) ;; *) return 0 ;; esac
            proposed=$(jq -ce --arg t "$tag" --argjson i "$idx" '
              .nodes[$t] |= (del(.relays[$i]) |
              if (.relays|length)==0 then del(.relays,.hide_direct) else . end)' <<<"$before") || return 1 ;;
        visibility)
            name=$(jq -er .landing <<<"$row") || return 1
            if [[ "$hidden" == true ]]; then reply=显示; else reply=隐藏; fi
            warn '仅改变该落地节点在订阅中的显示，不会关闭直连端口。'
            prompt_read "确认在订阅中${reply}「$name」的直连入口？[y/N]：" reply || return 0
            case "${reply,,}" in y|yes) ;; *) return 0 ;; esac
            proposed=$(jq -ce --arg t "$tag" '.nodes[$t].hide_direct |= not' <<<"$before") || return 1 ;;
        *) return 1 ;;
    esac
    save_relay_change "$config" "$before" "$proposed"
)

# Skip a snapshot if it would replace unrelated inbounds, rules or outbounds.
external_config() {
    egress_config "$1" "$2" null | jq -cS --slurpfile meta "$2" '
        $meta[0].nodes as $m |
        [.inbounds[]? | select(.type=="socks" and $m[.tag // ""]!=null) |
          {inbound:[.tag],network:"udp",action:"reject"}] as $managed |
        .inbounds = [.inbounds[]? | select($m[.tag // ""]==null)] |
        if .route.rules then .route.rules -= $managed else . end |
        if .route.rules==[] then del(.route.rules) else . end |
        if .route=={} then del(.route) else . end'
}

restore_backup() (
    local src=$1 old new tmp c m
    acquire_lock || return 1
    [[ "$src" == "$BACKUP_DIR/"* && ${src##*/} =~ ^transaction-[0-9]{8}T[0-9]{6}Z\.[a-zA-Z0-9]{6}$ &&
       "$src" == "$BACKUP_DIR/${src##*/}" && -d "$src" && ! -L "$src" &&
       -f "$src/config.json" && ! -L "$src/config.json" && -f "$src/nodes.json" && ! -L "$src/nodes.json" ]] || return 1
    old=$(external_config "$CONFIG_FILE" "$META_FILE") && new=$(external_config "$src/config.json" "$src/nodes.json") || return 1
    [[ "$old" == "$new" ]] || { err '备份中的其他服务或路由已变化，为保护现有配置拒绝覆盖。'; return 1; }
    tmp=$(mktemp -d "$STATE_DIR/restore.XXXXXXXX") || return 1
    c="$tmp/config.json"; m="$tmp/nodes.json"
    trap 'rm -f -- "$c" "$m" "$tmp/sub.txt" "$tmp/clash.yaml"; rmdir -- "$tmp" 2>/dev/null || true' EXIT
    cp -- "$src/config.json" "$c" && jq --slurpfile live "$META_FILE" '
        .nodes |= with_entries(.value.quota_bytes = ($live[0].nodes[.key].quota_bytes // .value.quota_bytes // 0))' \
        "$src/nodes.json" > "$m" || return 1
    jq -e 'all(.nodes|to_entries[]; (.key|test("^pnm-(vless|vmess|shadowsocks|hysteria2|socks)-[0-9a-f]{16}$")) and
        (.value.quota_bytes|type=="number" and .>=0 and .==floor and .<=1000000000000000))' "$m" >/dev/null || return 1
    if ! quota_enabled && jq -e 'any(.nodes[]; .quota_bytes>0)' "$m" >/dev/null; then
        err '备份含流量限制，请先从流量管理启用服务。'; return 1
    fi
    local bound
    bound=$(jq -r '[.nodes[].egress_ipv4 | strings] | unique[]' "$m") && egress_check_local "$bound" || return 1
    render_subscriptions "$c" "$m" "$tmp" && apply_candidate "$c" "$m"
)

interactive_restore() {
    local d n reply
    local -a snapshots=()
    ensure_dependencies || return 1
    for d in "$BACKUP_DIR"/transaction-*; do
        [[ -f "$d/config.json" && -f "$d/nodes.json" && ! -L "$d" ]] || continue
        snapshots+=("$d")
        printf '%d) %s  %s 条受管节点\n' "${#snapshots[@]}" "${d##*/}" "$(jq -r '.nodes | length' "$d/nodes.json")"
    done
    ((${#snapshots[@]})) || { ok '尚无可恢复的完整备份。'; return 0; }
    prompt_read '选择备份编号（UTC 时间，回车取消）：' n && [[ -n "$n" ]] || return 0
    [[ "$n" =~ ^[1-9][0-9]{0,7}$ ]] && (( n <= ${#snapshots[@]} )) || return 1
    warn '恢复会重启服务，可能移除后来创建的节点或重新启用旧密码。当前累计流量保留，防火墙不会自动更新。'
    prompt_read '确认恢复请输入 RESTORE：' reply && [[ "$reply" == RESTORE ]] || return 0
    ensure_singbox && ensure_service || return 1
    if quota_enabled; then quota_enable_runtime || return 1; fi
    restore_backup "${snapshots[n-1]}"
}

interactive_firewall() {
    local port proto source reply selected l4
    ensure_dependencies && choose_node && require_managed_node "$SELECTED_TAG" || return 1
    selected=$(jq -er --arg tag "$SELECTED_TAG" '.inbounds[]|select(.tag==$tag)|[.type,.listen_port]|@tsv' "$CONFIG_FILE") || return 1
    IFS=$'\t' read -r proto port <<<"$selected" || return 1
    valid_port "$port" || return 1
    case "$proto" in
        hysteria2) l4=udp ;;
        shadowsocks) l4='tcp udp' ;;
        socks|vless|vmess) l4=tcp ;;
        *) return 1 ;;
    esac
    printf '节点 %s  端口 %s  协议 %s\n' "$proto" "$port" "$l4"
    warn '云安全组需单独设置。换端口或删除节点后，请在 UFW 核对并清理不用的规则。'
    if ! command -v ufw >/dev/null || ! grep -q '^Status: active' <<<"$(LC_ALL=C ufw status)"; then
        ok '未检测到已启用的 UFW，未修改防火墙。'; return 0
    fi
    prompt_read '允许访问的来源 IP（其他协议可填 any，SOCKS5 必填单个 IP，回车取消）：' source || return 0
    [[ -n "$source" ]] || return 0
    if [[ $source == any ]]; then
        [[ $proto != socks ]] || { err 'SOCKS5 仅支持指定来源 IP。'; return 1; }
    else
        _links_valid_ipv4 "$source" || _links_valid_ipv6 "$source" || { err '来源 IP 无效。'; return 1; }
    fi
    prompt_read "允许 $source 访问 $port（$l4）？输入 ALLOW 确认：" reply && [[ $reply == ALLOW ]] || return 0
    (
        acquire_lock && require_managed_node "$SELECTED_TAG" &&
            jq -e --arg t "$SELECTED_TAG" --argjson p "$port" --arg type "$proto" \
            'any(.inbounds[]; .tag==$t and .listen_port==$p and .type==$type)' "$CONFIG_FILE" >/dev/null || return 1
        local network
        for network in $l4; do
            ufw allow proto "$network" from "$source" to any port "$port" comment "$SELECTED_TAG" || return 1
        done
    )
}
quota_system_paths_ok() {
    [[ "$WORK_DIR" == /etc/sing-box && "$CONFIG_FILE" == /etc/sing-box/config.json &&
       "$STATE_DIR" == /etc/sing-box/node-manager && "$SB_BIN" == /etc/sing-box/sing-box &&
       "$MANAGER_PATH" == /usr/local/lib/proxy-node-manager/manager.sh ]] || {
        err '自动流量服务只支持标准 /etc/sing-box 与 /usr/local/lib/proxy-node-manager/manager.sh 路径；自定义路径请自行配置服务。'; return 1;
    }
    [[ "$(service_backend)" == systemd ]] || { err '自动流量服务需要运行中的 systemd。'; return 1; }
}

ensure_quota_dependencies() {
    quota_system_paths_ok || return 1
    ensure_dependencies || return 1
    local nft_command="${NFT_BIN:-${PROXY_NFT_BIN:-nft}}" tables probe probe_table
    if ! command -v "$nft_command" >/dev/null; then
        [[ "$nft_command" == nft ]] || { err "指定的 nft 程序不存在：$nft_command"; return 1; }
        dns_preflight || return 1
        ok '安装 nftables 流量额度依赖。'
        if command -v apt-get >/dev/null; then
            apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y nftables || return 1
        elif command -v dnf >/dev/null; then dnf install -y nftables || return 1
        elif command -v yum >/dev/null; then yum install -y nftables || return 1
        elif command -v pacman >/dev/null; then pacman -S --needed --noconfirm nftables || return 1
        else err '请先手动安装 nftables。'; return 1
        fi
    fi
    command -v "$nft_command" >/dev/null || { err 'nftables 安装后仍无法找到 nft。'; return 1; }
    tables=$("$nft_command" -j list tables) || { err '无法读取 nftables；请检查内核支持及 CAP_NET_ADMIN 权限。'; return 1; }
    jq -e 'type == "object" and (.nftables | type == "array")' <<<"$tables" >/dev/null || {
        err 'nftables 未返回可识别的 JSON。'; return 1;
    }
    probe_table="pnm_probe_${BASHPID}_${RANDOM}_${RANDOM}"
    jq -e --arg t "$probe_table" 'any(.nftables[]?.table?; .family == "inet" and .name == $t) | not' <<<"$tables" >/dev/null || {
        err '能力检查临时表名冲突，请重试。'; return 1;
    }
    probe=$(mktemp "${TMPDIR:-/tmp}/pnm-nft-check.XXXXXXXX") || return 1
    if ! cat > "$probe" <<NFT
table inet $probe_table {
    comment "proxy-node-manager capability check"
    quota probe_q { over 1000000 bytes used 0 bytes; }
    counter probe_c { packets 0 bytes 0; }
    chain probe_input {
        type filter hook input priority -150; policy accept;
        tcp dport 65534 quota name "probe_q" drop
        udp dport 65534 counter name "probe_c"
    }
    chain probe_output {
        type filter hook output priority -150; policy accept;
        tcp sport 65534 quota name "probe_q" drop
        udp sport 65534 counter name "probe_c"
    }
}
NFT
    then rm -f -- "$probe"; return 1; fi
    # --check validates the complete transaction but does not install this table.
    if ! "$nft_command" -c -f "$probe"; then
        rm -f -- "$probe"
        err '内核/nftables 无法通过命名额度、计数器与双向过滤能力检查；现有代理未因此停止。'; return 1
    fi
    rm -f -- "$probe" || return 1
}

quota_service_unit() {
    cat <<'UNIT'
# Managed by proxy-node-manager quota service v1.
[Unit]
Description=proxy-node-manager cumulative traffic quotas
Wants=network-online.target
After=network-online.target nftables.service firewalld.service
Before=sing-box.service

[Service]
Type=simple
User=root
UMask=0077
WorkingDirectory=/etc/sing-box
ExecStartPre=/bin/bash /usr/local/lib/proxy-node-manager/manager.sh --quota-restore
ExecStart=/bin/bash /usr/local/lib/proxy-node-manager/manager.sh --quota-daemon
Restart=on-failure
RestartSec=3
TimeoutStartSec=60
TimeoutStopSec=15
KillMode=control-group

[Install]
WantedBy=multi-user.target
UNIT
}

quota_singbox_dropin() {
    cat <<'UNIT'
# Managed by proxy-node-manager quota service v1.
[Unit]
Requires=proxy-node-quota.service
After=proxy-node-quota.service
UNIT
}

# Only create an absent regular file or accept byte-identical owned content.
# Hard-linking the prepared file is atomic and never overwrites a raced-in path.
quota_install_service_file() {
    local destination="$1" generator="$2" parent temp
    QUOTA_FILE_CREATED=0
    if [[ -e "$destination" || -L "$destination" ]]; then
        [[ -f "$destination" && ! -L "$destination" ]] && cmp -s -- "$destination" <("$generator") || {
            err "发现外来或修改过的服务文件，保留原文件：$destination"; return 1;
        }
        return 0
    fi
    parent=$(dirname -- "$destination") || return 1
    temp=$(mktemp "$parent/.pnm-unit.XXXXXX") || return 1
    if ! "$generator" > "$temp" || ! chmod 644 "$temp" || ! ln -T -- "$temp" "$destination"; then
        rm -f -- "$temp"; return 1
    fi
    QUOTA_FILE_CREATED=1
    rm -f -- "$temp" || return 1
}

quota_service_files_match() {
    local unit=/etc/systemd/system/proxy-node-quota.service
    local dropin=/etc/systemd/system/sing-box.service.d/20-proxy-node-quota.conf
    [[ -f "$unit" && ! -L "$unit" && -f "$dropin" && ! -L "$dropin" &&
       ! -L /etc/systemd/system/sing-box.service.d ]] &&
        cmp -s -- "$unit" <(quota_service_unit) && cmp -s -- "$dropin" <(quota_singbox_dropin)
}

quota_effective_service_matches() {
    local fragment overrides requires after dropins
    fragment=$(systemctl show proxy-node-quota.service -p FragmentPath --value) &&
        overrides=$(systemctl show proxy-node-quota.service -p DropInPaths --value) &&
        requires=$(systemctl show sing-box.service -p Requires --value) &&
        after=$(systemctl show sing-box.service -p After --value) &&
        dropins=$(systemctl show sing-box.service -p DropInPaths --value) || return 1
    [[ "$fragment" == /etc/systemd/system/proxy-node-quota.service && -z "$overrides" &&
       " $requires " == *' proxy-node-quota.service '* && " $after " == *' proxy-node-quota.service '* &&
       " $dropins " == *' /etc/systemd/system/sing-box.service.d/20-proxy-node-quota.conf '* ]]
}

quota_install_service() {
    quota_system_paths_ok || return 1
    [[ -x /bin/bash && -f "$MANAGER_PATH" && ! -L "$MANAGER_PATH" ]] || {
        err '请先安装标准路径的本地管理脚本及 /bin/bash。'; return 1;
    }
    local unit=/etc/systemd/system/proxy-node-quota.service
    local dropin_dir=/etc/systemd/system/sing-box.service.d
    local dropin="$dropin_dir/20-proxy-node-quota.conf" fragment unit_created=0 dropin_created=0 was_enabled=0
    # Check the manager bus separately; nonexistent units may make show exit nonzero.
    systemctl show -p Version --value >/dev/null || return 1
    fragment=$(systemctl show proxy-node-quota.service -p FragmentPath --value 2>/dev/null) || fragment=''
    [[ -z "$fragment" || "$fragment" == "$unit" ]] || {
        err "已有外来流量服务，拒绝覆盖：$fragment"; return 1;
    }
    [[ ! -L "$dropin_dir" && ( ! -e "$dropin_dir" || -d "$dropin_dir" ) ]] || {
        err "服务覆盖目录不是普通目录，拒绝写入：$dropin_dir"; return 1;
    }
    mkdir -p -- "$dropin_dir" || return 1
    systemctl is-enabled --quiet proxy-node-quota.service 2>/dev/null && was_enabled=1
    if quota_install_service_file "$unit" quota_service_unit; then
        unit_created=$QUOTA_FILE_CREATED
        if quota_install_service_file "$dropin" quota_singbox_dropin; then
            dropin_created=$QUOTA_FILE_CREATED
            if systemctl daemon-reload && quota_effective_service_matches && systemctl enable proxy-node-quota.service >/dev/null; then
                return 0
            fi
        fi
    fi
    # Roll back only files created by this call and still containing our bytes.
    if ((was_enabled == 0)); then systemctl disable proxy-node-quota.service >/dev/null 2>&1 || warn '流量服务开机链接清理失败，请检查 systemctl is-enabled。'; fi
    if ((dropin_created)) && [[ -f "$dropin" && ! -L "$dropin" ]] && cmp -s -- "$dropin" <(quota_singbox_dropin); then
        rm -f -- "$dropin" || warn "无法撤回本次创建的覆盖文件：$dropin"
    fi
    if ((unit_created)) && [[ -f "$unit" && ! -L "$unit" ]] && cmp -s -- "$unit" <(quota_service_unit); then
        rm -f -- "$unit" || warn "无法撤回本次创建的服务文件：$unit"
    fi
    systemctl daemon-reload || warn '撤回安装后的 systemd 重新加载失败。'
    err '流量服务安装未完成；未启动或停止现有代理。'; return 1
}

quota_start_service() {
    [[ "${LOCK_HELD:-0}" == 0 ]] || { err '必须先释放节点管理锁，再启动流量服务，以免启动前恢复流程死锁。'; return 1; }
    quota_system_paths_ok && quota_service_files_match && quota_effective_service_matches || return 1
    local was_active=0 pid
    if systemctl is-active --quiet proxy-node-quota.service && ! quota_daemon_current; then
        systemctl is-active --quiet sing-box.service && was_active=1
        warn '正在更新旧版流量后台，代理可能短暂重连。'
        systemctl restart proxy-node-quota.service || return 1
    else
        systemctl start proxy-node-quota.service || return 1
    fi
    for pid in {1..30}; do
        if quota_daemon_current; then
            if ((was_active)); then systemctl start sing-box.service || return 1; fi
            return 0
        fi
        sleep 0.2
    done
    err '流量后台版本未能确认。'; return 1
}
quota_daemon_current() {
    local pid marker
    pid=$(systemctl show proxy-node-quota.service -p MainPID --value) || return 1
    [[ $pid =~ ^[1-9][0-9]*$ ]] && [[ -f "$STATE_DIR/daemon.pid" ]] && read -r marker < "$STATE_DIR/daemon.pid" &&
        [[ $marker == "$MANAGER_VERSION $pid" ]]
}

quota_service_ready() {
    quota_system_paths_ok && quota_service_files_match && quota_effective_service_matches &&
        systemctl is-active --quiet proxy-node-quota.service && quota_daemon_current
}
# Cumulative, per-listener packet quotas. Only this manager's inet table is used.
TRAFFIC_FILE="${STATE_DIR}/traffic-state.json"
TRAFFIC_ENABLED="${STATE_DIR}/traffic-enabled"
NFT_BIN="${PROXY_NFT_BIN:-nft}"
QUOTA_TABLE='pnm_traffic'
QUOTA_OWNER='proxy-node-manager quotas v1'
QUOTA_MAX_BYTES=1000000000000000

quota_enabled() { [[ -f "$TRAFFIC_ENABLED" ]]; }
quota_valid_bytes() { [[ "$1" =~ ^(0|[1-9][0-9]{0,15})$ ]] && ((10#$1 <= QUOTA_MAX_BYTES)); }
quota_parse_gb() {
    local value="$1" whole fraction
    [[ "$value" =~ ^(0|[1-9][0-9]{0,6})(\.[0-9]{1,3})?$ ]] || { err '额度请输入 GB 数值，最多三位小数；0 表示不限量。'; return 1; }
    whole=${value%%.*}; fraction=''
    [[ "$value" != *.* ]] || fraction=${value#*.}
    fraction="${fraction}000"; fraction=${fraction:0:3}
    local bytes=$((10#$whole * 1000000000 + 10#$fraction * 1000000))
    quota_valid_bytes "$bytes" || { err '额度最多 1000000 GB。'; return 1; }
    printf '%s\n' "$bytes"
}

quota_read_state() {
    if [[ ! -f "$TRAFFIC_FILE" ]]; then
        if quota_enabled; then err '流量状态文件丢失，拒绝按零用量恢复。请恢复备份。'; return 1; fi
        printf '{"version":1,"nodes":{}}\n'; return 0
    fi
    jq -e --argjson max "$QUOTA_MAX_BYTES" '
      def uint: type == "number" and . >= 0 and . <= $max and . == floor;
      if type == "object" and .version == 1 and (.nodes | type == "object") and
         all(.nodes[]; type == "object" and (.used_bytes | uint) and
             (.epoch | type == "number" and . >= 0 and . <= 1000000000 and . == floor))
      then . else error("invalid traffic state; refusing zero fallback") end' "$TRAFFIC_FILE"
}

quota_write_state() {
    local json="$1" temp
    temp=$(mktemp "$STATE_DIR/traffic.XXXXXX") || return 1
    if ! printf '%s\n' "$json" > "$temp" || ! chmod 600 "$temp" || ! mv -f -- "$temp" "$TRAFFIC_FILE"; then
        rm -f -- "$temp"; err '流量记录保存失败，原记录保留。'; return 1
    fi
}

quota_object_id() {
    local tag="$1" epoch="$2" kind="$3"
    [[ "$tag" =~ ^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[0-9a-f]{16}$ && "$epoch" =~ ^[0-9]{1,10}$ ]] || return 1
    tag=${tag//-/_}
    printf '%s_%s_g%s\n' "$kind" "$tag" "$epoch"
}

# nft 1.0.2 omits table comments from JSON. Verify its native table-level
# comment and table handle before supplying that one missing JSON field.
# An explicit JSON comment, including null or a foreign value, never falls back.
quota_native_table_owned() {
    local native="$1" handle="$2"
    [[ "$handle" =~ ^[1-9][0-9]*$ ]] || return 1
    awk -v header="table inet $QUOTA_TABLE { # handle $handle" \
        -v owner="\tcomment \"$QUOTA_OWNER\"" '
      BEGIN { depth=0; quoted=0; escaped=0; owners=0; bad=0 }
      NR == 1 { if ($0 != header) bad=1 }
      {
        if (NR > 1 && depth == 0 && $0 !~ /^[[:space:]]*$/) bad=1;
        if (depth == 1 && $0 ~ /^[[:space:]]*comment[[:space:]]/) {
          owners++; if ($0 != owner) bad=1;
        }
        for (i=1; i<=length($0); i++) {
          c=substr($0,i,1);
          if (quoted) {
            if (escaped) escaped=0;
            else if (c == "\\") escaped=1;
            else if (c == "\"") quoted=0;
          } else {
            if (c == "#") break;
            if (c == "\"") quoted=1;
            else if (c == "{") depth++;
            else if (c == "}") { depth--; if (depth < 0) bad=1 }
          }
        }
        if (quoted) bad=1;
      }
      END { exit (bad || NR < 3 || depth != 0 || owners != 1) }
    ' <<<"$native"
}

quota_kernel_owner_json() {
    local json="$1" handle native
    if jq -e --arg t "$QUOTA_TABLE" \
        'any(.nftables[]?.table?; .family == "inet" and .name == $t and has("comment"))' \
        <<<"$json" >/dev/null; then
        printf '%s\n' "$json"; return 0
    fi
    handle=$(jq -er --arg t "$QUOTA_TABLE" '
      [.nftables[]?.table? | select(.family == "inet" and .name == $t)] |
      if length == 1 and (.[0].handle | type == "number" and . > 0 and . == floor)
      then .[0].handle else error("invalid table identity") end' <<<"$json") || return 1
    native=$("$NFT_BIN" -a list table inet "$QUOTA_TABLE") || return 1
    quota_native_table_owned "$native" "$handle" || {
        err '旧版 nftables 的原生输出无法确认流量表归属，保留现状。'; return 1;
    }
    jq --arg t "$QUOTA_TABLE" --arg owner "$QUOTA_OWNER" \
        '(.nftables[] | select(has("table")) | .table |
          select(.family == "inet" and .name == $t) | .comment) = $owner' <<<"$json"
}

# A failure to read an existing table is not treated as an empty counter.
quota_read_kernel() {
    local json tables
    if json=$("$NFT_BIN" -j list table inet "$QUOTA_TABLE" 2>/dev/null); then
        json=$(quota_kernel_owner_json "$json") || return 1
        quota_validate_kernel "$json" || return 1
        printf '%s\n' "$json"; return 0
    fi
    tables=$("$NFT_BIN" -j list tables) || return 1
    jq -e --arg t "$QUOTA_TABLE" '(.nftables | type == "array") and
      (any(.nftables[]?.table?; .family == "inet" and .name == $t) | not)' <<<"$tables" >/dev/null || {
        err '流量表存在但无法读取，拒绝清零或覆盖。'; return 1;
    }
    printf '{"nftables":[]}\n'
}

quota_validate_kernel() {
    jq -e --arg t "$QUOTA_TABLE" --arg owner "$QUOTA_OWNER" --argjson max "$QUOTA_MAX_BYTES" '
      def uint: type == "number" and . >= 0 and . <= $max and . == floor;
      (.nftables | type == "array") and
      ([.nftables[]?.table? | select(.family == "inet" and .name == $t and .comment == $owner)] | length) == 1 and
      ([.nftables[]?.chain? | select(.family == "inet" and .table == $t and
        (.name == "input" or .name == "output") and .type == "filter" and .hook == .name and .prio == -150 and .policy == "accept")] | length) == 2 and
      all(.nftables[] | .quota? // .counter? // empty;
        .family == "inet" and .table == $t and
        (.name | test("^[qc]_pnm_(vless|vmess|shadowsocks|socks|hysteria2)_[0-9a-f]{16}_g[0-9]{1,10}$")) and
        (if has("used") then (.used | uint) and (.bytes | uint) and .bytes > 0 and .used <= .bytes and .inv == true
         else (.bytes | uint) and (.packets | uint) end)) and
      ([.nftables[] | .quota? // .counter? // empty | .name] as $names | ($names | length) == ($names | unique | length))
      ' <<<"$1" >/dev/null || { err '流量表的归属、对象或数值异常，保留现状。'; return 1; }
}

# Compare live rule expressions and object identities with the configured nodes.
# This detects a table/chain flush even when the owned table header survives.
quota_enforcement_valid() {
    local kernel="$1" state metadata config
    state=$(quota_read_state) && metadata=$(read_metadata) &&
      config=$(read_current_config | jq -c '{inbounds:[.inbounds[]? | {tag,listen_port}]}') || return 1
    jq -e --argjson s "$state" --argjson m "$metadata" --argjson cfg "$config" --arg t "$QUOTA_TABLE" '
      def sort_rules: sort_by(.chain,.expr[0].match.left.payload.protocol,.expr[0].match.right);
      [$cfg.inbounds[]? | select($m.nodes[.tag // ""] != null) | . as $n |
        ($m.nodes[.tag].quota_bytes // 0) as $limit | ($s.nodes[.tag].used_bytes // 0) as $used |
        ($s.nodes[.tag].epoch // 0) as $epoch |
        (if $limit > 0 then "q" else "c" end) as $kind |
        {id:($kind+"_"+(.tag | gsub("-";"_"))+"_g"+($epoch|tostring)),
         kind:$kind,port:.listen_port,used:$used,limit:([$used,$limit]|max)}] as $nodes |
      [.nftables[] | .quota? // .counter? // empty] as $objects |
      ($objects | length) == ($nodes | length) and
      all($nodes[]; . as $n |
        any($objects[]; .name == $n.id and
          (if $n.kind == "q" then .inv == true and .bytes == $n.limit and .used >= $n.used
           else has("packets") and .bytes >= $n.used end))) and
      (([$nodes[] | . as $n | ["input","output"][] as $chain | ["tcp","udp"][] as $protocol |
        {chain:$chain,expr:([{match:{op:"==",left:{payload:{protocol:$protocol,
           field:(if $chain=="input" then "dport" else "sport" end)}},right:$n.port}}] +
          (if $n.kind == "q" then [{quota:$n.id},{drop:null}] else [{counter:$n.id}] end))}] | sort_rules) as $expected |
      ([.nftables[]?.rule? | select(.family == "inet" and .table == $t) |
        {chain:.chain,expr:.expr}] | sort_rules) == $expected)
      ' <<<"$kernel" >/dev/null
}

# Caller holds the manager lock. Disk is monotonically nondecreasing per epoch.
quota_snapshot_json() {
    local kernel="$1" state metadata tag epoch qid cid used old now tags
    state=$(quota_read_state) && metadata=$(read_metadata) || return 1
    now=$(date -u +%FT%TZ)
    tags=$(jq -r '.nodes | keys[]' <<<"$metadata") || return 1
    while IFS= read -r tag; do
        [[ -n "$tag" ]] || continue
        epoch=$(jq -r --arg tag "$tag" '.nodes[$tag].epoch // 0' <<<"$state")
        qid=$(quota_object_id "$tag" "$epoch" q) && cid=$(quota_object_id "$tag" "$epoch" c) || return 1
        used=$(jq -r --arg q "$qid" --arg c "$cid" '[.nftables[] | .quota? // .counter? // empty |
          select(.name == $q or .name == $c) | (.used // .bytes)] | if length == 0 then "" elif length == 1 then .[0] else error("duplicate node counters") end' <<<"$kernel") || return 1
        old=$(jq -r --arg tag "$tag" '.nodes[$tag].used_bytes // 0' <<<"$state")
        [[ -n "$used" ]] || used="$old"
        quota_valid_bytes "$used" || { err '节点流量超出可表示范围，拒绝改写记录。'; return 1; }
        ((used >= old)) || used="$old"
        state=$(jq --arg tag "$tag" --argjson used "$used" --argjson epoch "$epoch" --arg now "$now" \
          '.nodes[$tag] = {used_bytes:$used,epoch:$epoch,updated_at:$now}' <<<"$state") || return 1
    done <<<"$tags"
    quota_write_state "$state"
}

quota_snapshot() {
    local kernel
    kernel=$(quota_read_kernel) || return 1
    quota_snapshot_json "$kernel"
}

# Guard client-facing ports while replacing quota limits or accounting epochs.
# It is removed by the final atomic batch; errors leave it fail-closed.
quota_guard() {
    local kernel="$1" config metadata ports port batch
    config=$(read_current_config) && metadata=$(read_metadata) || return 1
    ports=$(jq -r --argjson m "$metadata" '[.inbounds[]? | select($m.nodes[.tag // ""] != null) | .listen_port] | unique[]' <<<"$config") || return 1
    batch=$(mktemp "$STATE_DIR/guard.XXXXXX") || return 1
    if ! jq -e 'any(.nftables[]; has("table"))' <<<"$kernel" >/dev/null; then
        printf 'add table inet %s { comment "%s"; }\n' "$QUOTA_TABLE" "$QUOTA_OWNER" > "$batch"
        printf 'add chain inet %s input { type filter hook input priority -150; policy accept; }\n' "$QUOTA_TABLE" >> "$batch"
        printf 'add chain inet %s output { type filter hook output priority -150; policy accept; }\n' "$QUOTA_TABLE" >> "$batch"
    fi
    while IFS= read -r port; do
        [[ -n "$port" ]] || continue
        valid_port "$port" || { rm -f -- "$batch"; return 1; }
        printf 'insert rule inet %s input tcp dport %s drop comment "maintenance"\n' "$QUOTA_TABLE" "$port" >> "$batch"
        printf 'insert rule inet %s input udp dport %s drop comment "maintenance"\n' "$QUOTA_TABLE" "$port" >> "$batch"
        printf 'insert rule inet %s output tcp sport %s drop comment "maintenance"\n' "$QUOTA_TABLE" "$port" >> "$batch"
        printf 'insert rule inet %s output udp sport %s drop comment "maintenance"\n' "$QUOTA_TABLE" "$port" >> "$batch"
    done <<<"$ports"
    if [[ -s "$batch" ]]; then
        "$NFT_BIN" -c -f "$batch" && "$NFT_BIN" -f "$batch" || { rm -f -- "$batch"; return 1; }
    fi
    rm -f -- "$batch"
}

# Generate only validated identifiers/numbers, never interpolated user names.
# Existing objects are retained unless limit/kind/epoch must change.
quota_build_batch() {
    local kernel="$1" state metadata config tag port limit used epoch kind id effective old_type old_limit old_used name
    local wanted='[]' spec entries obsolete
    state=$(quota_read_state) && metadata=$(read_metadata) && config=$(read_current_config) || return 1
    entries=$(jq -r --argjson m "$metadata" '.inbounds[]? | select($m.nodes[.tag // ""] != null) |
      [.tag,.listen_port,($m.nodes[.tag // ""].quota_bytes // 0)] | @tsv' <<<"$config") || return 1
    if ! jq -e 'any(.nftables[]; has("table"))' <<<"$kernel" >/dev/null; then
        printf 'add table inet %s { comment "%s"; }\n' "$QUOTA_TABLE" "$QUOTA_OWNER"
        printf 'add chain inet %s input { type filter hook input priority -150; policy accept; }\n' "$QUOTA_TABLE"
        printf 'add chain inet %s output { type filter hook output priority -150; policy accept; }\n' "$QUOTA_TABLE"
    else
        printf 'flush chain inet %s input\nflush chain inet %s output\n' "$QUOTA_TABLE" "$QUOTA_TABLE"
    fi
    while IFS=$'\t' read -r tag port limit; do
        [[ -n "$tag" ]] || continue
        valid_port "$port" && quota_valid_bytes "$limit" || return 1
        used=$(jq -r --arg t "$tag" '.nodes[$t].used_bytes // 0' <<<"$state")
        epoch=$(jq -r --arg t "$tag" '.nodes[$t].epoch // 0' <<<"$state")
        if ((limit > 0)); then kind=q; else kind=c; fi
        id=$(quota_object_id "$tag" "$epoch" "$kind") || return 1
        wanted=$(jq -c --arg id "$id" '. + [$id]' <<<"$wanted") || return 1
        spec=$(jq -c --arg id "$id" '[.nftables[] | .quota? // .counter? // empty | select(.name == $id)] | .[0] // {}' <<<"$kernel") || return 1
        old_type=$(jq -r 'if has("used") then "q" elif has("packets") then "c" else "none" end' <<<"$spec")
        old_used=$(jq -r '.used // .bytes // 0' <<<"$spec")
        old_limit=$(jq -r '.bytes // 0' <<<"$spec")
        effective="$limit"; ((effective >= used)) || effective="$used"
        if [[ "$old_type" != "$kind" ]] || ((old_used < used)) || { [[ "$kind" == q ]] && ((old_limit != effective)); }; then
            if [[ "$old_type" != none ]]; then
                if [[ "$old_type" == q ]]; then name=quota; else name=counter; fi
                printf 'delete %s inet %s %s\n' "$name" "$QUOTA_TABLE" "$id"
            fi
            if [[ "$kind" == q ]]; then
                printf 'add quota inet %s %s { over %s bytes used %s bytes; }\n' "$QUOTA_TABLE" "$id" "$effective" "$used"
            else
                printf 'add counter inet %s %s { packets 0 bytes %s; }\n' "$QUOTA_TABLE" "$id" "$used"
            fi
        fi
        if [[ "$kind" == q ]]; then spec="quota name \"$id\" drop"; else spec="counter name \"$id\""; fi
        printf 'add rule inet %s input tcp dport %s %s\n' "$QUOTA_TABLE" "$port" "$spec"
        printf 'add rule inet %s input udp dport %s %s\n' "$QUOTA_TABLE" "$port" "$spec"
        printf 'add rule inet %s output tcp sport %s %s\n' "$QUOTA_TABLE" "$port" "$spec"
        printf 'add rule inet %s output udp sport %s %s\n' "$QUOTA_TABLE" "$port" "$spec"
    done <<<"$entries"
    obsolete=$(jq -r --argjson wanted "$wanted" '.nftables[] |
      if has("quota") then ["quota",.quota.name] elif has("counter") then ["counter",.counter.name] else empty end |
      select(.[1] as $id | ($wanted | index($id)) == null) | @tsv' <<<"$kernel") || return 1
    while IFS=$'\t' read -r name id; do
        [[ -n "$id" ]] && printf 'delete %s inet %s %s\n' "$name" "$QUOTA_TABLE" "$id"
    done <<<"$obsolete"
    return 0
}

quota_sync() {
    local kernel batch
    quota_enabled || return 0
    managed_pairs_valid || return 1
    kernel=$(quota_read_kernel) || return 1
    quota_guard "$kernel" || return 1
    kernel=$(quota_read_kernel) && quota_snapshot_json "$kernel" || return 1
    batch=$(mktemp "$STATE_DIR/quota.XXXXXX") || return 1
    if ! quota_build_batch "$kernel" > "$batch" || ! "$NFT_BIN" -c -f "$batch" || ! "$NFT_BIN" -f "$batch"; then
        rm -f -- "$batch"; err '流量规则未能应用，维护阻断规则保留。'; return 1
    fi
    rm -f -- "$batch"
    kernel=$(quota_read_kernel) && quota_enforcement_valid "$kernel" || {
        err '流量规则应用后的核验失败。'; return 1;
    }
}

quota_restore() (
    acquire_lock || return 1
    quota_enabled || { err '尚未启用流量管理。'; return 1; }
    quota_read_state >/dev/null && quota_sync
)

# Install/start outside a held manager lock: ExecStartPre obtains that lock.
quota_enable_runtime() {
    ensure_quota_dependencies && ensure_service && install_local_shortcut && quota_install_service || return 1
    (
        acquire_lock || return 1
        if ! quota_enabled; then
            local state marker
            state=$(quota_read_state) || return 1
            quota_write_state "$state" || return 1
            marker=$(mktemp "$STATE_DIR/enabled.XXXXXX") || return 1
            printf 'cumulative-manual-reset-v1\n' > "$marker" && chmod 600 "$marker" && mv -f -- "$marker" "$TRAFFIC_ENABLED" || {
                rm -f -- "$marker"; return 1;
            }
        fi
    ) || return 1
    quota_start_service || { svc_stop || true; err '流量服务启动失败，已尝试停止代理以防绕过额度。'; return 1; }
}

quota_set_limit() (
    local tag="$1" bytes="$2" metadata backup candidate
    acquire_lock && require_managed_node "$tag" || return 1
    quota_valid_bytes "$bytes" || { err '无效的字节额度。'; return 1; }
    quota_enabled && quota_service_ready || { err '请先启用并启动流量服务。'; return 1; }
    quota_snapshot || return 1
    metadata=$(read_metadata) || return 1
    backup=$(mktemp "$BACKUP_DIR/quota-meta.XXXXXX") && cp -p -- "$META_FILE" "$backup" || return 1
    candidate=$(mktemp "$STATE_DIR/meta-quota.XXXXXX") || return 1
    jq --arg t "$tag" --argjson n "$bytes" '.nodes[$t].quota_bytes=$n' <<<"$metadata" > "$candidate" &&
      chmod 600 "$candidate" && mv -f -- "$candidate" "$META_FILE" || { rm -f -- "$candidate"; return 1; }
    if quota_sync; then ok '该节点累计额度已更新，已用流量保留。'; return 0; fi
    candidate=$(mktemp "$STATE_DIR/meta-quota-restore.XXXXXX") || { svc_stop || true; return 1; }
    if ! cp -p -- "$backup" "$candidate" || ! mv -f -- "$candidate" "$META_FILE" || ! quota_sync; then
        rm -f -- "$candidate"; svc_stop || true
        err '额度修改回滚未完成，已尝试停止代理。'
    fi
    return 1
)

quota_reset_usage() (
    local tag="$1" state epoch kernel now
    acquire_lock && require_managed_node "$tag" || return 1
    quota_enabled && quota_service_ready || { err '请先启用并启动流量服务。'; return 1; }
    kernel=$(quota_read_kernel) && quota_guard "$kernel" && quota_snapshot || return 1
    state=$(quota_read_state) || return 1
    epoch=$(jq -r --arg t "$tag" '(.nodes[$t].epoch // 0) + 1' <<<"$state")
    ((epoch <= 1000000000)) || { err '重置代数超出范围。'; return 1; }
    now=$(date -u +%FT%TZ)
    state=$(jq --arg t "$tag" --argjson e "$epoch" --arg now "$now" \
      '.nodes[$t]={used_bytes:0,epoch:$e,updated_at:$now}' <<<"$state") || return 1
    # Persist the authorized new epoch before changing the kernel. A retry uses
    # the same epoch, so a crash cannot repeatedly grant fresh allowances.
    quota_write_state "$state" && quota_sync || {
        svc_stop || true; err '清零请求未完全应用，已尝试停止代理；记录保留，请从菜单检查并重启。'; return 1;
    }
    ok '仅选中节点已用流量归零；原额度保留。'
)

quota_show_usage() (
    local state metadata config kernel
    acquire_lock || return 1
    quota_enabled || { ok '尚未启用流量管理；启用之前的历史流量无法补算。'; return 0; }
    kernel=$(quota_read_kernel) && quota_enforcement_valid "$kernel" && quota_snapshot_json "$kernel" || {
        err '实时限额规则未通过核验，请先从菜单检查并重启。'; return 1;
    }
    state=$(quota_read_state) && metadata=$(read_metadata) && config=$(read_current_config) || return 1
    printf '名称\t端口\t已用 GB\t累计额度 GB\t额度状态\n'
    jq -r --argjson s "$state" --argjson m "$metadata" '.inbounds[]? | select($m.nodes[.tag // ""] != null) |
      . as $i | ($s.nodes[.tag].used_bytes // 0) as $u | ($m.nodes[.tag // ""].quota_bytes // 0) as $l |
      [$m.nodes[.tag // ""].name,.listen_port,($u/1000000000),
       (if $l == 0 then "不限量" else ($l/1000000000) end),
       (if $l > 0 and $u >= $l then "额度用完/阻断" else "额度内" end)] | @tsv' <<<"$config"
)

quota_tick() (
    # Lock contention is routine while a short manager transaction is active.
    prepare_workspace || return 1
    exec 9>"$STATE_DIR/manager.lock" || return 1
    flock -n 9 || return 75
    LOCK_HELD=1
    managed_pairs_valid || return 1
    local kernel
    kernel=$(quota_read_kernel) || return 1
    if quota_enforcement_valid "$kernel"; then
        quota_snapshot_json "$kernel"
    else
        quota_sync
    fi
)

quota_daemon() {
    local status
    prepare_workspace && printf '%s %s\n' "$MANAGER_VERSION" "$BASHPID" > "$STATE_DIR/daemon.pid" || return 1
    trap 'quota_tick >/dev/null 2>&1 || true; exit 0' TERM INT
    while true; do
        quota_tick; status=$?
        if ((status != 0 && status != 75)); then
            svc_stop || true
            err '流量监控失败，已尝试停止代理；请检查流量服务日志。'
            return 1
        fi
        sleep 5 & wait $! || true
    done
}
# Interactive menu. Opening the menu never merges or cleans node configs.
detect_public_address() {
    local detected
    detected=$(curl -q -4fsS --noproxy '*' --connect-timeout 3 --max-time 5 --max-filesize 128 https://api.ipify.org 2>/dev/null) || detected=''
    if ! _links_valid_ipv4 "$detected"; then
        detected=$(curl -q -6fsS --noproxy '*' --connect-timeout 3 --max-time 5 --max-filesize 128 https://api6.ipify.org 2>/dev/null) || return 1
        _links_valid_ipv6 "$detected" || return 1
    fi
    printf '%s\n' "$detected"
}

ask_server() {
    local default="${1:-}" entered
    DETECTED_PUBLIC_IP=''
    if [[ -z "$default" ]]; then
        default=$(detect_public_address) || default=''
        DETECTED_PUBLIC_IP=$default
    fi
    prompt_read "节点连接地址（仅 IP/域名，不含协议端口）[${default:-请填写}]：" entered || return 1
    SERVER_ADDRESS="${entered:-$default}"
    valid_server "$SERVER_ADDRESS" || { err '请输入不带协议和端口的 IP 或域名。'; return 1; }
}

interactive_show_link() (
    local config metadata inbound tag node default links current_config current_metadata count reply
    ensure_dependencies || return 1
    config=$(read_current_config) && metadata=$(read_metadata) || return 1
    pick_node_row "$config" "$metadata" || return 1
    inbound=$(jq -ce --argjson i "$SELECTED_ROW" '.inbounds[$i]' <<<"$config") || return 1
    tag=$(jq -er '(.tag // "") | strings | select(all(explode[]; .>=32 and .!=127))' <<<"$inbound") || {
        err '节点标签无效，已取消导出。'; return 1;
    }
    if [[ -n "$tag" ]]; then
        jq -e --arg tag "$tag" '[.inbounds[] | select(.tag==$tag)] | length==1' <<<"$config" >/dev/null || {
            err '节点标签重复，已取消导出。'; return 1;
        }
        node=$(jq -ce --arg tag "$tag" '.nodes[$tag] // {}' <<<"$metadata") || return 1
    else
        # install-dual.sh left tag unset. Do not invent one or touch the running config.
        node=$(jq -c '{name:(if .type=="vless" then "VLESS-Reality" else "\(.type)-\(.listen_port)" end)}' <<<"$inbound") || return 1
        ok '正在只读导出所选旧节点，请核对客户端要连接的服务器地址。'
    fi
    count=$(jq -r '(.users // []) | length' <<<"$inbound") || return 1
    if ((count > 1)); then
        prompt_read "该端口有 $count 个用户。输入 ALL 才会显示该端口全部链接，其他输入取消：" reply || return 1
        [[ "$reply" == ALL ]] || { ok '已取消。'; return 0; }
    fi
    local route=0 endpoint
    if jq -e '(.relays // []) | length>0' <<<"$node" >/dev/null; then
        printf '0\t落地直连（仅单独导出，不改变订阅显示）\n'
        jq -r '.relays|to_entries[]|[.key+1,.value.name,.value.server,.value.port]|@tsv' <<<"$node" || return 1
        prompt_read '选择要导出的入口编号（回车取消）：' route || return 0
        [[ -n "$route" ]] || return 0
    fi
    if [[ "$route" == 0 ]]; then
        default=$(jq -r '.server // empty' <<<"$node") || return 1
        ask_server "$default" || return 1
    else
        [[ "$route" =~ ^[1-9][0-9]{0,7}$ ]] &&
          endpoint=$(jq -ce --argjson i "$route" '.relays[$i-1] | objects' <<<"$node") ||
          { err '入口编号无效。'; return 1; }
        SERVER_ADDRESS=$(jq -er '.server | strings | select(length>0)' <<<"$endpoint") || return 1
        node=$(jq -ce --argjson r "$endpoint" '.name=$r.name' <<<"$node") || return 1
        inbound=$(jq -ce --argjson r "$endpoint" '.listen_port=$r.port' <<<"$inbound") || return 1
    fi
    # generate_links with an empty tag exports all inbounds. Render only the selected object.
    links=$(_links_render_inbound "$inbound" "$node" "$SERVER_ADDRESS") || return 1
    current_config=$(read_current_config) && current_metadata=$(read_metadata) || return 1
    if [[ "$config" != "$current_config" || "$metadata" != "$current_metadata" ]]; then
        err '选择期间节点配置已变化，请重新选择。'; return 1
    fi
    printf '\n复制下方完整链接（含凭据，请勿公开）：\n%s\n\n' "$links"
    qr_prepare
    qr_nodes <<<"$links" || warn '可复制上方链接手动导入。'
)

interactive_port() {
    local port
    ensure_dependencies || return 1
    choose_node && require_managed_node "$SELECTED_TAG" && ensure_singbox && ensure_service || return 1
    prompt_read '新的独立端口（1024–65535）：' port || return 1
    if quota_enabled; then quota_enable_runtime || return 1; fi
    update_node_port "$SELECTED_TAG" "$port" || return 1
    ok '请在客户端更新订阅，或重新导入单独的节点链接。'
    if jq -e --arg t "$SELECTED_TAG" '(.nodes[$t].relays // [])|length>0' "$META_FILE" >/dev/null; then
        warn "此节点有中转。请在每台中转机上把转发目标端口改为 $port，入口端口不变。"
    fi
}

interactive_rotate() {
    local confirm config protocol credential
    ensure_dependencies || return 1
    choose_node && require_managed_node "$SELECTED_TAG" && ensure_singbox && ensure_service || return 1
    prompt_read '重新生成该节点凭据会使它的旧链接失效，输入 YES 继续：' confirm || return 1
    [[ "$confirm" == YES ]] || { ok '已取消。'; return 0; }
    config=$(read_current_config) || return 1
    protocol=$(jq -r --arg tag "$SELECTED_TAG" '.inbounds[] | select(.tag == $tag) | .type' <<<"$config")
    if [[ "$protocol" == vless || "$protocol" == vmess ]]; then credential=$(new_uuid); else credential=$(random_hex 18); fi || return 1
    if quota_enabled; then quota_enable_runtime || return 1; fi
    rotate_node_credential "$SELECTED_TAG" "$credential" || return 1
    ok '已重新生成选中节点的凭据；其他节点的凭据不变。'
}

interactive_delete() {
    local confirm
    ensure_dependencies || return 1
    choose_node && require_managed_node "$SELECTED_TAG" && ensure_singbox && ensure_service || return 1
    if jq -e --arg t "$SELECTED_TAG" '(.nodes[$t].relays // [])|length>0' "$META_FILE" >/dev/null; then
        warn '删除落地节点将一并移除其全部中转订阅条目，请另行关闭中转机上的转发规则。'
    fi
    prompt_read "删除选中节点 $SELECTED_TAG？输入 DELETE 确认：" confirm || return 1
    [[ "$confirm" == DELETE ]] || { ok '已取消。'; return 0; }
    if quota_enabled; then quota_enable_runtime || return 1; fi
    delete_node_data "$SELECTED_TAG" || return 1
    ok '选中节点已删除，完整配置备份保留。'
}

show_service_status() {
    local backend
    backend=$(service_backend) || return 1
    if [[ "$backend" == systemd ]]; then systemctl --no-pager --full status sing-box.service
    else rc-service sing-box status; fi
}

manual_validate_restart() {
    if [[ ! -x "$SB_BIN" ]]; then dns_preflight || return 1; fi
    ensure_dependencies && ensure_singbox && ensure_service || return 1
    [[ -f "$CONFIG_FILE" ]] || { err '尚无配置，请先新增节点。'; return 1; }
    if quota_enabled; then quota_enable_runtime || return 1; fi
    ( acquire_lock && validate_config "$CONFIG_FILE" && quota_sync && svc_restart )
}

interactive_quota_show() {
    ensure_dependencies || return 1
    quota_enable_runtime && quota_show_usage
}

interactive_quota_limit() {
    local input bytes
    ensure_dependencies && choose_node && require_managed_node "$SELECTED_TAG" || return 1
    prompt_read '该节点累计额度 GB（上传＋下载，0=不限量）：' input || return 1
    bytes=$(quota_parse_gb "$input") || return 1
    quota_enable_runtime && quota_set_limit "$SELECTED_TAG" "$bytes"
}

interactive_quota_reset() {
    local confirm
    ensure_dependencies && choose_node && require_managed_node "$SELECTED_TAG" || return 1
    prompt_read '只清零该节点累计用量并恢复额度，输入 RESET 确认：' confirm || return 1
    [[ "$confirm" == RESET ]] || { ok '已取消。'; return 0; }
    quota_enable_runtime && quota_reset_usage "$SELECTED_TAG"
}

add_node_menu() {
    local option
    while true; do
        printf '\n%s\n' '新增节点（每次支持 1–20 条）' \
          '1) VLESS + TCP + Reality（默认）' \
          '2) VMess + WebSocket' \
          '3) Shadowsocks' \
          '4) Hysteria2（UDP）' \
          '5) SOCKS5（用户名和密码，仅 TCP）' \
          '6) 双协议组合  VLESS + Hysteria2' \
          '7) 三协议组合  VLESS + Hysteria2 + SOCKS5' \
          '0) 返回主菜单'
        prompt_read '请选择协议 [1]：' option || return 0
        case "${option:-1}" in
            1) interactive_add vless || warn '本次操作未完成。'; return 0 ;;
            2) interactive_add vmess || warn '本次操作未完成。'; return 0 ;;
            3) interactive_add shadowsocks || warn '本次操作未完成。'; return 0 ;;
            4) interactive_add hysteria2 || warn '本次操作未完成。'; return 0 ;;
            5) interactive_add socks || warn '本次操作未完成。'; return 0 ;;
            6) interactive_add dual || warn '本次操作未完成。'; return 0 ;;
            7) interactive_add triple || warn '本次操作未完成。'; return 0 ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}

node_management_menu() {
    local option
    while true; do
        printf '\n%s\n' '节点管理' \
          '1) 修改节点端口' \
          '2) 重新生成 UUID / 密码' \
          '3) 删除节点' \
          '4) 手动修改显示名称' \
          '5) 按 IP 重新识别国家 / 国旗并改名（支持批量）' \
          '6) 添加中转节点（关联落地节点）' \
          '7) 查看中转节点和转发目标' \
          '8) 删除中转节点（保留落地节点）' \
          '9) 显示 / 隐藏订阅中的落地直连' \
          '0) 返回主菜单'
        prompt_read '请选择 [0–9]：' option || return 0
        case "$option" in
            1) interactive_port || warn '端口未修改。' ;;
            2) interactive_rotate || warn '凭据未修改。' ;;
            3) interactive_delete || warn '节点未删除。' ;;
            4) interactive_rename || warn '名称未修改。' ;;
            5) interactive_geo_rename || warn '自动改名未完成。' ;;
            6) interactive_relay add || warn '未添加中转。' ;;
            7) interactive_relay list || warn '无法读取中转。' ;;
            8) interactive_relay remove || warn '未删除中转。' ;;
            9) interactive_relay visibility || warn '未更改订阅显示。' ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}

quota_menu() {
    local option
    while true; do
        printf '\n%s\n' '流量管理' \
          '1) 启用流量管理 / 查看额度和用量' \
          '2) 修改节点累计额度（保留已用量）' \
          '3) 手动清零节点用量并恢复额度' \
          '0) 返回主菜单'
        prompt_read '请选择 [0–3]：' option || return 0
        case "$option" in
            1) interactive_quota_show || warn '流量管理未就绪。' ;;
            2) interactive_quota_limit || warn '额度未成功修改。' ;;
            3) interactive_quota_reset || warn '清零未成功完成。' ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}

# Uninstall only the management tool, after its active nodes have been removed.
# Historical state and backups, the shared sing-box core and unrelated nodes stay.
uninstall_locations() {
    [[ "$WORK_DIR" == /etc/sing-box && "$STATE_DIR" == /etc/sing-box/node-manager &&
       "$CONFIG_FILE" == /etc/sing-box/config.json && "$META_FILE" == "$STATE_DIR/nodes.json" &&
       "$TRAFFIC_ENABLED" == "$STATE_DIR/traffic-enabled" &&
       "$MANAGER_PATH" == /usr/local/lib/proxy-node-manager/manager.sh &&
       "$SHORTCUT_PATH" == /usr/local/bin/menu ]] || {
        err '卸载仅支持标准安装路径；自定义路径请手动核对。'; return 1;
    }
    UNINSTALL_UNIT=/etc/systemd/system/proxy-node-quota.service
    UNINSTALL_DROPIN=/etc/systemd/system/sing-box.service.d/20-proxy-node-quota.conf
    local directory
    for directory in "$WORK_DIR" "$STATE_DIR" "$(dirname -- "$MANAGER_PATH")" "$(dirname -- "$SHORTCUT_PATH")" \
        /etc/systemd/system /etc/systemd/system/sing-box.service.d; do
        [[ "$(readlink -m -- "$directory")" == "$directory" && ! -L "$directory" ]] || {
            err "卸载路径包含链接或不规范目录，保留现状：$directory"; return 1;
        }
    done
}

uninstall_shortcut_content() { printf '#!/usr/bin/env bash\nexec bash %q "$@"\n' "$MANAGER_PATH"; }

uninstall_empty_kernel() {
    local kernel="$1"
    jq -e '(.nftables | type) == "array" and (.nftables | length) == 0' <<<"$kernel" >/dev/null && return 0
    quota_validate_kernel "$kernel" || return 1
    jq -e '
      all(.nftables[]; has("metainfo") or has("table") or has("chain")) and
      ([.nftables[] | select(has("chain"))] | length) == 2
    ' <<<"$kernel" >/dev/null || {
        err '流量表仍有规则、额度或其他对象，请先正常删除本工具节点并检查流量服务。'; return 1;
    }
}

uninstall_preflight() {
    uninstall_locations || return 1
    if [[ -e "$IP_CA/cleanup" || -e "$IP_UNIT.timer" || -e "$IP_UNIT.service" ]]; then
        err '本工具续期任务仍在，请先用 7 → 5 关闭并清理订阅。'; return 1
    fi
    if [[ -e "$FEED_STATE" || -e "$FEED_CONF" ]]; then err '请先在订阅管理中关闭在线发布。'; return 1; fi
    local file self config metadata count fragment overrides backend load_state
    for file in "$MANAGER_PATH" "$SHORTCUT_PATH" "$CONFIG_FILE" "$META_FILE" "$TRAFFIC_FILE" \
        "$TRAFFIC_ENABLED" "$UNINSTALL_UNIT" "$UNINSTALL_DROPIN"; do
        if [[ -e "$file" || -L "$file" ]]; then
            [[ -f "$file" && ! -L "$file" ]] || { err "发现链接或非普通文件，拒绝卸载：$file"; return 1; }
        fi
    done
    self=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
    [[ -f "$MANAGER_PATH" ]] && cmp -s -- "$self" "$MANAGER_PATH" || {
        err '本地管理程序与正在运行的版本不一致，保留原文件。'; return 1;
    }
    if [[ -e "$SHORTCUT_PATH" ]] && ! cmp -s -- "$SHORTCUT_PATH" <(uninstall_shortcut_content); then
        err 'menu 已被其他程序修改，保留现状。'; return 1
    fi
    if [[ -e "$TRAFFIC_ENABLED" ]] && [[ $(cat -- "$TRAFFIC_ENABLED") != cumulative-manual-reset-v1 ]]; then
        err '流量启用标记不属于本工具，保留现状。'; return 1
    fi
    config=$(read_current_config) && metadata=$(read_metadata) || return 1
    jq -e 'type=="object" and (.nodes|type=="object")' <<<"$metadata" >/dev/null || return 1
    count=$(jq -er --argjson m "$metadata" '[.inbounds[]? | select($m.nodes[.tag // ""] != null)] | length' <<<"$config") || return 1
    if ((count > 0)); then
        err "还有 $count 个本工具节点。请先返回主菜单 4 → 3 逐个删除，再卸载；本次未删除任何节点。"
        return 1
    fi
    if jq -e 'any(.inbounds[]?; (.tag // "") | test("^pnm-(vless|vmess|shadowsocks|socks|hysteria2)-[0-9a-f]{16}$"))' <<<"$config" >/dev/null; then
        err '发现缺少管理记录的本工具节点，请先核对配置并恢复记录。'; return 1
    fi
    UNINSTALL_HAS_UNIT=0; UNINSTALL_HAS_DROPIN=0; UNINSTALL_SYSTEMD=0; UNINSTALL_HAS_SB=0
    backend=$(service_backend 2>/dev/null) || backend=''
    [[ "$backend" != systemd ]] || UNINSTALL_SYSTEMD=1
    if [[ -e "$UNINSTALL_UNIT" || -e "$UNINSTALL_DROPIN" ]]; then
        ((UNINSTALL_SYSTEMD)) || { err '需要运行中的 systemd 才能安全移除流量服务。'; return 1; }
    fi
    if [[ -e "$UNINSTALL_UNIT" ]]; then
        cmp -s -- "$UNINSTALL_UNIT" <(quota_service_unit) || { err '流量服务文件被修改，拒绝卸载。'; return 1; }
        UNINSTALL_HAS_UNIT=1
    fi
    if [[ -e "$UNINSTALL_DROPIN" ]]; then
        cmp -s -- "$UNINSTALL_DROPIN" <(quota_singbox_dropin) || { err '流量依赖文件被修改，拒绝卸载。'; return 1; }
        UNINSTALL_HAS_DROPIN=1
    fi
    if ((UNINSTALL_SYSTEMD)); then
        systemctl show -p Version --value >/dev/null || return 1
        load_state=$(systemctl show sing-box.service -p LoadState --value 2>/dev/null) || {
            [[ "$load_state" == not-found ]] || { err '无法核对共享服务的加载状态。'; return 1; }
        }
        case "$load_state" in
            not-found) ;;
            loaded|masked|error|bad-setting) UNINSTALL_HAS_SB=1 ;;
            *) err '共享服务状态无法识别，保留现状。'; return 1 ;;
        esac
        fragment=$(systemctl show proxy-node-quota.service -p FragmentPath --value 2>/dev/null) || fragment=''
        overrides=$(systemctl show proxy-node-quota.service -p DropInPaths --value 2>/dev/null) || overrides=''
        [[ ( -z "$fragment" || "$fragment" == "$UNINSTALL_UNIT" ) && -z "$overrides" ]] || {
            err '发现其他来源的流量服务或覆盖配置，保留现状。'; return 1;
        }
        [[ -z "$fragment" || "$UNINSTALL_HAS_UNIT" == 1 ]] || { err '流量服务来源无法确认。'; return 1; }
    fi
    UNINSTALL_KERNEL='{"nftables":[]}'
    if command -v "$NFT_BIN" >/dev/null; then
        UNINSTALL_KERNEL=$(quota_read_kernel) && uninstall_empty_kernel "$UNINSTALL_KERNEL" || return 1
    elif ((UNINSTALL_HAS_UNIT || UNINSTALL_HAS_DROPIN)) || quota_enabled; then
        err '缺少 nft，无法核对流量表；保留现状。'; return 1
    fi
}

uninstall_manager() (
    uninstall_preflight && acquire_lock && uninstall_preflight || return 1
    local backup file requires active_before=0 active_after=0 kernel
    backup=$(mktemp -d "$STATE_DIR/uninstall-backup-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX") || return 1
    chmod 700 -- "$backup" || return 1
    for file in "$MANAGER_PATH" "$SHORTCUT_PATH" "$CONFIG_FILE" "$META_FILE" "$TRAFFIC_FILE" \
        "$TRAFFIC_ENABLED" "$UNINSTALL_UNIT" "$UNINSTALL_DROPIN"; do
        [[ ! -e "$file" ]] || cp -p -- "$file" "$backup/$(basename -- "$file")" || return 1
    done
    ok "卸载备份与记录保留位置：$backup"
    printf 'in-progress\n' > "$backup/uninstall-status" || return 1
    if ((UNINSTALL_SYSTEMD)); then
        systemctl is-active --quiet sing-box.service && active_before=1
        if ((UNINSTALL_HAS_DROPIN)); then
            rm -f -- "$UNINSTALL_DROPIN" || return 1
            if ! systemctl daemon-reload; then
                cp -p -- "$backup/$(basename -- "$UNINSTALL_DROPIN")" "$UNINSTALL_DROPIN" || true
                systemctl daemon-reload || true; err '服务重新加载失败，已尝试恢复依赖文件。'; return 1
            fi
        fi
        # Stopping a required unit can stop sing-box. Detach and verify FIRST.
        requires=''
        if ((UNINSTALL_HAS_SB)); then
            requires=$(systemctl show sing-box.service -p Requires --value 2>/dev/null) || requires='__read_failed__'
        fi
        if [[ "$requires" == __read_failed__ || " $requires " == *' proxy-node-quota.service '* ]]; then
            if ((UNINSTALL_HAS_DROPIN)); then
                cp -p -- "$backup/$(basename -- "$UNINSTALL_DROPIN")" "$UNINSTALL_DROPIN" || true
                systemctl daemon-reload || true
            fi
            err 'sing-box 仍依赖流量服务或无法核验依赖，已停止卸载。'; return 1
        fi
        if ((UNINSTALL_HAS_UNIT)); then
            systemctl stop proxy-node-quota.service && systemctl disable proxy-node-quota.service || {
                err '流量服务未能停止或取消开机启动，管理程序保留。'; return 1;
            }
            if systemctl is-active --quiet proxy-node-quota.service; then err '流量服务仍在运行，管理程序保留。'; return 1; fi
        fi
    fi
    if command -v "$NFT_BIN" >/dev/null; then
        kernel=$(quota_read_kernel) && uninstall_empty_kernel "$kernel" || return 1
        if jq -e 'any(.nftables[]; has("table"))' <<<"$kernel" >/dev/null; then
            "$NFT_BIN" delete table inet "$QUOTA_TABLE" || return 1
        fi
    fi
    if ((UNINSTALL_HAS_UNIT)); then
        cmp -s -- "$UNINSTALL_UNIT" <(quota_service_unit) && rm -f -- "$UNINSTALL_UNIT" || return 1
        systemctl daemon-reload || return 1
    fi
    if ((UNINSTALL_SYSTEMD)); then
        systemctl is-active --quiet sing-box.service && active_after=1
        [[ "$active_before" == "$active_after" ]] || {
            err '共享 sing-box 的运行状态发生变化，保留管理程序；请核对服务及卸载备份。'; return 1;
        }
    fi
    [[ ! -e "$TRAFFIC_ENABLED" ]] || rm -f -- "$TRAFFIC_ENABLED" || return 1
    # Recheck exact owned bytes immediately before removing the two entry files.
    [[ ! -e "$SHORTCUT_PATH" ]] || { cmp -s -- "$SHORTCUT_PATH" <(uninstall_shortcut_content) && rm -f -- "$SHORTCUT_PATH"; } || return 1
    cmp -s -- "${BASH_SOURCE[0]}" "$MANAGER_PATH" && rm -f -- "$MANAGER_PATH" || return 1
    printf 'complete\n' > "$backup/uninstall-status" || return 1
    ok '管理工具已卸载。sing-box 内核、其他节点、历史记录和备份保留；重新安装可使用原安装命令。'
)

interactive_uninstall() {
    local confirm
    uninstall_preflight || return 1
    printf '\n卸载管理工具：移除 menu、管理程序和本工具的空流量服务/规则。\n保留 sing-box 内核、其他节点、累计记录、已导出链接和备份。\n'
    prompt_read '确认卸载请输入 UNINSTALL（回车取消）：' confirm || return 0
    [[ "$confirm" == UNINSTALL ]] || { ok '已取消卸载。'; return 0; }
    uninstall_manager || { err '卸载未完全完成，管理记录及备份保留，请检查上方提示。'; return 1; }
    MANAGER_UNINSTALLED=1
}

service_menu() {
    local option
    while true; do
        printf '\n%s\n' '服务与工具' \
          '1) 查看服务状态' \
          '2) 检查配置并重启服务' \
          '3) 安装 / 更新快捷命令 menu' \
          '4) 卸载本工具（请先删除本工具节点）' \
          '5) 查看备份 / 恢复配置' \
          '6) 查看端口 / 按需放行 UFW' \
          '7) 检测 / 修复 DNS（确认后修改）' \
          '0) 返回主菜单'
        prompt_read '请选择 [0–7]：' option || return 0
        case "$option" in
            1) show_service_status || warn '无法读取服务状态。' ;;
            2) manual_validate_restart || warn '检查或重启未成功。' ;;
            3) install_local_shortcut || warn '本地快捷命令未安装。' ;;
            4) interactive_uninstall || warn '卸载未完成。'
               [[ ${MANAGER_UNINSTALLED:-0} != 1 ]] || return 0 ;;
            5) interactive_restore || warn '未完成恢复。' ;;
            6) interactive_firewall || warn '未完成防火墙操作。' ;;
            7) dns_tool || warn 'DNS 检测或修复未完成。' ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}

main_menu() {
    local option
    while true; do
        printf '\n========== 独立节点管理 v%s ==========\n' "$MANAGER_VERSION"
        printf '%s\n' \
          '1) 新增节点（自动命名 / 默认 HTTPS 订阅 / 小火箭二维码）' \
          '2) 查看全部节点' \
          '3) 导出单个节点链接和二维码（直连 / 中转）' \
          '4) 节点管理（改名 / IP 识别 / 中转）' \
          '5) 流量管理' \
          '6) 服务与工具（含 DNS 检测 / 修复）' \
          '7) 订阅管理（Clash 卡片改名 / 自定义地址 / HTTPS / 本地导出）' \
          '8) 快速创建 VLESS + Hysteria2 + SOCKS5' \
          '9) 查看或生成 Clash Verge 和 v2rayN 订阅' \
          '10) 分配出口 IP（按节点切换 / 检测公网 IPv4 / 恢复默认）' \
          '11) 小火箭扫码（单节点 / 全部节点逐条 / HTTPS 订阅）' \
          '0) 退出'
        prompt_read '请选择 [0–11]：' option || return 0
        case "$option" in
            1) add_node_menu ;;
            2) ensure_dependencies && list_nodes || warn '无法读取节点列表。' ;;
            3) interactive_show_link || warn '未导出节点。' ;;
            4) node_management_menu ;;
            5) quota_menu ;;
            6) service_menu; [[ ${MANAGER_UNINSTALLED:-0} != 1 ]] || return 0 ;;
            7) subscription_menu ;;
            8) interactive_add triple || warn '本次操作未完成。' ;;
            9) ensure_dependencies && feed_quick ;;
            11) qr_menu || warn '二维码未完整显示。' ;;
            10) interactive_egress || warn '出口设置未完成，请检查上方提示。' ;;
            0) return 0 ;;
            *) warn '请输入菜单中的编号。' ;;
        esac
    done
}

main() {
    set -uo pipefail
    case "${1:-}" in
        --version) printf '%s\n' "$MANAGER_VERSION"; return 0 ;;
        --help|-h)
            printf '%s\n' '用法：bash proxy-node-manager.sh' \
              '支持 VLESS Reality、VMess WS、Shadowsocks、Hysteria2 和带密码的 SOCKS5 TCP。' \
              '新增节点回车按公网 IP 自动命名，Country.is 仅接收查询 IP。4 → 4 手动修改，4 → 5 预览后重新识别。' \
              '在线订阅首次导入 Clash Verge 时按 IP 显示国旗和名称，7 → 6 可改名，订阅链接不变。' \
              '4 → 6 添加中转，7 查看，8 删除，9 切换直连显示。中转机的端口转发需自行配置。' \
              'Debian / Ubuntu 首次创建默认申请公网 IPv4 证书，TCP 80 用于验证和续期。按 L 仅保留本地节点。' \
              '9 查看 HTTPS 订阅，7 → 7 查续期状态，11 查看小火箭单节点码或订阅码。' \
              '主菜单 10 按节点绑定本机 IPv4，0 解除绑定。直连和中转共用出口，绑定后仅转发 IPv4 目标。' \
              '安装时缺少 curl 会自动补装。新增节点前检查 DNS。6 → 7 单独检测，确认后修复，失败回退。' \
              '首次安装默认校验并安装 sing-box 1.14.9，设置 PROXY_SINGBOX_VERSION 可指定其他带发布摘要的版本。' \
              '配置 /etc/sing-box/config.json；名称记录 /etc/sing-box/node-manager/nodes.json。' \
              '已安装的 sing-box 不会自动升级；原始分片 conf 只保留，不重新合并。' \
              '流量管理：systemd + nftables；累计上传＋下载，手动清零；1GB=1000000000字节。' \
              '本地入口 menu；内部服务参数 --quota-restore / --quota-daemon。'
            return 0 ;;
        ''|--quota-restore|--quota-daemon|--renew-ip-cert) ;;
        *) err '未知参数，使用 --help 查看用法。'; return 1 ;;
    esac
    [[ "$(uname -s)" == Linux ]] || { err '本脚本用于 Linux 服务器。'; return 1; }
    [[ "$(id -u)" == 0 ]] || { err '请以 root 身份运行。'; return 1; }
    if [[ ! -x "$SB_BIN" ]] && command -v sing-box >/dev/null; then
        SB_BIN=$(command -v sing-box)
    fi
    case "${1:-}" in
        --renew-ip-cert) ipcert_renew; return $? ;;
        --quota-restore) quota_restore; return $? ;;
        --quota-daemon) quota_daemon; return $? ;;
    esac
    if [[ -f /etc/hysteria/config.yaml || -f /root/proxy-links.txt ]]; then
        warn '检测到可能的旧版独立服务。它的 Hysteria 和订阅不会自动导入、停止或替换。'
    fi
    install_local_shortcut || { err 'menu 入口安装未完成，停止本次启动。'; return 1; }
    if [[ "${BASH_SOURCE[0]}" != "$MANAGER_PATH" ]]; then
        # A downloaded copy can also be launched via wget or a local file.
        # Keep the local menu usable if the network is down or repair is declined.
        if command -v curl >/dev/null; then
            dns_preflight && feed_on_install
        else
            ok "未找到 curl，将自动安装所需依赖。"
            ensure_dependencies && feed_on_install
        fi
    fi
    main_menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
PNM_EMBEDDED_V3_END
bash -n "$temp/manager.sh" && bash "$temp/manager.sh" "$@"
exit $?
