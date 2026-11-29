#!/bin/bash
# OpenSSH TCP 端口迁移工具，适用于由 systemd 管理的 Linux 主机。
set -uo pipefail
export LC_ALL=C
umask 077

SSHD_CONFIG=/etc/ssh/sshd_config
SSHD_DIR=/etc/ssh
SYSTEMD_DIR=/etc/systemd/system
LOCK_FILE=/run/lock/ssh-port.lock

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
fail() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

ask_yes() {
    local answer
    read -r -p "$1 [y/N] " answer && [[ "$answer" =~ ^[Yy]$ ]]
}

normalize_endpoint() {
    local address="${1%:*}" port="${1##*:}"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port > 0 && 10#$port <= 65535 )) || return 1
    [[ "$address" =~ ^([0-9]+\.){3}[0-9]+$ || "$address" =~ ^\[[0-9a-fA-F:.]+(%[a-zA-Z0-9_.-]+)?\]$ ]] || return 1
    printf '%s:%s\n' "$address" "$((10#$port))"
}

tcp_listeners() {
    local ipv4 ipv6
    ipv4=$(ss -4 -H -ltnp) && ipv6=$(ss -6 -H -ltnp) || return 1
    awk 'NF >= 4 { if ($4 ~ /^\*:/) sub(/^\*/, "0.0.0.0", $4); print }' <<< "$ipv4"
    awk 'NF >= 4 { if ($4 ~ /^\*:/) sub(/^\*/, "[::]", $4); print }' <<< "$ipv6"
}

unit_property() {
    local property="$1" value
    value=$(systemctl show -p "$property" "$2") && [[ "$value" == "$property="* ]] || return 1
    printf '%s\n' "${value#*=}"
}

