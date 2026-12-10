#!/bin/sh
# Starts the canary as a child, like npx starting a package's server, and waits for it.
/usr/bin/python3 "$(dirname "$0")/canary_mcp.py" "$@" <&0 &
wait
