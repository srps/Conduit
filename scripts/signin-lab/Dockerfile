# A one-container corporate network for lab.py: a Samba domain controller and a Squid proxy that wants a sign-in.
FROM debian:trixie-slim
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    krb5-user python3-setproctitle samba samba-ad-dc samba-ad-provision squid winbind \
 && rm -rf /var/lib/apt/lists/*
COPY network.sh squid.conf /lab/
CMD ["bash", "/lab/network.sh"]
