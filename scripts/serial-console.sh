#!/usr/bin/env bash
# Opens VM consoles in xterm.js when the VM has a serial port, and in noVNC when
# it has none. Covers the Console tab, the top-right Console button and the
# console opened from the tree. Run in the Proxmox host shell. In a cluster, run
# it on every host whose web page you open.
# Remove with:  bash -c "$(curl -fsSL <this file>)" -- uninstall
set -euo pipefail

ROOT=${PVE_ROOT:-} # only set when testing against a copy of the files
TPL=$ROOT/usr/share/pve-manager/index.html.tpl
OPTIONS=$ROOT/etc/pve/datacenter.cfg
HELPER=$ROOT/usr/local/bin/pve-serial-console
HOOK=$ROOT/etc/apt/apt.conf.d/pve-serial-console
SAVED=$ROOT/var/lib/pve-serial-console.previous # the default viewer before this script changed it

if [ ! -f "$TPL" ] || { [ -z "$ROOT" ] && [ "$(id -u)" != 0 ]; }; then
    echo "Run this as root in the Proxmox host shell." >&2
    exit 1
fi

default_viewer() {
    if [ -f "$OPTIONS" ]; then awk '$1 == "console:" { print $2 }' "$OPTIONS"; fi
}

if [ "${1:-}" = uninstall ]; then
    if [ -x "$HELPER" ]; then "$HELPER" remove; fi
    if [ -f "$SAVED" ]; then
        # put the old default back, unless someone picked another one since
        if [ "$(default_viewer)" = xtermjs ]; then
            previous=$(cat "$SAVED")
            if [ -n "$previous" ]; then
                pvesh set /cluster/options --console "$previous" > /dev/null
            else
                pvesh set /cluster/options --delete console > /dev/null
            fi
        fi
        rm -f "$SAVED"
    fi
    rm -f "$HELPER" "$HOOK"
    echo "Removed. Reload the Proxmox page."
    exit 0
fi

mkdir -p "$(dirname "$HELPER")" "$(dirname "$HOOK")" "$(dirname "$SAVED")"

cat > "$HELPER" <<'HELPER_EOF'
#!/bin/sh
# Adds the serial port check to the Proxmox web page. apt runs this after every
# package change, because a pve-manager update puts the original page back.
TPL=${PVE_ROOT:-}/usr/share/pve-manager/index.html.tpl
BEGIN='<!-- pve-serial-console begin -->'
END='<!-- pve-serial-console end -->'
[ -f "$TPL" ] || exit 0

page=$(mktemp) || exit 1
block=$(mktemp) || exit 1
trap 'rm -f "$page" "$block"' EXIT

# take out an older copy first (only when both markers are there)
if grep -qF -- "$BEGIN" "$TPL" && grep -qF -- "$END" "$TPL"; then
    awk -v b="$BEGIN" -v e="$END" '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }' "$TPL" > "$page" &&
        cat "$page" > "$TPL" # keeps the file's owner and permissions
fi
[ "${1:-}" = remove ] && exit 0
grep -q '</head>' "$TPL" || exit 0

cat > "$block" <<'BLOCK_EOF'
<!-- pve-serial-console begin -->
<script type="text/javascript">
// Proxmox always opens a VM's Console tab in noVNC. Ask for the VM's status each
// time the tab opens, and pick the viewer from that. Containers and the host
// shell are left alone.
Ext.define('PVE.noVncConsoleSerialCheck', {
    override: 'PVE.noVncConsole',

    initComponent: function () {
        const me = this;
        me.callParent();

        const box = me.down('[itemid=vncconsole]');
        if (me.consoleType !== 'kvm' || !box) {
            return;
        }

        const load = box.load;
        box.load = function (url) {
            const open = (viewer) => {
                if (!box.destroyed) {
                    load.call(box, url.replace(/([?&])(?:novnc|xtermjs)=1/, `$1${viewer}=1`));
                }
            };
            Proxmox.Utils.API2Request({
                url: `/nodes/${me.nodename}/qemu/${me.vmid}/status/current`,
                success: ({ result }) => open(result.data.serial ? 'xtermjs' : 'novnc'),
                failure: () => open('novnc'),
            });
        };
    },
});
</script>
<!-- pve-serial-console end -->
BLOCK_EOF

awk -v block="$block" '/<\/head>/ { while ((getline line < block) > 0) print line } { print }' "$TPL" > "$page" &&
    cat "$page" > "$TPL"
HELPER_EOF
chmod 755 "$HELPER"
echo 'DPkg::Post-Invoke { "/usr/local/bin/pve-serial-console || true"; };' > "$HOOK"

"$HELPER"
if ! grep -qF 'pve-serial-console begin' "$TPL"; then
    echo "Could not add it: the Proxmox page file looks different." >&2
    exit 1
fi

# The top-right button and the tree check for a serial port themselves, once
# xterm.js is the default viewer (a setting shared by the whole cluster).
current=$(default_viewer)
if [ "$current" != xtermjs ]; then
    pvesh set /cluster/options --console xtermjs > /dev/null
    echo "$current" > "$SAVED"
fi
echo "Done. Reload the Proxmox page."
