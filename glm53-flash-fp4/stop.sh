#!/usr/bin/env bash
# GLM-5.3-Flash-FP4-Local (vLLM TP=2) を両ノードで止める: head → worker の順に docker stop (正常終了させる。
# --ipc host なので SIGKILL だと /dev/shm にセグメントが残る)、ログを ~/.cache/glm53-flash-fp4/logs/ に gzip で
# 残してから docker rm する (両ノード。コンテナは --rm 無しで起動しているので、落ちたあとでもログが取れる)。
#   glm53-flash-fp4/stop.sh            /   DRY_RUN=1 glm53-flash-fp4/stop.sh   # 何を止めるかの表示だけ
set -euo pipefail
here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
source "$here/env.sh"

warn() { echo "[glm53-flash-fp4/stop.sh] WARN: $*" >&2; }
info() { echo "[glm53-flash-fp4/stop.sh] $*"; }
wssh() { ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER" "$@"; }
T="${STOP_TIMEOUT:-30}"

here_on=0; there_on=0; reach=1
docker inspect "$CONTAINER_NAME" >/dev/null 2>&1 && here_on=1
if ! wssh true 2>/dev/null; then
  reach=0; warn "worker ($WORKER) に ssh できない: rank 1 はそのまま"
elif wssh "docker inspect $CONTAINER_NAME >/dev/null 2>&1"; then
  there_on=1
fi
if (( ! here_on && ! there_on )); then info "$CONTAINER_NAME はどちらのノードにも無い: 何もしない"; exit 0; fi

# 処理中のリクエストがあれば知らせる (切れる)
busy=$(curl -s --max-time 3 "http://$API_HOST:$PORT/metrics" 2>/dev/null |
       awk '/^vllm:num_requests_running/ {s += $NF} END {printf "%d", s}' || true)
(( ${busy:-0} == 0 )) || warn "処理中のリクエストが ${busy} 件ある。切れる"

save='d=$HOME/.cache/glm53-flash-fp4/logs; mkdir -p "$d"; f="$d/'"$CONTAINER_NAME"'-$(date +%Y%m%d-%H%M%S)-$1.log.gz"; docker logs '"$CONTAINER_NAME"' 2>&1 | gzip > "$f" && echo "$f"'
if [[ "$DRY_RUN" == 1 ]]; then
  info "DRY_RUN=1: 何も止めない"
  (( here_on ))  && printf '[dry-run] rank 0 here:\n  docker stop -t %s %s; (ログを ~/.cache/glm53-flash-fp4/logs/ に保存); docker rm -f %s\n' "$T" "$CONTAINER_NAME" "$CONTAINER_NAME"
  (( there_on )) && printf '[dry-run] rank 1 on %s:\n  docker stop -t %s %s; (ログを向こうの ~/.cache/glm53-flash-fp4/logs/ に保存); docker rm -f %s\n' "$WORKER" "$T" "$CONTAINER_NAME" "$CONTAINER_NAME"
  exit 0
fi

if (( here_on )); then
  info "rank 0 を止める (最大 ${T}s)"
  docker stop -t "$T" "$CONTAINER_NAME" >/dev/null 2>&1 || true
fi
if (( there_on )); then
  info "rank 1 を $WORKER で止める (最大 ${T}s)"
  wssh "docker stop -t $T $CONTAINER_NAME >/dev/null 2>&1 || true" || true
fi
if (( here_on )); then
  f=$(bash -c "$save" _ rank0) && info "rank 0 のログ: $f" || warn "rank 0 のログを保存できなかった"
  docker rm -f "$CONTAINER_NAME" >/dev/null
fi
if (( there_on )); then
  f=$(wssh bash -c "$(printf '%q' "$save")" _ rank1) && info "rank 1 のログ ($WORKER): $f" || warn "rank 1 のログを保存できなかった"
  wssh "docker rm -f $CONTAINER_NAME >/dev/null"
fi
info "止めた"
