# GLM-5.3-Flash FP4-Local (vLLM TP=2, Spark 2 台)

`nvidia/GLM-5.3-Flash-FP4-Local`（NVIDIA の QAD NVFP4、~166 GiB）を、モデルカードの「2 x NVIDIA DGX Spark」節の
Manual launch どおりに vLLM TP=2 で動かすラッパー。レシピ（`eugr/spark-vllm-docker` の `run-recipe.sh`、
Ray / ビルド / 配布まで面倒を見る）は使わず、カードの `docker run` + `vllm serve` を `env.sh` の値で組み立てるだけ。
submodule は無い。

- head = enda-spark（rank 0 + API）、worker = enda-gx10（rank 1, `--headless`, `ken@10.0.0.2`）。CX7 port 0 で直結
- API: `http://172.28.0.1:8888/v1`、モデル ID **`GLM-5.3-Flash-FP4-Local`**（`--served-model-name`）
- コンテナ名は両ノードとも `glm53-flash-fp4`
- **172.28.0.1:8888 を使う他のモデル（`glm53-flash-tf` = EXL3 版、compose の `vllm-qwen38-fn`、DeepSeek、
  Qwen の 2 台構成）とは排他。** `start.sh` は 8888 が埋まっていると最初に止まる（他を勝手に止めない）
- prism-gw のルートはまだ無い（起動するときに `gateway/config.yaml` に足す）

## 起動・停止

```bash
glm53-flash-fp4/start.sh                # 起動。両ノードで動いていれば何もしない
glm53-flash-fp4/start.sh restart        # stop.sh してから起動 (設定を変えたあと)
glm53-flash-fp4/start.sh -- --foo 1     # -- 以降は両ノードの vllm serve に追加で渡る
DRY_RUN=1 glm53-flash-fp4/start.sh      # 確認して両ノードの docker run を表示するだけ。何も止めず、書かず、起動しない
glm53-flash-fp4/stop.sh                 # head → worker の順に docker stop、ログを保存して rm

docker logs -f glm53-flash-fp4                   # rank 0 (API)
ssh ken@10.0.0.2 docker logs -f glm53-flash-fp4  # rank 1
curl -s http://172.28.0.1:8888/health
```

`start.sh` は次の順に確かめ、どれかが駄目なら起動しない（`DRY_RUN=1` では警告にして最後まで続ける）。

1. 8888 が空いている（自分のコンテナがここで動いているときを除く）
2. worker に ssh できる。`glm53-flash-fp4` がどちらにも残っていない（片方だけ・停止済みは `stop.sh` で片付ける）
3. bind 先 `172.28.0.1`（prism-gw の compose network）がある
4. イメージ `eugr/spark-vllm-b12x:nightly-20261015` が両ノードにあり、`.Id` が同じ（pull はしない）
5. 両ノードの HF キャッシュに `snapshots/76348ddb…` があり、`blobs/*.incomplete` が無く、
   `model.safetensors.index.json` の shard が全部ある。`refs/main` がピンを指す（無ければ書く。別の sha なら止まる。
   vLLM は `HF_HUB_OFFLINE=1` で `MODEL_ID` を `refs/main` から解決し、`hf download --revision <sha>` は `refs/main` を書かない）
6. 空きメモリが `GPU_MEMORY_UTILIZATION x 全体` 以上（足りなければ警告だけ。vLLM が起動時に止まる）

そのあと worker → head の順に `docker run -d`（カード: start workers before the head）し、head の `/health` が
200 になるまで待つ（タイムアウトは無い。どちらかのコンテナが落ちればログの末尾を出して止まる）。
コンテナは `--rm` 無しで起動するので、落ちたあとでも `stop.sh` がログを `~/.cache/glm53-flash-fp4/logs/` に
gzip で残せる（両ノード）。

## モデルカードから変えた値（`env.sh`）

カードの環境変数（`CUTE_DSL_ARCH` 〜 `B12X_W4A16_A4_PREFILL`）と `vllm serve` の引数は、下の表以外そのまま。
どれも実行時に上書きできる（`MAX_MODEL_LEN=500000 glm53-flash-fp4/start.sh restart` など）。
`HOST` は zsh がホスト名を入れているので使わず、API の bind は `GLM53FP4_HOST` / `GLM53FP4_PORT` で変える。

