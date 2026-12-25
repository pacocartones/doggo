#!/usr/bin/env bash
# Runs the built CLI and web server with -A against a local resolver, on one checkout.
set -u
T=$(mktemp -d)
mkdir -p pc_srv
cat > pc_srv/main.go <<'GO'
package main

import (
	"net"
	"strings"

	"github.com/miekg/dns"
)

// 127.0.0.1: the system resolver. 127.0.0.2: server of the zones. 127.0.0.3: server of the parent, "test.".
func rr(s string) dns.RR {
	r, err := dns.NewRR(s)
	if err != nil {
		panic(err)
	}
	return r
}

func recursive(w dns.ResponseWriter, q *dns.Msg) {
	m := new(dns.Msg)
	m.SetReply(q)
	name, typ := strings.ToLower(q.Question[0].Name), q.Question[0].Qtype
	labels := dns.SplitDomainName(name)
	kind, apex := "", "test."
	if len(labels) >= 2 {
		kind = labels[len(labels)-2]
		apex = kind + ".test."
	}
	soa := func(z string) dns.RR { return rr(z + " 60 IN SOA ns." + z + " h." + z + " 1 2 3 4 5") }
	switch {
	case typ == dns.TypeA && name == "ns.child.test.":
		m.Answer = append(m.Answer, rr(name+" 60 IN A 127.0.0.2"))
	case typ == dns.TypeA && name == "ns.parent.test.":
		m.Answer = append(m.Answer, rr(name+" 60 IN A 127.0.0.3"))
	case typ == dns.TypeSOA && name == "test.":
		m.Answer = append(m.Answer, soa("test."))
	case typ == dns.TypeSOA:
		bad := kind
		if strings.HasPrefix(name, "sub.") {
			// Only the name below the zone fails.
			bad = strings.TrimPrefix(kind, "sub")
		} else if strings.HasPrefix(kind, "sub") {
			bad = ""
		}
		switch bad {
		case "drop":
			return
		case "malformed":
			_, _ = w.Write([]byte("bad"))
			return
		case "servfail":
			m.Rcode = dns.RcodeServerFailure
		case "refused":
			m.Rcode = dns.RcodeRefused
		case "notimp":
			m.Rcode = dns.RcodeNotImplemented
		case "trunc":
			m.Truncated = true
		case "truncsoa":
			m.Truncated = true
			m.Answer = append(m.Answer, soa(apex))
		case "nodata":
		case "nxdomain":
			m.Rcode = dns.RcodeNameError
		case "nxsoa":
			m.Rcode = dns.RcodeNameError
			m.Ns = append(m.Ns, soa("test."))
		default:
			if name == apex {
				m.Answer = append(m.Answer, soa(apex))
			} else {
				m.Ns = append(m.Ns, soa(apex))
			}
		}
	case typ == dns.TypeNS && name == "test.":
		m.Answer = append(m.Answer, rr("test. 60 IN NS ns.parent.test."))
	case typ == dns.TypeNS && kind == "nsdrop":
		return
	case typ == dns.TypeNS && kind == "nsservfail":
		m.Rcode = dns.RcodeServerFailure
	case typ == dns.TypeNS:
		m.Answer = append(m.Answer, rr(apex+" 60 IN NS ns.child.test."))
	}
	_ = w.WriteMsg(m)
}

func child(w dns.ResponseWriter, q *dns.Msg) {
	m := new(dns.Msg)
	m.SetReply(q)
	m.Authoritative = true
	if q.Question[0].Qtype == dns.TypeA {
		m.Answer = append(m.Answer, rr(q.Question[0].Name+" 60 IN A 192.0.2.10"))
	}
	_ = w.WriteMsg(m)
}

// The parent answers with a referral and its glue, as a TLD server does.
func parent(w dns.ResponseWriter, q *dns.Msg) {
	m := new(dns.Msg)
	m.SetReply(q)
	m.Ns = append(m.Ns, rr("child.test. 60 IN NS ns.child.test."))
	m.Extra = append(m.Extra, rr("ns.child.test. 60 IN A 127.0.0.2"))
	_ = w.WriteMsg(m)
}

func main() {
	for ip, h := range map[string]dns.HandlerFunc{"127.0.0.1": recursive, "127.0.0.2": child, "127.0.0.3": parent} {
		pc, err := net.ListenPacket("udp", ip+":53")
		if err != nil {
			panic(err)
		}
		go func() { panic((&dns.Server{PacketConn: pc, Handler: h}).ActivateAndServe()) }()
	}
	select {}
}
GO
go build -o "$T/srv" ./pc_srv && go build -o "$T/doggo" ./cmd/doggo && go build -o "$T/web" ./web || { echo "build	failed"; exit 1; }

