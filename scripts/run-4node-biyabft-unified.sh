#!/usr/bin/env bash
# 四节点一体启动：每个进程仅运行一次 `simd start`，进程内同时包含
# Cosmos SDK（BaseApp）与 BiyaBFT（Supernova）共识，ABCI 为内存直连，无需单独 ABCI 端口或 supernova 二进制。
#
# 依赖：
#   - 本仓库 cosmos-sdk 已能编译 simd（默认 BUILD_TAGS=bls12381，启用 Optimistic Execution）
#   - 若需关闭 OE：SIMD_BUILD_TAGS="disable_simapp_oe bls12381" ./scripts/run-4node-biyabft-unified.sh
#   - go.mod 中 github.com/meterio/supernova 指向含 genesis.AppGenesisDocProvider 的 BiyaBFT
#
# 用法（在 cosmos-sdk 根目录执行）：
#   ./scripts/run-4node-biyabft-unified.sh
#
# 环境变量：
#   DATA_DIR           数据根目录（默认：<cosmos-sdk>/data_tmp_unified）
#   COSMOS_SDK         cosmos-sdk 根目录（默认：本脚本所在仓库根，即 cosmos-sdk）
#   SKIP_INIT          设为 1 则跳过 testnet init（复用已有 simd-testnet）
#   SKIP_SIMD_BUILD    设为 1 则跳过 simd 编译
#   SIMD_LEDGER_ENABLED 默认 false
#   SIMD_BUILD_TAGS    默认 bls12381（启用 OE）；关闭 OE 时用 disable_simapp_oe bls12381
#   CGO_CFLAGS         默认 "-O2 -D__BLST_PORTABLE__"（避免部分 CPU 上 blst SIGILL）
#
# 停止：kill $(cat "$DATA_DIR/pids")
#
# 交易上链自测（链跑起来后）：./scripts/test-tx-biyabft-unified.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 脚本位于 cosmos-sdk/scripts/，上一级即 cosmos-sdk 根（理想工作目录）
COSMOS_SDK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COSMOS_SDK="${COSMOS_SDK:-$COSMOS_SDK_ROOT}"
DATA_DIR="${DATA_DIR:-$COSMOS_SDK_ROOT/data_tmp_unified}"
SIMD_BIN="${SIMD_BIN:-$COSMOS_SDK/build/simd}"
SIMD_TESTNET_DIR="$DATA_DIR/simd-testnet"
SKIP_INIT="${SKIP_INIT:-0}"
NODES=4

# BiyaBFT P2P：每节点必须不同端口，否则默认 13000/12000 会冲突（见 BiyaBFT node/getP2PPorts）
BASE_QUIC=23200
BASE_UDP=22200

die() { echo "error: $*" >&2; exit 1; }

if [[ "${SKIP_SIMD_BUILD:-0}" != "1" ]]; then
  SIMD_BUILD_TAGS="${SIMD_BUILD_TAGS:-bls12381}"
  echo "Building simd (BUILD_TAGS=${SIMD_BUILD_TAGS}, Optimistic Execution enabled unless disable_simapp_oe is in tags; CGO_CFLAGS portable blst)..."
  (
    cd "$COSMOS_SDK"
    export CGO_CFLAGS="${CGO_CFLAGS:--O2 -D__BLST_PORTABLE__}"
    LEDGER_ENABLED="${SIMD_LEDGER_ENABLED:-false}" BUILD_TAGS="$SIMD_BUILD_TAGS" make build
  ) || die "simd build failed"
elif [[ ! -f "$SIMD_BIN" ]]; then
  die "SKIP_SIMD_BUILD=1 但缺少 $SIMD_BIN"
fi
[[ -x "$SIMD_BIN" ]] || chmod +x "$SIMD_BIN" 2>/dev/null || true
[[ -x "$SIMD_BIN" ]] || die "no executable simd at $SIMD_BIN"
echo "使用 simd: $SIMD_BIN"

if [[ -f "$DATA_DIR/pids" ]]; then
  echo "Stopping previous processes from $DATA_DIR/pids ..."
  while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$DATA_DIR/pids" || true
  rm -f "$DATA_DIR/pids"
  sleep 2
fi

mkdir -p "$DATA_DIR"

if [[ "$SKIP_INIT" != "1" ]]; then
  rm -rf "$SIMD_TESTNET_DIR"
  mkdir -p "$SIMD_TESTNET_DIR"
  echo "Initializing simd testnet ($NODES validators, chain-id=1, single-host)..."
  # chain_id 需为数字字符串，以满足 Supernova genesis 解析
  "$SIMD_BIN" testnet init-files \
    --chain-id 1 \
    --validator-count "$NODES" \
    --output-dir "$SIMD_TESTNET_DIR" \
    --node-dir-prefix node \
    --node-daemon-home simd \
    --single-host \
    --keyring-backend test \
    --listen-ip-address 127.0.0.1 \
    --starting-ip-address 127.0.0.1
fi

[[ -d "$SIMD_TESTNET_DIR/node0/simd" ]] || die "missing $SIMD_TESTNET_DIR/node0/simd (run without SKIP_INIT=1)"

