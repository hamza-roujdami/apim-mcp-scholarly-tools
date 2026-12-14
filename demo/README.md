# Test bench: an agent that calls the library tools

A small chat app to try the library tools end to end: a [Microsoft Agent Framework](https://learn.microsoft.com/agent-framework/) agent connects to your API Management MCP server, and a [Chainlit](https://docs.chainlit.io/) UI shows every tool call with what was sent and what came back.

![The test bench: test prompts on the left, the agent's tool calls with their inputs and outputs on the right](../docs/images/test-bench.png)

- **Test prompts** on the left: copy one, or pick a starter. They cover DOIs, PubMed IDs, citations (including one only Crossref knows), retractions, free copies and library access.
- **Tool calls:** open each **Used …** step to see the arguments and API Management's answer.
- **EBSCO on or off:** the settings button (gear, by the message box). Off, the agent doesn't get `ebsco_check_access`.

The agent only reads. It runs on Azure Container Apps with a managed identity that has the `Tools.Read` role, behind Microsoft Entra sign-in (no client secret).

## Run it locally

You need Python 3.13, `az login` with an account that has `Tools.Read` on the library tools app, and access to a model deployment that supports tool calling.

```bash
cd demo
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
export MCP_URL=https://<apim>.azure-api.net/library-tools/mcp
export TOOLS_SCOPE=<tools-app-id>/.default
export MODEL_ENDPOINT=https://<foundry-account>.openai.azure.com   # or your AI gateway
export MODEL_DEPLOYMENT=<model-deployment>
export EBSCO_ON=true   # only if the ebsco_check_access tool is enabled
chainlit run app.py
```

## Deploy to Azure Container Apps

In a resource group with an Azure Container Registry:

```bash
# Build the image in Azure (no local Docker needed)
az acr build -r <registry> --image library-tools-demo:1 demo

# Deploy: identity, Container Apps environment, the app, and Entra sign-in
az deployment group create -g <resource-group> -f demo/infra/main.bicep -p \
  registryName=<registry> image=<registry>.azurecr.io/library-tools-demo:1 \
  mcpUrl=https://<apim>.azure-api.net/library-tools/mcp toolsAppId=<tools-app-id> \
  modelEndpoint=https://<foundry-account>.openai.azure.com modelDeployment=<model-deployment> \
  modelAccountName=<foundry-account> ebscoOn=true
```

The output `url` is the app. People in your tenant sign in with Microsoft Entra ID. The deployment:

- creates a managed identity and gives it `Tools.Read` on the library tools app, `AcrPull` on the registry and, with `modelAccountName`, the Cognitive Services OpenAI User role on that account (if you go through an AI gateway instead, give the identity access there);
- creates a Container Apps environment and the app (scales to zero, one replica at most);
- registers an Entra app for sign-in (ID tokens, no secret) and turns on Container Apps authentication.

It needs permission to create app registrations and role assignments. Cost when idle is close to zero, plus model tokens when used.

## Notes

- `requirements.txt` pins the versions this was tested with. In this version of Agent Framework, the token is added by an `httpx` client given to `MCPStreamableHTTPTool`, for the MCP server's host only.
- Each chat has its own agent and MCP connection; switching EBSCO starts a new conversation.
