#!/usr/bin/env bash
# 在「一体 simd + BiyaBFT」四节点已启动的前提下，发一笔 testtoken 转账并确认上链。
#
# 依赖：jq；已运行 ./scripts/run-4node-biyabft-unified.sh 且链在出块。
#
# 说明：
# - Biya 的 HTTP 只有 JSON-RPC（abci_query、broadcast_tx_sync 等），没有 Comet 的 tx/block 等查询 RPC，
#   因此不要用 simd q tx 做确认（会一直失败或挂起）。
# - 确认上链请用 --broadcast-mode sync：响应里的 tx_response.code==0 即表示已执行；不要求 height 字段一定非 0。
# - 一体进程里 ABCI Query 与共识共锁，q bank 可能较慢；就绪检测只用 TCP 端口。
#
# 用法（在 cosmos-sdk 根目录执行）：
#   ./scripts/test-tx-biyabft-unified.sh
#
# 环境变量：
#   DATA_DIR          与启动脚本一致（默认：<cosmos-sdk>/data_tmp_unified）
#   COSMOS_SDK        cosmos-sdk 根目录（默认：本脚本所在仓库根，即 cosmos-sdk）
#   SIMD_BIN          simd 可执行文件（默认：$COSMOS_SDK/build/simd）
#   RPC_PORT          Comet RPC 端口，默认 26657（对应 testnet node0）
#   RPC_HOST          默认 127.0.0.1（就绪检测用 /dev/tcp）
#   CHAIN_ID          默认从 node0 genesis.json 读取，失败则回退为 1
#   AMOUNT            转账金额，默认 1testtoken
#   GAS_PRICES        默认 0.000006stake（与 testnet init-files 生成的 app.toml 一致）
#   TX_GAS            固定 gas limit，默认 300000（不用 --gas auto，避免 Simulate 卡住）
#
set -euo pipefail

# 进度一律打 stderr，避免 stdout 被重定向时「像死机」；且尽早打印，便于定位卡在哪一步。
log() { printf '%s\n' "$*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 脚本位于 cosmos-sdk/scripts/，上一级即 cosmos-sdk 根（理想工作目录）
COSMOS_SDK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COSMOS_SDK="${COSMOS_SDK:-$COSMOS_SDK_ROOT}"
DATA_DIR="${DATA_DIR:-$COSMOS_SDK_ROOT/data_tmp_unified}"
SIMD_BIN="${SIMD_BIN:-$COSMOS_SDK/build/simd}"
SIMD_TESTNET_DIR="$DATA_DIR/simd-testnet"
RPC_PORT="${RPC_PORT:-26657}"
RPC_HOST="${RPC_HOST:-127.0.0.1}"
NODE_TCP="tcp://${RPC_HOST}:${RPC_PORT}"
AMOUNT="${AMOUNT:-1testtoken}"
GAS_PRICES="${GAS_PRICES:-0.000006stake}"
# 固定 gas，避免 --gas auto 走 Simulate 时再打 RPC（节点异常时可能长时间无响应）
TX_GAS="${TX_GAS:-300000}"

HOME0="$SIMD_TESTNET_DIR/node0/simd"
HOME1="$SIMD_TESTNET_DIR/node1/simd"
GENESIS="$HOME0/config/genesis.json"

die() { log "error: $*"; exit 1; }

log "[test-tx] 启动（DATA_DIR=$DATA_DIR，Comet RPC=$NODE_TCP）"

command -v jq >/dev/null || die "需要 jq（解析 JSON）"
[[ -x "$SIMD_BIN" ]] || die "未找到可执行 simd: $SIMD_BIN（请先编译或设置 SIMD_BIN）"
[[ -d "$HOME0" ]] || die "未找到 node0 目录: $HOME0（请先运行 run-4node-biyabft-unified.sh 做 testnet init）"
[[ -f "$GENESIS" ]] || die "缺少 genesis: $GENESIS"

CHAIN_ID="${CHAIN_ID:-}"
if [[ -z "$CHAIN_ID" ]] && [[ -f "$GENESIS" ]]; then
  CHAIN_ID="$(jq -r '.chain_id // empty' "$GENESIS" 2>/dev/null)" || CHAIN_ID=""
fi
CHAIN_ID="${CHAIN_ID:-1}"
log "[test-tx] chain-id=$CHAIN_ID"

# 与共识共用 ABCI 互斥锁时，simd q 会长时间阻塞；就绪只检测 RPC 端口已监听。
wait_rpc_port() {
  local max="${1:-60}"
  local i=0
  log "等待 RPC 端口 ${RPC_HOST}:${RPC_PORT} 可连接（最多 ${max}s）..."
  while [[ "$i" -lt "$max" ]]; do
    if (echo >/dev/tcp/"$RPC_HOST"/"$RPC_PORT") &>/dev/null; then
      log "端口已就绪（${RPC_HOST}:${RPC_PORT}）。"
      return 0
    fi
    if (( i % 5 == 0 && i > 0 )); then
      log "[test-tx] 仍在等待端口... (${i}s)（请确认节点已启动且 RPC 与 node0 testnet 一致）"
    fi
    sleep 1
    i=$((i + 1))
  done
  die "超时：${RPC_HOST}:${RPC_PORT} 未监听（请先启动四节点）"
}

# 可选：对可能阻塞在 ABCI 锁上的查询加超时（需系统有 timeout 命令）。
q_with_cap() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 30 "$@"
  else
    "$@"
  fi
}

