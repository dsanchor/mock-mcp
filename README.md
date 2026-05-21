# mock-mcp

Mock MCP server (Azure Functions, Python) exposing simple user CRUD tools.

## Deploy

Prereqs: `az` CLI (logged in) and Azure Functions Core Tools (`func`).

```bash
./deploy.sh -g <resource-group> [-l <location>] [-n <function-app-name>]
```

Example:

```bash
./deploy.sh -g ai-innovation-labs-rg -l swedencentral -n users-mcp
```

The script creates (if missing) the resource group, storage account and a Flex Consumption Function App with 1 always-ready instance, then publishes the code.

## Connect

```
URL:    https://<function-app>.azurewebsites.net/runtime/webhooks/mcp/sse
Header: x-functions-key: <mcp_extension key>
```

Get the key:

```bash
az functionapp keys list -g <rg> -n <function-app> --query "systemKeys.mcp_extension" -o tsv
```
