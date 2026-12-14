# PSK WireGuard VPN

A Bash manager for deploying a full-tunnel WireGuard server on Debian, Ubuntu,
Fedora, and RHEL-family Linux systems. It creates a separate static
WireGuard Pre-Shared Key (PSK) for every client, manages client profiles, and
installs a narrowly scoped host firewall policy.

## Installation

Run the script as root (or through `sudo`) in an interactive terminal:

```bash
curl -fL -o psk-wireguard.sh https://raw.githubusercontent.com/rold64/psk-wireguard-vpn/main/psk-wireguard.sh
# Alternatively, use wget:
# wget -O psk-wireguard.sh https://raw.githubusercontent.com/rold64/psk-wireguard-vpn/main/psk-wireguard.sh
chmod 700 psk-wireguard.sh
sudo ./psk-wireguard.sh
```

The installer:

1. Detects the distribution and available IPv4/IPv6 default routes.
2. Prompts for tunnel families, public endpoint, UDP port, and DNS provider (or
   custom resolver addresses).
3. Shows a review before making system changes.
4. Installs the distribution's WireGuard tools, automatically creates the
   initial `default` client and its profile, installs the firewall and systemd
   integration, and enables forwarding for the chosen families.
5. Shows an installation-success panel with the endpoint and profile path. The
   initial client profile is written to:
   `~/wireguard-client-profiles/default.conf` for the user who invoked `sudo`,
   or `/root/wireguard-client-profiles/default.conf` when run directly as root.

If installation fails after system changes start, the script attempts to roll
back its managed files, services, firewall rules, and forwarding sysctls. If
the process is interrupted before rollback can finish, the next run detects
the incomplete-install marker and retries safe cleanup; resolve any
reported service-stop or firewall error and run it again before reinstalling.

The initial profile contains a client's private key and PSK. Keep it
confidential. Import it into the target device using its WireGuard client.

For Android, the official client can import the `.conf` file. For other
platforms, use the app's import-from-file or import-from-clipboard feature.
Transfer profiles over a secure channel and remove temporary copies after
importing.

## Features

- Interactive installation flow and matching terminal menus for client and
  server management.
- IPv4-only, IPv6-only, or dual-stack tunnels, limited to address families for
  which the server has a detected default route.
- DNS hostname, IPv4, or IPv6 endpoint support in exported client profiles.
- DNS provider selection: Cloudflare, Google, Quad9 Secure, AdGuard, AdGuard
  Family, CleanBrowsing Security/Adult/Family, OpenDNS, OpenDNS FamilyShield,
  or custom resolver addresses.
- Per-client WireGuard key pair and unique 256-bit PSK.
- Client management: create, list, revoke/remove, and re-export profiles.
- Full-tunnel routes (`0.0.0.0/0`, `::/0`, or both) and configurable DNS
  resolvers for the selected families.
- Firewall rules that allow the WireGuard UDP listener and forwarded internet
  egress, allow only established return traffic back to clients, and block
  client-to-client and server-initiated client traffic.
- Client forwarding is restricted from reaching private, loopback, link-local,
  multicast, and reserved destination ranges. A specifically selected DNS
  resolver is allowed on port 53 even when it uses a private address.
- Root-only server configuration and peer keys; exported profiles have mode
  `0600`.
- Service status, restart, logs, OS package updates, and uninstall controls.

## Compatibility

The generated profiles use standard WireGuard syntax and are intended for the
official WireGuard clients on Windows, macOS, iOS, and Android. The same
profiles may be imported into UniFi OS devices that provide a WireGuard VPN
client. UniFi support depends on the specific gateway/model and installed
firmware; this script does not install or configure a UniFi gateway.

The server script supports:

- Debian and Ubuntu systems using `apt`.
- Fedora, RHEL, CentOS, Rocky Linux, AlmaLinux, and compatible RHEL-family
  distributions using `dnf` or `yum`.

The target needs systemd, a WireGuard-capable Linux kernel, `wireguard-tools`,
iptables/ip6tables NAT support for every selected family, Python 3, and a
default internet route for every selected family. The package manager must
have the required WireGuard packages in enabled repositories. The script does
not add third-party package repositories or build a custom kernel/module.

