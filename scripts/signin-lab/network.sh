# Runs inside the container. LAB_ADMIN and LAB_USER are the passwords lab.py made for this run.
set -euo pipefail
rm -f /etc/samba/smb.conf
samba-tool domain provision --realm=CONDUIT.TEST --domain=CONDUITLAB --server-role=dc --dns-backend=SAMBA_INTERNAL \
    --adminpass="$LAB_ADMIN" --option="ntlm auth = ntlmv2-only" > /tmp/provision.log 2>&1 || { tail -30 /tmp/provision.log; exit 1; }
cp /var/lib/samba/private/krb5.conf /etc/krb5.conf
samba-tool user create labuser "$LAB_USER"
samba-tool user create squidsvc --random-password
samba-tool spn add HTTP/proxy.localhost squidsvc
samba-tool domain exportkeytab /etc/squid/http.keytab --principal=HTTP/proxy.localhost
chown proxy /etc/squid/http.keytab
cp /lab/squid.conf /etc/squid/squid.conf
samba -F --no-process-group &
# The page lab.py asks for. Its name resolves only in here, so an answer proves the request came through the proxy.
mkdir -p /srv/origin && echo "conduit sign-in lab" > /srv/origin/index.html
python3 -m http.server --directory /srv/origin 8000 > /dev/null 2>&1 &
# Squid's NTLM helper talks to winbind through this directory, which samba creates once it is up.
until [ -S /var/lib/samba/winbindd_privileged/pipe ]; do sleep 0.2; done
usermod -aG winbindd_priv proxy
chgrp winbindd_priv /var/lib/samba/winbindd_privileged
exec squid -N -d1
