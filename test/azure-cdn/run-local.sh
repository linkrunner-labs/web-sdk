#!/usr/bin/env bash
# Starts Azurite in Docker on a free port, runs test/azure-cdn/publish.test.sh, and always
# removes the container. Used locally and by the azure-publish-script-test CI job (LIN-5772).
set -euo pipefail

IMAGE="${AZURITE_IMAGE:-mcr.microsoft.com/azure-storage/azurite:3.38.0@sha256:c26024d62bf4a5b88a40968afd217234c00e1fc9a4790dc6105d1ca7979f6eec}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME="azurite-web-sdk-test-$$"
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"

trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
# --skipApiVersionCheck: the az CLI speaks a newer Blob API version than Azurite knows.
docker run -d --rm --name "$NAME" -p "127.0.0.1:${PORT}:10000" "$IMAGE" \
  azurite-blob --blobHost 0.0.0.0 --skipApiVersionCheck --loose > /dev/null
timeout 60 bash -c "until (echo > /dev/tcp/127.0.0.1/${PORT}) 2>/dev/null; do sleep 0.5; done"

# Azurite's published, well-known development account key (not a secret).
export AZURE_STORAGE_CONNECTION_STRING="DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw==;BlobEndpoint=http://127.0.0.1:${PORT}/devstoreaccount1;"
bash "$HERE/publish.test.sh"