## Requirements and network preparation

1. Use a fresh or deliberately prepared Linux server. The manager refuses to
   overwrite an existing `/etc/wireguard/wg0.conf`.
2. Provide a public IPv4 and/or IPv6 route for the family you intend to use.
   The installer detects default routes and offers only available families.
   For IPv6, the server must have usable upstream IPv6 connectivity and NAT66
   support. If the WAN gets its default route from router advertisements, the
   script enables `accept_ra=2` on that WAN interface while forwarding.
3. Point a DNS name at the server if you want clients to use a hostname. The
   script accepts the hostname but does not create or update DNS records.
4. Permit inbound UDP on the chosen WireGuard port (default `51820`) in any
   cloud security group, provider firewall, or upstream router. The script
   adds a host firewall allow rule for the detected WAN interface(s).
5. Ensure outbound internet traffic is permitted. Client access to private
   networks behind the server is intentionally blocked, apart from DNS to the
   resolver address selected during installation.
6. Check that the server does not already use `172.22.64.0/20`. The WireGuard
   server address is `172.22.64.1`; client addresses are allocated from the
   remaining host addresses through `172.22.79.254`. The IPv6 tunnel subnet is
   `fd42:42:42:42::/64`, with the server at `fd42:42:42:42::1`.

The installer does not take over a general-purpose host firewall manager. It
adds and removes its own commented iptables rules and custom chains. Coordinate
with UFW, firewalld, nftables, container networking, or other firewall tooling
before deployment; reloads by another firewall manager can alter or remove
rules. Review the resulting firewall after installation.

### DNS providers

The installer offers these paired resolvers (IPv4 / IPv6):

| Provider | IPv4 | IPv6 |
| --- | --- | --- |
| Cloudflare | `1.1.1.1` | `2606:4700:4700::1111` |
| Google | `8.8.8.8` | `2001:4860:4860::8888` |
| Quad9 Secure (malware blocking) | `9.9.9.9` | `2620:fe::fe` |
| AdGuard | `94.140.14.14` | `2a10:50c0::ad1:ff` |
| AdGuard Family | `94.140.14.15` | `2a10:50c0::bad1:ff` |
| CleanBrowsing Security | `185.228.168.9` | `2a0d:2a00:1::2` |
| CleanBrowsing Adult | `185.228.168.10` | `2a0d:2a00:1::1` |
| CleanBrowsing Family | `185.228.168.168` | `2a0d:2a00:1::` |
| OpenDNS | `208.67.222.222` | `2620:119:35::35` |
| OpenDNS FamilyShield | `208.67.222.123` | `2620:119:35::123` |

You can instead enter custom resolver IP addresses for the address families
enabled on the tunnel. DNS settings are included in generated client profiles,
and the server firewall allows DNS over TCP/UDP port 53 to the selected
resolver.

## Management

Run the script again as root to open the control panel.

### Client management

- **Create:** generates fresh client keys and a PSK, assigns tunnel addresses,
  adds the peer to the server config, and exports its profile.
- **List:** shows the managed client names.
- **Re-export:** regenerates the profile with the current endpoint and DNS
  settings.
- **Revoke and remove:** deletes the peer from the server config and its
  server-side keys, then restarts WireGuard if running. Any old profile for
  that peer stops authenticating.

Use one client identity/profile per device. Do not copy one peer profile to
multiple devices: the server cannot reliably distinguish them, and connections
can interrupt one another.

### Server control

The server menu provides OS package updates, a WireGuard restart, service/peer
status, service logs, and uninstall. A kernel package update may require a
reboot.

The uninstall action stops and disables the server while retaining its config,
keys, systemd integration, and profiles. Run the manager and choose **Restart
WireGuard service** to reactivate it. Type `REMOVE` at the second prompt to
remove the managed service integration and server keys/configuration; exported
client profiles are retained in either case.

Uninstall will abort and retain the firewall integration if WireGuard cannot
be stopped or the managed firewall rules cannot be removed cleanly. Resolve
the reported service or firewall error and retry; it does not proceed to delete
those files after a failed stop.

