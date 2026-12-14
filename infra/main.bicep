// Library tools for AI agents, published in an existing Azure API Management instance:
// a REST API over Crossref, PubMed, Unpaywall (and optionally EBSCO LinkIQ), exposed as an MCP
// server. No other compute. https://learn.microsoft.com/azure/api-management/export-rest-mcp-server
//
// Deploy into the resource group of the API Management instance:
//   az deployment group create -g <apim-rg> -f infra/main.bicep -p infra/main.bicepparam

@description('Name of the existing API Management instance.')
param apimName string

@description('Microsoft Entra tenant whose tokens are accepted.')
param tenantId string = tenant().tenantId

@description('Application (client) ID of the Entra app registration that represents the library tools. Callers need a token for it.')
param toolsAppId string

@description('App role callers must have (for example Tools.Read). Empty: any token for the tools app is accepted.')
param requiredRole string = ''

@description('Library contact email sent to Crossref, NCBI and Unpaywall, as they ask.')
param contactEmail string

@description('Calls per minute allowed for each calling identity.')
param callsPerMinute int = 60

@description('Add the EBSCO LinkIQ tool (needs the Full Text Finder profile and the Key Vault secret below).')
param enableLinkIQ bool = false

@description('EBSCO Full Text Finder profile, customerid.groupid.profileid.')
param linkiqProfile string = ''

@description('Key Vault secret URI holding the LinkIQ password. Empty: no password (only for profiles that allow guest access). API Management\'s managed identity needs Key Vault Secrets User on it.')
param linkiqPasswordSecretUri string = ''

@description('LinkIQ base URL: production, or https://sandbox.ebsco.io for EBSCO\'s sandbox.')
param linkiqBaseUrl string = 'https://api.ebsco.io'

param restApiName string = 'library-sources'
param mcpApiName string = 'library-tools-mcp'
param mcpPath string = 'library-tools'

resource apim 'Microsoft.ApiManagement/service@2024-06-01-preview' existing = {
  name: apimName
}

// The same check on the REST API and on the MCP server: the REST API is reachable on its own.
var roleCheck = empty(requiredRole) ? '' : '<required-claims><claim name="roles" match="any"><value>${requiredRole}</value></claim></required-claims>'
var tokenCheck = '<validate-azure-ad-token tenant-id="${tenantId}" header-name="Authorization" failed-validation-httpcode="401" failed-validation-error-message="Unauthorized."><audiences><audience>${toolsAppId}</audience><audience>api://${toolsAppId}</audience></audiences>${roleCheck}</validate-azure-ad-token>'
var q = '"'

resource rest 'Microsoft.ApiManagement/service/apis@2025-09-01-preview' = {
  parent: apim
  name: restApiName
  properties: {
    displayName: 'Library article sources'
    description: 'Crossref, PubMed, Unpaywall and EBSCO LinkIQ, for article identification, retractions, free copies and library access.'
    path: restApiName
    protocols: [ 'https' ]
    subscriptionRequired: false
    serviceUrl: 'https://api.crossref.org'
  }
}

// Check the caller, then never pass their token (or cookies) on to the outside services:
// Crossref, for one, refuses any request with an unknown bearer token. Keep <backend><base /></backend>.
resource restPolicy 'Microsoft.ApiManagement/service/apis/policies@2025-09-01-preview' = {
  parent: rest
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base />${tokenCheck}<rate-limit-by-key calls="${callsPerMinute}" renewal-period="60" counter-key="@(context.Request.Headers.GetValueOrDefault(${q}Authorization${q},${q}${q}).GetHashCode().ToString())" /><set-header name="Authorization" exists-action="delete" /><set-header name="Cookie" exists-action="delete" /><set-header name="User-Agent" exists-action="override"><value>LibraryTools/1.0 (mailto:${contactEmail})</value></set-header></inbound><backend><base /></backend><outbound><base /><set-header name="Set-Cookie" exists-action="delete" /></outbound><on-error><base /></on-error></policies>'
  }
}

