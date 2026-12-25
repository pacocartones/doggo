#!/bin/bash
# The page in headless Chrome (chromedriver, no install) against the real server, and a local DNS server that logs the subnet.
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
"${CHROMEWEBDRIVER:-/usr/bin}/chromedriver" --port=9515 >$W/cd.log 2>&1 & C=$!
trap 'kill $D $S $C 2>/dev/null' EXIT
cat > $W/page.py <<'PY'
import json, sys, time, urllib.request
W = sys.argv[1]
def call(url, body=None, method=None):
    r = urllib.request.Request(url, None if body is None else json.dumps(body).encode(),
                               {"Content-Type": "application/json"}, method=method)
    try:
        with urllib.request.urlopen(r, timeout=30) as x:
            return x.status, json.loads(x.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read())
base = None
for _ in range(50):
    for p in (8099, 8080):
        try:
            urllib.request.urlopen(f"http://127.0.0.1:{p}/api/", timeout=2).read(); base = f"http://127.0.0.1:{p}"; break
        except OSError: pass
    if base: break
    time.sleep(0.2)
for _ in range(50):
    try: call("http://127.0.0.1:9515/status"); break
    except OSError: time.sleep(0.2)
def sent():
    try: s = open(W + "/log").read().split()
    except FileNotFoundError: s = []
    open(W + "/log", "w").close()
    return ",".join(s) or "nothing"
def api(label, body):
    sent()
    code, out = call(base + "/api/lookup/", body)
    print(f"api: {label}\t{code} sent={sent()} {out.get('message', '')}", flush=True)
q = {"query": ["example.test."], "type": ["A"], "nameservers": ["127.0.0.1:5399"]}
api("ecs missing", q)
api("ecs null", {**q, "ecs": None})
api("ecs empty", {**q, "ecs": ""})
api("ecs one space", {**q, "ecs": " "})
api("ecs true", {**q, "ecs": True})
api("ecs a list", {**q, "ecs": ["192.0.2.0/24"]})
api("ecs prefix with a plus sign", {**q, "ecs": "192.0.2.0/+24"})
api("ecs space after the slash", {**q, "ecs": "192.0.2.0/ 24"})
api("ecs in upper case key, invalid", {**q, "ECS": "foo"})
api("ecs quotes and tags", {**q, "ecs": '"<b>x</b>'})
api("ecs invalid, no query", {"ecs": "foo"})
api("ecs invalid, invalid type", {**q, "type": ["NOPE"], "ecs": "foo"})
api("invalid type alone", {**q, "type": ["NOPE"]})
api("ecs invalid, three names", {**q, "query": ["a.test.", "b.test.", "c.test."], "ecs": "foo"})
D = "http://127.0.0.1:9515/session"
code, s = call(D, {"capabilities": {"alwaysMatch": {"browserName": "chrome", "goog:chromeOptions": {
    "args": ["--headless=new", "--no-sandbox", "--disable-gpu"]}}}})
if code != 200:
    print("page\tno browser:", str(s)[:200]); sys.exit()
sid = D + "/" + s["value"]["sessionId"]
def js(code, *args):
    return call(sid + "/execute/sync", {"script": code, "args": list(args)})[1]["value"]
def page(label, ecs, then=None):
    call(sid + "/url", {"url": base + "/"})
    out = []
    for v in ([ecs] if then is None else [ecs, then]):
        # The server that the page asks is pointed at the local one, so that nothing leaves the runner.
        js("""const f = window.__f || (window.__f = window.fetch);
              window.fetch = (u, o) => { const b = JSON.parse(o.body); b.nameservers = ['127.0.0.1:5399'];
                window.__ecs = JSON.stringify(b.ecs) || 'no field'; return f(u, {...o, body: JSON.stringify(b)}); };
              document.querySelector('#domain').value = 'example.test.';""")
        el = call(sid + "/element", {"using": "css selector", "value": "#ecs"})[1]["value"]
        if isinstance(el, dict) and "error" not in el:
            js("const e = document.querySelector('#ecs'); const d = e.closest('details'); if (d) d.open = true; e.value = arguments[0];", v)
        sent()
        js("document.querySelector('#form').requestSubmit();")
        for _ in range(60):
            time.sleep(0.1)
            if not js("return document.querySelector('button[type=submit]').disabled"): break
        time.sleep(0.2)
        r = js("""const v = (s) => { const e = document.querySelector(s); return !!e && getComputedStyle(e).display !== 'none'; };
                  const m = document.querySelector('#message'), b = document.querySelector('button[type=submit]');
                  return {ecs: window.__ecs, message: v('#message') ? m.innerText : 'none', results: v('#results'),
                          above: m.getBoundingClientRect().bottom <= b.getBoundingClientRect().top, disabled: b.disabled};""")
        out.append(f"field={r['ecs']} sent={sent()} message={r['message']} above_button={r['above']} "
                   f"results_shown={r['results']} button_disabled={r['disabled']}")
    print(f"page: {label}\t" + " || then ".join(out), flush=True)
page("ecs left empty", "")
page("ecs 192.0.2.0/24", "192.0.2.0/24")
page("ecs with a space at the end", "192.0.2.0/24 ")
page("ecs 192.0.2.0", "192.0.2.0")
page("ecs 192.0.2.0/33", "192.0.2.0/33")
page("ecs with a tag", "<b>x</b>/24")
page("invalid, then corrected", "192.0.2.0", "192.0.2.0/24")
page("valid, then invalid", "192.0.2.0/24", "192.0.2.0")
call(sid, method="DELETE")
PY
timeout 200 python3 $W/page.py $W 2>&1 | grep -v '^Traceback\|^  '
