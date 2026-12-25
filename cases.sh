#!/usr/bin/env bash
# Times lookups through the built web server and CLI against local DNSCrypt servers that are slow or silent.
set -u
T=$(mktemp -d)
mkdir -p pc_srv
cat > pc_srv/main.go <<'GO'
package main

import (
	"fmt"
	"net"
	"os"
	"time"

	"github.com/ameshkov/dnscrypt/v2"
	"github.com/miekg/dns"
)

type handler struct{}

func (handler) ServeDNS(rw dnscrypt.ResponseWriter, r *dns.Msg) error {
	m := new(dns.Msg)
	m.SetReply(r)
	rr, _ := dns.NewRR(r.Question[0].Name + " 60 IN A 192.0.2.10")
	m.Answer = append(m.Answer, rr)
	return rw.WriteMsg(m)
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func listen() *net.UDPConn {
	c, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	must(err)
	return c
}

// relay passes packets to the server and holds back the replies. The request for the certificate is plain DNS; the
// queries are encrypted. A negative delay means no reply.
func relay(backend string, cert, query time.Duration) string {
	c := listen()
	go func() {
		for {
			b := make([]byte, 4096)
			n, from, err := c.ReadFromUDP(b)
			must(err)
			go func() {
				delay := query
				if m := new(dns.Msg); m.Unpack(b[:n]) == nil && len(m.Question) == 1 && m.Question[0].Qtype == dns.TypeTXT {
					delay = cert
				}
				if delay < 0 {
					return
				}
				up, err := net.Dial("udp", backend)
				must(err)
				defer up.Close()
				_, _ = up.Write(b[:n])
				out := make([]byte, 4096)
				k, err := up.Read(out)
				must(err)
				time.Sleep(delay)
				_, _ = c.WriteToUDP(out[:k], from)
			}()
		}
	}()
	return c.LocalAddr().String()
}

func main() {
	rc, err := dnscrypt.GenerateResolverConfig("2.dnscrypt-cert.example.test", nil)
	must(err)
	cert, err := rc.CreateCert()
	must(err)
	backend := listen()
	srv := &dnscrypt.Server{ProviderName: rc.ProviderName, ResolverCert: cert, Handler: handler{}}
	go func() { must(srv.ServeUDP(backend)) }()
	f, err := os.Create(os.Args[1] + ".tmp")
	must(err)
	s := time.Second
	for name, d := range map[string][2]time.Duration{
		"GOOD": {0, 0}, "SILENT": {-1, -1}, "NOQUERY": {0, -1}, "CERT3": {3 * s, 0}, "BOTH3": {3 * s, 3 * s},
		"BOTH1": {s, s}, "CERT15": {1500 * time.Millisecond, 0},
	} {
		stamp, err := rc.CreateStamp(relay(backend.LocalAddr().String(), d[0], d[1]))
		must(err)
		fmt.Fprintf(f, "%s=%s\n", name, stamp.String())
	}
	quiet := listen()
	fmt.Fprintf(f, "PLAIN=%s\n", quiet.LocalAddr())
	must(f.Close())
	must(os.Rename(os.Args[1]+".tmp", os.Args[1]))
	select {}
}
GO
go build -o "$T/srv" ./pc_srv && go build -o "$T/doggo" ./cmd/doggo && go build -o "$T/web" ./web || { echo "build	failed"; exit 1; }
"$T/srv" "$T/env" & SRV=$!
# Web server 1 may write its answer late; web server 2 has the timeouts of config-api-sample.toml.
printf '[server]\naddress = "127.0.0.1:18081"\nread_timeout=60000\nwrite_timeout=60000\nkeepalive_timeout=5000\n' > "$T/1.toml"
sed 's/^address.*/address = "127.0.0.1:18082"/' config-api-sample.toml > "$T/2.toml"
"$T/web" --config "$T/1.toml" > "$T/1.log" 2>&1 & W1=$!
"$T/web" --config "$T/2.toml" > "$T/2.log" 2>&1 & W2=$!
for _ in $(seq 50); do [ -s "$T/env" ] && curl -s -o "$T/ping" http://127.0.0.1:18081/api/ping/ && curl -s -o "$T/ping" http://127.0.0.1:18082/api/ping/ && break; sleep 0.1; done
. "$T/env"

web() { # name, port, timeout or "-", nameservers...
  local name=$1 port=$2 to=$3 ns="" r; shift 3
  for n in "$@"; do ns="$ns,\"$n\""; done
  [ "$to" = - ] && to="" || to=",\"timeout\":$to"
  r=$(curl -s -m 50 -o "$T/b.$name" -w '%{http_code} %{time_total}' -d "{\"query\":[\"example.test.\"],\"type\":[\"A\"],\"nameservers\":[${ns#,}]$to}" "http://127.0.0.1:$port/api/lookup/")
  touch "$T/b.$name"
  printf 'web %s\tHTTP %s after %.0f s; answers %s; status %s\n' "$name" "${r% *}" "${r#* }" "$(grep -o 192.0.2.10 "$T/b.$name" | wc -l)" "$(grep -oE '"status":"(error|success)"' "$T/b.$name" | head -1)" > "$T/o.web-$name"
}
cli() { # name, arguments...
  local name=$1 s=$EPOCHREALTIME out code; shift
  out=$(timeout 50 "$T/doggo" example.test. A "$@" 2>&1); code=$?
  printf 'cli %s\texit %s after %.0f s; answers %s\n' "$name" "$code" "$(echo "$EPOCHREALTIME - $s" | bc)" "$(echo "$out" | grep -c 192.0.2.10)" > "$T/o.cli-$name"
}
P=()
bg() { "$@" & P+=($!); }
bg web good 18081 - "$GOOD"
bg web good-timeout-2 18081 2 "$GOOD"
bg web good-twice 18081 - "$GOOD" "$GOOD"
bg web silent 18081 - "$SILENT"
bg web silent-timeout-1 18081 1 "$SILENT"
bg web silent-timeout-4 18081 4 "$SILENT"
bg web silent-timeout-10 18081 10 "$SILENT"
bg web silent-timeout-20 18081 20 "$SILENT"
bg web silent-timeout-10-sample-config 18082 10 "$SILENT"
bg web plain-silent-timeout-10 18081 10 "$PLAIN"
bg web tcp-refused-timeout-10 18081 10 "tcp://127.0.0.1:1"
bg web query-silent-timeout-10 18081 10 "$NOQUERY"
bg web cert-3s 18081 - "$CERT3"
bg web cert-3s-timeout-10 18081 10 "$CERT3"
bg web cert-1s-query-1s 18081 - "$BOTH1"
bg web cert-3s-query-3s-timeout-10 18081 10 "$BOTH3"
bg web good-then-silent-timeout-10 18081 10 "$GOOD" "$SILENT"
bg web silent-then-good-timeout-10 18081 10 "$SILENT" "$GOOD"
bg web cert-3s-twice-timeout-10 18081 10 "$CERT3" "$CERT3"
bg web cert-1.5s-three-times 18081 - "$CERT15" "$CERT15" "$CERT15"
bg web cert-1.5s-four-times 18081 - "$CERT15" "$CERT15" "$CERT15" "$CERT15"
bg web bad-stamp 18081 - "sdns://AAAA"
bg cli good "@$GOOD"
bg cli silent "@$SILENT"
bg cli silent-timeout-8 "@$SILENT" --timeout 8s
bg cli cert-3s-query-3s "@$BOTH3"
bg cli cert-3s-query-3s-timeout-4 "@$BOTH3" --timeout 4s
bg cli query-silent-timeout-2 "@$NOQUERY" --timeout 2s
wait "${P[@]}"
cat "$T"/o.*
kill "$W1" "$W2" "$SRV"

# Mutants, on the side that has the fix.
names="handler-passes-no-context no-cap unset-timeout-not-read timeout-ignored handler-passes-the-request-context"
if grep -q certClient pkg/resolvers/dnscrypt.go; then
  cp pkg/resolvers/dnscrypt.go "$T/d.go"; cp web/handlers.go "$T/h.go"
  mutant() {
    cp "$T/d.go" pkg/resolvers/dnscrypt.go; cp "$T/h.go" web/handlers.go; sed -i "$3" "$2"
    if cmp -s "$T/d.go" pkg/resolvers/dnscrypt.go && cmp -s "$T/h.go" web/handlers.go; then printf 'mutant %s\tNOT APPLIED\n' "$1"; return; fi
    printf 'mutant %s\tfails: %s\n' "$1" "$(go test -count=3 -run TestHandleLookupDNSCryptDeadline ./web 2>&1 | grep -E -- '--- FAIL|build failed' | sed -E 's/ \([0-9.]+s\)//; s/^ *--- FAIL: //' | grep -E '/|build' | sort | uniq -c | tr '\n' ';' | tr -s ' ')"
  }
  D=pkg/resolvers/dnscrypt.go
  mutant handler-passes-no-context web/handlers.go 's/LoadResolversContext(ctx, /LoadResolversContext(context.Background(), /'
  mutant no-cap $D 's/certClient.Timeout = min(.*/_, _ = deadline, cmp.Or(0)/'
  mutant unset-timeout-not-read $D 's/cmp.Or(certClient.Timeout, 2\*time.Second)/cmp.Or(certClient.Timeout)/'
  mutant timeout-ignored $D 's/min(cmp.Or(certClient.Timeout, 2\*time.Second), time.Until(deadline))/cmp.Or(time.Until(deadline))/'
  mutant handler-passes-the-request-context web/handlers.go 's/LoadResolversContext(ctx, /LoadResolversContext(r.Context(), /'
  cp "$T/d.go" pkg/resolvers/dnscrypt.go; cp "$T/h.go" web/handlers.go
else
  for m in $names; do printf 'mutant %s\tno fix on this side\n' "$m"; done
fi
rm -rf pc_srv