var end = '</inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
var crossrefTrim = '<choose><when condition="@(context.Response.StatusCode == 200)"><set-body>@{ var j = context.Response.Body.As<JObject>(); var m = j["message"] as JObject; if (m != null) { foreach (var k in new[] { "reference", "relation", "license", "link", "funder", "assertion" }) { m.Remove(k); } var a = m["author"] as JArray; if (a != null) { var keep = new JArray(); foreach (var x in a.Take(5)) { keep.Add(new JObject(new JProperty("given", x["given"]), new JProperty("family", x["family"]))); } m["author"] = keep; m["author-count"] = a.Count; } } return j.ToString(Newtonsoft.Json.Formatting.None); }</set-body></when></choose>'
var crossrefSearchTrim = '<choose><when condition="@(context.Response.StatusCode == 200)"><set-body>@{ var j = context.Response.Body.As<JObject>(); var items = j["message"]?["items"] as JArray; var slim = new JArray(); if (items != null) { foreach (var it in items) { slim.Add(new JObject(new JProperty("DOI", it["DOI"]), new JProperty("title", it["title"]), new JProperty("container-title", it["container-title"]), new JProperty("issued", it["issued"]), new JProperty("author", new JArray(((it["author"] as JArray) ?? new JArray()).Take(3).Select(x => new JObject(new JProperty("family", x["family"]))))))); } } return new JObject(new JProperty("items", slim)).ToString(Newtonsoft.Json.Formatting.None); }</set-body></when></choose>'
var ncbi = '<set-query-parameter name="db" exists-action="override"><value>pubmed</value></set-query-parameter><set-query-parameter name="retmode" exists-action="override"><value>json</value></set-query-parameter><set-query-parameter name="tool" exists-action="override"><value>librarytools</value></set-query-parameter><set-query-parameter name="email" exists-action="override"><value>${contactEmail}</value></set-query-parameter>'

var baseOperations = [
  {
    name: 'crossref_get_work'
    url: '/crossref/work'
    display: 'Get an article by DOI (Crossref)'
    description: 'Get a journal article\'s record by DOI: title, journal, first authors, year, ISSN. Retraction or correction notices are in message.updated-by (type retraction, withdrawal or expression_of_concern); Crossref includes Retraction Watch data. Returns 404 if the DOI is unknown.'
    params: [ { name: 'doi', description: 'The DOI, for example 10.1056/NEJMoa2034577' } ]
    policy: '<policies><inbound><base /><set-backend-service base-url="https://api.crossref.org" /><rewrite-uri template="@(${q}/works/${q} + context.Request.Url.Query.GetValueOrDefault(${q}doi${q}, ${q}${q}))" copy-unmatched-params="false" /><set-query-parameter name="mailto" exists-action="override"><value>${contactEmail}</value></set-query-parameter></inbound><backend><base /></backend><outbound><base />${crossrefTrim}</outbound><on-error><base /></on-error></policies>'
  }
  {
    name: 'crossref_search'
    url: '/crossref/search'
    display: 'Find articles from a citation (Crossref)'
    description: 'Find up to 3 journal articles matching a free-text citation (authors, title, journal, year). Use when there is no DOI or PubMed ID and PubMed search finds nothing. Returns items, each with DOI, title, container-title (journal), issued (date) and first authors.'
    params: [ { name: 'citation', description: 'The citation text as the person gave it.' } ]
    policy: '<policies><inbound><base /><set-backend-service base-url="https://api.crossref.org" /><set-variable name="q" value="@(context.Request.Url.Query.GetValueOrDefault(${q}citation${q}, ${q}${q}))" /><rewrite-uri template="/works" copy-unmatched-params="false" /><set-query-parameter name="query.bibliographic" exists-action="override"><value>@((string)context.Variables[${q}q${q}])</value></set-query-parameter><set-query-parameter name="filter" exists-action="override"><value>type:journal-article</value></set-query-parameter><set-query-parameter name="rows" exists-action="override"><value>3</value></set-query-parameter><set-query-parameter name="mailto" exists-action="override"><value>${contactEmail}</value></set-query-parameter></inbound><backend><base /></backend><outbound><base />${crossrefSearchTrim}</outbound><on-error><base /></on-error></policies>'
  }
  {
    name: 'pubmed_search'
    url: '/pubmed/search'
    display: 'Search PubMed'
    description: 'Search PubMed for up to 3 articles, most relevant first. Returns PubMed IDs in esearchresult.idlist; then call pubmed_summary with them.'
    params: [ { name: 'term', description: 'Search terms or a citation.' } ]
    policy: '<policies><inbound><base /><set-backend-service base-url="https://eutils.ncbi.nlm.nih.gov" /><rewrite-uri template="/entrez/eutils/esearch.fcgi" copy-unmatched-params="true" />${ncbi}<set-query-parameter name="retmax" exists-action="override"><value>3</value></set-query-parameter><set-query-parameter name="sort" exists-action="override"><value>relevance</value></set-query-parameter>${end}'
  }
  {
    name: 'pubmed_summary'
    url: '/pubmed/summary'
    display: 'Get articles by PubMed ID'
    description: 'Get PubMed records by PubMed ID: title, journal, authors, year, ISSN, and the DOI in articleids (idtype doi). pubtype contains "Retracted Publication" if the article was retracted.'
    params: [ { name: 'id', description: 'One PubMed ID, or several separated by commas.' } ]
    policy: '<policies><inbound><base /><set-backend-service base-url="https://eutils.ncbi.nlm.nih.gov" /><rewrite-uri template="/entrez/eutils/esummary.fcgi" copy-unmatched-params="true" />${ncbi}${end}'
  }
  {
    name: 'unpaywall_get'
    url: '/unpaywall/work'
    display: 'Find a free legal copy (Unpaywall)'
    description: 'Find a free, legal copy of an article by DOI. best_oa_location gives the url, version (publishedVersion or acceptedVersion), license and host_type; null means no free copy is known.'
    params: [ { name: 'doi', description: 'The DOI, for example 10.1056/NEJMoa2034577' } ]
    policy: '<policies><inbound><base /><set-backend-service base-url="https://api.unpaywall.org" /><rewrite-uri template="@(${q}/v2/${q} + context.Request.Url.Query.GetValueOrDefault(${q}doi${q}, ${q}${q}))" copy-unmatched-params="false" /><set-query-parameter name="email" exists-action="override"><value>${contactEmail}</value></set-query-parameter>${end}'
  }
]

