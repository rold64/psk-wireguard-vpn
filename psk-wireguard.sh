#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly WG_IF="wg0"
readonly WG_DIR="/etc/wireguard"
readonly SERVER_CONFIG="${WG_DIR}/${WG_IF}.conf"
readonly SETTINGS_FILE="${WG_DIR}/psk-wireguard.env"
readonly PEERS_DIR="${WG_DIR}/clients"
readonly SYSCTL_STATE="/var/lib/psk-wireguard/sysctl.previous"
readonly INSTALL_STATE="/var/lib/psk-wireguard/install.incomplete"
readonly FIREWALL_HELPER="/usr/local/sbin/psk-wireguard-firewall"
readonly FIREWALL_UNIT="/etc/systemd/system/psk-wireguard-firewall.service"
readonly WG_DROPIN="/etc/systemd/system/wg-quick@${WG_IF}.service.d/10-psk-wireguard.conf"
readonly PROFILE_SUBDIR="wireguard-client-profiles"
readonly VPN4_CIDR="172.22.64.0/20"
readonly SERVER4="172.22.64.1"
readonly SERVER6="fd42:42:42:42::1"
readonly CLIENT6_PREFIX="fd42:42:42:42::"
readonly MANAGED_MARKER="# Managed by psk-wireguard.sh"

VPN_PORT="51820"
VPN_FAMILIES=""
WAN_IF4=""
WAN_IF6=""
DNS4="1.1.1.1"
DNS6="2606:4700:4700::1111"
ENDPOINT=""
ENDPOINT_DISPLAY=""
PROFILE_DIR=""
PROFILE_OWNER=""
INSTALL_IN_PROGRESS=0
UI_RESET=""
UI_BOLD=""
UI_CYAN=""
UI_YELLOW=""
UI_RED=""
UI_DIM=""

if [[ -t 1 && -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    UI_RESET=$'\033[0m'
    UI_BOLD=$'\033[1m'
    UI_CYAN=$'\033[38;5;45m'
    UI_YELLOW=$'\033[38;5;220m'
    UI_RED=$'\033[38;5;203m'
    UI_DIM=$'\033[2m'
fi

die() {
    printf '%b[error]%b %s\n' "$UI_RED" "$UI_RESET" "$*" >&2
    exit 1
}

info() {
    printf '\n%b[>]%b %s\n' "$UI_CYAN" "$UI_RESET" "$*"
}

warn() {
    printf '%b[! ]%b %s\n' "$UI_YELLOW" "$UI_RESET" "$*" >&2
}

ui_header() {
    local title="$1" subtitle="${2:-}"
    printf '\n%b◆ %s%b\n' "${UI_BOLD}${UI_CYAN}" "$title" "$UI_RESET"
    [[ -z "$subtitle" ]] || printf '  %b%s%b\n' "$UI_DIM" "$subtitle" "$UI_RESET"
    printf '  %b────────────────────────────────────────────────────────%b\n' "$UI_DIM" "$UI_RESET"
}

ui_option() {
    printf '  %b[%s]%b  %s\n' "${UI_BOLD}${UI_CYAN}" "$1" "$UI_RESET" "$2"
}

confirm() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]
}

require_root() {
    if (( EUID != 0 )); then
        command -v sudo >/dev/null 2>&1 || die "Run this script as root (sudo is not installed)."
        exec sudo -E bash "$(readlink -f "${BASH_SOURCE[0]}")" "$@"
    fi
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot identify this Linux distribution."
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu) PACKAGE_FAMILY="debian" ;;
        fedora|rhel|centos|rocky|almalinux|ol) PACKAGE_FAMILY="rhel" ;;
        *)
            case " ${ID_LIKE:-} " in
                *" rhel "*|*" fedora "*) PACKAGE_FAMILY="rhel" ;;
                *) die "Unsupported distribution: ${PRETTY_NAME:-unknown}. Use Debian/Ubuntu or Fedora/RHEL-family." ;;
            esac
            ;;
    esac
    command -v systemctl >/dev/null 2>&1 || die "systemd is required."
    command -v ip >/dev/null 2>&1 || die "iproute2 is required."
    command -v python3 >/dev/null 2>&1 || die "Python 3 is required for strict address validation."
}

