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
| `ebsco_check_access` (optional) | EBSCO LinkIQ | **Your library's access**, from a DOI or PubMed ID: full-text and document-delivery links, and whether EBSCO recognised the article (needs an EBSCO Full Text Finder subscription) |

All tools only read. Exposing a REST API as an MCP server works on every API Management tier, classic and v2 ([docs](https://learn.microsoft.com/azure/api-management/export-rest-mcp-server)).

## Before you start

1. **An Entra app registration** for the tools (for example "Library tools"), with an app role **`Tools.Read`** (allowed for applications and users) assigned to each agent's managed identity. Agents get tokens for it. To run the test script as yourself, assign the role to yourself too, and add a delegated scope with the Azure CLI (`04b07795-8ddb-461a-bbee-02f9e1bf7b46`) as a pre-authorised client.
2. **Outbound HTTPS** from API Management to `api.crossref.org`, `eutils.ncbi.nlm.nih.gov`, `api.unpaywall.org` (and `api.ebsco.io` for EBSCO, `sandbox.ebsco.io` to try its sandbox).
3. If diagnostic logging is set at the **All APIs** scope, set **Frontend response payload bytes to 0**. Logging response bodies breaks MCP streaming.
4. **For EBSCO with a password:** the password as a Key Vault secret, and API Management's managed identity given **Key Vault Secrets User** on the vault. API Management is a trusted Microsoft service, so it reaches a vault with public access disabled. Right after the role assignment, the first deployment can fail on the `linkiq-password` named value; run it again a few minutes later.

**Testing first?** EBSCO has a [sandbox](https://developer.ebsco.com/knowledge-services/docs/linkiq-environment) (`linkiqBaseUrl = 'https://sandbox.ebsco.io'`). Like production, it needs a Full Text Finder profile: use yours, or ask EBSCO for a sandbox profile. With `enableLinkIQ = true`, the test script checks `ebsco_check_access` too.

## Set it up

**With Bicep:** fill in `infra/main.bicepparam` (API Management name, tools app ID, role, contact email), then:

```bash
az deployment group create -g <apim-resource-group> -f infra/main.bicep -p infra/main.bicepparam
```

**In the portal:** follow [docs/portal-setup.md](docs/portal-setup.md). Every policy is there to copy and paste.

## Test

```bash
# With an Entra token (your az login account)
python3 scripts/test_tools.py https://<apim-gateway>/library-tools/mcp api://<tools-app-id>/.default

# Or with an API Management subscription key
APIM_SUBSCRIPTION_KEY=<key> python3 scripts/test_tools.py https://<apim-gateway>/library-tools/mcp
```

It lists the tools, calls each one with real articles (a retracted paper, a citation, a PubMed ID, free copy and no free copy, and EBSCO when enabled), and checks that a call without credentials is refused. It saves every tool's input schema and sample answer to `mcp-tools-report.json`, for whoever builds the agent. Python 3.10+, no packages to install. The portal guide has the same tests as a table for the API Management **Test** tab.

## Try it: a test bench

[demo/](demo/) is a small chat app for trying the tools end to end: a Microsoft Agent Framework agent calls your MCP server, the UI shows each tool call with its input and output, EBSCO can be switched on and off, and test prompts are ready to copy. It runs locally or on Azure Container Apps behind Microsoft Entra sign-in.

## What we learned building it

- **API Management forwards the caller's token to the backend by default.** The policy checks it, then removes `Authorization` before calling the outside APIs. Otherwise Crossref refuses every call, and the agent's token leaks to third parties.
- **The REST API checks the token too.** It's reachable on its own, so the MCP checks alone aren't enough.
- **Trim responses in the REST API's outbound policy, never in the MCP server's policy.** A Crossref record drops from about 10,000 tokens to about 450. Reading the body in the MCP server's policy breaks streaming.
- Keep `<backend><base /></backend>` in the REST API policy; a custom `forward-request` there stopped the API-level policy from applying in our tests.
- These are low-level tools: the agent chains them (identify, then retraction, then free copy, then access). Test your agent's answers end to end, especially retractions. Agents and apps can also call the REST API directly (output `restUrl`), for checks that must run in code.
- **PubMed allows 3 requests a second per address without an NCBI API key**, and all calls come from API Management's address. If volume grows, add an `api_key` query parameter to the two PubMed operations.
- **EBSCO LinkIQ needs only a DOI or PubMed ID.** It finds the journal, ISSN and dates itself, so the agent doesn't have to pass them.
- **A link from LinkIQ isn't always proof of access.** For an article it can't identify, a profile can still return a catch-all "full text" link. The tool reports `recognised`; treat links as unreliable when it's false.
- **EBSCO's error messages name the customer profile.** The tool replaces them with a short, neutral message: password refused (401), network address not allowed (403), too many requests (429), or unavailable.

## Status

Tested end to end in December 2026 on API Management Basic v2, and used by a full agent (Microsoft Agent Framework on Azure Container Apps, with a managed identity) that passes its live evaluation scenarios:
- the MCP protocol, all five public tools, token checks and response trimming;
- `ebsco_check_access` against EBSCO's sandbox: a DOI and a PubMed ID resolve, an unknown DOI comes back `recognised: false`, the password header reaches EBSCO (a wrong one is refused), and errors are neutral.

Still to test with a real library profile: that the links match the library's holdings, the real password, and whether EBSCO needs your outbound IP allow-listed (it answers 403 if so).

## License

[MIT](LICENSE)
