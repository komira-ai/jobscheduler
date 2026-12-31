# =============================================================================
# _templates.mojo: the text of the templates and of pins.txt of crates/js-mdm-core, as literals.
#
# The Rust crate compiles `templates/*` and `pins.txt` in with `include_str!`; Mojo has no such embed here, so each file
# is a literal of this module, byte for byte (none holds a backslash, and the one double quote of pins.txt is escaped).
# tests/test_embedded.mojo holds every literal to the file the Rust crate keeps, so an edit of either side fails there.
# Not part of the public API (the text is reached through `template_text` and `BUILT_IN`).
# =============================================================================

comptime SLICE_TEXT = """# @SLICE@: the caps of every @PREFIX@ service (NanoHUB, the
# SCEP server, NanoDEP, the HTTPS proxy, the certificate job), rendered by
# `js-mdm install` into /etc/systemd/system/. Edit the template,
# not the installed copy. Past MemoryMax the slice's processes are OOM-killed
# inside it; the host and its other services stay up.
[Unit]
Description=@PREFIX@ services (capped)

[Slice]
MemoryMax=@MEMORY_MAX@
MemorySwapMax=0
CPUQuota=@CPU_QUOTA@
TasksMax=@TASKS_MAX@
"""
"""The text of the slice."""

comptime SCEP_TEXT = """# @PREFIX@-scep.service: the SCEP server that issues each Mac its MDM identity
# certificate at enrollment, rendered by `js-mdm install`.
#
# Loopback only, and its sockets may talk to loopback only (IPAddressDeny).
# The challenge comes from EnvironmentFile as SCEP_CHALLENGE_PASSWORD, never
# argv. The CA key lives in the depot under the 0700 state directory, without
# a passphrase (a passphrase would have to be on argv or in the same place).
[Unit]
Description=@PREFIX@ SCEP server (loopback only)
After=network-online.target

[Service]
Type=simple
User=@USER@
Group=@USER@
Slice=@SLICE@
EnvironmentFile=@ETC@/scep.env
ExecStart=@BIN@/scepserver -http-addr 127.0.0.1:@SCEP_PORT@ -depot @STATE@/scep/depot -crtvalid 365 -allowrenew 14
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=@STATE@/scep
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
IPAddressDeny=any
IPAddressAllow=localhost

[Install]
WantedBy=multi-user.target
"""
"""The text of the SCEP server unit."""

comptime NANOHUB_TEXT = """# @PREFIX@-nanohub.service: NanoHUB (NanoMDM + KMFDDM + NanoCMD in one process),
# rendered by `js-mdm install`. Edit the template.
#
# Listens on loopback only; the Macs reach /mdm through @PREFIX@-proxy (TLS on
# the LAN address). Its API (/api/v1/, one all-powerful key) is NOT proxied:
# only processes on this box reach it. The key comes from EnvironmentFile (a
# 0600 root file systemd reads before dropping to the service user), as
# NANOHUB_API_KEY, never from argv. -ca is the SCEP CA: NanoHUB accepts a
# device whose identity certificate (Mdm-Signature, SignMessage=true in the
# enrollment profile) chains to it.
[Unit]
Description=@PREFIX@ NanoHUB (loopback only)
After=network-online.target @PREFIX@-scep.service
Wants=network-online.target

[Service]
Type=simple
User=@USER@
Group=@USER@
Slice=@SLICE@
EnvironmentFile=@ETC@/nanohub.env
ExecStart=@BIN@/nanohub -listen 127.0.0.1:@NANOHUB_PORT@ -storage file -storage-dsn @STATE@/nanohub -ca @STATE@/scep/depot/ca.pem
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=@STATE@/nanohub
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
"""
"""The text of the NanoHUB unit."""

comptime DEPSERVER_TEXT = """# @PREFIX@-depserver.service: NanoDEP's depserver (the Apple Business Manager
# token, the ADE profile, Apple's device API behind /proxy/), rendered by
# `js-mdm install`. Loopback only and never proxied. The API key
# comes from EnvironmentFile as NANODEP_API, never argv.
[Unit]
Description=@PREFIX@ NanoDEP depserver (loopback only)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=@USER@
Group=@USER@
Slice=@SLICE@
EnvironmentFile=@ETC@/nanodep.env
ExecStart=@BIN@/depserver -listen 127.0.0.1:@DEP_PORT@ -storage filekv -storage-dsn @STATE@/dep
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=@STATE@/dep
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
"""
"""The text of the NanoDEP depserver unit."""

