#!/usr/bin/env bash
# shellcheck shell=bash
# Print the Image Factory schematic ID for factory.yaml. Fails if the factory is
# unreachable or returns no ID, so a task never builds an image reference
# without one.
set -euo pipefail

FACTORY_FILE="$(cd "$(dirname "$0")/.." && pwd)/factory.yaml"

curl -sSf -X POST --data-binary "@$FACTORY_FILE" https://factory.talos.dev/schematics | jq -er '.id'