profile_location() {
    local entry owner_home
    PROFILE_OWNER="${SUDO_USER:-root}"
    entry="$(getent passwd "$PROFILE_OWNER")" || die "Could not resolve home for $PROFILE_OWNER."
    owner_home="$(cut -d: -f6 <<<"$entry")"
    [[ -n "$owner_home" && "$owner_home" == /* ]] || die "Invalid home directory for $PROFILE_OWNER."
    PROFILE_DIR="${owner_home}/${PROFILE_SUBDIR}"
}

profile_location_for_user() {
    local user="$1" entry owner_home
    [[ "$user" =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ ]] || die "Invalid saved profile owner."
    entry="$(getent passwd "$user")" || die "Could not resolve saved profile owner '$user'."
    owner_home="$(cut -d: -f6 <<<"$entry")"
    [[ -n "$owner_home" && "$owner_home" == /* ]] || die "Invalid home directory for $user."
    PROFILE_OWNER="$user"
    PROFILE_DIR="${owner_home}/${PROFILE_SUBDIR}"
}

load_settings() {
    local saved_profile_dir
    [[ -r "$SETTINGS_FILE" ]] || die "Managed settings are missing: $SETTINGS_FILE"
    # The file is created as root-only by this script.
    # shellcheck disable=SC1090
    source "$SETTINGS_FILE"
    [[ "${VPN_PORT:-}" =~ ^[0-9]{1,5}$ ]] && (( VPN_PORT >= 1 && VPN_PORT <= 65535 )) ||
        die "Invalid listen port in managed settings."
    [[ "${VPN_FAMILIES:-}" == "4" || "${VPN_FAMILIES:-}" == "6" || "${VPN_FAMILIES:-}" == "4 6" ]] ||
        die "Invalid address-family setting in managed settings."
    saved_profile_dir="${PROFILE_DIR:-}"
    profile_location_for_user "${PROFILE_OWNER:-}"
    [[ "$saved_profile_dir" == "$PROFILE_DIR" ]] ||
        die "The saved profile path no longer matches the home directory of $PROFILE_OWNER."
}

install_prerequisites() {
    info "Installing WireGuard and firewall prerequisites"
    if [[ "$PACKAGE_FAMILY" == "debian" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y wireguard-tools iproute2 iptables ca-certificates python3
        unset DEBIAN_FRONTEND
    else
        local package_manager
        if command -v dnf >/dev/null 2>&1; then
            package_manager="dnf"
        elif command -v yum >/dev/null 2>&1; then
            package_manager="yum"
        else
            die "Neither dnf nor yum is available."
        fi
        "$package_manager" install -y wireguard-tools iproute iptables python3
    fi

    command -v wg >/dev/null 2>&1 || die "wireguard-tools did not install the wg command."
    command -v wg-quick >/dev/null 2>&1 || die "wireguard-tools did not install wg-quick."
    command -v iptables >/dev/null 2>&1 || die "iptables is required for managed firewall rules."
    command -v ip6tables >/dev/null 2>&1 || die "ip6tables is required for managed firewall rules."
    modprobe wireguard 2>/dev/null ||
        die "WireGuard kernel support is unavailable; install/enable the kernel WireGuard module."
    if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
        iptables -t nat -S >/dev/null 2>&1 || die "IPv4 NAT support is required for full-tunnel egress."
    fi
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        ip6tables -t nat -S >/dev/null 2>&1 ||
            die "IPv6 NAT support is required for IPv6 full-tunnel egress."
    fi
}

default_interface() {
    local family="$1" result
    result="$(ip "-${family}" route show default 2>/dev/null | awk 'NR == 1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
    [[ "$result" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]] || return 1
    printf '%s\n' "$result"
}

valid_ip() {
    local family="$1" address="$2"
    python3 - "$family" "$address" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.ip_address(sys.argv[2])
    expected = 4 if sys.argv[1] == "4" else 6
    raise SystemExit(0 if address.version == expected else 1)
except ValueError:
    raise SystemExit(1)
PY
}

valid_dns_ip() {
    local family="$1" address="$2"
    python3 - "$family" "$address" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.ip_address(sys.argv[2])
    expected = 4 if sys.argv[1] == "4" else 6
    raise SystemExit(0 if address.version == expected and not (
        address.is_unspecified or address.is_loopback or address.is_link_local or
        address.is_multicast or address.is_reserved
    ) else 1)
except ValueError:
    raise SystemExit(1)
PY
}

select_dns_provider() {
    local choice
    ui_header "DNS PROVIDER" "Choose the resolver used by generated client profiles"
    ui_option 1 "Cloudflare             1.1.1.1 / 2606:4700:4700::1111"
    ui_option 2 "Google                 8.8.8.8 / 2001:4860:4860::8888"
    ui_option 3 "Quad9 Secure           9.9.9.9 / 2620:fe::fe (malware blocking)"
    ui_option 4 "AdGuard                94.140.14.14 / 2a10:50c0::ad1:ff"
    ui_option 5 "AdGuard Family         94.140.14.15 / 2a10:50c0::bad1:ff"
    ui_option 6 "CleanBrowsing Security 185.228.168.9 / 2a0d:2a00:1::2"
    ui_option 7 "CleanBrowsing Adult    185.228.168.10 / 2a0d:2a00:1::1"
    ui_option 8 "CleanBrowsing Family   185.228.168.168 / 2a0d:2a00:1::"
    ui_option 9 "OpenDNS                208.67.222.222 / 2620:119:35::35"
    ui_option 10 "OpenDNS FamilyShield  208.67.222.123 / 2620:119:35::123"
    ui_option 11 "Enter custom resolver addresses"
    read -r -p "Select DNS provider [1]: " choice
    case "${choice:-1}" in
        1) DNS4="1.1.1.1"; DNS6="2606:4700:4700::1111" ;;
        2) DNS4="8.8.8.8"; DNS6="2001:4860:4860::8888" ;;
        3) DNS4="9.9.9.9"; DNS6="2620:fe::fe" ;;
        4) DNS4="94.140.14.14"; DNS6="2a10:50c0::ad1:ff" ;;
        5) DNS4="94.140.14.15"; DNS6="2a10:50c0::bad1:ff" ;;
        6) DNS4="185.228.168.9"; DNS6="2a0d:2a00:1::2" ;;
        7) DNS4="185.228.168.10"; DNS6="2a0d:2a00:1::1" ;;
        8) DNS4="185.228.168.168"; DNS6="2a0d:2a00:1::" ;;
        9) DNS4="208.67.222.222"; DNS6="2620:119:35::35" ;;
        10) DNS4="208.67.222.123"; DNS6="2620:119:35::123" ;;
        11)
            if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
                read -r -p "Custom IPv4 DNS resolver: " DNS4
            fi
            if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
                read -r -p "Custom IPv6 DNS resolver: " DNS6
            fi
            ;;
        *) die "Select a DNS provider from 1 to 11." ;;
    esac

    if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
        valid_dns_ip 4 "$DNS4" || die "Enter a usable IPv4 DNS resolver address."
    fi
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        valid_dns_ip 6 "$DNS6" || die "Enter a usable IPv6 DNS resolver address."
    fi
}

valid_endpoint() {
    local host="$1"
    python3 - "$host" <<'PY'
import ipaddress
import re
import sys

host = sys.argv[1]
if host.startswith("[") and host.endswith("]"):
    host = host[1:-1]
try:
    ipaddress.ip_address(host)
    raise SystemExit(0)
except ValueError:
    pass
if len(host) > 253 or not host:
    raise SystemExit(1)
labels = host.rstrip(".").split(".")
if len(labels) < 2:
    raise SystemExit(1)
raise SystemExit(0 if all(
    1 <= len(label) <= 63 and
    re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?", label)
    for label in labels
) else 1)
PY
}

normalize_endpoint() {
    local host="$1"
    host="${host#[}"
    host="${host%]}"
    if valid_ip 6 "$host"; then
        ENDPOINT="[$host]"
    else
        ENDPOINT="$host"
    fi
    ENDPOINT_DISPLAY="$host"
}

prompt_server_settings() {
    local detected4="" detected6="" family_choice answer
    detected4="$(default_interface 4 || true)"
    detected6="$(default_interface 6 || true)"
    [[ -n "$detected4" ]] || warn "No IPv4 default route detected."
    [[ -n "$detected6" ]] || warn "No IPv6 default route detected."
    [[ -n "$detected4" || -n "$detected6" ]] ||
        die "A default route for at least one IP family is required for internet egress."

    ui_header "INSTALL // WIREGUARD SERVER" "${PRETTY_NAME:-Linux}  |  WireGuard + static PSKs"
    printf '  Each client receives a unique symmetric pre-shared key in addition to WireGuard keys.\n'
    printf '  Only address families with detected default routes can be selected.\n\n'
    printf '  Detected IPv4 WAN  %s\n' "${detected4:-not detected}"
    printf '  Detected IPv6 WAN  %s\n\n' "${detected6:-not detected}"

    if [[ -n "$detected4" && -n "$detected6" ]]; then
        printf '  [1] IPv4 only\n  [2] IPv6 only\n  [3] IPv4 + IPv6\n'
        read -r -p "Tunnel address families [3]: " family_choice
        case "${family_choice:-3}" in
            1) VPN_FAMILIES="4"; WAN_IF4="$detected4" ;;
            2) VPN_FAMILIES="6"; WAN_IF6="$detected6" ;;
            3) VPN_FAMILIES="4 6"; WAN_IF4="$detected4"; WAN_IF6="$detected6" ;;
            *) die "Choose 1, 2, or 3." ;;
        esac
    elif [[ -n "$detected4" ]]; then
        VPN_FAMILIES="4"
        WAN_IF4="$detected4"
    else
        VPN_FAMILIES="6"
        WAN_IF6="$detected6"
    fi

    while true; do
        read -r -p "Public server DNS name or IP address: " answer
        if valid_endpoint "$answer"; then
            normalize_endpoint "$answer"
            break
        fi
        warn "Enter a DNS hostname, IPv4 address, or IPv6 address."
    done
    read -r -p "WireGuard UDP port [51820]: " answer
    VPN_PORT="${answer:-51820}"
    [[ "$VPN_PORT" =~ ^[0-9]{1,5}$ ]] && (( VPN_PORT >= 1 && VPN_PORT <= 65535 )) ||
        die "The UDP port must be between 1 and 65535."
    select_dns_provider
}

save_settings() {
    local tmpfile
    install -d -o root -g root -m 0700 "$WG_DIR"
    tmpfile="$(mktemp "${SETTINGS_FILE}.XXXXXX")"
    if ! {
        printf 'VPN_PORT=%q\n' "$VPN_PORT"
        printf 'VPN_FAMILIES=%q\n' "$VPN_FAMILIES"
        printf 'WAN_IF4=%q\n' "$WAN_IF4"
        printf 'WAN_IF6=%q\n' "$WAN_IF6"
        printf 'DNS4=%q\n' "$DNS4"
        printf 'DNS6=%q\n' "$DNS6"
        printf 'ENDPOINT=%q\n' "$ENDPOINT"
        printf 'PROFILE_OWNER=%q\n' "$PROFILE_OWNER"
        printf 'PROFILE_DIR=%q\n' "$PROFILE_DIR"
    } >"$tmpfile"; then
        rm -f -- "$tmpfile"
        return 1
    fi
    chmod 0600 "$tmpfile" || { rm -f -- "$tmpfile"; return 1; }
    mv -f -- "$tmpfile" "$SETTINGS_FILE"
}

valid_client_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]]
}

client_names() {
    local path name
    for path in "$PEERS_DIR"/*; do
        [[ -d "$path" ]] || continue
        name="${path##*/}"
        valid_client_name "$name" && printf '%s\n' "$name"
    done | sort
}

client_exists() {
    valid_client_name "$1" && [[ -d "${PEERS_DIR}/$1" ]]
}

next_address4() {
    local host third last name address
    local -A used=()
    while IFS= read -r name; do
        [[ -r "${PEERS_DIR}/${name}/address4" ]] || continue
        address="$(cat "${PEERS_DIR}/${name}/address4")"
        used["$address"]=1
    done < <(client_names)
    for ((host = 2; host <= 4094; host++)); do
        third=$((64 + host / 256))
        last=$((host % 256))
        address="172.22.${third}.${last}"
        if [[ -z "${used[$address]:-}" ]]; then
            printf '%s\n' "$address"
            return 0
        fi
    done
    return 1
}

next_address6() {
    local candidate name address
    local -A used=()
    while IFS= read -r name; do
        [[ -r "${PEERS_DIR}/${name}/address6" ]] || continue
        address="$(cat "${PEERS_DIR}/${name}/address6")"
        used["$address"]=1
    done < <(client_names)
    for ((candidate = 2; candidate <= 65535; candidate++)); do
        address="${CLIENT6_PREFIX}${candidate}"
        if [[ -z "${used[$address]:-}" ]]; then
            printf '%s\n' "$address"
            return 0
        fi
    done
    return 1
}

write_server_config() {
    local name tmpfile address4 address6 public_key psk
    local -a server_addresses=()
    tmpfile="$(mktemp "${SERVER_CONFIG}.XXXXXX")"
    [[ " $VPN_FAMILIES " == *" 4 "* ]] && server_addresses+=("${SERVER4}/${VPN4_CIDR##*/}")
    [[ " $VPN_FAMILIES " == *" 6 "* ]] && server_addresses+=("${SERVER6}/64")
    if ! {
        printf '%s\n' "$MANAGED_MARKER"
        printf '[Interface]\n'
        printf 'Address = %s\n' "$(IFS=,; printf '%s' "${server_addresses[*]}")"
        printf 'ListenPort = %s\n' "$VPN_PORT"
        printf 'PrivateKey = %s\n' "$(cat "${WG_DIR}/server.key")"
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            public_key="$(cat "${PEERS_DIR}/${name}/publickey")"
            psk="$(cat "${PEERS_DIR}/${name}/presharedkey")"
            address4=""
            address6=""
            [[ -r "${PEERS_DIR}/${name}/address4" ]] && address4="$(cat "${PEERS_DIR}/${name}/address4")"
            [[ -r "${PEERS_DIR}/${name}/address6" ]] && address6="$(cat "${PEERS_DIR}/${name}/address6")"
            printf '\n# Client: %s\n[Peer]\n' "$name"
            printf 'PublicKey = %s\nPresharedKey = %s\n' "$public_key" "$psk"
            if [[ -n "$address4" && -n "$address6" ]]; then
                printf 'AllowedIPs = %s/32, %s/128\n' "$address4" "$address6"
            elif [[ -n "$address4" ]]; then
                printf 'AllowedIPs = %s/32\n' "$address4"
            else
                printf 'AllowedIPs = %s/128\n' "$address6"
            fi
        done < <(client_names)
    } >"$tmpfile"; then
        rm -f -- "$tmpfile"
        return 1
    fi
    chmod 0600 "$tmpfile" || { rm -f -- "$tmpfile"; return 1; }
    mv -f -- "$tmpfile" "$SERVER_CONFIG"
}

write_client_profile() {
    local name="$1" private_key psk address4="" address6="" dns_list="" allowed_ips
    client_exists "$name" || die "No client named '$name'."
    private_key="$(cat "${PEERS_DIR}/${name}/privatekey")"
    psk="$(cat "${PEERS_DIR}/${name}/presharedkey")"
    [[ -r "${PEERS_DIR}/${name}/address4" ]] && address4="$(cat "${PEERS_DIR}/${name}/address4")"
    [[ -r "${PEERS_DIR}/${name}/address6" ]] && address6="$(cat "${PEERS_DIR}/${name}/address6")"
    [[ -n "$address4" ]] && dns_list="$DNS4"
    if [[ -n "$address6" ]]; then
        [[ -n "$dns_list" ]] && dns_list+=", "
        dns_list+="$DNS6"
    fi
    allowed_ips=""
    [[ " $VPN_FAMILIES " == *" 4 "* ]] && allowed_ips="0.0.0.0/0"
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        [[ -n "$allowed_ips" ]] && allowed_ips+=", "
        allowed_ips+="::/0"
    fi
    install -d -o "$(id -u "$PROFILE_OWNER")" -g "$(id -gn "$PROFILE_OWNER")" -m 0700 "$PROFILE_DIR"
    {
        printf '# Managed by psk-wireguard.sh; %s client profile; keep this file private.\n' "$name"
        printf '[Interface]\nPrivateKey = %s\n' "$private_key"
        [[ -n "$address4" ]] && printf 'Address = %s/32\n' "$address4"
        [[ -n "$address6" ]] && printf 'Address = %s/128\n' "$address6"
        printf 'DNS = %s\n' "$dns_list"
        printf '\n[Peer]\nPublicKey = %s\nPresharedKey = %s\n' \
            "$(cat "${WG_DIR}/server.pub")" "$psk"
        printf 'Endpoint = %s:%s\nAllowedIPs = %s\nPersistentKeepalive = 25\n' \
            "$ENDPOINT" "$VPN_PORT" "$allowed_ips"
    } >"${PROFILE_DIR}/${name}.conf"
    chown "$(id -u "$PROFILE_OWNER"):$(id -g "$PROFILE_OWNER")" "${PROFILE_DIR}/${name}.conf"
    chmod 0600 "${PROFILE_DIR}/${name}.conf"
    info "Client profile exported to ${PROFILE_DIR}/${name}.conf"
    warn "This profile contains the client's private key and PSK; share it only through a trusted channel."
}

create_client() {
    local name address4="" address6=""
    read -r -p "Client name (letters, digits, dot, underscore, hyphen): " name
    valid_client_name "$name" || { warn "Invalid client name."; return; }
    if client_exists "$name"; then
        warn "A client named '$name' already exists."
        return
    fi
    if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
        address4="$(next_address4)" || die "IPv4 client address pool is exhausted."
    fi
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        address6="$(next_address6)" || die "IPv6 client address pool is exhausted."
    fi
    install -d -o root -g root -m 0700 "$PEERS_DIR/$name"
    wg genkey >"${PEERS_DIR}/${name}/privatekey"
    wg pubkey <"${PEERS_DIR}/${name}/privatekey" >"${PEERS_DIR}/${name}/publickey"
    wg genpsk >"${PEERS_DIR}/${name}/presharedkey"
    if [[ -n "$address4" ]]; then
        printf '%s\n' "$address4" >"${PEERS_DIR}/${name}/address4"
    fi
    if [[ -n "$address6" ]]; then
        printf '%s\n' "$address6" >"${PEERS_DIR}/${name}/address6"
    fi
    chmod 0600 "${PEERS_DIR}/${name}"/*
    write_server_config
    write_client_profile "$name"
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service"; then
        systemctl restart "wg-quick@${WG_IF}.service"
    fi
}

remove_client() {
    local name
    read -r -p "Client name to revoke and remove: " name
    client_exists "$name" || { warn "No client named '$name'."; return; }
    confirm "Revoke '$name' and delete its server-side keys and profile?" || return
    rm -rf -- "${PEERS_DIR:?}/${name}"
    rm -f -- "${PROFILE_DIR:?}/${name}.conf"
    write_server_config
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service"; then
        systemctl restart "wg-quick@${WG_IF}.service"
    fi
    info "Client '$name' revoked."
}

clients_menu() {
    local choice name
    while true; do
        ui_header "CLIENT MANAGEMENT" "Peer identities, PSKs and profile exports"
        ui_option 1 "Create a client"
        ui_option 2 "Revoke and remove a client"
        ui_option 3 "List clients"
        ui_option 4 "Re-export a client profile"
        ui_option 0 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) create_client ;;
            2) remove_client ;;
            3)
                local names
                names="$(client_names)"
                if [[ -n "$names" ]]; then printf '%s\n' "$names"; else printf 'No clients.\n'; fi
                ;;
            4)
                read -r -p "Client name: " name
                client_exists "$name" && write_client_profile "$name" || warn "No client named '$name'."
                ;;
            0) return ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

write_firewall_helper() {
    cat >"$FIREWALL_HELPER" <<'FIREWALL'
#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
source /etc/wireguard/psk-wireguard.env
readonly WG_IF="wg0"
readonly CHAIN_IN="PSKWG_INPUT"
readonly CHAIN_FWD="PSKWG_FORWARD"
readonly CHAIN_OUT="PSKWG_OUTPUT"
readonly VPN4="172.22.64.0/20"
readonly VPN6="fd42:42:42:42::/64"

remove_jump() {
    local tool="$1" chain="$2" target="$3"
    shift 3
    while "$tool" -w -C "$chain" "$@" -m comment --comment psk-wireguard.sh -j "$target" 2>/dev/null; do
        "$tool" -w -D "$chain" "$@" -m comment --comment psk-wireguard.sh -j "$target"
    done
}

setup_family() {
    local tool="$1" family="$2" wan="$3" pool="$4" dns
    "$tool" -w -N "$CHAIN_IN" 2>/dev/null || true
    "$tool" -w -N "$CHAIN_FWD" 2>/dev/null || true
    "$tool" -w -N "$CHAIN_OUT" 2>/dev/null || true
    "$tool" -w -F "$CHAIN_IN"
    "$tool" -w -F "$CHAIN_FWD"
    "$tool" -w -F "$CHAIN_OUT"

    "$tool" -w -A "$CHAIN_IN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$tool" -w -A "$CHAIN_IN" -j DROP
    remove_jump "$tool" INPUT "$CHAIN_IN" -i "$WG_IF"
    "$tool" -w -I INPUT 1 -i "$WG_IF" -m comment --comment psk-wireguard.sh -j "$CHAIN_IN"

    "$tool" -w -A "$CHAIN_FWD" -m conntrack --ctstate INVALID -j DROP
    "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" ! -s "$pool" -j DROP
    if [[ "$family" == "4" ]]; then dns="$DNS4"; else dns="$DNS6"; fi
    "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" -o "$wan" -s "$pool" -d "$dns" \
        -p udp --dport 53 -j ACCEPT
    "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" -o "$wan" -s "$pool" -d "$dns" \
        -p tcp --dport 53 -j ACCEPT
    if [[ "$family" == "4" ]]; then
        for network in \
            0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 \
            172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 \
            198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 \
            240.0.0.0/4 255.255.255.255/32; do
            "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" -o "$wan" -d "$network" -j DROP
        done
    else
        for network in \
            ::/128 ::1/128 ::ffff:0:0/96 64:ff9b:1::/48 100::/64 \
            2001:db8::/32 2001:10::/28 2002::/16 fc00::/7 fe80::/10 ff00::/8; do
            "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" -o "$wan" -d "$network" -j DROP
        done
    fi
    "$tool" -w -A "$CHAIN_FWD" -i "$WG_IF" -o "$wan" -s "$pool" -j ACCEPT
    "$tool" -w -A "$CHAIN_FWD" -i "$wan" -o "$WG_IF" -d "$pool" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$tool" -w -A "$CHAIN_FWD" -j DROP
    remove_jump "$tool" FORWARD "$CHAIN_FWD" -i "$WG_IF"
    remove_jump "$tool" FORWARD "$CHAIN_FWD" -o "$WG_IF"
    "$tool" -w -I FORWARD 1 -o "$WG_IF" -m comment --comment psk-wireguard.sh -j "$CHAIN_FWD"
    "$tool" -w -I FORWARD 1 -i "$WG_IF" -m comment --comment psk-wireguard.sh -j "$CHAIN_FWD"

    "$tool" -w -A "$CHAIN_OUT" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    "$tool" -w -A "$CHAIN_OUT" -j DROP
    remove_jump "$tool" OUTPUT "$CHAIN_OUT" -o "$WG_IF"
    "$tool" -w -I OUTPUT 1 -o "$WG_IF" -m comment --comment psk-wireguard.sh -j "$CHAIN_OUT"

    "$tool" -w -C INPUT -i "$wan" -p udp --dport "$VPN_PORT" \
        -m comment --comment psk-wireguard.sh -j ACCEPT 2>/dev/null ||
        "$tool" -w -I INPUT 1 -i "$wan" -p udp --dport "$VPN_PORT" \
            -m comment --comment psk-wireguard.sh -j ACCEPT
    "$tool" -w -t nat -C POSTROUTING -s "$pool" -o "$wan" \
        -m comment --comment psk-wireguard.sh -j MASQUERADE 2>/dev/null ||
        "$tool" -w -t nat -A POSTROUTING -s "$pool" -o "$wan" \
            -m comment --comment psk-wireguard.sh -j MASQUERADE
}

remove_family() {
    local tool="$1" wan="$2" pool="$3"
    remove_jump "$tool" INPUT "$CHAIN_IN" -i "$WG_IF"
    remove_jump "$tool" FORWARD "$CHAIN_FWD" -i "$WG_IF"
    remove_jump "$tool" FORWARD "$CHAIN_FWD" -o "$WG_IF"
    remove_jump "$tool" OUTPUT "$CHAIN_OUT" -o "$WG_IF"
    if [[ -n "$wan" ]]; then
        while "$tool" -w -C INPUT -i "$wan" -p udp --dport "$VPN_PORT" \
            -m comment --comment psk-wireguard.sh -j ACCEPT 2>/dev/null; do
            "$tool" -w -D INPUT -i "$wan" -p udp --dport "$VPN_PORT" \
                -m comment --comment psk-wireguard.sh -j ACCEPT
        done
        while "$tool" -w -t nat -C POSTROUTING -s "$pool" -o "$wan" \
            -m comment --comment psk-wireguard.sh -j MASQUERADE 2>/dev/null; do
            "$tool" -w -t nat -D POSTROUTING -s "$pool" -o "$wan" \
                -m comment --comment psk-wireguard.sh -j MASQUERADE
        done
    fi
    for chain in "$CHAIN_IN" "$CHAIN_FWD" "$CHAIN_OUT"; do
        "$tool" -w -F "$chain" 2>/dev/null || true
        "$tool" -w -X "$chain" 2>/dev/null || true
    done
    local filter_rules nat_rules
    filter_rules="$("$tool" -w -S)"
    nat_rules="$("$tool" -w -t nat -S)"
    if grep -Eq "(^-N (${CHAIN_IN}|${CHAIN_FWD}|${CHAIN_OUT})$|-j (${CHAIN_IN}|${CHAIN_FWD}|${CHAIN_OUT})( |$)|--comment psk-wireguard\\.sh)" \
        <<<"${filter_rules}
${nat_rules}"; then
        printf 'Managed %s firewall rules remain after cleanup.\n' "$family" >&2
        return 1
    fi
}

start() {
    if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
        setup_family iptables 4 "$WAN_IF4" "$VPN4"
    fi
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        setup_family ip6tables 6 "$WAN_IF6" "$VPN6"
    fi
}

stop() {
    remove_family iptables "$WAN_IF4" "$VPN4"
    remove_family ip6tables "$WAN_IF6" "$VPN6"
}

case "${1:-}" in
    start) start ;;
    stop) stop ;;
    *) printf 'Usage: %s {start|stop}\n' "$0" >&2; exit 2 ;;
esac
FIREWALL
    chmod 0750 "$FIREWALL_HELPER"
    chown root:root "$FIREWALL_HELPER"
}

install_firewall_service() {
    cat >"$FIREWALL_UNIT" <<EOF
[Unit]
Description=Firewall policy for the managed WireGuard server
Wants=network-online.target
After=network-online.target
Before=wg-quick@${WG_IF}.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${FIREWALL_HELPER} start
ExecStop=${FIREWALL_HELPER} stop

[Install]
WantedBy=multi-user.target
EOF
    install -d -o root -g root -m 0755 "$(dirname "$WG_DROPIN")"
    cat >"$WG_DROPIN" <<EOF
[Unit]
BindsTo=psk-wireguard-firewall.service
After=psk-wireguard-firewall.service
PartOf=psk-wireguard-firewall.service
EOF
}

install_sysctl_settings() {
    local ipv4="" ipv6="" ra=""
    install -d -o root -g root -m 0700 "$(dirname "$SYSCTL_STATE")"
    : >"$SYSCTL_STATE"
    if [[ " $VPN_FAMILIES " == *" 4 "* ]]; then
        ipv4=1
        printf 'net.ipv4.ip_forward=%s\n' "$(sysctl -n net.ipv4.ip_forward)" >>"$SYSCTL_STATE"
    fi
    if [[ " $VPN_FAMILIES " == *" 6 "* ]]; then
        ipv6=1
        printf 'net.ipv6.conf.all.forwarding=%s\n' "$(sysctl -n net.ipv6.conf.all.forwarding)" >>"$SYSCTL_STATE"
        ra="net.ipv6.conf.${WAN_IF6}.accept_ra"
        printf '%s=%s\n' "$ra" "$(sysctl -n "$ra")" >>"$SYSCTL_STATE"
    fi
    chmod 0600 "$SYSCTL_STATE"
    : >/etc/sysctl.d/90-psk-wireguard.conf
    [[ -z "$ipv4" ]] || printf 'net.ipv4.ip_forward=%s\n' "$ipv4" >>/etc/sysctl.d/90-psk-wireguard.conf
    if [[ -n "$ipv6" ]]; then
        printf 'net.ipv6.conf.all.forwarding=%s\n' "$ipv6" >>/etc/sysctl.d/90-psk-wireguard.conf
        printf 'net.ipv6.conf.%s.accept_ra=2\n' "$WAN_IF6" >>/etc/sysctl.d/90-psk-wireguard.conf
    fi
    sysctl --system >/dev/null
}

preflight_install_paths() {
    local path
    for path in \
        "$SERVER_CONFIG" "$SETTINGS_FILE" "${WG_DIR}/server.key" "${WG_DIR}/server.pub" \
        "$PEERS_DIR" "$SYSCTL_STATE" "$INSTALL_STATE" "$FIREWALL_HELPER" \
        "$FIREWALL_UNIT" "$WG_DROPIN" /etc/sysctl.d/90-psk-wireguard.conf \
        "${PROFILE_DIR}/default.conf"; do
        [[ ! -e "$path" && ! -L "$path" ]] ||
            die "Managed installation target already exists: $path. Move it aside explicitly before installing."
    done
}

restore_install_sysctls() {
    local setting value
    [[ -r "$SYSCTL_STATE" ]] || return 0
    while IFS='=' read -r setting value; do
        if [[ "$setting" =~ ^net\.(ipv4\.ip_forward|ipv6\.conf\.all\.forwarding)$ ]]; then
            [[ "$value" =~ ^[01]$ ]] || continue
        elif [[ "$setting" =~ ^net\.ipv6\.conf\.[A-Za-z0-9_.:-]{1,15}\.accept_ra$ ]]; then
            [[ "$value" =~ ^[0-2]$ ]] || continue
        else
            continue
        fi
        sysctl -w "${setting}=${value}" >/dev/null
    done <"$SYSCTL_STATE"
}

recover_install_profile_path() {
    local saved_dir
    [[ -f "$SETTINGS_FILE" && ! -L "$SETTINGS_FILE" ]] || return 0
    [[ "$(stat -c '%u:%a' "$SETTINGS_FILE")" == "0:600" ]] ||
        die "Refusing to read incomplete settings with unexpected ownership or permissions."
    # This root-owned 0600 file is written by save_settings before other install changes.
    # shellcheck disable=SC1090
    source "$SETTINGS_FILE"
    saved_dir="${PROFILE_DIR:-}"
    profile_location_for_user "${PROFILE_OWNER:-}"
    [[ "$PROFILE_DIR" == "$saved_dir" ]] ||
        die "Saved profile directory does not match the recorded owner."
}

cleanup_incomplete_install() {
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service"; then
        systemctl stop "wg-quick@${WG_IF}.service" ||
            { warn "Could not stop WireGuard; preserving incomplete installation files."; return 1; }
    fi
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service" ||
       ip link show dev "$WG_IF" >/dev/null 2>&1; then
        warn "WireGuard is still active; preserving incomplete installation files and firewall policy."
        return 1
    fi

    if systemctl is-active --quiet psk-wireguard-firewall.service; then
        systemctl stop psk-wireguard-firewall.service ||
            { warn "Could not stop the firewall service; preserving incomplete installation files."; return 1; }
    fi
    if [[ -x "$FIREWALL_HELPER" && -f "$SETTINGS_FILE" ]]; then
        "$FIREWALL_HELPER" stop ||
            { warn "Could not remove the managed firewall rules; preserving recovery files."; return 1; }
    fi
    if systemctl is-enabled --quiet "wg-quick@${WG_IF}.service"; then
        systemctl disable "wg-quick@${WG_IF}.service" ||
            { warn "Could not disable the WireGuard service; preserving recovery files."; return 1; }
    fi
    if systemctl is-enabled --quiet psk-wireguard-firewall.service; then
        systemctl disable psk-wireguard-firewall.service ||
            { warn "Could not disable the firewall service; preserving recovery files."; return 1; }
    fi

    restore_install_sysctls || {
        warn "Could not restore the previous forwarding sysctls; preserving recovery files."
        return 1
    }
    rm -f -- /etc/sysctl.d/90-psk-wireguard.conf
    if [[ -f "$SERVER_CONFIG" ]] && [[ "$(head -n 1 "$SERVER_CONFIG")" == "$MANAGED_MARKER" ]]; then
        rm -f -- "$SERVER_CONFIG"
    fi
    rm -rf -- "$PEERS_DIR"
    rm -f -- "${WG_DIR}/server.key" "${WG_DIR}/server.pub" "$SETTINGS_FILE"
    rm -f -- "$WG_DROPIN" "$FIREWALL_UNIT" "$FIREWALL_HELPER"
    if [[ -n "$PROFILE_DIR" && -f "${PROFILE_DIR}/default.conf" ]] &&
       [[ "$(head -n 1 "${PROFILE_DIR}/default.conf")" == "# Managed by psk-wireguard.sh; default client profile; keep this file private." ]]; then
        rm -f -- "${PROFILE_DIR}/default.conf"
    fi
    rm -f -- "$SYSCTL_STATE"
    systemctl daemon-reload
    rm -f -- "$INSTALL_STATE"
}

installation_exit_cleanup() {
    local status=$?
    if (( INSTALL_IN_PROGRESS )); then
        trap - EXIT
        if (( status != 0 )); then
            warn "Installation did not complete; attempting to roll back managed changes."
            cleanup_incomplete_install ||
                warn "Automatic rollback was incomplete. Re-run this script to recover; marker: $INSTALL_STATE"
        fi
    fi
    exit "$status"
}

install_new_server() {
    preflight_install_paths
    systemctl is-active --quiet "wg-quick@${WG_IF}.service" &&
        die "A WireGuard interface is already active. Stop or migrate it before installing."

    install_prerequisites
    profile_location
    install -d -o root -g root -m 0700 "$(dirname "$INSTALL_STATE")"
    printf 'installing\n' >"$INSTALL_STATE"
    chmod 0600 "$INSTALL_STATE"
    INSTALL_IN_PROGRESS=1
    trap installation_exit_cleanup EXIT
    save_settings
    install -d -o root -g root -m 0700 "$PEERS_DIR"
    wg genkey >"${WG_DIR}/server.key"
    wg pubkey <"${WG_DIR}/server.key" >"${WG_DIR}/server.pub"
    chmod 0600 "${WG_DIR}/server.key" "${WG_DIR}/server.pub"

    write_firewall_helper
    install_firewall_service
    install_sysctl_settings
    create_client default
    write_server_config
    systemctl daemon-reload
    systemctl enable --now psk-wireguard-firewall.service
    systemctl enable --now "wg-quick@${WG_IF}.service"
    rm -f -- "$INSTALL_STATE"
    INSTALL_IN_PROGRESS=0
    trap - EXIT

    info "WireGuard server installed."
    printf '  Client profile: %s/default.conf\n' "$PROFILE_DIR"
    printf '  Endpoint:       %s:%s/UDP\n' "$ENDPOINT_DISPLAY" "$VPN_PORT"
    printf '  VPN families:   IPv%s\n' "${VPN_FAMILIES// / + IPv}"
    printf '  Firewall:       client-to-client and unsolicited server-to-client traffic blocked\n'
    printf '  Ensure UDP/%s is permitted in any upstream/cloud firewall for the selected WAN interface(s).\n' "$VPN_PORT"
    printf '  Standard WireGuard clients are supported; device/firmware support may vary, especially on UniFi OS.\n'
    printf '  Client profiles contain unique WireGuard keys and pre-shared keys.\n'
    systemctl --no-pager --full status "wg-quick@${WG_IF}.service" || true
}

show_status() {
    systemctl --no-pager --full status "wg-quick@${WG_IF}.service" || true
    printf '\nWireGuard peers:\n'
    wg show "$WG_IF" 2>/dev/null || printf 'Interface is not running.\n'
}

restart_server() {
    systemctl stop "wg-quick@${WG_IF}.service"
    systemctl enable psk-wireguard-firewall.service
    systemctl restart psk-wireguard-firewall.service
    systemctl enable "wg-quick@${WG_IF}.service"
    systemctl start "wg-quick@${WG_IF}.service"
    info "WireGuard interface restarted."
}

update_system() {
    confirm "Update OS packages? This may restart services; review your maintenance window." || return
    if [[ "$PACKAGE_FAMILY" == "debian" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get upgrade -y
        unset DEBIAN_FRONTEND
    elif command -v dnf >/dev/null 2>&1; then
        dnf upgrade -y
    else
        yum update -y
    fi
    info "System package update completed. A kernel update may require a reboot."
}

uninstall_server() {
    local answer
    printf '\nThis stops and disables the managed server. Profiles are retained.\n'
    confirm "Continue?" || return
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service"; then
        systemctl stop "wg-quick@${WG_IF}.service" ||
            { warn "WireGuard did not stop; firewall integration and files were left untouched."; return 1; }
    fi
    if systemctl is-active --quiet "wg-quick@${WG_IF}.service" ||
       ip link show dev "$WG_IF" >/dev/null 2>&1; then
        warn "WireGuard still appears active; refusing to stop or remove its firewall rules."
        return 1
    fi
    if systemctl is-active --quiet psk-wireguard-firewall.service; then
        systemctl stop psk-wireguard-firewall.service ||
            { warn "Firewall service did not stop cleanly; its files were retained for recovery."; return 1; }
    fi
    "$FIREWALL_HELPER" stop ||
        { warn "Firewall rules could not be removed cleanly; its files were retained for recovery."; return 1; }
    systemctl disable "wg-quick@${WG_IF}.service" ||
        { warn "Could not disable WireGuard; managed files were retained."; return 1; }
    systemctl disable psk-wireguard-firewall.service ||
        { warn "Could not disable the firewall service; managed files were retained."; return 1; }
    read -r -p "Also remove the managed server configuration, keys, services and firewall integration? Type REMOVE to confirm: " answer
    if [[ "$answer" == "REMOVE" ]]; then
        rm -f -- "$WG_DROPIN" "$FIREWALL_UNIT" "$FIREWALL_HELPER" /etc/sysctl.d/90-psk-wireguard.conf
        systemctl daemon-reload
        systemctl reset-failed "wg-quick@${WG_IF}.service" psk-wireguard-firewall.service 2>/dev/null || true
        if [[ -r "$SYSCTL_STATE" ]]; then
            local setting value
            while IFS='=' read -r setting value; do
                if [[ "$setting" =~ ^net\.(ipv4\.ip_forward|ipv6\.conf\.all\.forwarding)$ ]]; then
                    [[ "$value" =~ ^[01]$ ]] || continue
                elif [[ "$setting" =~ ^net\.ipv6\.conf\.[A-Za-z0-9_.:-]{1,15}\.accept_ra$ ]]; then
                    [[ "$value" =~ ^[0-2]$ ]] || continue
                else
                    continue
                fi
                sysctl -w "${setting}=${value}" >/dev/null
            done <"$SYSCTL_STATE"
            rm -f -- "$SYSCTL_STATE"
        fi
        rm -rf -- "$PEERS_DIR"
        rm -f -- "$SERVER_CONFIG" "${WG_DIR}/server.key" "${WG_DIR}/server.pub" "$SETTINGS_FILE"
        info "Managed server files and service integration removed. Exported profiles remain at $PROFILE_DIR."
    else
        info "Server files retained. Run the manager and choose 'Restart WireGuard service' to reactivate it."
    fi
}

server_menu() {
    local choice
    while true; do
        ui_header "SERVER CONTROL" "Service, updates, health and diagnostics"
        ui_option 1 "Update OS packages"
        ui_option 2 "Restart WireGuard service"
        ui_option 3 "View service status and peers"
        ui_option 4 "Follow live service logs"
        ui_option 5 "Uninstall the managed server"
        ui_option 0 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) update_system ;;
            2) restart_server ;;
            3) show_status ;;
            4) journalctl -fu "wg-quick@${WG_IF}.service" ;;
            5) uninstall_server; return ;;
            0) return ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

main_menu() {
    local choice
    while true; do
        ui_header "PSK WIREGUARD // CONTROL PANEL" "WireGuard  |  Static PSKs  |  Full-tunnel VPN"
        ui_option 1 "Client management"
        ui_option 2 "Server control"
        ui_option 0 "Exit"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) clients_menu ;;
            2) server_menu ;;
            0) exit 0 ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

main() {
    require_root "$@"
    check_os
    command -v flock >/dev/null 2>&1 || die "util-linux (flock) is required."
    exec 9>/run/lock/psk-wireguard-manager.lock
    flock -n 9 || die "Another WireGuard manager operation is running."

    if [[ -f "$SETTINGS_FILE" && -f "$SERVER_CONFIG" && -f "$FIREWALL_HELPER" ]]; then
        load_settings
        [[ -n "${ENDPOINT:-}" ]] && ENDPOINT_DISPLAY="${ENDPOINT#[}" && ENDPOINT_DISPLAY="${ENDPOINT_DISPLAY%]}"
        main_menu
        return
    fi
    if [[ -e "$INSTALL_STATE" ]]; then
        warn "An interrupted installation was detected."
        recover_install_profile_path
        cleanup_incomplete_install ||
            die "Could not safely recover the interrupted installation. Fix the stop/cleanup error, then retry."
        info "Incomplete managed installation removed. Start the script again to install."
        exit 0
    fi
    [[ ! -e "$SERVER_CONFIG" ]] ||
        die "A WireGuard config exists but is not verified as this script's setup. No files were changed."

    profile_location
    prompt_server_settings
    ui_header "INSTALL REVIEW" "Check these settings before installation"
    printf '  Distribution       %s\n' "${PRETTY_NAME:-${ID:-Linux}}"
    printf '  VPN endpoint       %s:%s/UDP\n' "$ENDPOINT_DISPLAY" "$VPN_PORT"
    printf '  Address families   IPv%s\n' "${VPN_FAMILIES// / + IPv}"
    printf '  IPv4 WAN           %s\n' "${WAN_IF4:-not used}"
    printf '  IPv6 WAN           %s\n' "${WAN_IF6:-not used}"
    printf '  DNS resolvers      %s %s\n' "$([[ " $VPN_FAMILIES " == *" 4 "* ]] && printf '%s' "$DNS4")" "$([[ " $VPN_FAMILIES " == *" 6 "* ]] && printf '%s' "$DNS6")"
    printf '  Initial client     default\n'
    printf '  Client profile     %s/default.conf\n\n' "$PROFILE_DIR"
    if ! confirm "Proceed with package installation and server setup?"; then
        info "Installation cancelled; no packages or server configuration were changed."
        exit 0
    fi
    install_new_server
    ui_header "INSTALLATION SUCCESSFUL" "WireGuard server is ready"
    printf '  Client profiles folder: %s\n\n' "$PROFILE_DIR"
    printf 'Run this script again to open the CONTROL PANEL.\n'
}

main "$@"
