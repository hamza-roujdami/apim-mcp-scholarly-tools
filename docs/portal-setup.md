# Portal setup: scholarly article tools as an MCP server in API Management

Publishes Crossref, PubMed and Unpaywall (and later EBSCO LinkIQ) in your existing Azure API Management as a **remote MCP server** for AI agents. Portal only, no code to deploy. Every policy below is copied from a working, tested setup.

**Replace these placeholders everywhere before pasting:**

| Placeholder | Value |
|---|---|
| `{TENANT-ID}` | Your Microsoft Entra tenant ID |
| `{TOOLS-APP-ID}` | Application (client) ID of the "Library tools" app registration (step 1) |
| `{LIBRARY-EMAIL}` | The library's contact email (Crossref, NCBI and Unpaywall ask for one) |

---

## Step 1. Entra ID: the "Library tools" app registration

1. **Entra ID → App registrations → New registration:**
   - name **Library tools**;
   - single tenant;
   - no redirect URI.
2. **Expose an API → Application ID URI → Set** (accept `api://<app-id>`).
3. **App roles → Create app role:**
   - display name **Tools.Read**, value **`Tools.Read`**;
   - allowed member types **Applications** (add **Users** if people will test it).
4. **Enterprise applications → Library tools → Users and groups:** assign **Tools.Read** to each agent's managed identity, and to testers. For a managed identity, use `New-MgServicePrincipalAppRoleAssignment` or `az rest` (Microsoft Graph); the portal can't assign app roles to managed identities.
5. Copy the **Application (client) ID**: that's `{TOOLS-APP-ID}`.

## Step 2. Network and diagnostics (platform team)

