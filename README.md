# Ignore Power Button Input
   ```
   bash -c "grep -q '^HandlePowerKey=' /etc/systemd/logind.conf && sed -i 's/^HandlePowerKey=.*/HandlePowerKey=ignore/' /etc/systemd/logind.conf || echo 'HandlePowerKey=ignore' >> /etc/systemd/logind.conf; systemctl restart systemd-logind.service"
   ```
# Mount a folder in the host to the LXC container:
1. Create a mount folder inside the LXC first:
   ```
   mkdir -p /mnt/mymedia
   ```
2. Power off the LXC and add the following to the LXC config file
   ```
   echo 'lxc.mount.entry: /mnt/onedrive mnt/mymedia none bind,ro 0 0' >> /etc/pve/lxc/<CTID>.conf
   ```

# Configure SMTP notifications to be relayed to Discord
   https://github.com/kinhsman/Proxmox/blob/main/SMTP-to-Discord.md

# Mount OneDrive to Proxmox
   https://github.com/kinhsman/Proxmox/blob/main/mount-onedrive-to-proxmox.md

# Edit the login banner for Docker LXC
   ```
   chmod -x /etc/update-motd.d/*
   truncate -s 0 /etc/motd
   echo > /etc/profile.d/00_lxc-details.sh 
   nano /etc/profile.d/00_lxc-details.sh 
   ```
   ```
   echo
   echo -e "\e[1;92m         Docker Server LXC\e[0m"
   echo
   echo -e "    🖥️  \e[0m\e[33m  OS: \e[1;92m$(grep '^PRETTY_NAME=' /etc/os-release | cut -d= -f2 | tr -d '\"')\e[0m"
   echo -e "    🏠  \e[0m\e[33m Hostname: \e[1;92m$(hostname)\e[0m"
   echo -e "    💡  \e[0m\e[33m IP Address: \e[1;92m$(hostname -I | awk '{print $1}')\e[0m"
   echo -e "    🐳  \e[0m\e[33m Running Docker Containers:\e[0m"
   
   for container in $(docker ps -a --format '{{.Names}}' | sort); do
       ports=$(docker inspect --format='{{range $p, $conf := .NetworkSettings.Ports}}{{if $conf}}{{printf "%s -> %s\n" $p (index $conf 0).HostPort}}{{end}}{{end}}' "$container" | paste -sd ", " -)
       if [ -z "$ports" ]; then
           ports="No published ports"
       fi
       printf "          \e[1;92m%-20s\e[0m \e[36m%s\e[0m\n" "$container" "$ports"
   done
   
   echo
   echo
   ```

# LXC browser in a Debian LXC
A full Chromium you open from any other browser, with a web login page that asks for one token (or a login link with the token in it). Handy for testing a site from another network (for example, through a hotel or VPN exit). Closing the last tab reopens Chromium instead of leaving a black screen.

Run in the Proxmox host shell. It makes a new Debian LXC (2 cores, up to 4 GB RAM, 10 GB disk, DHCP on vmbr0), sets it up, and prints the URL, token and login link:
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh)"
   ```
   Options: `BROWSER_TOKEN=my-long-token BROWSER_DNS=10.0.0.1 BROWSER_CTID=150 BROWSER_BRIDGE=vmbr1 bash -c "$(curl -fsSL ...)"`

   An Intel or AMD graphics card is used by itself when the server has one: smoother, and far less CPU. Without one it works as before. Skip it with `BROWSER_GPU=0`. A box made earlier needs `pct set <CTID> --dev0 /dev/dri/renderD128,mode=0666 && pct reboot <CTID>` on the host, then the command run again inside it.

   Remove it: `pct stop <CTID> && pct destroy <CTID>`

   The first run downloads about 1.5 GB.

   Netflix, Disney+ and Spotify play: the script adds Widevine (the DRM piece plain Chromium lacks, Netflix error M7701-1003) from Google's Chrome package, and every re-run refreshes it. 64-bit Intel/AMD only. Skip it with `BROWSER_WIDEVINE=0`.

   It stays signed in like a regular PC: logins and tabs come back after the browser or the LXC restarts.

   Forgot the login? Open the LXC's Console in Proxmox: it logs in as root by itself and shows the URL, token and login link.

Already have a Debian LXC? Turn nesting on from the host (`pct set <CTID> --features nesting=1,keyctl=1 && pct reboot <CTID>`), then run the same command inside it as root (`apt-get install -y curl` first on a bare template). Remove it from inside with `bash -c "$(curl -fsSL ...)" -- uninstall`.

# Expand the resource tree automatically
Opens the whole Proxmox VE tree when the page loads, after you sign in and when you switch views. Groups you collapse stay collapsed. No browser extension needed. Written for Proxmox VE 9.3 (desktop page).

Run in the Proxmox host shell, then reload the Proxmox page:
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/expand-resource-tree.sh)"
   ```
   It adds a few lines to `/usr/share/pve-manager/index.html.tpl` and an apt hook that adds them again after updates. No service restart.

   Remove it:
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/expand-resource-tree.sh)" -- uninstall
   ```

# Open VM consoles in xterm.js when there is a serial port
Proxmox always opens a VM's Console tab in noVNC. This checks the VM each time: a serial port means xterm.js, none means noVNC. The top-right Console button and the tree do the same. Containers and the host shell are left alone. Written for Proxmox VE 9.3 (desktop page).

Run in the Proxmox host shell, then reload the Proxmox page. In a cluster, run it on every host whose web page you open:
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/serial-console.sh)"
   ```
   It adds a few lines to `/usr/share/pve-manager/index.html.tpl` and an apt hook that adds them again after updates. It also makes xterm.js the default console viewer (a cluster-wide setting). No service restart.

   Give a VM a serial port: `qm set <VMID> --serial0 socket`. The system inside must also use that port, or the console stays blank.

   A port added to a running VM needs a restart from Proxmox. The script finds those VMs and asks about each one: restart now, after some minutes, or skip. Run it again any time to be asked again. A timed restart is lost if the host itself reboots first.

   Remove it (this also puts the old default viewer back):
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/serial-console.sh)" -- uninstall
   ```

# Jump container for a site whose router is a VM
A small always-on container that gets you into the server when the router is broken: Tailscale exit node, a browser terminal and the Proxmox web page behind a Cloudflare email login, and a rule that restarts a stuck router. Run in the Proxmox host shell; it asks everything and shows each step:
   ```
   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/jump-container.sh)"
   ```
   Details: https://github.com/kinhsman/Proxmox/blob/main/jump-container.md
