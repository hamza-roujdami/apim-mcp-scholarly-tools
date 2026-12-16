"""Test the library tools on the API Management MCP server, the way an agent calls them.

Initializes, lists the tools, calls each one with a real article, checks that a call without
credentials is refused, and saves every tool's input schema and a sample answer to
mcp-tools-report.json, for whoever builds the agent.

Sign in with either:
  - an Entra token: your Azure CLI account (az login) gets one for the tools app scope;
  - an API Management subscription key: set APIM_SUBSCRIPTION_KEY and leave out the scope.

Usage:  python3 test_tools.py <mcp-url> <token-scope>
        APIM_SUBSCRIPTION_KEY=<key> python3 test_tools.py <mcp-url>
  e.g.  python3 test_tools.py https://<apim>.azure-api.net/library-tools/mcp api://<tools-app-id>/.default
"""
import json, os, subprocess, sys, urllib.error, urllib.request

URL = sys.argv[1]
SCOPE = sys.argv[2] if len(sys.argv) > 2 else None
KEY = os.environ.get("APIM_SUBSCRIPTION_KEY")
REPORT = "mcp-tools-report.json"

if KEY:
    AUTH = {"Ocp-Apim-Subscription-Key": KEY}
elif SCOPE:
    token = subprocess.check_output(["az", "account", "get-access-token", "--scope", SCOPE,
                                     "--query", "accessToken", "-o", "tsv"], text=True).strip()
    AUTH = {"Authorization": f"Bearer {token}"}
else:
    sys.exit("Give a token scope, or set APIM_SUBSCRIPTION_KEY.")

ids = iter(range(1, 1000))
report = {"server": URL, "tools": [], "samples": []}


def rpc(method: str, params: dict | None = None) -> dict:
    body = {"jsonrpc": "2.0", "id": next(ids), "method": method, "params": params or {}}
    req = urllib.request.Request(URL, json.dumps(body).encode(), {
        **AUTH, "Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
    raw = urllib.request.urlopen(req, timeout=60).read().decode()
    data = [l[5:].strip() for l in raw.splitlines() if l.startswith("data:")]
    return json.loads(data[-1] if data else raw)


def call(name: str, **args) -> dict:
    result = rpc("tools/call", {"name": name, "arguments": args})["result"]
    text = "".join(c.get("text", "") for c in result["content"])
    try:
        answer = json.loads(text)
    except json.JSONDecodeError:
        answer = {"text": text}
    report["samples"].append({"tool": name, "input": args, "output": answer})
    return answer


def step(title: str, run) -> None:
    print(f"\n{title}")
    try:
        run()
    except Exception as error:
        print(f"   FAILED: {type(error).__name__}: {error}")


try:
    info = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                              "clientInfo": {"name": "test_tools", "version": "1"}})["result"]
except urllib.error.HTTPError as e:
    sys.exit(f"The MCP server refused the connection: HTTP {e.code}. Check the URL and the key or token.")
print(f"Connected to {info['serverInfo']['name']} (MCP {info['protocolVersion']})\n")
tools = rpc("tools/list")["result"]["tools"]
report["tools"] = [{k: t.get(k) for k in ("name", "description", "inputSchema")} for t in tools]
print("Tools:")
for t in tools:
    print(f"  - {t['name']}: {t['description'][:90]}…")
names = {t["name"] for t in tools}


def citation():
    for it in call("crossref_search", citation="Coronary flow velocity reserve women angina iPOWER 2020")["items"]:
        print(f"   {it['DOI']}  {it['title'][0][:70]}")


def retracted():
    m = call("crossref_get_work", doi="10.1016/S0140-6736(97)11096-0")["message"]
    print(f"   {m['title'][0][:70]}… ({m['container-title'][0]})")
    print(f"   notices: {[u['type'] for u in m.get('updated-by', [])]}  ← retraction flagged")


def pubmed_id():
    s = call("pubmed_summary", id="33301246")["result"]["33301246"]
    print(f"   {s['title'][:70]}  DOI {[a['value'] for a in s['articleids'] if a['idtype'] == 'doi'][0]}")


def topic():
    print(f"   PMIDs: {call('pubmed_search', term='BNT162b2 vaccine efficacy')['esearchresult']['idlist']}")


def free_copy():
    for doi in ("10.1056/NEJMoa2034577", "10.1093/eurheartj/ehaa944"):
        best = call("unpaywall_get", doi=doi).get("best_oa_location")
        print(f"   {doi}: {best['url'] + ' (' + best['version'] + ')' if best else 'no free copy'}")


def ebsco():
    for ident in ("10.1056/NEJMoa2034577", "33301246", "10.9999/does-not-exist"):
        r = call("ebsco_check_access", identifier=ident)
        if "error" in r:
            print(f"   {ident}: {r['error']}")
        else:
            print(f"   {ident}: recognised={r['recognised']}  {r.get('journal')}  links={[l['category'] for l in r['links']]}")


def refused():
    try:
        urllib.request.urlopen(urllib.request.Request(URL, b'{"jsonrpc":"2.0","id":1,"method":"tools/list"}',
                                                      {"Content-Type": "application/json"}), timeout=30)
        print("   NOT refused: the server answered without credentials")
    except urllib.error.HTTPError as e:
        print(f"   refused: HTTP {e.code}")


step("1. A citation, no DOI → crossref_search", citation)
step("2. A retracted paper → crossref_get_work", retracted)
step("3. A PubMed ID → pubmed_summary", pubmed_id)
step("4. A topic → pubmed_search", topic)
step("5. A free legal copy → unpaywall_get", free_copy)
if "ebsco_check_access" in names:
    step("5b. The library's access → ebsco_check_access", ebsco)
step("6. Security: a call without credentials", refused)

with open(REPORT, "w") as f:
    json.dump(report, f, indent=2)
print(f"\nSaved the tools' input schemas and sample answers to {REPORT}")
