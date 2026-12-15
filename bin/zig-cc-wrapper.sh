#!/bin/sh
# zig cc wrapper: drop --target/-target flags that zig can't parse
n=$#
skip=0
while [ $n -gt 0 ]; do
  a="$1"; shift; n=$((n-1))
  if [ $skip = 1 ]; then skip=0; continue; fi
  case "$a" in
    --target=*|-target=*) continue ;;
    --target|-target) skip=1; continue ;;
  esac
  set -- "$@" "$a"
done
exec zig cc "$@"
