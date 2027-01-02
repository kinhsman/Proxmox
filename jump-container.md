# Jump container for a site whose router is a VM

Status: design. Not built or tested yet.

## Why

The router runs on the same Proxmox server it routes for. If the router breaks, you are locked out. A small container that never depends on the router gives you a way in. There is no second "backup router".

## Picture

```
modem ──┬── router VM (WAN side) ── LAN
        └── jump container, card 1 (DHCP, nothing open)
                       card 2  169.254.100.2/30
                          │  private bridge, no physical port
               Proxmox host    169.254.100.1/30
```

## Private bridge on the host

Add to `/etc/network/interfaces`, then `ifup vmbr2` (pick a free bridge number):

```
auto vmbr2
iface vmbr2 inet static
	address 169.254.100.1/30
	bridge-ports none
	bridge-stp off
	bridge-fd 0
```

If the host already has a recovery address on the modem port, keep it. Use a different /30 here.

## The container

- Unprivileged Debian, starts at boot, has `/dev/net/tun`.
- Card 1 on the modem-side bridge, DHCP. DNS is a public server, never the router.
- Card 2 on the private bridge.
- Firewall:
  - nothing comes in on card 1
  - only traffic from Tailscale is forwarded, and only out card 1
  - nothing is forwarded to the private link
- Tailscale as exit node. Do not accept routes or DNS. Turn off key expiry for this machine.
- Web terminal (ttyd) on `127.0.0.1` only, and it asks for a login.
- cloudflared with two names:
  - terminal → `http://localhost:7681`
  - Proxmox web page → `https://169.254.100.1:8006` (no TLS verify)

## Safety rules

- Cloudflare Access (email one-time code) on both names. Make it **before** the names go live.
- No key to the host inside the container. Type the password.

## Router restart rule (on the host)

Once a minute, check the internet two ways: through the router (ping from the host) and direct (ping from the jump container, with `pct exec`).

| Through router | Direct | Action |
|---|---|---|
| works | any | nothing |
| fails 5 times in a row | works | restart the router VM, once |
| fails | fails | nothing, the provider is down |

- No second restart until the router has worked again.
- A router VM that is stopped or locked (backup, snapshot) is left alone.
- Wait 10 minutes after the host boots.

## Limits

- The container lives inside the host. A frozen host, a bad update or a power cut still locks you out. That needs a smart plug or a remote KVM.
- Exit node through this container skips the router's VPN rules and ad blocking. Use the router's own exit node first.
- The modem must hand out a second address.
