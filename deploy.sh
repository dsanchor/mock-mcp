#!/usr/bin/env bash
#
# Deploy this MCP Azure Functions app to a Flex Consumption plan in the given resource group.
# Uses managed identity for storage access (works when Azure Policy disables shared keys).
#
# Usage:
#   ./deploy.sh -g <resource-group> [-l <location>] [-n <function-app-name>] [-s <storage-account>] [-u <subscription-id>]
#
# Requirements: az CLI (logged in), Azure Functions Core Tools (`func`).

set -euo pipefail

LOCATION="swedencentral"
FUNCTIONAPP_NAME=""
STORAGE_NAME=""
RESOURCE_GROUP=""
SUBSCRIPTION=""

usage() {
  grep '^#' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

while getopts ":g:l:n:s:u:h" opt; do
  case "$opt" in
    g) RESOURCE_GROUP="$OPTARG" ;;
    l) LOCATION="$OPTARG" ;;
    n) FUNCTIONAPP_NAME="$OPTARG" ;;
    s) STORAGE_NAME="$OPTARG" ;;
    u) SUBSCRIPTION="$OPTARG" ;;
    h|*) usage ;;
  esac
done

if [[ -z "$RESOURCE_GROUP" ]]; then
  echo "ERROR: -g <resource-group> is required." >&2
  usage
fi

command -v az >/dev/null   || { echo "ERROR: az CLI not found." >&2; exit 1; }
command -v func >/dev/null || { echo "ERROR: Azure Functions Core Tools (func) not found." >&2; exit 1; }

if [[ -n "$SUBSCRIPTION" ]]; then
  az account set --subscription "$SUBSCRIPTION"
fi

SUBSCRIPTION_ID="$(az account show --query id -o tsv)"

# Generate deterministic-ish unique suffix from RG + subscription if names not provided.
SUFFIX="$(echo -n "${RESOURCE_GROUP}-${SUBSCRIPTION_ID}" | sha1sum | cut -c1-6)"

[[ -z "$FUNCTIONAPP_NAME" ]] && FUNCTIONAPP_NAME="mcp-mock-${SUFFIX}"
[[ -z "$STORAGE_NAME"     ]] && STORAGE_NAME="mcpmock${SUFFIX}sa"

# Storage account names: 3-24 chars, lowercase alphanumeric only.
STORAGE_NAME="$(echo "$STORAGE_NAME" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9' | cut -c1-24)"

DEPLOY_CONTAINER="app-package-${FUNCTIONAPP_NAME}"

echo "Subscription   : $SUBSCRIPTION_ID"
echo "Resource group : $RESOURCE_GROUP"
echo "Location       : $LOCATION"
echo "Function app   : $FUNCTIONAPP_NAME (Flex Consumption, Python 3.11)"
echo "Storage acct   : $STORAGE_NAME"
echo "Deploy contnr  : $DEPLOY_CONTAINER"

# 1) Resource group
if ! az group show -n "$RESOURCE_GROUP" >/dev/null 2>&1; then
  echo ">>> Creating resource group $RESOURCE_GROUP in $LOCATION"
  az group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none
fi

# 2) Storage account (shared-key may be disabled by policy; managed identity will be used)
if ! az storage account show -n "$STORAGE_NAME" -g "$RESOURCE_GROUP" >/dev/null 2>&1; then
  echo ">>> Creating storage account $STORAGE_NAME"
  az storage account create \
    -n "$STORAGE_NAME" \
    -g "$RESOURCE_GROUP" \
    -l "$LOCATION" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --allow-blob-public-access false \
    --public-network-access Enabled \
    --default-action Allow \
    --min-tls-version TLS1_2 \
    -o none
fi

