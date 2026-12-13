#!/bin/bash

# copies stdin to stdout with secrets masked, for anything printed to the log (which init.sh also
# tees to /config/supervisord.log, so it persists on the host). masks:
#   wireguard config keys    PrivateKey = ...   PresharedKey = ...
#   shell variables (set)    NAME=...  where NAME contains PASS, TOKEN, SECRET or PRIVATE_KEY
#
# usage: redact.sh < /config/wireguard/wg0.conf
#        set | redact.sh

sed -E \
	-e 's~^([[:space:]]*(PrivateKey|PresharedKey)[[:space:]]*=[[:space:]]*).*~\1***MASKED***~I' \
	-e 's~^([A-Za-z0-9_]*(PASS|TOKEN|SECRET|PRIVATE_KEY)[A-Za-z0-9_]*=).*~\1***MASKED***~I'