wait_rpc_port 60

log "[test-tx] 读取 node1 收款地址..."
TO_ADDR="$("$SIMD_BIN" keys show node1 -a --keyring-backend test --home "$HOME1" 2>/dev/null)" \
  || die "无法读取 node1 地址（检查 $HOME1）"
[[ -n "$TO_ADDR" ]] || die "node1 地址为空"

log "从 node0 -> node1 ($TO_ADDR) 转账 ${AMOUNT}，chain-id=${CHAIN_ID}，gas=${TX_GAS}"

OUT="$("$SIMD_BIN" tx bank send node0 "$TO_ADDR" "$AMOUNT" \
  --chain-id "$CHAIN_ID" \
  --home "$HOME0" \
  --keyring-backend test \
  --node "$NODE_TCP" \
  --gas "$TX_GAS" \
  --gas-prices "$GAS_PRICES" \
  --broadcast-mode sync \
  --output json \
  --yes 2>&1)" || true

# sync 广播：以响应中的 code 为准（SDK 多为 tx_response.code）；Biya 无 tx 查询 RPC，不能用 simd q tx 轮询。
TXHASH="$(echo "$OUT" | jq -r '.txhash // .tx_response.txhash // empty')"
if [[ -z "$TXHASH" || "$TXHASH" == "null" ]]; then
  echo "$OUT" >&2
  die "未解析到 txhash（广播可能失败）"
fi

if ! echo "$OUT" | jq -e '((.tx_response.code // .code // -1) | tonumber) == 0' >/dev/null 2>&1; then
  echo "$OUT" >&2
  die "交易执行失败（code!=0），见上输出"
fi

log "交易已确认（sync 广播 code=0），txhash=$TXHASH"
log ""
log "=== 交易详情（来自广播 JSON）==="
echo "$OUT" | jq '{txhash: (.txhash // .tx_response.txhash), code: (.tx_response.code // .code), height: (.height // .tx_response.height)}'

log ""
log "=== node1 余额（含 testtoken，abci_query，可能稍慢）==="
# AutoCLI 的 q bank 子命令无 --chain-id（链 ID 来自 --home 下 client.toml，或由节点校验）
q_with_cap "$SIMD_BIN" q bank balances "$TO_ADDR" --node "$NODE_TCP" --home "$HOME0" --output json | jq .

log ""
log "测试通过：转账已上链。"
