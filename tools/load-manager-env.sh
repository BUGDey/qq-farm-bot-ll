#!/usr/bin/env bash
# 此文件由源码管理入口 source。只加载 qq-farm.sh 生成的私有配置，不执行根目录 .env。
_farm_manager_env="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/runtime/qq-farm-manager/source.env"
if [[ -f "$_farm_manager_env" ]]; then
  # shellcheck disable=SC1090
  source "$_farm_manager_env"
fi
unset _farm_manager_env
