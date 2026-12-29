#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR"

# 读取 qq-farm.sh 自动配置的本机 NapCat 参数。
source "$SCRIPT_DIR/tools/load-manager-env.sh"

command -v node >/dev/null 2>&1 || {
    echo "update.sh: node is required." >&2
    exit 1
}

exec node "$SCRIPT_DIR/tools/service-control.mjs" update "$@"
