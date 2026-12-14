"""Test the library tools on the API Management MCP server, the way an agent calls them.

Signs in with your Azure CLI account (az login) for the tools app, then: initialize, list the
tools, call each one with a real article, and check a call without a token is refused.

Usage:  python3 test_tools.py <mcp-url> <token-scope>
  e.g.  python3 test_tools.py https://<apim>.azure-api.net/library-tools/mcp api://<tools-app-id>/.default
"""
import json, subprocess, sys, urllib.request

URL = sys.argv[1]
SCOPE = sys.argv[2]


def token() -> str:
    return subprocess.check_output(["az", "account", "get-access-token", "--scope", SCOPE,
                                    "--query", "accessToken", "-o", "tsv"], text=True).strip()


TOKEN = token()
ids = iter(range(1, 100))


def rpc(method: str, params: dict | None = None) -> dict:
    body = {"jsonrpc": "2.0", "id": next(ids), "method": method, "params": params or {}}
    req = urllib.request.Request(URL, json.dumps(body).encode(), {
        "Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream"})
    raw = urllib.request.urlopen(req, timeout=60).read().decode()
    data = [l[5:].strip() for l in raw.splitlines() if l.startswith("data:")]
    return json.loads(data[-1] if data else raw)


def call(name: str, **args) -> dict:
    result = rpc("tools/call", {"name": name, "arguments": args})["result"]
    return json.loads("".join(c.get("text", "") for c in result["content"]))


info = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                          "clientInfo": {"name": "demo", "version": "1"}})["result"]
print(f"Connected to {info['serverInfo']['name']} (MCP {info['protocolVersion']})\n")
print("Tools:")
for t in rpc("tools/list")["result"]["tools"]:
    print(f"  - {t['name']}: {t['description'][:90]}…")

print("\n1. A citation, no DOI → crossref_search")
for it in call("crossref_search", citation="Coronary flow velocity reserve women angina iPOWER 2020")["items"]:
    print(f"   {it['DOI']}  {it['title'][0][:70]}")

print("\n2. A retracted paper → crossref_get_work")
m = call("crossref_get_work", doi="10.1016/S0140-6736(97)11096-0")["message"]
print(f"   {m['title'][0][:70]}… ({m['container-title'][0]})")
print(f"   notices: {[u['type'] for u in m.get('updated-by', [])]}  ← retraction flagged")

print("\n3. A PubMed ID → pubmed_summary")
s = call("pubmed_summary", id="33301246")["result"]["33301246"]
print(f"   {s['title'][:70]}  DOI {[a['value'] for a in s['articleids'] if a['idtype'] == 'doi'][0]}")

print("\n4. A topic → pubmed_search")
print(f"   PMIDs: {call('pubmed_search', term='BNT162b2 vaccine efficacy')['esearchresult']['idlist']}")

print("\n5. A free legal copy → unpaywall_get")
for doi in ("10.1056/NEJMoa2034577", "10.1093/eurheartj/ehaa944"):
    best = call("unpaywall_get", doi=doi).get("best_oa_location")
    print(f"   {doi}: {best['url'] + ' (' + best['version'] + ')' if best else 'no free copy'}")

tool_names = {t["name"] for t in rpc("tools/list")["result"]["tools"]}
if "ebsco_check_access" in tool_names:
    print("\n5b. The library's access → ebsco_check_access")
    for ident in ("10.1056/NEJMoa2034577", "33301246", "10.9999/does-not-exist"):
        r = call("ebsco_check_access", identifier=ident)
        if "error" in r:
            print(f"   {ident}: {r['error']}")
        else:
            print(f"   {ident}: recognised={r['recognised']}  {r.get('journal')}  links={[l['category'] for l in r['links']]}")

print("\n6. Security: a call without a token")
try:
    urllib.request.urlopen(urllib.request.Request(URL, b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}',
                                                  {"Content-Type": "application/json"}), timeout=30)
except urllib.error.HTTPError as e:
    print(f"   refused: HTTP {e.code}")
