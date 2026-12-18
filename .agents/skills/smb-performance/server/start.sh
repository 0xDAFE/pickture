set -eu
mkdir -p /run/samba /photos
chown pickture:pickture /photos
password=$(cat /run/secrets/pickture-smb-password)
printf '%s\n%s\n' "$password" "$password" | smbpasswd -s -a pickture
unset password
exec smbd --foreground --no-process-group
