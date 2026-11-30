#!/bin/sh
m="https://mirror.rackspace.com/archlinux/core/os/x86_64/"
f=$(curl -fsSL --connect-timeout 10 "$m" | grep -oE "busybox-static-[0-9][^"]*\.pkg\.tar\.zst" | head -1)
if [ -n "$f" ]; then curl -fsSL --connect-timeout 30 "${m}$f" -o .busybox.pkg.tar.zst && echo "cached $f"; else echo "not found on mirror"; fi
ls -la .busybox.pkg.tar.zst 2>/dev/null