- **Outbound from API Management** (through your firewall), HTTPS 443:
  - `api.crossref.org`
  - `eutils.ncbi.nlm.nih.gov`
  - `api.unpaywall.org`
  - `api.ebsco.io` (EBSCO may need your firewall's public IP on its allow-list), and `sandbox.ebsco.io` to try its sandbox
- **API Management → APIs → All APIs → Settings → Diagnostic logs:** if Application Insights or Azure Monitor logging is on here, set **Frontend → Response → Number of payload bytes to log** to **0**. Logging response bodies breaks MCP.

## Step 3. Create the REST API

**APIs → + Add API → HTTP (Define a new API):**

| Field | Value |
|---|---|
| Display name | `Library article sources` |
| Name | `library-sources` |
| Web service URL | `https://api.crossref.org` (each operation sets its own backend) |
| API URL suffix | `library-sources` |
| Subscription required | **Off** (**Settings** tab). Access is by Entra token |

### 3a. API-level policy (applies to all operations)

**library-sources → All operations → Policies `</>`**. Replace everything with:

```xml
<policies>
	<inbound>
		<base />
		<validate-azure-ad-token tenant-id="{TENANT-ID}" header-name="Authorization" failed-validation-httpcode="401" failed-validation-error-message="Unauthorized.">
			<audiences>
				<audience>{TOOLS-APP-ID}</audience>
				<audience>api://{TOOLS-APP-ID}</audience>
			</audiences>
			<required-claims>
				<claim name="roles" match="any">
					<value>Tools.Read</value>
				</claim>
			</required-claims>
		</validate-azure-ad-token>
		<rate-limit-by-key calls="60" renewal-period="60" counter-key="@(context.Request.Headers.GetValueOrDefault("Authorization","").GetHashCode().ToString())" />
		<set-header name="Authorization" exists-action="delete" />
		<set-header name="Cookie" exists-action="delete" />
		<set-header name="User-Agent" exists-action="override">
			<value>LibraryTools/1.0 (mailto:{LIBRARY-EMAIL})</value>
		</set-header>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
		<set-header name="Set-Cookie" exists-action="delete" />
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

What it does:
- **Checks the caller's Entra token** (tenant, the tools app, the `Tools.Read` role).
- Limits each caller to 60 calls a minute.
- **Removes the caller's token** before calling the outside sites. Without this, Crossref refuses every call, and the token would leak to third parties.
- Keep `<backend><base /></backend>` as is.

## Step 4. Add the operations

For each one: **library-sources → + Add operation**.
- **Frontend:** method **GET** and the URL.
- **Query** tab: add the parameter, tick **Required**, type `string`.
- **Description:** paste the text given. It becomes the tool's description for the AI, so paste it exactly.
- **Save**, then open the operation → **Policies `</>`** and paste its policy.

### 4.1 `crossref_get_work`

| Field | Value |
|---|---|
| Display name | `Get an article by DOI (Crossref)` |
| Name | `crossref_get_work` |
| URL | **GET** `/crossref/work` |
| Query parameter (required) | `doi`: The DOI, for example 10.1056/NEJMoa2034577 |

**Description:**

```text
Get a journal article's record by DOI: title, journal, first authors, year, ISSN. Retraction or correction notices are in message.updated-by (type retraction, withdrawal or expression_of_concern); Crossref includes Retraction Watch data. Returns 404 if the DOI is unknown.
```

**Policy:**

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://api.crossref.org" />
		<rewrite-uri template="@("/works/" + context.Request.Url.Query.GetValueOrDefault("doi", ""))" copy-unmatched-params="false" />
		<set-query-parameter name="mailto" exists-action="override">
			<value>{LIBRARY-EMAIL}</value>
		</set-query-parameter>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
		<choose>
			<when condition="@(context.Response.StatusCode == 200)">
				<set-body>@{ var j = context.Response.Body.As<JObject>(); var m = j["message"] as JObject; if (m != null) { foreach (var k in new[] { "reference", "relation", "license", "link", "funder", "assertion" }) { m.Remove(k); } var a = m["author"] as JArray; if (a != null) { var keep = new JArray(); foreach (var x in a.Take(5)) { keep.Add(new JObject(new JProperty("given", x["given"]), new JProperty("family", x["family"]))); } m["author"] = keep; m["author-count"] = a.Count; } } return j.ToString(Newtonsoft.Json.Formatting.None); }</set-body>
			</when>
		</choose>
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

### 4.2 `crossref_search`

| Field | Value |
|---|---|
| Display name | `Find articles from a citation (Crossref)` |
| Name | `crossref_search` |
| URL | **GET** `/crossref/search` |
| Query parameter (required) | `citation`: The citation text as the person gave it. |

**Description:**

```text
Find up to 3 journal articles matching a free-text citation (authors, title, journal, year). Use when there is no DOI or PubMed ID and PubMed search finds nothing. Returns items, each with DOI, title, container-title (journal), issued (date) and first authors.
```

**Policy:**

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://api.crossref.org" />
		<set-variable name="q" value="@(context.Request.Url.Query.GetValueOrDefault("citation", ""))" />
		<rewrite-uri template="/works" copy-unmatched-params="false" />
		<set-query-parameter name="query.bibliographic" exists-action="override">
			<value>@((string)context.Variables["q"])</value>
		</set-query-parameter>
		<set-query-parameter name="filter" exists-action="override">
			<value>type:journal-article</value>
		</set-query-parameter>
		<set-query-parameter name="rows" exists-action="override">
			<value>3</value>
		</set-query-parameter>
		<set-query-parameter name="mailto" exists-action="override">
			<value>{LIBRARY-EMAIL}</value>
		</set-query-parameter>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
		<choose>
			<when condition="@(context.Response.StatusCode == 200)">
				<set-body>@{ var j = context.Response.Body.As<JObject>(); var items = j["message"]?["items"] as JArray; var slim = new JArray(); if (items != null) { foreach (var it in items) { slim.Add(new JObject(new JProperty("DOI", it["DOI"]), new JProperty("title", it["title"]), new JProperty("container-title", it["container-title"]), new JProperty("issued", it["issued"]), new JProperty("author", new JArray(((it["author"] as JArray) ?? new JArray()).Take(3).Select(x => new JObject(new JProperty("family", x["family"]))))))); } } return new JObject(new JProperty("items", slim)).ToString(Newtonsoft.Json.Formatting.None); }</set-body>
			</when>
		</choose>
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

### 4.3 `pubmed_search`

| Field | Value |
|---|---|
| Display name | `Search PubMed` |
| Name | `pubmed_search` |
| URL | **GET** `/pubmed/search` |
| Query parameter (required) | `term`: Search terms or a citation. |

**Description:**

```text
Search PubMed for up to 3 articles, most relevant first. Returns PubMed IDs in esearchresult.idlist; then call pubmed_summary with them.
```

**Policy:**

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://eutils.ncbi.nlm.nih.gov" />
		<rewrite-uri template="/entrez/eutils/esearch.fcgi" copy-unmatched-params="true" />
		<set-query-parameter name="db" exists-action="override">
			<value>pubmed</value>
		</set-query-parameter>
		<set-query-parameter name="retmode" exists-action="override">
			<value>json</value>
		</set-query-parameter>
		<set-query-parameter name="tool" exists-action="override">
			<value>librarytools</value>
		</set-query-parameter>
		<set-query-parameter name="email" exists-action="override">
			<value>{LIBRARY-EMAIL}</value>
		</set-query-parameter>
		<set-query-parameter name="retmax" exists-action="override">
			<value>3</value>
		</set-query-parameter>
		<set-query-parameter name="sort" exists-action="override">
			<value>relevance</value>
		</set-query-parameter>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

### 4.4 `pubmed_summary`

| Field | Value |
|---|---|
| Display name | `Get articles by PubMed ID` |
| Name | `pubmed_summary` |
| URL | **GET** `/pubmed/summary` |
| Query parameter (required) | `id`: One PubMed ID, or several separated by commas. |

**Description:**

```text
Get PubMed records by PubMed ID: title, journal, authors, year, ISSN, and the DOI in articleids (idtype doi). pubtype contains "Retracted Publication" if the article was retracted.
```

**Policy:**

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://eutils.ncbi.nlm.nih.gov" />
		<rewrite-uri template="/entrez/eutils/esummary.fcgi" copy-unmatched-params="true" />
		<set-query-parameter name="db" exists-action="override">
			<value>pubmed</value>
		</set-query-parameter>
		<set-query-parameter name="retmode" exists-action="override">
			<value>json</value>
		</set-query-parameter>
		<set-query-parameter name="tool" exists-action="override">
			<value>librarytools</value>
		</set-query-parameter>
		<set-query-parameter name="email" exists-action="override">
			<value>{LIBRARY-EMAIL}</value>
		</set-query-parameter>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

### 4.5 `unpaywall_get`

| Field | Value |
|---|---|
| Display name | `Find a free legal copy (Unpaywall)` |
| Name | `unpaywall_get` |
| URL | **GET** `/unpaywall/work` |
| Query parameter (required) | `doi`: The DOI, for example 10.1056/NEJMoa2034577 |

**Description:**

```text
Find a free, legal copy of an article by DOI. best_oa_location gives the url, version (publishedVersion or acceptedVersion), license and host_type; null means no free copy is known.
```

**Policy:**

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://api.unpaywall.org" />
		<rewrite-uri template="@("/v2/" + context.Request.Url.Query.GetValueOrDefault("doi", ""))" copy-unmatched-params="false" />
		<set-query-parameter name="email" exists-action="override">
			<value>{LIBRARY-EMAIL}</value>
		</set-query-parameter>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

## Step 5. Expose the operations as an MCP server

1. **APIs → MCP Servers → + Create MCP server → Expose an API as an MCP server.**
2. **API:** `library-sources`. **Operations:** tick all five (later, also the EBSCO one).
3. **Display name** `Library tools (MCP)`, **Name** `library-tools-mcp`, **Description** `Article identification, retraction status, free copies and library access, for AI agents. Read-only.`
4. **Create.** The **Server URL** column shows the endpoint, for example `https://<apim-gateway>/library-tools-mcp/mcp`.
5. **library-tools-mcp → Policies.** Replace everything with:

```xml
<policies>
	<inbound>
		<base />
		<validate-azure-ad-token tenant-id="{TENANT-ID}" header-name="Authorization" failed-validation-httpcode="401" failed-validation-error-message="Unauthorized.">
			<audiences>
				<audience>{TOOLS-APP-ID}</audience>
				<audience>api://{TOOLS-APP-ID}</audience>
			</audiences>
			<required-claims>
				<claim name="roles" match="any">
					<value>Tools.Read</value>
				</claim>
			</required-claims>
		</validate-azure-ad-token>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

In this policy, **never read or log the response body**: it breaks MCP streaming. All response trimming is done in the operation policies above.

6. **library-tools-mcp → Tools:** the page lists every operation in the instance, including other APIs such as the model gateway. **Only the five library operations should be ticked.**

## Step 6. Test

**Get a token** (needs the `Tools.Read` role):

```bash
az account get-access-token --scope api://{TOOLS-APP-ID}/.default --query accessToken -o tsv
```

**In the portal:**
1. **library-sources → an operation → Test.**
2. **+ Add header:** name `Authorization`, value `Bearer <token>`.
3. Enter the parameter, then **Send**.

| Operation | Input | Expected |
|---|---|---|
| Get an article by DOI | `10.1016/S0140-6736(97)11096-0` | 200, "RETRACTED: …", *The Lancet*, `updated-by` includes **retraction** |
| Get an article by DOI | `10.1056/NEJMoa2034577` | 200, BNT162b2 trial, *NEJM*, ISSN, 5 authors, no reference list |
| Get an article by DOI | `10.9999/does-not-exist` | 404 |
| Find articles from a citation | `Coronary flow velocity reserve women angina iPOWER 2020` | 200, 3 items including **10.1093/eurheartj/ehaa944** |
| Search PubMed | `BNT162b2 vaccine efficacy` | 200, first ID **33301246** |
| Get articles by PubMed ID | `33301246` | 200, DOI **10.1056/NEJMoa2034577** |
| Get articles by PubMed ID | `9500320` | 200, `pubtype` includes **Retracted Publication** |
| Find a free legal copy | `10.1056/NEJMoa2034577` | 200, a PubMed Central PDF |
| Find a free legal copy | `10.1093/eurheartj/ehaa944` | 200, `best_oa_location` is null (no free copy) |
| Any operation **without** the header | | **401** |

**With an AI agent (VS Code + GitHub Copilot):**
1. **MCP: Add Server → HTTP** → the MCP server URL.
2. In `mcp.json`, add the header `"Authorization": "Bearer <token>"`.
3. In Copilot Chat, **Agent** mode, ask: *"Is 10.1016/S0140-6736(97)11096-0 retracted, and is there a free copy of 10.1056/NEJMoa2034577?"*

## Step 7 (optional). EBSCO LinkIQ: your library's own access

Needs an EBSCO Full Text Finder subscription: the profile `customerid.groupid.profileid` and, unless the profile allows guest access, its password. **Try EBSCO's sandbox first:** use `https://sandbox.ebsco.io` below with the public demo profile from [EBSCO's LinkIQ developer docs](https://developer.ebsco.com/knowledge-services/docs/linkiq-overview) and no password, then switch to `https://api.ebsco.io` and your own profile.

1. **Key Vault:** store the password as a secret. Give API Management's managed identity **Key Vault Secrets User** on it.
2. **API Management → Named values:**
   - `linkiq-profile`: plain value, the profile;
   - `linkiq-password`: type **Key vault**, pointing at the secret.
3. **library-sources → + Add operation:**

| Field | Value |
|---|---|
| Display name | `Check the library's access (EBSCO LinkIQ)` |
| Name | `ebsco_check_access` |
| URL | **GET** `/ebsco/access` |
| Query parameter (required) | `identifier`: The DOI (10.1056/NEJMoa2034577) or the PubMed ID (33301246). |

**Description:**

```text
Check whether the library has access to an article, through EBSCO Full Text Finder (LinkIQ). Give its DOI or PubMed ID. Returns recognised (false means EBSCO could not identify the article: treat any link as unreliable), journal, issn, and links: FullText links mean the library has full text; DocumentDelivery or ILL links mean it can be requested.
```

**Policy.** For a guest-access profile, remove the `password` header:

```xml
<policies>
	<inbound>
		<base />
		<set-backend-service base-url="https://api.ebsco.io" />
		<set-variable name="identifier" value="@(context.Request.Url.Query.GetValueOrDefault("identifier", "").Trim())" />
		<rewrite-uri template="/ftf/ftfaccount/{{linkiq-profile}}/openurl" copy-unmatched-params="false" />
		<set-query-parameter name="id" exists-action="override">
			<value>@{ var v = (string)context.Variables["identifier"]; return System.Text.RegularExpressions.Regex.IsMatch(v, "^[0-9]{1,9}$") ? "pmid:" + v : "doi:" + v; }</value>
		</set-query-parameter>
		<set-header name="password" exists-action="override">
			<value>{{linkiq-password}}</value>
		</set-header>
	</inbound>
	<backend>
		<base />
	</backend>
	<outbound>
		<base />
		<choose>
			<when condition="@(context.Response.StatusCode == 200)">
				<set-body>@{ var j = context.Response.Body.As<JObject>(); var co = (j["contextObjects"] as JArray)?.FirstOrDefault() as JObject; var facts = new Dictionary<string, string>(); foreach (var f in (co?["contextObjectFacts"] as JArray) ?? new JArray()) { var n = (string)f["name"]; if (n != null && !facts.ContainsKey(n)) { facts[n] = (string)f["value"]; } } string Get(string k) { return facts.ContainsKey(k) ? facts[k] : null; } var resolved = Get("jtitle") != null && Get("Publication.StartDate") != "99991231"; var links = new JArray(); foreach (var l in (co?["targetLinks"] as JArray) ?? new JArray()) { var cat = (string)l["category"]; if (cat == "FullText" || cat == "DocumentDelivery" || cat == "ILL") { links.Add(new JObject(new JProperty("category", cat), new JProperty("name", l["linkName"]), new JProperty("text", l["linkText"]), new JProperty("url", l["targetUrl"]))); } } return new JObject(new JProperty("recognised", resolved), new JProperty("journal", Get("jtitle")), new JProperty("issn", Get("issn1") ?? Get("issn")), new JProperty("article", Get("atitle")), new JProperty("doi", Get("doi")), new JProperty("links", links), new JProperty("source", "EBSCO LinkIQ")).ToString(Newtonsoft.Json.Formatting.None); }</set-body>
			</when>
			<otherwise>
				<set-body>@{ var code = context.Response.StatusCode; var reason = code == 401 ? "the profile password was refused" : code == 403 ? "this network address is not allowed (IP allow-list)" : code == 429 ? "too many requests; try again shortly" : "EBSCO could not answer"; return new JObject(new JProperty("error", "Library access check unavailable: " + reason + "."), new JProperty("status", code), new JProperty("source", "EBSCO LinkIQ")).ToString(Newtonsoft.Json.Formatting.None); }</set-body>
			</otherwise>
		</choose>
	</outbound>
	<on-error>
		<base />
	</on-error>
</policies>
```

4. **library-tools-mcp → Tools:** tick `ebsco_check_access`.

**Test** (Test tab, with the `Authorization` header):

| Input | Expected |
|---|---|
| `10.1056/NEJMoa2034577` | 200, `recognised: true`, *The New England Journal of Medicine*, ISSN, and `links` showing what your library offers (`FullText` = access) |
| `33301246` (a PubMed ID) | 200, the same article |
| `10.9999/does-not-exist` | 200, `recognised: false`. Ignore any links |
| With a wrong password | 401 → `"Library access check unavailable: the profile password was refused."` |

**What we tested:**
- Against EBSCO's sandbox, through API Management and MCP: DOI and PubMed ID lookups, an unknown DOI, the password header (a wrong one refused), and neutral errors.
- **Only your profile can show:**
  - whether the links match your real holdings;
  - whether your password works;
  - whether EBSCO needs your outbound IP allow-listed (a 403 means it does).
- **Limits and errors:** 500 requests a minute per customer ID; an unknown profile returns a 500.

## Good to know

- All tools only read. Anything with consequences (requests, approvals, orders) belongs in your application, with a person deciding.
- An agent now chains these tools itself: identify, then retraction, then free copy, then library access. Before go-live, run the agent's evaluation scenarios through this MCP server, especially retractions and the ISSN and date passed to EBSCO.
- Optional: a free **NCBI API key** raises PubMed's limit from 3 to 10 requests a second. Add it as a named value and an `api_key` query parameter in the two PubMed policies.