// LinkIQ needs only a DOI or PubMed ID: it finds the journal, ISSN and dates itself. The response is
// reduced to what an agent needs, including whether EBSCO recognised the article at all: an
// unrecognised one can still come back with a catch-all link, which is not proof of access.
// EBSCO's own error messages name the profile, so errors come back as a short, neutral message.
var linkiqPasswordHeader = empty(linkiqPasswordSecretUri) ? '' : '<set-header name="password" exists-action="override"><value>{{linkiq-password}}</value></set-header>'
var linkiqTrim = '<choose><when condition="@(context.Response.StatusCode == 200)"><set-body>@{ var j = context.Response.Body.As<JObject>(); var co = (j["contextObjects"] as JArray)?.FirstOrDefault() as JObject; var facts = new Dictionary<string, string>(); foreach (var f in (co?["contextObjectFacts"] as JArray) ?? new JArray()) { var n = (string)f["name"]; if (n != null && !facts.ContainsKey(n)) { facts[n] = (string)f["value"]; } } string Get(string k) { return facts.ContainsKey(k) ? facts[k] : null; } var resolved = Get("jtitle") != null && Get("Publication.StartDate") != "99991231"; var links = new JArray(); foreach (var l in (co?["targetLinks"] as JArray) ?? new JArray()) { var cat = (string)l["category"]; if (cat == "FullText" || cat == "DocumentDelivery" || cat == "ILL") { links.Add(new JObject(new JProperty("category", cat), new JProperty("name", l["linkName"]), new JProperty("text", l["linkText"]), new JProperty("url", l["targetUrl"]))); } } return new JObject(new JProperty("recognised", resolved), new JProperty("journal", Get("jtitle")), new JProperty("issn", Get("issn1") ?? Get("issn")), new JProperty("article", Get("atitle")), new JProperty("doi", Get("doi")), new JProperty("links", links), new JProperty("source", "EBSCO LinkIQ")).ToString(Newtonsoft.Json.Formatting.None); }</set-body></when><otherwise><set-body>@{ var code = context.Response.StatusCode; var reason = code == 401 ? "the profile password was refused" : code == 403 ? "this network address is not allowed (IP allow-list)" : code == 429 ? "too many requests; try again shortly" : "EBSCO could not answer"; return new JObject(new JProperty("error", "Library access check unavailable: " + reason + "."), new JProperty("status", code), new JProperty("source", "EBSCO LinkIQ")).ToString(Newtonsoft.Json.Formatting.None); }</set-body></otherwise></choose>'