# systemctl show Listen serializes each entry as "address (type)".
socket_endpoints() {
    local listen endpoint type i
    local -a entries=()
    listen=$(systemctl show -p Listen "$SSH_SOCKET") && [[ -n "$listen" ]] || return 1
    listen=$(awk '
        /^Listen=/ { sub(/^Listen=/, ""); printf "%s ", $0; next }
        /^ListenStream=/ { sub(/^ListenStream=/, ""); printf "%s (Stream) ", $0; next }
        { exit 1 }
    ' <<< "$listen") || return 1
    read -r -a entries <<< "$listen"
    (( ${#entries[@]} > 0 && ${#entries[@]} % 2 == 0 )) || return 1
    for ((i = 0; i < ${#entries[@]}; i += 2)); do
        endpoint="${entries[i]}"
        type="${entries[i+1]}"
        [[ "$type" == '(Stream)' ]] || return 1
        if [[ "$endpoint" =~ ^[0-9]{1,5}$ ]]; then
            endpoint="[::]:$endpoint"
        fi
        normalize_endpoint "$endpoint" || return 1
    done
}

detect_ssh() {
    local unit triggers service
    local -a sockets=() services=()
    for unit in ssh.socket sshd.socket; do
        systemctl is-active --quiet "$unit" || continue
        unit=$(unit_property Id "$unit") && [[ -n "$unit" ]] || return 1
        [[ "$unit" == "${sockets[0]:-}" ]] || sockets+=("$unit")
    done
    (( ${#sockets[@]} <= 1 )) || return 1
    if (( ${#sockets[@]} == 1 )); then
        SSH_SOCKET="${sockets[0]}"
        [[ $(unit_property Accept "$SSH_SOCKET") == no ]] || return 1
        triggers=$(unit_property Triggers "$SSH_SOCKET") || return 1
        [[ "$triggers" =~ ^(ssh|sshd)\.service$ ]] || return 1
        SSH_SERVICE="$triggers"
        return 0
    fi
    for unit in ssh.service sshd.service; do
        systemctl is-active --quiet "$unit" || continue
        service=$(unit_property Id "$unit") && [[ -n "$service" ]] || return 1
        [[ "$service" == "${services[0]:-}" ]] || services+=("$service")
    done
    (( ${#services[@]} == 1 )) || return 1
    SSH_SERVICE="${services[0]}"
}

ssh_endpoints() {
    local listeners main_pid socket_listen endpoint
    listeners=$(tcp_listeners) || return 1
    if [[ -n "$SSH_SOCKET" ]]; then
        systemctl is-active --quiet "$SSH_SOCKET" || return 1
        socket_listen=$(socket_endpoints) || return 1
        while IFS= read -r endpoint; do
            awk -v address="$endpoint" '$4 == address && /"systemd",pid=1,/ { found=1 } END { exit !found }' <<< "$listeners" || return 1
            printf '%s\n' "$endpoint"
        done <<< "$socket_listen"
    else
        main_pid=$(unit_property MainPID "$SSH_SERVICE") || return 1
        [[ "$main_pid" =~ ^[1-9][0-9]*$ ]] || return 1
        awk -v pid="$main_pid" '$0 ~ ("pid=" pid ",") {print $4}' <<< "$listeners"
    fi
}

effective_endpoints() {
    awk 'tolower($1) == "listenaddress" { if (NF != 2) exit 1; print $2 }' | sort -u
}

verify_endpoints() {
    local expected="$1" actual attempt
    for ((attempt = 0; attempt < 5; attempt++)); do
        if actual=$(ssh_endpoints | sort -u) && [[ "$actual" == "$expected" ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

verify_new_ssh() {
    local endpoint host keys
    while IFS= read -r endpoint; do
        [[ "${endpoint##*:}" == "$NEW_PORT" ]] || continue
        host="${endpoint%:*}"
        host="${host#\[}"
        host="${host%\]}"
        case "$host" in
            0.0.0.0) host=127.0.0.1 ;;
            ::) host=::1 ;;
        esac
        keys=$(ssh-keyscan -T 3 -p "$NEW_PORT" "$host" 2>/dev/null) && [[ -n "$keys" ]] || return 1
    done <<< "$1"
}

restart_keeps_sessions() {
    local mode
    mode=$(unit_property KillMode "$SSH_SERVICE") && [[ "$mode" == process || "$mode" == none ]]
}

apply_units() {
    if [[ -n "$SSH_SOCKET" ]]; then
        if systemctl is-active --quiet "$SSH_SERVICE"; then
            restart_keeps_sessions || return 1
            systemctl restart "$SSH_SOCKET" "$SSH_SERVICE"
        else
            systemctl restart "$SSH_SOCKET"
        fi
    else
        if ! systemctl is-active --quiet "$SSH_SERVICE"; then
            systemctl start "$SSH_SERVICE"
        else
            systemctl reload "$SSH_SERVICE" || { restart_keeps_sessions && systemctl restart "$SSH_SERVICE"; }
        fi
    fi
}

BACKUP_ROOT=
STAGE=
PREVIOUS_ENDPOINTS=
STAGE_FILES=()
STAGE_DIR=
APPLY_STARTED=0
UNITS_RELOADED=0
SELINUX_ADDED=0
FIREWALL_ADDED=()
FIREWALL_KIND=
FIREWALL_ZONE=
IPTABLES_SAVED=0

begin_stage() {
    STAGE="$BACKUP_ROOT/$1"
    mkdir -- "$STAGE" || { STAGE=; return 1; }
    PREVIOUS_ENDPOINTS="$2"
    STAGE_FILES=()
    STAGE_DIR=
    APPLY_STARTED=0
    UNITS_RELOADED=0
    SELINUX_ADDED=0
    FIREWALL_ADDED=()
    IPTABLES_SAVED=0
}

replace_file() {
    local dest="$1" src="$2" temp
    temp=$(mktemp "${dest%/*}/.ssh-port.XXXXXX") || return 1
    if { [[ ! -e "$dest" ]] || cp -a -- "$dest" "$temp"; } &&
        cat -- "$src" > "$temp" && mv -fT -- "$temp" "$dest"; then
        return 0
    fi
    rm -f -- "$temp"
    return 1
}

write_file() {
    local dest="$1" src="$2" index="${#STAGE_FILES[@]}"
    [[ ! -L "$dest" && ( ! -e "$dest" || -f "$dest" ) ]] || return 1
    if [[ -e "$dest" ]]; then
        cp -a -- "$dest" "$STAGE/$index.original" || return 1
    fi
    printf '%s\t%s\n' "$index" "$dest" >> "$STAGE/files" || return 1
    STAGE_FILES+=("$dest")
    replace_file "$dest" "$src"
}

restore_file() {
    local dest="$1" original="$2" temp
    if [[ ! -f "$original" ]]; then
        rm -f -- "$dest"
        return
    fi
    temp=$(mktemp "${dest%/*}/.ssh-port.XXXXXX") || return 1
    if cp -a -- "$original" "$temp" && mv -fT -- "$temp" "$dest"; then
        return 0
    fi
    rm -f -- "$temp"
    return 1
}

rollback() {
    local failed=0 i
    warn "正在恢复本阶段之前的配置和监听。备份目录 $STAGE"
    for ((i = ${#STAGE_FILES[@]} - 1; i >= 0; i--)); do
        restore_file "${STAGE_FILES[i]}" "$STAGE/$i.original" || failed=1
    done
    if [[ -n "$STAGE_DIR" ]]; then
        rmdir -- "$STAGE_DIR" || failed=1
    fi
    if (( UNITS_RELOADED )); then
        systemctl daemon-reload || failed=1
    fi
    if (( APPLY_STARTED )); then
        if (( failed == 0 )); then
            apply_units || failed=1
        fi
        verify_endpoints "$PREVIOUS_ENDPOINTS" || failed=1
    fi
    # 如果原 SSH 监听未恢复，保留可能仍能使用的新入口。
    if (( failed == 0 )); then
        undo_firewall || failed=1
        if (( SELINUX_ADDED )); then
            semanage port -d -p tcp "$NEW_PORT" || failed=1
        fi
    fi
    if (( failed )); then
        warn "回滚未能完整完成。请通过控制台检查服务、监听和备份 $STAGE"
        return 1
    fi
    info "已恢复本阶段之前的配置"
}

on_exit() {
    local status=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [[ -n "$STAGE" ]]; then
        rollback || status=1
    fi
    exit "$status"
}

configure_selinux() {
    local ports mode
    command -v getenforce >/dev/null || return 0
    mode=$(getenforce) || return 1
    [[ "$mode" == Enforcing ]] || return 0
    command -v semanage >/dev/null || fail "SELinux enforcing，请先安装提供 semanage 的软件包。"
    ports=$(semanage port -l) || return 1
    if awk -v port="$NEW_PORT" '
        $1 == "ssh_port_t" && $2 == "tcp" {
            for (i=3; i<=NF; i++) {
                gsub(/,/, "", $i); split($i, range, "-")
                if (port >= range[1]+0 && port <= (range[2] == "" ? range[1]+0 : range[2]+0)) found=1
            }
        }
        END { exit !found }
    ' <<< "$ports"; then
        return 0
    fi
    semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" || return 1
    SELINUX_ADDED=1
}

ufw_allows() {
    local status="$1" port="$2" family="$3"
    awk -v port="$port" -v family="$family" '
        $1 == port && family == 4 && $2 != "(v6)" {
            if ($2 == "ALLOW" && ($3 == "Anywhere" || ($3 == "IN" && $4 == "Anywhere"))) found=1
            else if ($2 == "DENY" || $2 == "REJECT") exit
        }
        $1 == port && family == 6 && $2 == "(v6)" {
            if ($3 == "ALLOW" && ($4 == "Anywhere" || ($4 == "IN" && $5 == "Anywhere"))) found=1
            else if ($3 == "DENY" || $3 == "REJECT") exit
        }
        END { exit !found }
    ' <<< "$status"
}

ufw_uses_stock_ssh_profile() {
    ufw app info OpenSSH | awk '
        /^Ports?:/ { ports=1; next }
        ports && NF { count++; if (NF != 1 || $1 != "22/tcp") invalid=1 }
        END { exit count != 1 || invalid }
    '
}

ufw_existing_ssh_access() {
    local status="$1" family="$2" endpoint port
    while IFS= read -r endpoint; do
        port="${endpoint##*:}"
        if [[ "$family" == 4 && "$endpoint" == '['* && "$endpoint" != '[::]:'* ]] ||
           [[ "$family" == 6 && "$endpoint" != '['* ]]; then
            continue
        fi
        if ufw_allows "$status" "$port/tcp" "$family" ||
            { [[ "$port" == 22 ]] && ufw_allows "$status" OpenSSH "$family" && ufw_uses_stock_ssh_profile; }; then
            return 0
        fi
    done <<< "$PREVIOUS_ENDPOINTS"
    return 1
}

choose_firewalld_zone() {
    local output answer zone
    local -a zones=()
    output=$(firewall-cmd --get-active-zones) || return 1
    while IFS= read -r zone; do
        zones+=("$zone")
    done < <(awk 'NF && !/^[[:space:]]/ {print $1}' <<< "$output")
    if (( ${#zones[@]} == 0 )); then
        FIREWALL_ZONE=$(firewall-cmd --get-default-zone) || return 1
        [[ -n "$FIREWALL_ZONE" ]]
        return
    fi
    if (( ${#zones[@]} == 1 )); then
        FIREWALL_ZONE="${zones[0]}"
        return 0
    fi
    info "firewalld 活动区域为 ${zones[*]}"
    read -r -p '请输入实际接收 SSH 流量的 zone，留空退出 ' answer || return 1
    for zone in "${zones[@]}"; do
        if [[ "$answer" == "$zone" ]]; then
            FIREWALL_ZONE="$zone"
            return 0
        fi
    done
    return 1
}

# Check both scopes before changing either one. A rich rule can restrict
# traffic even when the zone also contains an ordinary port declaration.
firewalld_generic_access() {
    local rich ports services ssh_ports endpoint port
    rich=$(firewall-cmd "$@" --zone="$FIREWALL_ZONE" --list-rich-rules) &&
        ports=$(firewall-cmd "$@" --zone="$FIREWALL_ZONE" --list-ports) || return 2
    [[ " $ports " != *" $NEW_PORT/tcp "* ]] || return 0
    [[ -z "$rich" ]] || return 1
    services=$(firewall-cmd "$@" --zone="$FIREWALL_ZONE" --list-services) || return 2
    ssh_ports=
    if [[ " $services " == *' ssh '* ]]; then
        ssh_ports=$(firewall-cmd "$@" --info-service=ssh | awk '
            $1 == "ports:" { $1=""; ports=$0 }
            $1 == "destination:" && NF > 1 { restricted=1 }
            END { if (!restricted) print ports }
        ') || return 2
    fi
    while IFS= read -r endpoint; do
        port="${endpoint##*:}"
        [[ " $ports $ssh_ports " == *" $port/tcp "* ]] || return 1
    done <<< "$PREVIOUS_ENDPOINTS"
}

firewalld_allow() {
    local status scope="$1"
    shift
    if firewall-cmd "$@" --zone="$FIREWALL_ZONE" --query-port="$NEW_PORT/tcp" >/dev/null; then
        return 0
    else
        status=$?
    fi
    (( status == 1 )) || return 1
    firewall-cmd "$@" --zone="$FIREWALL_ZONE" --add-port="$NEW_PORT/tcp" || return 1
    FIREWALL_ADDED+=("$scope")
    firewall-cmd "$@" --zone="$FIREWALL_ZONE" --query-port="$NEW_PORT/tcp" >/dev/null
}

save_iptables() {
    if command -v netfilter-persistent >/dev/null; then
        IPTABLES_SAVED=1
        netfilter-persistent save
        return
    fi
    if [[ -x /etc/init.d/iptables ]] && command -v service >/dev/null &&
        [[ " ${FIREWALL_ADDED[*]} " != *' ip6tables '* || -x /etc/init.d/ip6tables ]]; then
        IPTABLES_SAVED=1
        local backend failed=0
        for backend in ${FIREWALL_ADDED[@]+"${FIREWALL_ADDED[@]}"}; do
            service "$backend" save || failed=1
        done
        return "$failed"
    fi
    return 1
}

prepare_iptables() {
    local family backend rules old_ports position config i
    local -a backends=() positions=()
    for family in 4 6; do
        if [[ "$family" == 4 ]]; then
            backend=iptables
            config=$(awk '!/^\[/' <<< "$CANDIDATE_ENDPOINTS")
            # A dual-stack IPv6 wildcard can also accept IPv4 connections.
            if grep -q '^\[::\]:' <<< "$CANDIDATE_ENDPOINTS"; then
                config="$CANDIDATE_ENDPOINTS"
            fi
        else
            backend=ip6tables
            config=$(awk '/^\[/' <<< "$CANDIDATE_ENDPOINTS")
        fi
        [[ -n "$config" ]] && command -v "$backend" >/dev/null || continue
        rules=$("$backend" -w -S INPUT) || return 1
        [[ "$rules" != '-P INPUT ACCEPT' ]] || continue
        FIREWALL_KIND=iptables
        old_ports=$(awk -F: -v port="$NEW_PORT" '$NF != port { printf "%s ", $NF }' <<< "$config")
        position=$(awk -v new="$NEW_PORT" -v previous="$old_ports" '
            BEGIN { n=split(previous, ports); for (i=1; i<=n; i++) old[ports[i]]=1 }
            /^-A INPUT / { index_in_chain++ }
            /^-A INPUT -p tcp (-m tcp )?--dport [0-9]+ (-m comment --comment "?ssh-port\.sh"? )?-j ACCEPT$/ {
                for (field=1; field<NF; field++) if ($field == "--dport") port=$(field+1)
                if (port == new) already=1
                if (port in old && !position) position=index_in_chain+1
            }
            END { if (already) print "existing"; else if (position) print position }
        ' <<< "$rules") || return 1
        [[ "$position" != existing ]] || continue
        if [[ -z "$position" ]]; then
            ask_yes "检测到自定义 $backend 入站规则。是否已按现有策略手动持久放行 $NEW_PORT/tcp？" || return 1
            continue
        fi
        backends+=("$backend")
        positions+=("$position")
    done
    if (( ${#backends[@]} == 0 )); then
        return 0
    fi
    if ! command -v netfilter-persistent >/dev/null &&
        { [[ ! -x /etc/init.d/iptables ]] || ! command -v service >/dev/null ||
          [[ " ${backends[*]} " == *' ip6tables '* && ! -x /etc/init.d/ip6tables ]]; }; then
        ask_yes "未找到 iptables 规则持久化工具。是否已手动持久放行 $NEW_PORT/tcp？"
        return
    fi
    for ((i = 0; i < ${#backends[@]}; i++)); do
        backend="${backends[i]}"
        "$backend" -w -I INPUT "${positions[i]}" -p tcp --dport "$NEW_PORT" -m comment --comment ssh-port.sh -j ACCEPT || return 1
        FIREWALL_ADDED+=("$backend")
    done
    save_iptables
}

prepare_firewall() {
    local status rules
    local ufw_active=0 firewalld_active=0
    if command -v ufw >/dev/null; then
        status=$(ufw status) || return 1
        case "${status%%$'\n'*}" in
            'Status: active') ufw_active=1 ;;
            'Status: inactive') ;;
            *) return 1 ;;
        esac
    fi
    if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        firewalld_active=1
    fi
    if (( ufw_active + firewalld_active > 1 )); then
        fail "UFW 和 firewalld 均处于活动状态，请先确认实际防火墙并手动放行。"
    fi
    if (( ufw_active )); then
        FIREWALL_KIND=ufw
        local have_ipv4=0 have_ipv6=0
        if grep -Eq '^[0-9]|^\[::\]:' <<< "$CANDIDATE_ENDPOINTS"; then
            have_ipv4=1
        fi
        if [[ "$CANDIDATE_ENDPOINTS" == *'['* ]] && grep -qiE '^[[:space:]]*IPV6=yes([[:space:]]|$)' /etc/default/ufw; then
            have_ipv6=1
        fi
        if { (( ! have_ipv4 )) || ufw_allows "$status" "$NEW_PORT/tcp" 4; } &&
            { (( ! have_ipv6 )) || ufw_allows "$status" "$NEW_PORT/tcp" 6; }; then
            return 0
        fi
        if awk -v port="$NEW_PORT" '$1 == port || $1 == port "/tcp" {found=1} END {exit !found}' <<< "$status"; then
            ask_yes "UFW 已有此端口的规则，请保留其访问范围。是否已手动确认 $NEW_PORT/tcp 放行？"
            return
        fi
        if { (( have_ipv4 )) && ! ufw_existing_ssh_access "$status" 4; } ||
           { (( have_ipv6 )) && ! ufw_existing_ssh_access "$status" 6; }; then
            ask_yes "当前 UFW 规则对旧 SSH 端口没有通用放行。是否已按现有访问范围手动放行 $NEW_PORT/tcp？"
            return
        fi
        ufw allow "$NEW_PORT/tcp" comment "ssh-port.sh" || return 1
        FIREWALL_ADDED+=(ufw)
        status=$(ufw status) && { (( ! have_ipv4 )) || ufw_allows "$status" "$NEW_PORT/tcp" 4; } &&
            { (( ! have_ipv6 )) || ufw_allows "$status" "$NEW_PORT/tcp" 6; }
        return
    fi
    if (( firewalld_active )); then
        FIREWALL_KIND=firewalld
        choose_firewalld_zone || return 1
        info "firewalld 使用 $FIREWALL_ZONE 区域"
        local scope rc
        for scope in runtime permanent; do
            local -a options=()
            [[ "$scope" == runtime ]] || options+=(--permanent)
            if firewalld_generic_access ${options[@]+"${options[@]}"}; then
                continue
            else
                rc=$?
            fi
            (( rc == 1 )) || return 1
            ask_yes "请按现有来源限制在 $FIREWALL_ZONE 的运行时和永久配置中放行 $NEW_PORT/tcp。是否已完成？"
            return
        done
        firewalld_allow permanent --permanent && firewalld_allow runtime
        return
    fi
    # 自定义 nftables 策略可能有多个 hook/链，以及源地址限制。
    # 自动插入通用规则无法验证这些策略，保留由管理员管理的规则。
    if command -v nft >/dev/null; then
        rules=$(nft list ruleset) || return 1
        if grep -Eq 'hook[[:space:]]+input([[:space:]]|;)' <<< "$rules"; then
            FIREWALL_KIND=manual
            ask_yes "检测到原生 nftables 入站链。是否已按现有策略手动持久放行 $NEW_PORT/tcp？"
            return
        fi
    fi
    prepare_iptables
}

undo_firewall() {
    local change failed=0
    for change in ${FIREWALL_ADDED[@]+"${FIREWALL_ADDED[@]}"}; do
        case "$change" in
            ufw) ufw --force delete allow "$NEW_PORT/tcp" || failed=1 ;;
            permanent) firewall-cmd --permanent --zone="$FIREWALL_ZONE" --remove-port="$NEW_PORT/tcp" || failed=1 ;;
            runtime) firewall-cmd --zone="$FIREWALL_ZONE" --remove-port="$NEW_PORT/tcp" || failed=1 ;;
            iptables|ip6tables)
                "$change" -w -D INPUT -p tcp --dport "$NEW_PORT" -m comment --comment ssh-port.sh -j ACCEPT || failed=1
                ;;
        esac
    done
    if (( IPTABLES_SAVED )); then
        save_iptables || failed=1
    fi
    (( failed == 0 ))
}

configure_socket() {
    local endpoints="$1" endpoint dir="$SYSTEMD_DIR/$SSH_SOCKET.d"
    local override="$dir/zz-ssh-port.conf" current
    if [[ ! -d "$dir" ]]; then
        mkdir -- "$dir" || return 1
        STAGE_DIR="$dir"
    fi
    {
        printf '[Socket]\nListenStream=\n'
        while IFS= read -r endpoint; do
            # Escape systemd specifier markers in IPv6 zone identifiers.
            printf 'ListenStream=%s\n' "${endpoint//%/%%}" || return 1
        done <<< "$endpoints"
    } > "$STAGE/socket.conf" || return 1
    write_file "$override" "$STAGE/socket.conf" || return 1
    UNITS_RELOADED=1
    systemctl daemon-reload || return 1
    current=$(socket_endpoints | sort -u) && [[ "$current" == "$endpoints" ]]
}

config_files() {
    {
        printf '%s\n' "$SSHD_CONFIG"
        awk '/^debug2: load_server_config: filename / {
            sub(/^debug2: load_server_config: filename /, "")
            sub(/\r$/, "")
            print
        }' "$1"
    } | sort -u
}

configure_service() {
    local endpoints="$1" config file endpoint port desired_ports candidate
    desired_ports=$(awk -F: '{print $NF}' <<< "$endpoints" | sort -nu) || return 1
    # Let sshd resolve nested Include globs and quoting. Validate the effective
    # result before reloading, even if an OpenSSH build emits different traces.
    config=$(sshd -T -ddd -f "$SSHD_CONFIG" 2>"$STAGE/config.trace") || return 1
    candidate=$(effective_endpoints <<< "$config") || return 1
    [[ "$candidate" == "$PREVIOUS_ENDPOINTS" ]] || return 1
    config_files "$STAGE/config.trace" > "$STAGE/config.files" || return 1
    while IFS= read -r file; do
        config=$(readlink -f -- "$file") && [[ -f "$config" ]] || return 1
        file="$config"
        awk '
            /^# BEGIN ssh-port\.sh$/ { managed=1; next }
            /^# END ssh-port\.sh$/ { managed=0; next }
            managed { next }
            tolower($0) ~ /^[[:space:]]*(port|listenaddress)([[:space:]=]|$)/ { print "# " $0; next }
            { print }
            END { if (managed) exit 1 }
        ' "$file" > "$STAGE/config.body" || return 1
        if [[ "$file" -ef "$SSHD_CONFIG" ]]; then
            {
                printf '# BEGIN ssh-port.sh\n'
                while IFS= read -r port; do printf 'Port %s\n' "$port" || return 1; done <<< "$desired_ports"
                while IFS= read -r endpoint; do printf 'ListenAddress %s\n' "$endpoint" || return 1; done <<< "$endpoints"
                printf '# END ssh-port.sh\n'
                cat "$STAGE/config.body"
            } > "$STAGE/config.new" || return 1
        else
            cmp -s -- "$file" "$STAGE/config.body" && continue
            cp -- "$STAGE/config.body" "$STAGE/config.new" || return 1
        fi
        write_file "$file" "$STAGE/config.new" || return 1
    done < "$STAGE/config.files"
    sshd -t -f "$SSHD_CONFIG" || return 1
    config=$(sshd -T -f "$SSHD_CONFIG") || return 1
    candidate=$(effective_endpoints <<< "$config") && [[ "$candidate" == "$endpoints" ]]
}

apply_stage() {
    local endpoints="$1"
    verify_endpoints "$PREVIOUS_ENDPOINTS" || return 1
    if [[ -n "$SSH_SOCKET" ]]; then
        configure_socket "$endpoints" || return 1
    else
        configure_service "$endpoints" || return 1
    fi
    APPLY_STARTED=1
    apply_units && verify_endpoints "$endpoints" && verify_new_ssh "$endpoints" || return 1
    STAGE=
}

close_firewall_22() {
    local listeners status scope rule rc backend service_info
    local mode="$1"
    listeners=$(tcp_listeners) || return 1
    if awk '$4 ~ /:22$/ {found=1} END {exit !found}' <<< "$listeners"; then
        [[ "$mode" != inspect ]] || return 3
        warn "仍有本地 TCP 22 监听，无法安全删除防火墙规则。"
        return 1
    fi
    case "$FIREWALL_KIND" in
        ufw)
            status=$(ufw status) || return 1
            if ufw_allows "$status" 22/tcp 4 || ufw_allows "$status" 22/tcp 6; then
                [[ "$mode" != inspect ]] || return 0
                ufw --force delete allow 22/tcp || return 1
            fi
            if { ufw_allows "$status" OpenSSH 4 || ufw_allows "$status" OpenSSH 6; } && ufw_uses_stock_ssh_profile; then
                [[ "$mode" != inspect ]] || return 0
                ufw --force delete allow OpenSSH || return 1
            fi
            ;;
        firewalld)
            local -a options scope_option
            for scope in runtime permanent; do
                scope_option=()
                [[ "$scope" == runtime ]] || scope_option+=(--permanent)
                options=(--zone="$FIREWALL_ZONE" ${scope_option[@]+"${scope_option[@]}"})
                for rule in port=22/tcp service=ssh; do
                    if [[ "$rule" == service=* ]]; then
                        # Only remove the stock service if it still contains just 22/tcp.
                        service_info=$(firewall-cmd ${scope_option[@]+"${scope_option[@]}"} --info-service=ssh) || return 1
                        awk '
                            $1 == "ports:" && NF == 2 && $2 == "22/tcp" { found=1 }
                            $1 ~ /^(protocols|source-ports|modules|helpers|includes|destination):$/ && NF > 1 { invalid=1 }
                            END { exit !found || invalid }
                        ' <<< "$service_info" || continue
                    fi
                    if firewall-cmd "${options[@]}" "--query-$rule"; then
                        [[ "$mode" != inspect ]] || return 0
                        firewall-cmd "${options[@]}" "--remove-$rule" || return 1
                    else
                        rc=$?
                        (( rc == 1 )) || return 1
                    fi
                done
            done
            ;;
        iptables)
            FIREWALL_ADDED=()
            for backend in iptables ip6tables; do
                command -v "$backend" >/dev/null || continue
                status=$("$backend" -w -S INPUT) || return 1
                if grep -Eq '^-A INPUT -p tcp (-m tcp )?--dport 22 -j ACCEPT$' <<< "$status"; then
                    [[ "$mode" != inspect ]] || return 0
                    if ! command -v netfilter-persistent >/dev/null &&
                        { [[ ! -x /etc/init.d/$backend ]] || ! command -v service >/dev/null; }; then
                        warn "无法持久化 $backend 防火墙规则。"
                        return 1
                    fi
                    while "$backend" -w -C INPUT -p tcp --dport 22 -j ACCEPT; do
                        "$backend" -w -D INPUT -p tcp --dport 22 -j ACCEPT || return 1
                    done
                    status=$("$backend" -w -S INPUT) || return 1
                    if grep -Eq '^-A INPUT -p tcp (-m tcp )?--dport 22 -j ACCEPT$' <<< "$status"; then
                        return 1
                    fi
                    FIREWALL_ADDED+=("$backend")
                fi
            done
            if (( ${#FIREWALL_ADDED[@]} > 0 )); then
                save_iptables || return 1
            fi
            ;;
        *) return 1 ;;
    esac
    [[ "$mode" != inspect ]] || return 3
    info "已处理 $FIREWALL_KIND 中的通用 22/tcp 放行规则。自定义规则和云安全组需单独检查。"
}

main() {
    local command config listeners old_endpoints endpoints endpoint port answer new_addresses actual_new
    if [[ $# != 0 ]]; then
        fail "此脚本通过终端交互使用，无需参数。"
    fi
    [[ $(id -u) == 0 ]] || fail "请使用 root 运行。"
    (( BASH_VERSINFO[0] >= 4 )) || fail "需要 Bash 4 或更新版本。"
    for command in systemctl flock ss sshd ssh-keyscan; do
        command -v "$command" >/dev/null || fail "缺少命令 $command。"
    done
    [[ -f "$SSHD_CONFIG" ]] || fail "找不到 $SSHD_CONFIG"
    exec 9>"$LOCK_FILE" || fail "无法创建锁文件。"
    flock -n 9 || fail "已有 SSH 端口迁移正在运行。"

    SSH_SOCKET=
    SSH_SERVICE=
    detect_ssh || fail "无法唯一确定正在运行的 SSH service 或 socket。"
    if [[ -n "$SSH_SOCKET" ]] && systemctl is-active --quiet "$SSH_SERVICE" && ! restart_keeps_sessions; then
        fail "当前 SSH service 的 KillMode 可能在重启时终止已有会话。"
    fi
    sshd -t -f "$SSHD_CONFIG" || fail "当前 OpenSSH 配置校验失败。"
    old_endpoints=$(ssh_endpoints | sort -u) && [[ -n "$old_endpoints" ]] ||
        fail "无法确认当前 SSH 监听，未执行迁移。"
    while IFS= read -r endpoint; do
        normalize_endpoint "$endpoint" >/dev/null || fail "无法识别监听地址 $endpoint"
    done <<< "$old_endpoints"
    if [[ -z "$SSH_SOCKET" ]]; then
        config=$(sshd -T -f "$SSHD_CONFIG") &&
            endpoints=$(effective_endpoints <<< "$config") &&
            [[ "$endpoints" == "$old_endpoints" ]] ||
            fail "运行中的 SSH 监听与配置不一致，请检查固定地址或服务启动参数。"
    fi
    info "当前 SSH 监听"
    printf '%s\n' "$old_endpoints"

    while true; do
        read -r -p '请输入新的 SSH 端口 [1024-65535] ' answer || fail "未读到新端口。"
        if ! [[ "$answer" =~ ^0*([0-9]{1,5})$ ]]; then
            warn "请输入 1024 到 65535 之间的端口。"
            continue
        fi
        port=$((10#${BASH_REMATCH[1]}))
        if (( port < 1024 || port > 65535 )); then
            warn "请输入 1024 到 65535 之间的端口。"
            continue
        fi
        NEW_PORT="$port"
        listeners=$(tcp_listeners) || fail "无法读取当前 TCP 监听。"
        if ! awk -v port="$NEW_PORT" '
            NR==FNR { old[$1]=1; next }
            $4 ~ (":" port "$") && !($4 in old) { print; conflict=1 }
            END {exit conflict}
        ' <(printf '%s\n' "$old_endpoints") <<< "$listeners"; then
            warn "端口 $NEW_PORT 已被其他监听占用。"
            continue
        fi
        break
    done
    # If the requested port is already in service, retain the exact addresses
    # it uses. Otherwise migrate to the addresses accepting the current ports.
    actual_new=$(awk -v port="$NEW_PORT" '$0 ~ (":" port "$")' <<< "$old_endpoints")
    new_addresses="$actual_new"
    if [[ -z "$actual_new" ]]; then
        new_addresses=$(awk -v port="$NEW_PORT" '
            { sub(/:[0-9]+$/, ""); addresses[$0]=1 }
            END {
                for (address in addresses) {
                    wildcard = address ~ /^\[/ ? "[::]" : "0.0.0.0"
                    if (address == wildcard || !(wildcard in addresses)) print address ":" port
                }
            }
        ' <<< "$old_endpoints" | sort -u) ||
            fail "无法生成新监听地址。"
    fi
    CANDIDATE_ENDPOINTS=$(printf '%s\n%s\n' "$old_endpoints" "$new_addresses" | sort -u) ||
        fail "无法生成过渡监听配置。"
    info "过渡阶段将保留当前入口。请先在云安全组或上游防火墙放行 $NEW_PORT/tcp。"
    ask_yes "开始迁移到端口 $NEW_PORT？" || return 0

    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    BACKUP_ROOT=$(mktemp -d "$SSHD_DIR/backup-ssh-port-$(date +%Y%m%d_%H%M%S).XXXXXX") ||
        fail "无法创建备份目录。"
    begin_stage migration "$old_endpoints" || fail "无法创建迁移备份。"
    # sshd logs Match expressions after expanding nested Includes, including
    # blocks whose user/address conditions do not match this invocation.
    sshd -T -ddd -f "$SSHD_CONFIG" > /dev/null 2>"$STAGE/policy.trace" ||
        fail "无法读取 SSH 认证策略。"
    config_files "$STAGE/policy.trace" > "$STAGE/policy.files" || fail "无法枚举 SSH 配置文件。"
    local policy_file port_match=0
    while IFS= read -r policy_file; do
        if grep -Ei '^[[:space:]]*"?match"?[[:space:]=]+[^#]*localport' "$policy_file" >/dev/null; then
            port_match=1
            break
        else
            [[ $? == 1 ]] || fail "无法读取认证配置 $policy_file"
        fi
    done < "$STAGE/policy.files"
    if (( port_match )) || grep -Ei 'checking (syntax for|match for).*localport' "$STAGE/policy.trace" >/dev/null; then
        warn "检测到 Match LocalPort。新端口可能使用不同的登录策略。"
        ask_yes "是否已核对各用户和来源在 $NEW_PORT 上的认证限制，并确认符合预期？" ||
            fail "请先调整或核实 Match LocalPort 策略。"
    fi
    configure_selinux || fail "无法为 $NEW_PORT/tcp 添加 SSH SELinux 标签，现有标签未被覆盖。"
    prepare_firewall || fail "无法确认防火墙已放行 $NEW_PORT/tcp。"
    if [[ "$CANDIDATE_ENDPOINTS" == "$old_endpoints" ]]; then
        verify_new_ssh "$old_endpoints" || fail "现有端口 $NEW_PORT 未响应 SSH 握手。"
        STAGE=
    else
        apply_stage "$CANDIDATE_ENDPOINTS" || fail "无法应用或验证过渡监听配置。"
    fi
    info "本机 SSH 监听已验证。备份目录 $BACKUP_ROOT"
    info "请在另一个终端用新连接测试 ssh -p $NEW_PORT 用户名@服务器地址"
    ask_yes "是否已通过新端口建立独立的 SSH 登录？" || return 0

    endpoints="$CANDIDATE_ENDPOINTS"
    if [[ "$endpoints" != "$new_addresses" ]] && ask_yes "仅保留端口 $NEW_PORT，移除所有其他 SSH 监听？"; then
        endpoints="$new_addresses"
    elif grep -q ':22$' <<< "$endpoints" && ask_yes "仅停止 SSH 监听 22，保留其他端口？"; then
        endpoints=$(awk '$0 !~ /:22$/' <<< "$endpoints") || fail "无法生成最终监听配置。"
    fi
    if [[ "$endpoints" != "$CANDIDATE_ENDPOINTS" ]]; then
        begin_stage cleanup "$CANDIDATE_ENDPOINTS" || fail "无法备份已验证的过渡配置。"
        apply_stage "$endpoints" || fail "无法应用或验证最终监听配置。"
        info "最终 SSH 监听已验证"
        printf '%s\n' "$endpoints"
    fi
    if ! grep -q ':22$' <<< "$endpoints" &&
        [[ "$FIREWALL_KIND" == ufw || "$FIREWALL_KIND" == firewalld || "$FIREWALL_KIND" == iptables ]]; then
        if close_firewall_22 inspect; then
            ask_yes "移除此防火墙中原有的通用 22/tcp 放行规则？" || return 0
        else
            [[ $? == 3 ]] || fail "读取防火墙 22/tcp 规则失败。"
            return 0
        fi
        verify_endpoints "$endpoints" && verify_new_ssh "$endpoints" && close_firewall_22 apply ||
            fail "未能完成防火墙 22/tcp 清理，请检查当前规则。"
    fi
}

main "$@"
