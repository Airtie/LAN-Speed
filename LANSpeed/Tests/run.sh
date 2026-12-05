#!/bin/sh
# Linux only. Tests the portable code (no Apple frameworks needed).
set -eu
cd "$(dirname "$0")"
S=../LANSpeed
swiftc -swift-version 6 -O -parse-as-library $S/Core.swift $S/Transfer.swift $S/ServerSession.swift $S/WebPage.swift Harness.swift -o /tmp/lanspeed-harness
/tmp/lanspeed-harness
