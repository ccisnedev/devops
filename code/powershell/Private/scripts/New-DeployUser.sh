#!/bin/bash
# New-DeployUser.sh
# Creates the deploy service account (idempotent) and refuses one with admin rights.
# Runs as the administrator; New-DeployUser appends Install-AuthorizedKey.sh after it,
# so the account and its key are set up in a single connection (one sudo prompt).
#
# Variables replaced by PowerShell:
#   __DEPLOY_USER__ : service account (e.g. deploy)
#   __USE_SUDO__    : "1" when the administrator is not root

set -e

DEPLOY_USER="__DEPLOY_USER__"
if [ "__USE_SUDO__" = "1" ]; then SUDO="sudo"; else SUDO=""; fi

if getent passwd "$DEPLOY_USER" >/dev/null; then
    echo "DEPLOYUSER:exists"
else
    # No password at all ('*'): the account can only log in with its SSH key, and sudo
    # could never ask it for one. '!' would also lock out key login when sshd has UsePAM no.
    $SUDO useradd --create-home --shell /bin/bash --user-group "$DEPLOY_USER"
    $SUDO usermod -p '*' "$DEPLOY_USER"
    echo "DEPLOYUSER:created"
fi

for g in sudo wheel admin docker; do
    if id -nG "$DEPLOY_USER" | tr ' ' '\n' | grep -qx "$g"; then
        echo "ERROR: '$DEPLOY_USER' is in group '$g' (administrator rights); remove it: sudo gpasswd -d $DEPLOY_USER $g" >&2
        exit 3
    fi
done
if $SUDO sudo -l -U "$DEPLOY_USER" 2>/dev/null | grep -q "may run the following"; then
    echo "ERROR: '$DEPLOY_USER' has sudoers rules; remove them (sudo -l -U $DEPLOY_USER shows them)" >&2
    exit 4
fi
echo "DEPLOYUSER:no-admin-rights"