| 変数 | 値（カード） | 理由 |
|---|---|---|
| イメージ | `eugr/spark-vllm-b12x:nightly-20261015`（`:latest`） | 2026-10-15 時点の latest に固定。b12x のビルドは実験的で日々変わる |
| モデル revision | `76348ddb2be2e35e39ecfc00e75dc07703f4f3d5`（無し = main） | 両ノードで同じものを読むため。`refs/main` で保証する（上の 5） |
| `--host` / `--port` | `172.28.0.1` / `8888`（`0.0.0.0` / `8000`） | 他の大物と同じ。docker bridge の GW だけで listen し、prism-gw は届き、LAN と tailscale からは見えない。worker は `--headless` で API を持たないので付けない |
| `--served-model-name` | `GLM-5.3-Flash-FP4-Local`（無し = `nvidia/GLM-5.3-Flash-FP4-Local`） | `/` 無しの短い ID |
| `IB_HCA`（→ `NCCL_IB_HCA`） | `rocep1s0f0`（`rocep1s0f0,roceP2p1s0f0`） | 下記「1 rail」 |
| `IB_GID_INDEX`（→ `NCCL_IB_GID_INDEX`） | `5`（指定なし） | 両ノードとも RoCE v2 IPv4 の GID は 5（qwen38-flash-next-dual で確認済み） |
| `VLLM_HOST_IP` | `10.0.0.1` / `10.0.0.2`（指定なし） | レシピの launch-cluster.sh と同じく各ノードの CX7 アドレスを渡す |
| `HF_HUB_OFFLINE` | `1`（`HF_TOKEN` を渡す） | ダウンロード済みのものだけ使う。トークンはコンテナに入れない |
| `MAX_MODEL_LEN` | `262144`（500000） | glm53-flash（EXL3 版）と同じ窓に揃える。KV を小さくしても 1 リクエスト分が入るように（下記「メモリ」） |
| `GPU_MEMORY_UTILIZATION` | `0.80`（0.87） | 下記「メモリ」 |
| `KV_CACHE_MEMORY_BYTES` | 空 = 付けない | レシピの `defaults` に `kv_cache_memory_bytes: 8G` があるが、2026-10-16 のコマンド（0bdc9c94）は参照していない（2M KV にするため外した名残）。KV を固定量にしたいときだけ `KV_CACHE_MEMORY_BYTES=8G` などで `--kv-cache-memory-bytes` を足す |
| マウント | カードと同じ（HF キャッシュ・`~/.cache/{vllm,flashinfer,b12x}`・`~/.triton`） | コンパイル済みカーネル / AOT のキャッシュを両ノードに残す |

**1 rail。** モデルカードは「twin 両方（`rocep1s0f0,roceP2p1s0f0`）を別サブネットで使え」と書く。この 2 台は
`enp1s0f0np0` に 10.0.0.1/24 / 10.0.0.2/24 があるだけで、twin（`enP2p1s0f0np0` / `roceP2p1s0f0`）には IPv4 が無い。
IPv4 が無いと RoCE v2 IPv4 の GID（index 5）が twin に無く、そのまま並べても NCCL がそのデバイスを使えないので、既定は 1 rail（`NCCL_IB_HCA=rocep1s0f0`）にした。
2 rail にするなら、両ノードの twin に別サブネットの IPv4 を振って（例 10.0.1.1/24 / 10.0.1.2/24、ネットワーク設定の
変更なので別途）から `IB_HCA=rocep1s0f0,roceP2p1s0f0` で起動する。twin 側の GID index が 5 になるかはそのとき確かめる
（`NCCL_IB_GID_INDEX` は全デバイス共通）。EXL3 版・Qwen 2 台構成もいまは 1 rail で動いている。

**メモリ。** vLLM は `GPU_MEMORY_UTILIZATION x 全体`（spark は 121.7 GiB）を起動時の空きから取り、重みと
活性化を引いた残りを KV に回す。カードの 0.87 は ~105.9 GiB で、qwen38-flash-next-dual の実測（0.80 で配信中の
head の MemAvailable 4.5 GiB、0.01 ≈ 1.1 GiB）から見ると head に technoplasm/vision（~8 GiB）の空きが残らない。
0.80（~97.4 GiB）にした。重みは 1 ノード ~83 GiB（166 / 2）なので KV と活性化に ~14 GiB 残る見込み。
カードは 0.87 で「2M トークンの FP8 KV」なので、0.80 でも 262,144 の窓 x `--max-num-seqs 4` は入るはず（未確認）。
それでも vision の空きが足りなければ、`GPU_MEMORY_UTILIZATION` をさらに下げるか `KV_CACHE_MEMORY_BYTES=8G`
（レシピが 2026-09-06 に「メモリの圧迫を和らげるため」入れていた値）を試す。