# 为 BiyaBFT 写入 per-node QUIC/TCP/UDP；并关闭无外置 Comet 时会失败的 API/gRPC 客户端依赖（与旧脚本一致）
patch_node_for_biyabft() {
  local simd_idx="$1"
  local quic="$2"
  local udp="$3"
  local home="$SIMD_TESTNET_DIR/node${simd_idx}/simd"
  local cfg="$home/config/config.toml"

  [[ -f "$cfg" ]] || die "missing $cfg"

  if ! grep -q '^quic_port' "$cfg"; then
    sed -i.bak "/^\[p2p\]/a\\
quic_port = $quic\\
tcp_port = $quic\\
udp_port = $udp\\
" "$cfg"
  else
    sed -i.bak "s/^quic_port = .*/quic_port = $quic/" "$cfg"
    sed -i.bak "s/^tcp_port = .*/tcp_port = $quic/" "$cfg"
    sed -i.bak "s/^udp_port = .*/udp_port = $udp/" "$cfg"
  fi
  # testnet 默认 pex=false；多节点需交换 peer 信息，否则除种子外难以互通
  if grep -q '^pex = false' "$cfg" 2>/dev/null; then
    sed -i.bak 's/^pex = false/pex = true/' "$cfg"
  fi
  rm -f "${cfg}.bak"

  local app_toml="$home/config/app.toml"
  if [[ -f "$app_toml" ]]; then
    if grep -q '^\[grpc\]' "$app_toml"; then
      sed -i.bak '/^\[grpc\]/,/^\[/ s/^enable = true/enable = false/' "$app_toml" || true
    fi
    if grep -q '^\[api\]' "$app_toml"; then
      sed -i.bak '/^\[api\]/,/^\[/ s/^enable = true/enable = false/' "$app_toml" || true
    fi
    rm -f "${app_toml}.bak"
  fi
}

echo "Patching config.toml [p2p] (quic/tcp/udp per node) for BiyaBFT..."
for i in $(seq 0 $((NODES - 1))); do
  quic=$((BASE_QUIC + i))
  udp=$((BASE_UDP + i))
  patch_node_for_biyabft "$i" "$quic" "$udp"
done

rm -f "$DATA_DIR/pids"
# BiyaBFT 的 libp2p 只认 config 里 p2p.seeds（或 SUPERNOVA_BOOTSTRAP_ENRS），
# 不会用 Comet 的 persistent_peers；且 multiaddr 里的 /p2p/<id> 是 libp2p ID，与 persistent_peers 里 nodeID@ 不同。
# 因此先只启动 node1，从日志解析 multiAddr，再写入 node2–4 的 seeds 后启动（与 run-4node-biyabft-cosmos-grpc.sh 一致）。
start_one() {
  local i="$1"
  local simd_idx=$((i - 1))
  local simd_home="$SIMD_TESTNET_DIR/node${simd_idx}/simd"
  local log="$DATA_DIR/simd-unified-node${i}.log"
  echo "  node $i  home=$simd_home  log=$log"
  "$SIMD_BIN" start \
    --home "$simd_home" \
    --with-comet=true \
    --api.enable=false \
    --grpc.enable=false \
    >"$log" 2>&1 &
  echo $! >>"$DATA_DIR/pids"
}

echo "Starting node 1 first (to obtain libp2p multiAddr for seeds) ..."
start_one 1
sleep 3

SEED=""
for _ in $(seq 1 45); do
  SEED=$(grep -oE 'multiAddr=/ip4/[^ ]+' "$DATA_DIR/simd-unified-node1.log" 2>/dev/null | head -1 | sed 's/^multiAddr=//') || true
  [[ -n "$SEED" ]] && break
  sleep 1
done

if [[ -z "$SEED" ]]; then
  echo "error: 未在 simd-unified-node1.log 中解析到 multiAddr=（请检查 P2P 是否启动）" >&2
  exit 1
fi
SEED="${SEED//0.0.0.0/127.0.0.1}"
echo "Node1 libp2p seed (p2p.seeds for nodes 2–4): $SEED"

for simd_idx in 1 2 3; do
  cfg="$SIMD_TESTNET_DIR/node${simd_idx}/simd/config/config.toml"
  sed -i.bak "s|^seeds = .*|seeds = \"$SEED\"|" "$cfg"
  rm -f "${cfg}.bak"
done

echo "Starting nodes 2–4 with seeds set ..."
for i in 2 3 4; do
  start_one "$i"
  sleep 2
done

wait_rpc() {
  local port="$1" label="$2" max_wait="${3:-120}"
  local t=0
  while [[ "$t" -lt "$max_wait" ]]; do
    if (echo >/dev/tcp/127.0.0.1/"$port") &>/dev/null; then
      echo "  $label 127.0.0.1:$port 已监听"
      return 0
    fi
    sleep 1
    t=$((t + 1))
  done
  echo "warning: 等待超时 $label :$port（可查看 $DATA_DIR/simd-unified-node*.log）" >&2
  return 1
}

echo "等待各节点 RPC 端口（testnet 单机上为 26657..）..."
for i in $(seq 1 "$NODES"); do
  wait_rpc $((26656 + i)) "node$i-rpc" 90 || true
done

echo ""
echo "已启动 $NODES 个一体节点。PID 列表: $DATA_DIR/pids"
echo "日志: $DATA_DIR/simd-unified-node*.log"
echo "停止: kill \$(cat $DATA_DIR/pids)"
echo ""
echo "=== 约 25s 后摘录 node1 日志（共识/出块/错误）==="
sleep 25
if [[ -f "$DATA_DIR/simd-unified-node1.log" ]]; then
  grep -E 'proposed|commit|Commit|Finalize|Finalized|ERR|WRN|Handshake|Best block|Supernova' "$DATA_DIR/simd-unified-node1.log" 2>/dev/null | tail -40 || tail -40 "$DATA_DIR/simd-unified-node1.log"
else
  echo "(无 simd-unified-node1.log)"
fi