comptime DEPSYNCER_TEXT = """# @PREFIX@-depsyncer.service: NanoDEP's depsyncer. Every 30 minutes it fetches
# the device list from Apple Business Manager and assigns the ADE profile the
# assigner names to devices it has not seen. Rendered and
# installed by `js-mdm install`, which does not enable it: it is enabled once
# a token and an assigner exist (before that it only fails).
[Unit]
Description=@PREFIX@ NanoDEP depsyncer
After=network-online.target @PREFIX@-depserver.service
Wants=network-online.target

[Service]
Type=simple
User=@USER@
Group=@USER@
Slice=@SLICE@
ExecStart=@BIN@/depsyncer -storage filekv -storage-dsn @STATE@/dep -duration 1800 @DEP_NAME@
Restart=on-failure
RestartSec=60
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=@STATE@/dep
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX

[Install]
WantedBy=multi-user.target
"""
"""The text of the NanoDEP depsyncer unit."""

comptime PROXY_TEXT = """# @PREFIX@-proxy.service: Caddy as the TLS front of the MDM, rendered by
# `js-mdm install`. Edit the template.
#
# Binds the LAN address only (the Caddyfile's default_bind), port 443 through
# CAP_NET_BIND_SERVICE and no other capability, and its sockets talk only to
# loopback and the rack LAN (IPAddressAllow). It routes /mdm, /checkin, /scep,
# /enroll and /version; everything else, NanoHUB's API included, is 404.
# The certificate is lego's (@PREFIX@-cert.service); a renewal restarts this
# unit through @PREFIX@-proxy-reload.path.
[Unit]
Description=@PREFIX@ HTTPS proxy (LAN address only)
After=network-online.target @PREFIX@-nanohub.service @PREFIX@-scep.service
Wants=network-online.target

[Service]
Type=simple
User=@USER@
Group=@USER@
Slice=@SLICE@
Environment=XDG_DATA_HOME=@STATE@/caddy XDG_CONFIG_HOME=@STATE@/caddy
ExecStart=@BIN@/caddy run --config @ETC@/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ReadWritePaths=@STATE@/caddy
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
IPAddressDeny=any
IPAddressAllow=localhost @LAN_CIDR@

[Install]
WantedBy=multi-user.target
"""
"""The text of the HTTPS proxy unit."""

comptime CERT_SERVICE_TEXT = """# @PREFIX@-cert.service: obtain or renew the MDM's ACME certificate with lego over
# DNS-01, rendered by `js-mdm tls`. Edit the template. Run twice a day by
# @PREFIX@-cert.timer, and once by `js-mdm tls --apply` when no certificate is there
# yet. The DNS provider's API key comes from EnvironmentFile (a 0600 root file),
# never argv.
[Unit]
Description=@PREFIX@ TLS certificate (ACME, DNS-01)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=@USER@
Group=@USER@
Slice=@SLICE@
EnvironmentFile=@ETC@/dns.env
ExecStart=@BIN@/lego run --accept-tos --email @ACME_EMAIL@ --server @ACME_SERVER@ --path @STATE@/lego --key-type ec256 --dns @DNS_PROVIDER@ --domains @DNS_NAME@ --dns.resolvers @DNS_RESOLVERS@ --dns.propagation.wait @PROPAGATION_WAIT@
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=@STATE@/lego
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
"""
"""The text of the certificate job."""

comptime CERT_TIMER_TEXT = """# @PREFIX@-cert.timer: run @PREFIX@-cert.service twice a day (a run missed while the
# host was down runs at boot). Rendered by `js-mdm tls`.
[Unit]
Description=@PREFIX@ TLS certificate renewal, twice a day

[Timer]
OnCalendar=*-*-* 04,16:23:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
"""
"""The text of the certificate job timer."""

comptime PROXY_RELOAD_PATH_TEXT = """# @PREFIX@-proxy-reload.path: when lego writes a new certificate, restart the proxy
# so it serves it (Caddy runs with its admin API off, so a restart is how it
# reloads). Rendered by `js-mdm tls`.
[Unit]
Description=@PREFIX@: restart the proxy when the certificate changes

[Path]
PathChanged=@STATE@/lego/certificates/@DNS_NAME@.crt
Unit=@PREFIX@-proxy-reload.service

[Install]
WantedBy=multi-user.target
"""
"""The text of the proxy reload path unit."""

