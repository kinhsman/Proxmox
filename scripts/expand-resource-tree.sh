#!/usr/bin/env bash
# Opens the whole Proxmox VE resource tree on load, after login and on view
# switch. Groups you collapse stay collapsed. Run in the Proxmox host shell.
# Remove with:  bash -c "$(curl -fsSL <this file>)" -- uninstall
set -euo pipefail

ROOT=${PVE_ROOT:-} # only set when testing against a copy of the files
TPL=$ROOT/usr/share/pve-manager/index.html.tpl
HELPER=$ROOT/usr/local/bin/pve-expand-tree
HOOK=$ROOT/etc/apt/apt.conf.d/pve-expand-tree

if [ ! -f "$TPL" ] || { [ -z "$ROOT" ] && [ "$(id -u)" != 0 ]; }; then
    echo "Run this as root in the Proxmox host shell." >&2
    exit 1
fi

if [ "${1:-}" = uninstall ]; then
    if [ -x "$HELPER" ]; then "$HELPER" remove; fi
    rm -f "$HELPER" "$HOOK"
    echo "Removed. Reload the Proxmox page."
    exit 0
fi

mkdir -p "$(dirname "$HELPER")" "$(dirname "$HOOK")"

cat > "$HELPER" <<'HELPER_EOF'
#!/bin/sh
# Adds the tree auto-expand to the Proxmox web page. apt runs this after every
# package change, because a pve-manager update puts the original page back.
TPL=${PVE_ROOT:-}/usr/share/pve-manager/index.html.tpl
BEGIN='<!-- pve-expand-tree begin -->'
END='<!-- pve-expand-tree end -->'
[ -f "$TPL" ] || exit 0

# take out an older copy first (only when both markers are there)
if grep -qF -- "$BEGIN" "$TPL" && grep -qF -- "$END" "$TPL"; then
    sed -i "/$BEGIN/,/$END/d" "$TPL"
fi
[ "${1:-}" = remove ] && exit 0
grep -q '</head>' "$TPL" || exit 0

block=$(mktemp)
page=$(mktemp)
cat > "$block" <<'BLOCK_EOF'
<!-- pve-expand-tree begin -->
<script type="text/javascript">
// runs right after Proxmox's own onReady has built the page
Ext.onReady(function () {
    const tree = Ext.ComponentQuery.query('pveResourceTree')[0];
    if (!tree) {
        return;
    }

    // Proxmox empties the tree (clearTree) on view switch, tree settings
    // change and logout. Only then is another expand due, so the regular
    // refresh never undoes a manual collapse.
    let pending = true;
    const expandIfPending = () => {
        if (pending && tree.getRootNode().hasChildNodes()) {
            pending = false;
            tree.expandAll();
        }
    };

    const clearTree = tree.clearTree;
    tree.clearTree = function (...args) {
        pending = true;
        clearTree.apply(this, args);
        // a view switch refills the tree right away, a login does it later
        setTimeout(expandIfPending);
    };

    // registered after the tree's own listener, so the tree is filled first
    PVE.data.ResourceStore.on('load', expandIfPending);
    expandIfPending();
});
</script>
<!-- pve-expand-tree end -->
BLOCK_EOF

awk -v block="$block" '/<\/head>/ { while ((getline line < block) > 0) print line } { print }' "$TPL" > "$page" &&
    cat "$page" > "$TPL" # keeps the file's owner and permissions
rm -f "$block" "$page"
HELPER_EOF
chmod 755 "$HELPER"
echo 'DPkg::Post-Invoke { "/usr/local/bin/pve-expand-tree || true"; };' > "$HOOK"

"$HELPER"
if grep -qF 'pve-expand-tree begin' "$TPL"; then
    echo "Done. Reload the Proxmox page."
else
    echo "Could not add it: the Proxmox page file looks different." >&2
    exit 1
fi
