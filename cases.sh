#!/bin/bash
# Real web server and a local DNS server that reports the ECS option it got.
set -u
W=$(mktemp -d)
mkdir -p zz_dns && cat > zz_dns/main.go <<'GO'
package main

import (
	"fmt"
	"os"

	"github.com/miekg/dns"
)

func main() {
	dns.HandleFunc(".", func(w dns.ResponseWriter, r *dns.Msg) {
		ecs := "none"
		if o := r.IsEdns0(); o != nil {
			for _, x := range o.Option {
				if s, ok := x.(*dns.EDNS0_SUBNET); ok {
					ecs = fmt.Sprintf("%s/%d", s.Address, s.SourceNetmask)
				}
			}
		}
		f, _ := os.OpenFile(os.Args[1], os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
		fmt.Fprintln(f, ecs)
		f.Close()
		m := new(dns.Msg)
		m.SetReply(r)
		rr, _ := dns.NewRR(r.Question[0].Name + " 60 IN A 192.0.2.1")
		m.Answer = append(m.Answer, rr)
		w.WriteMsg(m)
	})
	panic(dns.ListenAndServe("127.0.0.1:5399", "udp", nil))
}
GO
go build -o $W/dns ./zz_dns >&2 && go build -o $W/web ./web >&2 || { printf 'build\tfailed\n'; exit 0; }
rm -rf zz_dns
$W/dns $W/log & D=$!
DOGGO_API_SERVER__ADDRESS=127.0.0.1:8099 $W/web --config config-api-sample.toml >$W/web.log 2>&1 & S=$!
trap 'kill $D $S 2>/dev/null' EXIT
PORT=
for i in $(seq 1 50); do
  for p in 8099 8080; do curl -s -o /dev/null "http://127.0.0.1:$p/api/" && PORT=$p && break 2; done; sleep 0.2
done
[ -n "$PORT" ] || { printf 'server\tnot up: %s\n' "$(tail -1 $W/web.log)"; exit 0; }
q() { # label, json value or nothing, extra json
  : > $W/log
  local f=''; [ -n "$2" ] && f=",\"ecs\":$2"
  local c; c=$(curl -s -o $W/out -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d "{\"query\":[\"example.test.\"],\"type\":[\"A\"],\"nameservers\":[\"127.0.0.1:5399\"]$f${3:-}}" "http://127.0.0.1:$PORT/api/lookup/")
  local m; m=$(sed -n 's/.*"message":"\([^"]*\)".*/\1/p' $W/out)
  printf '%s\t%s sent=%s %s\n' "$1" "$c" "$(paste -sd, $W/log)" "$m"
}
q 'omitted' ''
q 'null' 'null'
q 'empty string' '""'
q 'IPv4 /24' '"192.0.2.0/24"'
q 'IPv4 host /32 (upper bound)' '"192.0.2.1/32"'
q 'IPv4 /0 (lower bound)' '"0.0.0.0/0"'
q 'IPv6 /32' '"2001:db8::/32"'
q 'IPv6 /128 (upper bound)' '"2001:db8::1/128"'
q 'valid with cookie, nsid, do' '"192.0.2.0/24"' ',"cookie":true,"nsid":true,"do":true'
q 'space before the slash' '"192.0.2.0 /24"'
q 'spaces only' '"  "'
q 'space at the end' '"192.0.2.0/24 "'
q 'word' '"foo"'
q 'address without prefix' '"192.0.2.0"'
q 'prefix is a word' '"192.0.2.0/abc"'
q 'IPv4 /33' '"192.0.2.0/33"'
q 'negative prefix' '"192.0.2.0/-1"'
q 'IPv6 /129' '"2001:db8::/129"'
q 'IPv6 with zone' '"fe80::1%eth0/64"'
q 'IPv4-mapped /120' '"::ffff:192.0.2.0/120"'
q 'two subnets' '"192.0.2.0/24,198.51.100.0/24"'
q 'number' '24'
q 'invalid with nsid' '"foo"' ',"nsid":true'
q 'bufsize 100, no ecs' '' ',"bufsize":100'
