#!/bin/bash
# Probe-DeployUser.sh
# Read-only probe for New-DeployUser -Plan. Runs as the administrator (no prompts:
# only `sudo -n`, which never asks for a password).
#
# Variables replaced by PowerShell:
#   __DEPLOY_USER__ : service account to inspect (e.g. deploy)
#   __KEY_BLOB__    : base64 blob of the local public key, or empty if there is none yet

DEPLOY_USER="__DEPLOY_USER__"
KEY_BLOB="__KEY_BLOB__"
PRIV_GROUPS="sudo wheel admin docker"

echo "ADMIN:$(id -un)"
if [ "$(id -u)" = "0" ]; then
    ADMINSUDO="root"
elif sudo -n true 2>/dev/null; then
    ADMINSUDO="nopasswd"
elif ! command -v sudo >/dev/null 2>&1; then
    ADMINSUDO="none"
elif LC_ALL=C sudo -n -l 2>&1 | grep -qi "may not run sudo"; then
    ADMINSUDO="none"
else
    # Has sudoers rules (by group or by a file in /etc/sudoers.d) that require a password.
    ADMINSUDO="password"
fi
echo "ADMINSUDO:$ADMINSUDO"
if [ "$ADMINSUDO" = "root" ]; then SUDO=""; else SUDO="sudo -n"; fi

ENTRY=$(getent passwd "$DEPLOY_USER")
if [ -z "$ENTRY" ]; then
    echo "USER:missing"
    exit 0
fi
echo "USER:exists"
HOME_DIR=$(printf '%s' "$ENTRY" | cut -d: -f6)
echo "HOME:$HOME_DIR"
echo "SHELL:$(printf '%s' "$ENTRY" | cut -d: -f7)"
GROUPS_OF=$(id -nG "$DEPLOY_USER")
echo "GROUPS:$GROUPS_OF"
FOUND=""
for g in $PRIV_GROUPS; do
    if printf '%s\n' $GROUPS_OF | grep -qx "$g"; then FOUND="$FOUND $g"; fi
done
echo "PRIVGROUPS:$(echo $FOUND)"

# sudoers rules and authorized_keys are only readable as root: without passwordless
# sudo the probe reports them as unknown and -Apply checks them (with the admin's sudo).
if [ "$ADMINSUDO" = "root" ] || [ "$ADMINSUDO" = "nopasswd" ]; then
    if $SUDO sudo -l -U "$DEPLOY_USER" 2>/dev/null | grep -q "may run the following"; then
        echo "SUDOERS:has-rules"
    else
        echo "SUDOERS:none"
    fi
    AUTH="$HOME_DIR/.ssh/authorized_keys"
    if [ -n "$KEY_BLOB" ] && $SUDO grep -qF "$KEY_BLOB" "$AUTH" 2>/dev/null; then
        echo "AUTHKEY:present"
    else
        echo "AUTHKEY:absent"
    fi
else
    echo "SUDOERS:unknown"
    echo "AUTHKEY:unknown"
fi