## gx10 に要るもの

- `~/.cache/huggingface/hub/models--nvidia--GLM-5.3-Flash-FP4-Local/`
  （`blobs/`、`snapshots/76348ddb2be2e35e39ecfc00e75dc07703f4f3d5/`、`refs/main` = そのピン。~166 GiB）
- イメージ `eugr/spark-vllm-b12x:nightly-20261015`（head と同じ `.Id`）
- ken が docker group、`~/.cache/{huggingface,vllm,flashinfer,b12x}` と `~/.triton` が書ける

gx10 は 2026-10-19 時点で空きが足りず未配置。場所を作ってから下の手順で入れる。

## gx10 へのコピー（CX7 経由）

head のダウンロードが終わってから。**この huggingface_hub は実体を repo の `blobs/` ではなく
共有の `~/.cache/huggingface/hub/blobs/<2桁>/<sha>` に置き**、`models--…/blobs/` には小さいリンクしか
残らない（2026-10-19 実測: `models--…` の `du` は 608K、`du -L` の snapshot は 166G）。なので blob 単位では
送らず、**snapshot を `-L` で実体化して**送る（worker 側は snapshot に実ファイルが並ぶ形。vLLM の
`HF_HUB_OFFLINE=1` 読み込みはそれで通る）。2026-10-19 にこの手順で 166G を送り、照合 OK。

```bash
H=$HOME/.cache/huggingface/hub
W=ken@10.0.0.2
SSH='ssh -c aes128-gcm@openssh.com -o Compression=no'
d=models--nvidia--GLM-5.3-Flash-FP4-Local; r=76348ddb2be2e35e39ecfc00e75dc07703f4f3d5
ssh $W "mkdir -p .cache/huggingface/hub/$d/snapshots/$r/tensors .cache/huggingface/hub/$d/refs"
# 1) snapshot の各ファイルを実体で 8 並列
(cd $H/$d/snapshots/$r && find -L . -type f -printf '%P\n') |
  xargs -P8 -I{} rsync -aL --partial -e "$SSH" $H/$d/snapshots/$r/{} $W:.cache/huggingface/hub/$d/snapshots/$r/{}
# 2) refs/main
ssh $W "printf %s $r > .cache/huggingface/hub/$d/refs/main"
# 3) 照合 (何も出なければ OK)
diff <(cd $H/$d/snapshots/$r && find -L . -type f -printf '%P %s\n' | LC_ALL=C sort) \
     <(ssh $W "cd .cache/huggingface/hub/$d/snapshots/$r && find -L . -type f -printf '%P %s\n' | LC_ALL=C sort") &&
  echo "$d OK"

# イメージ (gx10 で pull が通らなければ head から)
docker save eugr/spark-vllm-b12x:nightly-20261015 | ssh ken@10.0.0.2 docker load
```

## 未確認

- **1 rail で性能が出るか。** カードの検証は 2 rail。`VLLM_ENABLE_ROCE_ALLREDUCE`（vLLM 側の RoCE allreduce）が
  `NCCL_IB_HCA` のデバイスを使うのか、自前で twin を探すのかも見ていない。起動したら decode の tok/s を EXL3 版と比べる
- **`GPU_MEMORY_UTILIZATION=0.80` で入るか、配信中に vision の空きが残るか。** 上の見込みは qwen の実測からの推算。
  起動ログの KV のトークン数と、配信中の `free -g` を見て決め直す
- **`--entrypoint vllm` で起動できるか。** カードは `--entrypoint /bin/bash` で入ってから `vllm serve` を打つ。
  イメージの PATH に `vllm` がある前提
- `/v1/models` が `max_model_len` を返すか（vLLM なので返すはず）。prism-gw のルートを足すときに確かめる
- reasoning parser `glm45` / tool parser `glm47` での `reasoning_effort` の効き方（EXL3 版は gateway で `low` を既定にしている）