var linkiqOperation = {
  name: 'ebsco_check_access'
  url: '/ebsco/access'
  display: 'Check the library\'s access (EBSCO LinkIQ)'
  description: 'Check whether the library has access to an article, through EBSCO Full Text Finder (LinkIQ). Give its DOI or PubMed ID. Returns recognised (false means EBSCO could not identify the article: treat any link as unreliable), journal, issn, and links: FullText links mean the library has full text; DocumentDelivery or ILL links mean it can be requested.'
  params: [ { name: 'identifier', description: 'The DOI (10.1056/NEJMoa2034577) or the PubMed ID (33301246).' } ]
  policy: '<policies><inbound><base /><set-backend-service base-url="${linkiqBaseUrl}" /><set-variable name="identifier" value="@(context.Request.Url.Query.GetValueOrDefault(${q}identifier${q}, ${q}${q}).Trim())" /><rewrite-uri template="/ftf/ftfaccount/{{linkiq-profile}}/openurl" copy-unmatched-params="false" /><set-query-parameter name="id" exists-action="override"><value>@{ var v = (string)context.Variables[${q}identifier${q}]; return System.Text.RegularExpressions.Regex.IsMatch(v, ${q}^[0-9]{1,9}$${q}) ? ${q}pmid:${q} + v : ${q}doi:${q} + v; }</value></set-query-parameter>${linkiqPasswordHeader}</inbound><backend><base /></backend><outbound><base />${linkiqTrim}</outbound><on-error><base /></on-error></policies>'
}

var operations = enableLinkIQ ? concat(baseOperations, [ linkiqOperation ]) : baseOperations

resource linkiqProfileValue 'Microsoft.ApiManagement/service/namedValues@2024-06-01-preview' = if (enableLinkIQ) {
  parent: apim
  name: 'linkiq-profile'
  properties: { displayName: 'linkiq-profile', value: linkiqProfile, secret: false }
}

resource linkiqPassword 'Microsoft.ApiManagement/service/namedValues@2024-06-01-preview' = if (enableLinkIQ && !empty(linkiqPasswordSecretUri)) {
  parent: apim
  name: 'linkiq-password'
  properties: {
    displayName: 'linkiq-password'
    secret: true
    keyVault: { secretIdentifier: linkiqPasswordSecretUri }
  }
}

resource ops 'Microsoft.ApiManagement/service/apis/operations@2025-09-01-preview' = [for op in operations: {
  parent: rest
  name: op.name
  properties: {
    displayName: op.display
    description: op.description
    method: 'GET'
    urlTemplate: op.url
    request: {
      queryParameters: [for p in op.params: { name: p.name, description: p.description, type: 'string', required: true }]
    }
    responses: [ { statusCode: 200, description: 'The source\'s JSON response.' } ]
  }
}]

resource opPolicies 'Microsoft.ApiManagement/service/apis/operations/policies@2025-09-01-preview' = [for (op, i) in operations: {
  parent: ops[i]
  name: 'policy'
  properties: { format: 'rawxml', value: op.policy }
  dependsOn: [ linkiqProfileValue, linkiqPassword ]
}]

resource mcp 'Microsoft.ApiManagement/service/apis@2025-09-01-preview' = {
  parent: apim
  name: mcpApiName
  properties: {
    displayName: 'Library tools (MCP)'
    description: 'Article identification, retraction status, free copies and library access, for AI agents. Read-only.'
    path: mcpPath
    protocols: [ 'https' ]
    subscriptionRequired: false
    type: 'mcp'
    apiType: 'mcp'
  }
}

resource tools 'Microsoft.ApiManagement/service/apis/tools@2025-09-01-preview' = [for (op, i) in operations: {
  parent: mcp
  name: op.name
  properties: {
    displayName: op.name
    description: op.description
    operationId: '/apis/${rest.name}/operations/${op.name}'
  }
  dependsOn: [ ops ]
}]

// Don't read or log response bodies here: it breaks MCP streaming.
resource mcpPolicy 'Microsoft.ApiManagement/service/apis/policies@2025-09-01-preview' = {
  parent: mcp
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base />${tokenCheck}</inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}

output mcpUrl string = '${apim.properties.gatewayUrl}/${mcpPath}/mcp'
output restUrl string = '${apim.properties.gatewayUrl}/${restApiName}'
