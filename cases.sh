#!/bin/bash
# Every boolean option by its three ways in, against a closed port. «refused» = the new check (stdout), «old-error» = the
# decoding error that some options already had, «lookup» = the value was accepted and the lookup was tried.
set -u
W=$(mktemp -d)
go build -o $W/doggo ./cmd/doggo >&2 || { printf 'build\tfailed\n'; exit 0; }
export HOME=$W XDG_CONFIG_HOME=$W NO_COLOR=1
ALL="reverse search ipv4 ipv6 http3 skip-hostname-verification any authoritative trace json short time color debug aa ad cd rd z do nsid cookie padding ede"
one() { # way, value, option: one run in its own folder, prints «result<TAB>option»
  local d; d=$(mktemp -d -p $W); local a=()
  case $1 in
    env) export "DOGGO_$(echo $3 | tr 'a-z-' 'A-Z_')=$2";;
    file) echo "$3 = $2" >$d/c.toml; export DOGGO_CONFIG=$d/c.toml;;
    flag) a=("--$3=$2");;
  esac
  timeout 10 $W/doggo --timeout=300ms "${a[@]}" A 192.0.2.7 @127.0.0.1:9 >$d/out 2>$d/err; local x=$? k=accepted
  if grep -q '^Error loading configuration: invalid .*must be true or false' $d/out; then k=refused
  elif grep -q '^Error loading configuration' $d/out; then k=flag-error
  elif grep -qi 'cannot parse\|decoding failed\|parsing failed' $d/err; then k=old-error; fi
  printf '%s exit=%s\t%s\n' $k $x $3
}
export -f one; export W
sum() { # way, value: the options grouped by result
  printf '%s\n' $ALL | WAY=$1 V=$2 xargs -P 8 -I@ bash -c 'one "$WAY" "$V" @' | sort |
    awk -F'\t' '{a[$1]=a[$1]" "$2} END{for(k in a) print k":"a[k]}' | sort | paste -sd'|' | sed "s/^/$1 '$2'\t/"
}
for v in '' ' ' 1 0 TRUE True true false FALSE t f yes no on off 2 ' true'; do sum env "$v"; done
for v in true false 1 0 2 -1 1.0 0.5 '""' '" "' '"1"' '"0"' '"TRUE"' '"yes"' '"off"'; do sum file "$v"; done
for v in '' ' ' 1 0 TRUE yes off 2; do sum flag "$v"; done
# What did a number in the file mean for each kind of option? A local UDP server is not needed: --help shows no values, so
# look at the effect that is visible without network.
eff() { echo "$1" >$W/c.toml; shift; DOGGO_CONFIG=$W/c.toml timeout 10 $W/doggo --timeout=300ms "$@" >$W/out 2>$W/err; local x=$?
  echo "exit=$x $(cat $W/out $W/err | grep -v '^$' | sed 's/time=[^ ]* //; s/[0-9]\{4,5\}->/PORT->/g' | head -2 | cut -c1-150 | paste -sd'~')"; }
printf 'http3 = 2 with a UDP server\t%s\n' "$(eff 'http3 = 2' A example.test @127.0.0.1:9)"
printf 'http3 = true with a UDP server\t%s\n' "$(eff 'http3 = true' A example.test @127.0.0.1:9)"
printf 'http3 = false with a UDP server\t%s\n' "$(eff 'http3 = false' A example.test @127.0.0.1:9)"
# --version, help and no arguments with bad settings
v() { local l=$1 e=$2; shift 2; env "$e" $W/doggo "$@" >$W/out 2>$W/err; printf '%s\texit=%s %s\n' "$l" $? "$(cat $W/out $W/err | grep -v '^$' | head -1 | cut -c1-90)"; }
v '--version, clean' ZZ=1 --version
for e in DOGGO_DEBUG=off DOGGO_JSON=yes DOGGO_STRATEGY=foo DOGGO_TIMEOUT=5 DOGGO_ECS=foo DOGGO_BUFSIZE=9; do v "$e --version" $e --version; done
v 'DOGGO_CONFIG=/none --version' DOGGO_CONFIG=/none --version
v '--version=false' ZZ=1 --version=false
v '--version=yes' ZZ=1 --version=yes
v 'DOGGO_DEBUG=off, no arguments' DOGGO_DEBUG=off
v 'DOGGO_STRATEGY=foo, no arguments' DOGGO_STRATEGY=foo
v 'DOGGO_DEBUG=off --help' DOGGO_DEBUG=off --help
v 'DOGGO_JSON=yes --json' DOGGO_JSON=yes --json A x.test @127.0.0.1:9 --timeout=300ms