## Firewall and traffic model

The managed firewall policy is deliberately limited to its VPN paths:

- Inbound access is opened only for the selected UDP port on each detected WAN
  interface.
- Packets arriving from the tunnel can be forwarded only to the configured WAN
  interface and only when their source is in the assigned tunnel pool.
- Client-to-client forwarding is dropped, including traffic routed back out
  `wg0`.
- Forwarded responses are accepted only when conntrack marks them
  `ESTABLISHED` or `RELATED`.
- Client traffic destined for private and special-use networks is dropped;
  configured DNS on TCP/UDP port 53 is the exception.
- New traffic from the server to a client is dropped. The output policy permits
  only established/related traffic; client-originated connections to services
  on the server are blocked as well.
- NAT masquerading provides IPv4 and IPv6 internet egress for the configured
  tunnel pools.

The script does not configure a DNS server on the VPN host. It places the
selected resolver address(es) in each profile, so DNS queries from the client
are routed through the full tunnel to those resolvers. Applications using their
own DNS-over-HTTPS or DNS-over-TLS resolver may not use the profile's resolver,
though their IP traffic still follows the tunnel while it is active.

Full-tunnel `AllowedIPs` routes are active only while the client tunnel is
connected. Enable the platform's always-on/on-demand or kill-switch option if
you need to prevent traffic from using the ordinary network when the tunnel
drops. DNS and route behavior can vary between operating systems and client
versions; verify it on each deployed device.

## Security notes

- Each client has a separate WireGuard key pair and PSK. The PSK supplements
  WireGuard's standard Curve25519-based handshake; the script does not modify
  the WireGuard protocol or replace its key exchange.
- The server stores private client keys and PSKs under `/etc/wireguard/clients`
  with root-only permissions. Client profiles necessarily contain the same
  client private key and PSK.
- The script does not transmit keys, profiles, or configuration to an external
  service.
- Profiles are full-tunnel and include DNS settings for only the selected
  address families. External DNS services can observe queries sent to them.
- No internet-facing service beyond the WireGuard UDP listener is intentionally
  opened by this script. Existing host services and firewall policy remain the
  administrator's responsibility.
- Review the firewall rules, upstream firewall, SSH access policy, system
  updates, and client profiles before exposing the host publicly.

## Troubleshooting

- **No address family offered:** the corresponding default route was not
  detected. Check `ip -4 route` / `ip -6 route`, server addressing, and
  provider routing.
- **WireGuard service fails:** inspect `systemctl status wg-quick@wg0` and
  `journalctl -u wg-quick@wg0`. Check that the kernel module and selected-family
  NAT support are available.
- **Handshake does not complete:** check the endpoint DNS record, UDP port,
  cloud/provider firewall, host rules, and the client's system clock.
- **Handshake succeeds but internet access fails:** check IP forwarding,
  default routes, NAT support, provider egress filtering, and the firewall
  manager in use. IPv6 egress additionally requires working upstream IPv6.
- **DNS fails:** verify the resolver entered at install is reachable and that
  the client app applied the profile's DNS setting. The firewall permits that
  resolver on TCP/UDP port 53.
- **UniFi import or connection fails:** confirm the exact UniFi model and
  firmware support WireGuard client profiles and full-tunnel routing.

## Files managed

| Path | Purpose |
| --- | --- |
| `/etc/wireguard/wg0.conf` | Server interface and peer configuration |
| `/etc/wireguard/clients/` | Root-only client key and address material |
| `/etc/wireguard/psk-wireguard.env` | Root-only manager settings |
| `/usr/local/sbin/psk-wireguard-firewall` | Managed firewall rule helper |
| `/etc/systemd/system/psk-wireguard-firewall.service` | Firewall service |
| `/etc/systemd/system/wg-quick@wg0.service.d/10-psk-wireguard.conf` | Firewall ordering dependency |
| `/etc/sysctl.d/90-psk-wireguard.conf` | Selected-family forwarding settings |

## License

This project is distributed under the MIT License. See [LICENSE](./LICENSE).
