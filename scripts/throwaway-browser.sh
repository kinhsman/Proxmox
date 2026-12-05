#!/usr/bin/env bash
# Old name of lxc-browser.sh, kept so the old one-line install command still works.
exec bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh)" -- "$@"
