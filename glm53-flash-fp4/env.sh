# nvidia/GLM-5.3-Flash-FP4-Local を vLLM TP=2 (enda-spark = rank 0 + API、enda-gx10 = rank 1) で動かす値。
# start.sh / stop.sh が source する。中身はモデルカードの「2 x NVIDIA DGX Spark」の Manual launch を
# この 2 台に合わせたもので、レシピ (eugr/spark-vllm-docker) は使わない。
# どれも実行時に上書きできる (例: MAX_MODEL_LEN=500000 glm53-flash-fp4/start.sh restart)。理由は README.md。

# worker (rank 1) の ssh 先。CX7 のアドレスなので、そのまま VLLM_HOST_IP にもなる
export WORKER="${WORKER:-ken@10.0.0.2}"
# rank 0 の CX7 のアドレス (vLLM の master-addr、head の VLLM_HOST_IP)
export HEAD_IP="${HEAD_IP:-10.0.0.1}"
export MASTER_PORT="${MASTER_PORT:-29501}"
# API は docker bridge の GW だけで listen する (prism-gw が届き、LAN / tailscale からは見えない)。
# zsh が HOST にホスト名を入れているので HOST という名前は使わない (変えるなら GLM53FP4_HOST)
export API_HOST="${GLM53FP4_HOST:-172.28.0.1}"
export PORT="${GLM53FP4_PORT:-8888}"
export SERVED_NAME="${SERVED_NAME:-GLM-5.3-Flash-FP4-Local}"
export CONTAINER_NAME="${CONTAINER_NAME:-glm53-flash-fp4}"

# NCCL の制御面 (socket) とデータ面 (RoCE)。twin (enP2p1s0f0np0 / roceP2p1s0f0) は IPv4 が無いので 1 rail。
# モデルカードは twin 両方 ("rocep1s0f0,roceP2p1s0f0") を別サブネットで使えと書くが、それはネットワーク設定が
# 要るので今はやらない。2 rail にするなら twin に IPv4 を振ってから IB_HCA を書き換える (README.md)
export ETH_IF="${ETH_IF:-enp1s0f0np0}"
export IB_HCA="${IB_HCA:-rocep1s0f0}"
# RoCE v2 IPv4 の GID。両ノードとも 5 (qwen38-flash-next-dual で確認済み。モデルカードは指定なし = NCCL の自動選択)
export IB_GID_INDEX="${IB_GID_INDEX:-5}"

# vLLM の値。モデルカード / レシピ (0bdc9c94) の既定から変えたのは MAX_MODEL_LEN と GPU_MEMORY_UTILIZATION だけ
export MAX_MODEL_LEN="${MAX_MODEL_LEN:-262144}"          # カードは 500000。glm53-flash と同じ窓に揃える
export MAX_NUM_SEQS="${MAX_NUM_SEQS:-4}"
export MAX_NUM_BATCHED_TOKENS="${MAX_NUM_BATCHED_TOKENS:-4096}"
export NUM_SPECULATIVE_TOKENS="${NUM_SPECULATIVE_TOKENS:-5}"  # MTP
# カードは 0.87 (~106 GiB)。それだと head に technoplasm/vision (~8 GiB) の空きが残らないので下げる (README.md)
export GPU_MEMORY_UTILIZATION="${GPU_MEMORY_UTILIZATION:-0.80}"
# 空なら付けない。入れると KV を固定量にする (--kv-cache-memory-bytes。レシピ defaults の 8G は今のコマンドでは未使用)
export KV_CACHE_MEMORY_BYTES="${KV_CACHE_MEMORY_BYTES:-}"
# DRY_RUN=1 で両ノードの docker run を表示するだけ (何も止めず、書かず、起動しない)
export DRY_RUN="${DRY_RUN:-0}"

# ピン。モデルは両ノードの HF キャッシュに snapshots/<sha> が揃っていること、イメージは両ノードで同じ Id であること。
# latest は使わない (b12x のビルドは実験的で、日々変わる)
export MODEL_ID="nvidia/GLM-5.3-Flash-FP4-Local"
export MODEL_REVISION="${MODEL_REVISION:-76348ddb2be2e35e39ecfc00e75dc07703f4f3d5}"
export IMAGE="${IMAGE:-eugr/spark-vllm-b12x:nightly-20261015}"