sudo cp -L /etc/resolv.conf "$T/resolv.bak"
sudo "$T/srv" & SRV=$!
echo "nameserver 127.0.0.1" > "$T/resolv.new"
sudo rm -f /etc/resolv.conf && sudo cp "$T/resolv.new" /etc/resolv.conf
printf '[server]\naddress = "127.0.0.1:18080"\nread_timeout=20000\nwrite_timeout=20000\nkeepalive_timeout=5000\n' > "$T/web.toml"
"$T/web" --config "$T/web.toml" > "$T/web.log" 2>&1 & WEB=$!
sleep 1

# What the user sees: exit code, the address and server printed, the error text (ports masked).
cli() {
  local name=$1; shift
  local out code
  out=$(timeout 40 "$T/doggo" --color=false "$@" 2>&1); code=$?
  printf '%s\t%s\n' "cli $name" "exit $code; $(echo "$out" | tr '\n' ' ' | sed -E 's/time=[^ ]+ //g; s/:[0-9]{5}/:PORT/g; s/[0-9.]+(µs|ms)/RTT/g; s/ +/ /g' | cut -c1-420)" > "$T/out.$name"
}
web() {
  local name=$1 body=$2 code
  code=$(curl -s -m 40 -o "$T/body.$name" -w '%{http_code}' -d "$body" http://127.0.0.1:18080/api/lookup/)
  printf '%s\t%s\n' "web $name" "HTTP $code; 192.0.2.10: $(grep -c 192.0.2.10 "$T/body.$name"); names the NS or SOA query: $(grep -cE 'failed to query (NS|SOA)' "$T/body.$name")" > "$T/out.web-$name"
}
P=()
bg() { "$@" & P+=($!); }
bg cli ok -A ok.test
bg cli ok-www -A www.ok.test
bg cli ok-fqdn-MX-A -A MX A ok.test.
bg cli ok-json -A ok.test --json --short
for k in drop malformed servfail refused notimp trunc truncsoa nodata nxdomain nxsoa; do
  bg cli "$k-apex" -A "$k.test"
  bg cli "$k-www" -A "www.$k.test"
done
# The zone answers its SOA query; only the query for the name below it fails.
for k in drop malformed servfail refused trunc nodata nxdomain; do bg cli "$k-only-below" -A "sub.sub$k.test"; done
bg cli nsdrop -A nsdrop.test
bg cli nsservfail -A nsservfail.test
bg cli explicit-server -A drop.test @127.0.0.2
bg cli no-A drop.test
bg cli drop-debug -A drop.test --debug
bg web ok '{"query":["ok.test"],"type":["A"],"authoritative":true}'
bg web drop '{"query":["drop.test"],"type":["A"],"authoritative":true}'
bg web servfail '{"query":["servfail.test"],"type":["A"],"authoritative":true}'
bg web nsdrop '{"query":["nsdrop.test"],"type":["A"],"authoritative":true}'
wait "${P[@]}"
sort "$T"/out.*

kill "$WEB"
sudo pkill -P "$SRV" 2>/dev/null; sudo kill "$SRV" 2>/dev/null
sudo cp "$T/resolv.bak" /etc/resolv.conf

# Mutants, on the side that has the fix.
F=internal/app/nameservers.go
if grep -q 'SOA query failed' "$F"; then
  cp "$F" "$T/orig.go"
  mutant() {
    cp "$T/orig.go" "$F"; sed -i "$2" "$F"
    if cmp -s "$T/orig.go" "$F"; then printf 'mutant %s\tNOT APPLIED\n' "$1"; return; fi
    printf 'mutant %s\tfails: %s\n' "$1" "$(go test -count=10 -run 'TestClosestZoneFailedSOAQuery|TestZoneNameserversFailedQuery' ./internal/app 2>&1 | grep -E '^ *--- FAIL|build failed' | sed -E 's/ \([0-9.]+s\)//; s/^ *--- FAIL: //' | grep -E '/|Zone.*Failed.*Query$|build' | sort | uniq -c | tr '\n' ';' | tr -s ' ')"
  }
  mutant no-truncated-check 's/if r.Truncated || (/if (/'
  mutant no-rcode-check 's/if r.Truncated || (.*) {$/if r.Truncated {/'
  mutant nxdomain-not-exempt 's/ \&\& r.Rcode != dns.RcodeNameError//'
  mutant transport-error-walks-up '/^\t\tif err != nil {$/{N;/SOA query failed/s/err != nil/err != nil \&\& r != nil/}'
  mutant names-the-typed-name 's/SOA records for %q", strings.TrimSuffix(candidate/SOA records for %q", strings.TrimSuffix(domain/'
  mutant ns-error-with-cause 's/failed to query NS records for zone %q", strings.TrimSuffix(zone, "."))$/failed to query NS records for zone %q: %w", strings.TrimSuffix(zone, "."), err)/'
  cp "$T/orig.go" "$F"
else
  for m in no-truncated-check no-rcode-check nxdomain-not-exempt transport-error-walks-up names-the-typed-name ns-error-with-cause; do
    printf 'mutant %s\tno fix on this side\n' "$m"
  done
fi
rm -rf pc_srv
