# Scholarly article tools for AI agents, in Azure API Management

Give your AI agents trustworthy article lookups (identify an article, flag retractions, find a free legal copy, check your library's access) as a **remote MCP server published by Azure API Management**. No code to host: API Management runs the [Model Context Protocol](https://modelcontextprotocol.io/) and calls the public APIs.

```mermaid
flowchart LR
  A["AI agents<br/>Agent Framework, Foundry, Copilot, ..."] -- "MCP + Entra ID token" --> M
  subgraph APIM["Azure API Management"]
    M["MCP server<br/>library-tools"] --> R["REST API<br/>library-sources<br/>token check, strip caller token,<br/>trim responses"]
  end
  R --> C["Crossref"]
  R --> P["PubMed (NCBI)"]
  R --> U["Unpaywall"]
  R -. "optional" .-> E["EBSCO LinkIQ"]
```

| MCP tool | Source | What the agent gets |
|---|---|---|
| `crossref_get_work` | Crossref | Article by DOI: title, journal, first authors, year, ISSN, **retraction and correction notices** (includes Retraction Watch) |
| `crossref_search` | Crossref | Up to 3 articles matching a typed citation |
| `pubmed_search` | PubMed | Up to 3 PubMed IDs for a topic or citation |
| `pubmed_summary` | PubMed | Record by PubMed ID, with its DOI and **"Retracted Publication"** flag |
| `unpaywall_get` | Unpaywall | A **free legal copy** (URL, version, licence), or none |
| `ebsco_check_access` (optional) | EBSCO LinkIQ | **Your library's full-text access** (needs an EBSCO Full Text Finder profile) |

All tools only read. Exposing a REST API as an MCP server works on every API Management tier, classic and v2 ([docs](https://learn.microsoft.com/azure/api-management/export-rest-mcp-server)).

## Before you start

1. **An Entra app registration** for the tools (for example "Library tools"), with an app role **`Tools.Read`** assigned to each agent's managed identity. Agents get tokens for it.
2. **Outbound HTTPS** from API Management to `api.crossref.org`, `eutils.ncbi.nlm.nih.gov`, `api.unpaywall.org` (and `api.ebsco.io` for EBSCO).
3. If diagnostic logging is set at the **All APIs** scope, set **Frontend response payload bytes to 0**. Logging response bodies breaks MCP streaming.

## Set it up

**With Bicep:** fill in `infra/main.bicepparam` (API Management name, tools app ID, role, contact email), then:

```bash
az deployment group create -g <apim-resource-group> -f infra/main.bicep -p infra/main.bicepparam
```

**In the portal:** follow [docs/portal-setup.md](docs/portal-setup.md). Every policy is there to copy and paste.

## Test

```bash
python3 scripts/test_tools.py https://<apim-gateway>/library-tools/mcp api://<tools-app-id>/.default
```

It signs in with your `az login` account, lists the tools, calls each one with real articles (a retracted paper, a citation, a PubMed ID, free copy and no free copy), and checks that a call without a token is refused. The portal guide has the same tests as a table for the API Management **Test** tab.

## What we learned building it

- **API Management forwards the caller's token to the backend by default.** The policy checks it, then removes `Authorization` before calling the outside APIs. Otherwise Crossref refuses every call, and the agent's token leaks to third parties.
- **The REST API checks the token too.** It's reachable on its own, so the MCP checks alone aren't enough.
- **Trim responses in the REST API's outbound policy, never in the MCP server's policy.** A Crossref record drops from about 10,000 tokens to about 450. Reading the body in the MCP server's policy breaks streaming.
- Keep `<backend><base /></backend>` in the REST API policy; a custom `forward-request` there stopped the API-level policy from applying in our tests.
- These are low-level tools: the agent chains them (identify, then retraction, then free copy, then access). Test your agent's answers end to end, especially retractions and what it passes between tools.

## Status

Tested end to end in December 2026 on API Management Basic v2: the MCP protocol, all five public tools, token checks, and response trimming. The optional EBSCO LinkIQ tool follows EBSCO's documentation but hasn't been run against a real profile yet.

## License

[MIT](LICENSE)