comptime PROXY_RELOAD_SERVICE_TEXT = """# @PREFIX@-proxy-reload.service: started by @PREFIX@-proxy-reload.path. Rendered by
# `js-mdm tls`.
[Unit]
Description=@PREFIX@: restart the proxy for a new certificate

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl try-restart @PREFIX@-proxy.service
"""
"""The text of the proxy reload service."""

comptime CADDYFILE_TEXT = """# Caddyfile of @PREFIX@-proxy, rendered by `js-mdm install` into
# @ETC@/Caddyfile. Edit the template in js-mdm-core.
#
# TLS only, on the LAN address only, with lego's certificate. Caddy's own ACME,
# its HTTP->HTTPS redirect listener on :80 and its admin API are all off.
{
	admin off
	auto_https off
	persist_config off
	default_bind @BIND@
	servers {
		protocols h1 h2
	}
}

https://@DNS_NAME@:443 {
	tls @STATE@/lego/certificates/@DNS_NAME@.crt @STATE@/lego/certificates/@DNS_NAME@.key

	# MDM check-in and command channels (NanoHUB).
	handle /mdm {
		reverse_proxy 127.0.0.1:@NANOHUB_PORT@
	}
	handle /checkin {
		reverse_proxy 127.0.0.1:@NANOHUB_PORT@
	}
	handle /version {
		reverse_proxy 127.0.0.1:@NANOHUB_PORT@
	}

	# Identity certificates at enrollment (the SCEP server).
	handle /scep {
		reverse_proxy 127.0.0.1:@SCEP_PORT@
	}

	# The enrollment profile: ADE posts to this URL, a person downloads it with
	# GET. Either way the same file, @STATE@/www/enroll.mobileconfig.
	handle /enroll {
		method GET
		root * @STATE@/www
		rewrite * /enroll.mobileconfig
		header Content-Type application/x-apple-aspen-config
		file_server
	}

	# Everything else, NanoHUB's /api/ and NanoDEP included, is not served here.
	handle {
		respond 404
	}
}
"""
"""The text of the Caddyfile."""

comptime PINS_TEXT = """# The upstream binaries `js-mdm fetch` downloads and `js-mdm install` installs:
# tool, version, URL, sha256 of the download. Compiled into js-mdm-core; both verbs
# refuse an archive whose sha256 differs. Each pin equals the sha256 GitHub records for
# the release asset (`gh api repos/OWNER/REPO/releases/tags/TAG --jq '.assets[] |
# .name, .digest'`), except scepserver, whose release predates asset digests: its pin
# is the hash of a first download, so it proves \"the same bytes as then\", not
# provenance. None of NanoHUB, NanoDEP, the SCEP server or MicroMDM publishes a
# signature; lego and Caddy publish checksum files (the pins agree with them).
# To move a pin: change version, URL and hash together, in one commit, with the
# release notes read; the parser refuses a URL without /v<version>/.
nanohub    0.2.0   https://github.com/micromdm/nanohub/releases/download/v0.2.0/nanohub-linux-amd64-v0.2.0.zip     286f2d7ed5fe6297ef48010ac6d7d921b90fe16e62367caaf18154ad649329cf
nanodep    0.7.0   https://github.com/micromdm/nanodep/releases/download/v0.7.0/nanodep-linux-amd64-v0.7.0.zip     c62bcee59464222de24f149f3f782690e8efcc7ccea3101c8397f8eca506f4f3
scepserver 2.3.0   https://github.com/micromdm/scep/releases/download/v2.3.0/scepserver-linux-amd64-v2.3.0.zip     cb429621a5dee8acaa19012b42e8126699a13469fe47e8a264793d6c4ba0f845
caddy      2.11.7  https://github.com/caddyserver/caddy/releases/download/v2.11.7/caddy_2.11.7_linux_amd64.tar.gz  727b91701a392de6ebc5027509f548bf39979e5216340d0faed8fa5e69c84f8b
lego       5.5.2   https://github.com/go-acme/lego/releases/download/v5.5.2/lego_v5.5.2_linux_amd64.tar.gz       2a35505089e7772c92e1e9ac144df91151ef2eca8568630db0ff91fca06d9bef
mdmctl     1.13.1  https://github.com/micromdm/micromdm/releases/download/v1.13.1/micromdm_v1.13.1.zip             201b5c09faf55686feac4373fa5f69bd262689a9c74a3cca19d5291913650c37
"""
"""The text of the pins."""
