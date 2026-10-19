#!/usr/bin/env bash
# nvidia/GLM-5.3-Flash-FP4-Local を vLLM TP=2 で enda-spark (rank 0 + API) と enda-gx10 (rank 1, headless) に起動する。
# モデルカードの Manual launch (docker run + vllm serve) を env.sh の値で組み立てるだけ。レシピは使わない。
#   glm53-flash-fp4/start.sh                 # 起動 (両ノードで動いていれば何もしない)
#   glm53-flash-fp4/start.sh restart         # stop.sh してから起動 (設定を変えたあと)
#   glm53-flash-fp4/start.sh -- --foo 1      # -- 以降は両ノードの vllm serve に追加で渡る
#   DRY_RUN=1 glm53-flash-fp4/start.sh       # 両ノードの docker run を表示するだけ。何も止めず、書かず、起動しない
# **172.28.0.1:8888 の他のモデル (glm53-flash-tf / vllm-qwen38-fn / DeepSeek / Qwen 2 台構成) とは排他。**
# ポートが埋まっていたら止まる (他のモデルを勝手に止めない)。重み・イメージも取りに行かない (README.md の手順で入れる)。
set -euo pipefail
here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
source "$here/env.sh"

die()  { echo "[glm53-flash-fp4/start.sh] ERROR: $*" >&2; exit 1; }
warn() { echo "[glm53-flash-fp4/start.sh] WARN: $*" >&2; }
info() { echo "[glm53-flash-fp4/start.sh] $*"; }

MODE=start
case "${1:-}" in restart) MODE=restart; shift ;; --) ;; "") ;; *) [[ "$1" == -* ]] || die "不明な引数: $1 (start / restart / -- <vllm serve の追加引数>)" ;; esac
[[ "${1:-}" == -- ]] && shift
EXTRA=("$@")
DRY=0; [[ "$DRY_RUN" == 1 ]] && DRY=1
# DRY_RUN では止まらずに続け、本番なら止まる理由を全部表示する
fail() { if (( DRY )); then warn "DRY_RUN: $* (本番ならここで止まる)"; else die "$*"; fi; }

WORKER_IP="${WORKER#*@}"
WREACH=1   # DRY_RUN で worker に届かないときは 0 (worker 側の確認は飛ばし、コマンドだけ表示する)
wssh() { (( WREACH )) || return 255; ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER" "$@"; }
command -v docker >/dev/null || die "docker が無い"
state_here()   { local s; s=$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null) || s=none; echo "$s"; }
state_worker() { (( WREACH )) || { echo unreachable; return; }
                 wssh "s=\$(docker inspect -f '{{.State.Running}}' $CONTAINER_NAME 2>/dev/null) || s=none; echo \$s"; }