# 3) Deployment blob container (created via AAD/RBAC to avoid needing shared key).
echo ">>> Ensuring deployment blob container '$DEPLOY_CONTAINER'"
CURRENT_USER_OID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
SA_ID="$(az storage account show -n "$STORAGE_NAME" -g "$RESOURCE_GROUP" --query id -o tsv)"
if [[ -n "$CURRENT_USER_OID" ]]; then
  az role assignment create \
    --assignee-object-id "$CURRENT_USER_OID" \
    --assignee-principal-type User \
    --role "Storage Blob Data Owner" \
    --scope "$SA_ID" -o none 2>/dev/null || true
  # Give RBAC a moment to propagate before creating the container.
  for _ in 1 2 3 4 5 6; do
    if az storage container create \
         --name "$DEPLOY_CONTAINER" \
         --account-name "$STORAGE_NAME" \
         --auth-mode login -o none 2>/dev/null; then
      break
    fi
    sleep 5
  done
fi

# 4) Function App on Flex Consumption (Python 3.11) using MI for deployment storage.
if ! az functionapp show -n "$FUNCTIONAPP_NAME" -g "$RESOURCE_GROUP" >/dev/null 2>&1; then
  echo ">>> Creating Function App $FUNCTIONAPP_NAME (Flex Consumption)"
  az functionapp create \
    -g "$RESOURCE_GROUP" \
    -n "$FUNCTIONAPP_NAME" \
    --flexconsumption-location "$LOCATION" \
    --runtime python \
    --runtime-version 3.11 \
    --storage-account "$STORAGE_NAME" \
    --deployment-storage-name "$STORAGE_NAME" \
    --deployment-storage-container-name "$DEPLOY_CONTAINER" \
    --deployment-storage-auth-type SystemAssignedIdentity \
    --assign-identity '[system]' \
    -o none
fi

# 4b) Ensure at least one always-ready instance (Flex Consumption).
echo ">>> Setting always-ready instances = 1 (http group)"
az functionapp scale config always-ready set \
  -g "$RESOURCE_GROUP" -n "$FUNCTIONAPP_NAME" \
  --settings http=1 -o none 2>/dev/null || \
  echo "WARN: could not set always-ready (older az CLI?). Run 'az upgrade' and retry: az functionapp scale config always-ready set -g $RESOURCE_GROUP -n $FUNCTIONAPP_NAME --settings http=1"

# 5) Grant the Function App MI access to the storage account.
echo ">>> Granting storage roles to Function App MI"
APP_PRINCIPAL_ID="$(az functionapp identity show -g "$RESOURCE_GROUP" -n "$FUNCTIONAPP_NAME" --query principalId -o tsv)"
for role in "Storage Blob Data Owner" "Storage Queue Data Contributor" "Storage Table Data Contributor"; do
  az role assignment create \
    --assignee-object-id "$APP_PRINCIPAL_ID" \
    --assignee-principal-type ServicePrincipal \
    --role "$role" \
    --scope "$SA_ID" -o none 2>/dev/null || true
done

# 6) Configure AzureWebJobsStorage to use managed identity (no connection string).
echo ">>> Configuring identity-based AzureWebJobsStorage + app settings"
az functionapp config appsettings delete \
  -g "$RESOURCE_GROUP" -n "$FUNCTIONAPP_NAME" \
  --setting-names AzureWebJobsStorage -o none 2>/dev/null || true

az functionapp config appsettings set \
  -g "$RESOURCE_GROUP" -n "$FUNCTIONAPP_NAME" \
  --settings \
    "AzureWebJobsStorage__accountName=$STORAGE_NAME" \
    "AzureWebJobsFeatureFlags=EnableWorkerIndexing" \
  -o none

# 7) Wait for RBAC propagation then publish.
echo ">>> Waiting 30s for RBAC propagation before publish"
sleep 30

echo ">>> Publishing code with func"
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
pushd "$PROJECT_DIR" >/dev/null
func azure functionapp publish "$FUNCTIONAPP_NAME"
popd >/dev/null

HOSTNAME="$(az functionapp show -g "$RESOURCE_GROUP" -n "$FUNCTIONAPP_NAME" --query defaultHostName -o tsv)"
echo
echo "Done."
echo "Function App: https://${HOSTNAME}"
echo "MCP endpoint: https://${HOSTNAME}/runtime/webhooks/mcp/sse"
