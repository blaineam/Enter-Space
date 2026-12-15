#!/bin/bash
# Fails when THIRD_PARTY_NOTICES.txt is stale relative to the dependency manifests.
# Used by CI (.github/workflows/notices.yml) and the Soren "legal-notices" suite.
cd "$(dirname "$0")/../.." && exec python3 Scripts/legal/generate-notices.py --check