port_busy()    { ss -ltn "sport = :$PORT" 2>/dev/null | grep -q LISTEN; }
port_fail()    { fail "port $PORT は使用中: $(ss -ltnp "sport = :$PORT" 2>/dev/null | tail -n +2 | tr -s ' ')
    glm53-flash-tf / vllm-qwen38-fn / DeepSeek / Qwen 2 台構成のどれかが動いている。先にそちらを止めること (ここでは止めない)"; }

# ポート: 自分のコンテナがここで動いていないのに 8888 が埋まっていれば、他のモデルが居る。最初に止まる
# (ロードし切ったあとで bind に失敗するのを防ぐ。他のモデルは勝手に止めない)
sh=$(state_here)
[[ "$sh" == true ]] || ! port_busy || port_fail
wssh true 2>/dev/null || { WREACH=0; fail "worker ($WORKER) に ssh できない"; }
(( WREACH )) || info "DRY_RUN: worker 側の確認は飛ばして続ける"

state="$HOME/.cache/glm53-flash-fp4"
if (( ! DRY )); then
  mkdir -p "$state"
  exec 8>"$state/start.lock"
  flock -n 8 || die "別の start.sh が動いている。終わるまで待つこと"
else
  info "DRY_RUN=1: 確認して docker run を表示するだけ。何も止めず、書かず、起動しない"
fi

# --- もう動いている? ---------------------------------------------------------------------
sw=$(state_worker)
if [[ "$MODE" == restart ]]; then
  if (( DRY )); then info "DRY_RUN: restart なら先に glm53-flash-fp4/stop.sh が走る (head: $sh, worker: $sw)"
  else "$here/stop.sh"; sh=none; sw=none; fi
elif [[ "$sh" == true && "$sw" == true ]] && (( ! DRY )); then
  info "$CONTAINER_NAME は両ノードで動いている (http://$API_HOST:$PORT/v1)。何もしない"
  info "設定を変えたなら glm53-flash-fp4/start.sh restart、止めるなら glm53-flash-fp4/stop.sh"
  exit 0
fi
[[ "$sh" == none && ( "$sw" == none || "$sw" == unreachable ) ]] ||
  fail "$CONTAINER_NAME が残っている (head: $sh, worker: $sw)。片方だけ / 停止済みのものは glm53-flash-fp4/stop.sh で片付けてから (ログが残る)"

# --- 前提の確認 ----------------------------------------------------------------------------
# ポート (restart で自分を止めたあとにもう一度)
if (( ! DRY )) || [[ "$sh" == true ]]; then ! port_busy || port_fail; fi
# bind 先のブリッジ (prism-gw の compose network) があること
ip -o -4 addr show | grep -q " inet $API_HOST/" || fail "$API_HOST がこのホストに無い (compose の network が無い? docker compose up -d prism-gw)"

# イメージ: 両ノードに同じ Id であること (pull はしない。nightly タグは後で中身が変わりうるので Id で比べる)
id_here=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
id_there=$(wssh "docker image inspect -f '{{.Id}}' $IMAGE 2>/dev/null" || true)
[[ -n "$id_here" ]] || fail "head に $IMAGE が無い (docker pull $IMAGE)"
[[ -n "$id_there" ]] || (( ! WREACH )) || fail "worker に $IMAGE が無い (ssh $WORKER docker pull $IMAGE、または docker save | ssh docker load)"
[[ -z "$id_here" || -z "$id_there" || "$id_here" == "$id_there" ]] ||
  fail "$IMAGE の Id が両ノードで違う (head ${id_here:7:12} / worker ${id_there:7:12})。head のものを docker save | ssh docker load で入れ直す"

# 重み: vLLM は HF_HUB_OFFLINE=1 で MODEL_ID を refs/main から解決するので、両ノードで
# snapshots/<ピン> が揃っていて refs/main = ピン であることを保証する (hf download --revision <sha> は refs/main を書かない)
hub_dir="models--${MODEL_ID//\//--}"
check_snapshot() {  # check_snapshot <write 0|1> <run-prefix...>: そのノードのピンの snapshot を確かめる
  local write=$1; shift
  "$@" bash -s "$hub_dir" "$MODEL_REVISION" "$write" <<'EOS'
d="${HF_HOME:-$HOME/.cache/huggingface}/hub/$1"; rev=$2; write=$3; s="$d/snapshots/$rev"
[ -d "$s" ] || { echo "$s が無い"; exit 3; }
ls "$d"/blobs/*.incomplete >/dev/null 2>&1 && { echo "$d/blobs に *.incomplete がある (ダウンロード / コピーの途中)"; exit 5; }
idx="$s/model.safetensors.index.json"
[ -e "$idx" ] || { echo "$idx が無い"; exit 6; }
miss=$(grep -o '"[^"]*\.safetensors"' "$idx" | tr -d '"' | sort -u | while read -r f; do [ -e "$s/$f" ] || echo "$f"; done)
[ -z "$miss" ] || { echo "shard が欠けている: $(echo $miss | head -c 300)"; exit 7; }
if [ -f "$d/refs/main" ]; then
  cur=$(tr -d '[:space:]' < "$d/refs/main")
  [ "$cur" = "$rev" ] || { echo "refs/main が $cur (ピン $rev ではない)"; exit 4; }
elif [ "$write" = 1 ]; then
  mkdir -p "$d/refs" && printf %s "$rev" > "$d/refs/main" && echo "refs/main を書いた ($rev)"
else
  echo "refs/main が無い (本番なら $rev を書く)"
fi
EOS
}
w=1; (( DRY )) && w=0
out=$(check_snapshot $w env) && { [[ -z "$out" ]] || info "head: $out"; } || fail "head: $out"
if (( WREACH )); then
  out=$(check_snapshot $w wssh) && { [[ -z "$out" ]] || info "worker: $out"; } ||
    fail "worker: $out
    head から rsync で入れる (README.md「gx10 へのコピー」)"
fi

# 空きメモリ: vLLM は起動時の空きが GPU_MEMORY_UTILIZATION x 全体 に足りないと止まる。ここでは警告だけ
mem_line='awk '\''/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%.1f %.1f\n", t/1048576, a/1048576}'\'' /proc/meminfo'
read -r tot_here av_here < <(bash -c "$mem_line")
read -r tot_there av_there < <(wssh "$mem_line" || echo "0 0")
for n in "head $tot_here $av_here" "worker $tot_there $av_there"; do
  read -r name tot av <<<"$n"
  [[ "$tot" != 0 ]] || continue   # 届かなかった worker
  need=$(awk -v t="$tot" -v u="$GPU_MEMORY_UTILIZATION" 'BEGIN{printf "%.1f", t*u}')
  if awk -v a="$av" -v n="$need" 'BEGIN{exit !(a < n)}'; then
    warn "$name の空きが ${av} GiB (要 ${need} GiB = ${tot} x $GPU_MEMORY_UTILIZATION)。vLLM が起動時に止まる。他の GPU の仕事を止めるか GPU_MEMORY_UTILIZATION を下げる"
  else
    info "$name: 空き ${av} GiB / 要 ${need} GiB (起動後の残りは ~$(awk -v a="$av" -v n="$need" 'BEGIN{printf "%.1f", a-n}') GiB)"
  fi
done

# --- docker run を組み立てる -----------------------------------------------------------------
# 環境変数はモデルカードの「Both nodes share the same environment」そのまま + NCCL / socket の向き先
env_common=(
  CUTE_DSL_ARCH=sm_121a SAFETENSORS_FAST_GPU=1
  VLLM_ENABLE_ROCE_ALLREDUCE=1 VLLM_ROCE_ALLREDUCE_MAX_SIZE=2MB
  NCCL_BUFFSIZE=1048576 NCCL_MAX_CTAS=8
  VLLM_WORKER_MULTIPROC_METHOD=spawn VLLM_SSM_CONV_STATE_LAYOUT=DS
  VLLM_USE_AOT_COMPILE=1 VLLM_USE_MEGA_AOT_ARTIFACT=1 VLLM_USE_V2_MODEL_RUNNER=1 VLLM_ENABLE_PCIE_ALLREDUCE=0
  B12X_POLICY_MODE=auto VLLM_B12X_MOE_FP4_FORCE_A16=1 B12X_W4A16_A4_PREFILL=1
  MN_IF_NAME="$ETH_IF" UCX_NET_DEVICES="$ETH_IF" NCCL_SOCKET_IFNAME="$ETH_IF"
  NCCL_IB_HCA="$IB_HCA" NCCL_IB_DISABLE=0 NCCL_IB_GID_INDEX="$IB_GID_INDEX"
  OMPI_MCA_btl_tcp_if_include="$ETH_IF" GLOO_SOCKET_IFNAME="$ETH_IF" TP_SOCKET_IFNAME="$ETH_IF"
  NCCL_IGNORE_CPU_AFFINITY=1 MASTER_PORT="$MASTER_PORT" HEAD_IP="$HEAD_IP"
  HF_HUB_OFFLINE=1
)
env_args() { local e; for e in "${env_common[@]}" "VLLM_HOST_IP=$1"; do printf -- '-e\n%s\n' "$e"; done; }
# $HOME で始まるものは worker では向こうの $HOME に展開させる (下の remote 組み立て)
run_args=(--privileged --gpus all --ipc host --network host --shm-size=16g
          --ulimit nofile=1048576:1048576 --ulimit memlock=-1 --ulimit stack=67108864
          -v '$HOME/.cache/huggingface:/root/.cache/huggingface'
          -v '$HOME/.cache/vllm:/root/.cache/vllm'
          -v '$HOME/.cache/flashinfer:/root/.cache/flashinfer'
          -v '$HOME/.triton:/root/.triton'
          -v '$HOME/.cache/b12x:/root/.cache/b12x'
          --entrypoint vllm)
cache_dirs='$HOME/.cache/huggingface $HOME/.cache/vllm $HOME/.cache/flashinfer $HOME/.triton $HOME/.cache/b12x'
serve=(serve "$MODEL_ID"
  --served-model-name "$SERVED_NAME"
  --tensor-parallel-size 2
  --mamba-cache-mode align --enable-prefix-caching --enable-chunked-prefill
  --dtype bfloat16 --kv-cache-dtype fp8 --quantization modelopt_mixed
  --attention-backend B12X --block-size 256 --moe-backend b12x --linear-backend b12x
  --no-enable-flashinfer-autotune --load-format b12x
  --max-model-len "$MAX_MODEL_LEN" --max-num-seqs "$MAX_NUM_SEQS" --max-num-batched-tokens "$MAX_NUM_BATCHED_TOKENS"
  --speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":$NUM_SPECULATIVE_TOKENS,\"moe_backend\":\"humming\",\"attention_backend\":\"B12X\"}"
  --reasoning-parser glm45 --tool-call-parser glm47 --enable-auto-tool-choice
  --gpu-memory-utilization "$GPU_MEMORY_UTILIZATION"
  ${KV_CACHE_MEMORY_BYTES:+--kv-cache-memory-bytes "$KV_CACHE_MEMORY_BYTES"}
  --nnodes 2 --master-addr "$HEAD_IP" --master-port "$MASTER_PORT"
  "${EXTRA[@]}")
mapfile -t env_w < <(env_args "$WORKER_IP")
mapfile -t env_h < <(env_args "$HEAD_IP")
# worker は API を持たない (--headless)。--host / --port は head だけ
worker_cmd=(docker run -d --name "$CONTAINER_NAME" "${run_args[@]}" "${env_w[@]}" "$IMAGE" "${serve[@]}" --node-rank 1 --headless)
head_cmd=(docker run -d --name "$CONTAINER_NAME" "${run_args[@]//\$HOME/$HOME}" "${env_h[@]}" "$IMAGE" "${serve[@]}"
          --node-rank 0 --host "$API_HOST" --port "$PORT")
remote="mkdir -p $cache_dirs &&"
for a in "${worker_cmd[@]}"; do
  case "$a" in '$HOME'*) remote+=" \"$a\"" ;; *) remote+=" $(printf '%q' "$a")" ;; esac
done

if (( DRY )); then
  printf '[dry-run] rank 1 on %s (先に起動):\n  %s\n' "$WORKER" "$remote"
  printf '[dry-run] rank 0 here:\n  %s\n' "$(printf '%q ' "${head_cmd[@]}" | sed 's/ $//')"
  exit 0
fi

# --- 起動: worker → head の順 (モデルカード: start workers before the head) ---------------------
info "rank 1 を $WORKER で起動"
wssh "$remote" >/dev/null || die "worker で docker run に失敗"
info "rank 0 をここで起動 (API: http://$API_HOST:$PORT/v1, model: $SERVED_NAME)"
eval "mkdir -p ${cache_dirs}"
"${head_cmd[@]}" >/dev/null || die "head で docker run に失敗 (worker は glm53-flash-fp4/stop.sh で止める)"

# /health が 200 になるまで待つ。どちらかのコンテナが落ちたら止まる (タイムアウトは無い)
t0=$SECONDS
until curl -sf --max-time 3 "http://$API_HOST:$PORT/health" >/dev/null 2>&1; do
  if [[ "$(state_here)" != true ]]; then
    docker logs --tail 40 "$CONTAINER_NAME" 2>&1 | sed 's/^/  head| /' >&2
    die "rank 0 が落ちた。ログを見て glm53-flash-fp4/stop.sh で片付ける"
  fi
  if [[ "$(state_worker)" != true ]]; then
    wssh "docker logs --tail 40 $CONTAINER_NAME 2>&1" | sed 's/^/  worker| /' >&2 || true
    die "rank 1 が落ちた。ログを見て glm53-flash-fp4/stop.sh で片付ける"
  fi
  (( (SECONDS - t0) % 60 < 10 )) && info "ロード中 ($(( (SECONDS - t0) / 60 )) 分経過)。docker logs -f $CONTAINER_NAME"
  sleep 10
done
info "起動した ($(( (SECONDS - t0) / 60 )) 分): http://$API_HOST:$PORT/v1"
curl -s --max-time 5 "http://$API_HOST:$PORT/v1/models" | python3 -c 'import json,sys
for m in json.load(sys.stdin).get("data", []): print("  model:", m.get("id"), " max_model_len:", m.get("max_model_len"))' || true
