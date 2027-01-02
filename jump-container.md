# Jump container for a site whose router is a VM

## Install

Run in the Proxmox host shell. It asks everything, shows each step, and changes nothing until you say yes to "Start?":

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/jump-container.sh)"
```

You need a domain on Cloudflare and two tokens. The script says how to get them, never saves them, and you delete them afterwards:

- Tailscale **API access token** (not an auth key), 1 day.
- Cloudflare API token: Cloudflare Tunnel, Access: Apps and Policies, Access: Organizations, Identity Providers, and Groups, and Zone DNS, all "Edit".

It makes the Cloudflare login lock before it publishes any address, and stops if the lock fails. Running it again reuses the tunnel, lock and addresses, and offers to replace the old container (found by the note the script puts on it, or a name ending in `-jump`). Log: `/var/log/jump-container-install.log`. Test: [tests/jump-container-test.sh](tests/jump-container-test.sh).

The rest of this page is how it is built.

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
- Card 1 on the modem-side bridge, DHCP. DNS comes from the modem, never the router.
- Card 2 on the private bridge.
- Firewall:
  - nothing comes in on card 1
  - only traffic from Tailscale is forwarded, and only out card 1
  - nothing is forwarded to the private link
  - use your own nftables table and never flush, or Tailscale's rules go too. `jump` is a reserved word, so don't name the table that
- Tailscale as exit node. Do not accept routes or DNS. Turn off key expiry for this machine.
- cloudflared with two names:
  - terminal → SSH `localhost:22`, with Cloudflare's browser terminal turned on
  - Proxmox web page → `https://169.254.100.1:8006` (no TLS verify)
- SSH: no root login, password only for a user you make yourself. The browser terminal wants that user name to match the start of your email (`adduser <name>`). It signs you in by itself: Cloudflare issues a short-lived SSH certificate for the email that passed the code, and the box trusts that certificate authority (`TrustedUserCAKeys`). Only the public key is on the box. So your email account alone gets a shell; root still needs the password. That user is in `sudo`, so `sudo -i` with the same password gives root in the container. Anyone who passes the email code and knows the password is root on the box. A box built before this: run `bash jump-container.sh signin` on the host. It asks for one Cloudflare token (Access: Apps and Policies, Edit) and changes nothing else.

## Web terminal = the backup

Tailscale is the normal way in. The web terminal is for when Tailscale is down, so nothing in it may depend on Tailscale.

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

- Script: [scripts/router-watchdog.sh](scripts/router-watchdog.sh), test: [tests/router-watchdog-test.sh](tests/router-watchdog-test.sh). Install on the host: `sh router-watchdog.sh install <router vmid> <container id>`.
- No second restart until the router has worked again.
- A router VM that is stopped or locked (backup, snapshot) is left alone.
- Wait 10 minutes after the host boots.

## Limits

- The container lives inside the host. A frozen host, a bad update or a power cut still locks you out. That needs a smart plug or a remote KVM.
- Exit node through this container skips the router's VPN rules and ad blocking. Use the router's own exit node first.
- The modem must hand out a second address.
