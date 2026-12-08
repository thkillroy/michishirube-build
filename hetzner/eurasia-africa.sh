#!/bin/bash
# MICHISHIRUBE：Hetzner の借りたサーバーで「ユーラシア＋アフリカの道のデータ」を1つに作り、自分のサーバー（XServer kilroy）へ送る
# 地域：ヨーロッパ・アジア（中国・モンゴルを含む）・アフリカ・ロシア を1つに合わせる（陸の道とフェリーでつながる所は全部1つ）
# 置き場所：GitHub thkillroy/michishirube-build の hetzner/eurasia-africa.sh ／ ローカル E:\AppDEV\michishirube-build\hetzner\
# 使い方（Hetzner のサーバーの中で。1行ずつ打つ）：
#   tmux new -s build
#   bash /root/eurasia-africa.sh            ← 作って、試して、送って、入れ替える（同時の数は最初から8）
#   SEND=0 bash /root/eurasia-africa.sh     ← 作って試すだけ（送らない）
# ヨーロッパのテスト（12/8）の結果：同時16 は 32GB で足りず止まった／同時8 でメモリ最大 約15GB。そのため最初から8にし、予備メモリ32GBも自動で作る
# 中身は GitHub の valhalla-deploy.yml と同じやり方（同じ Valhalla の版・同じ試し方・同じ容量の確認・同じ swap.sh）
# 分かること：作る時間・メモリの最大・ディスクの最大・出来たデータの大きさ・送る時間
# 地図データ：OpenStreetMap（© OpenStreetMap contributors、ODbL）を Geofabrik から取得
set -euo pipefail

G=eurasia-africa
REGIONS="europe asia africa russia"
SEND="${SEND:-1}"
THREADS="${THREADS:-8}"
VPS="deploy@153.115.44.205"
KEY="$HOME/.ssh/build_deploy"
W=/root/work
LOG="$W/result.txt"

mkdir -p "$W/data/valhalla_tiles"
cd "$W"
say() { echo "$*" | tee -a "$LOG"; }
: > "$LOG"
say "== 開始 $(date '+%F %T')  同時の数 $THREADS  送る=$SEND"

# ── 0. 送る準備の確認（作った後で送れないと時間とお金のむだなので、最初に確かめる）──
if [ "$SEND" = 1 ]; then
  [ -s "$KEY" ] || { echo "鍵 $KEY が無い（手順書の 4-3）"; exit 1; }
  chmod 600 "$KEY"
  S="ssh -i $KEY -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
  $S "$VPS" "grep -q 'eurasia-africa)' /srv/valhalla/bin/swap.sh" \
    || { echo "サーバーの swap.sh に eurasia-africa がまだ無い"; exit 1; }
  FREE0=$($S "$VPS" "df -Pm /srv/valhalla | awk 'NR==2{print \$4}'")
  say "サーバーの空き（作る前）${FREE0}MB"
  [ "$FREE0" -gt 80000 ] || { echo "サーバーの空きが80GBより少ない"; exit 1; }
fi

# ── 予備のメモリ（無ければ32GB作る。足りなくなっても止まらず遅くなるだけにする）──
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 32G /swapfile && chmod 600 /swapfile && mkswap /swapfile > /dev/null && swapon /swapfile
fi
say "予備のメモリ $(free -g | awk '/Swap:/{print $2}')GB"

# ── 1. 道具 ──
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq docker.io osmium-tool rsync python3 > /dev/null
systemctl start docker
IMG=ghcr.io/valhalla/valhalla:latest
docker pull -q "$IMG" > /dev/null
IMG=$(docker image inspect --format '{{index .RepoDigests 0}}' "$IMG")
say "使う image: $IMG"

# ── メモリとディスクの最大を30秒ごとに記録（後で一番大きい所を出す）──
( while true; do
    echo "$(date +%T) $(free -m | awk '/Mem:/{print $3}') $(df -Pm / | awk 'NR==2{print $3}')" >> "$W/usage.log"
    sleep 30
  done ) &
WATCH=$!
trap 'kill $WATCH 2>/dev/null || true' EXIT

# ── 2. 地図データ（地域ごとに取って、重なりを除いて1つにする）──
start=$(date +%s)
mkdir -p src
for r in $REGIONS; do
  curl -fL --retry 3 -o "src/$r.osm.pbf" "https://download.geofabrik.de/${r}-latest.osm.pbf"
  say "$r: $(( $(stat -c %s "src/$r.osm.pbf") / 1048576 ))MB"
done
osmium merge src/*.osm.pbf -o data/map.osm.pbf --overwrite
rm -rf src
say "地図データ（合わせた後）$(( $(stat -c %s data/map.osm.pbf) / 1048576 ))MB（取って合わせる時間 $(( ($(date +%s) - start) / 60 ))分）"

# ── 3. 道のデータを作る ──
docker run --rm --user root -v "$W/data:/data" "$IMG" bash -c \
  "valhalla_build_config --mjolnir-tile-dir /data/valhalla_tiles --mjolnir-tile-extract /data/valhalla_tiles.tar --mjolnir-timezone /data/valhalla_tiles/timezones.sqlite --mjolnir-admin /data/valhalla_tiles/admins.sqlite > /data/valhalla.json"
python3 -c "import json; p='data/valhalla.json'; c=json.load(open(p)); c['mjolnir']['concurrency']=int('$THREADS'); json.dump(c, open(p,'w'), indent=1)"
start=$(date +%s)
docker run --rm --user root -v "$W/data:/data" -w /data "$IMG" bash -c '
  set -e
  echo "== timezones $(date +%T)"; valhalla_build_timezones > /data/valhalla_tiles/timezones.sqlite || { echo "timezones: 作れない（無しで続ける）"; rm -f /data/valhalla_tiles/timezones.sqlite; }
  echo "== admins $(date +%T)";    valhalla_build_admins --config /data/valhalla.json /data/map.osm.pbf
  echo "== tiles $(date +%T)";     valhalla_build_tiles -c /data/valhalla.json /data/map.osm.pbf
  echo "== extract $(date +%T)";   valhalla_build_extract -c /data/valhalla.json -v
  echo "== done $(date +%T)"
'
say "作る時間 $(( ($(date +%s) - start) / 60 ))分"
say "出来たデータ $(du -sh data/valhalla_tiles.tar | cut -f1)"

# ── 4. 試しのルート（1本でも失敗したら送らない）──
cat > routes.txt <<'R'
高崎駅→東京駅|36.3227|139.0128|35.6812|139.7671|auto
高崎駅→東京駅|36.3227|139.0128|35.6812|139.7671|truck
新宿駅→渋谷駅|35.6896|139.7006|35.6580|139.7016|pedestrian
博多駅→釜山駅（フェリー）|33.5902|130.4207|35.1151|129.0422|auto
ソウル駅→釜山駅|37.5547|126.9707|35.1151|129.0422|auto
バンコク→ハノイ（ラオス経由）|13.7373|100.5170|21.0245|105.8412|auto
バンコク→昆明（中国）|13.7373|100.5170|25.0389|102.7183|auto
ジャカルタ→バンドン|-6.1754|106.8272|-6.9175|107.6191|motorcycle
デリー→カトマンズ|28.6139|77.2090|27.7172|85.3240|auto
イスタンブール→トビリシ|41.0082|28.9784|41.7151|44.8271|auto
モスクワ→ノボシビルスク|55.7558|37.6173|55.0084|82.9357|truck
パリ→ベルリン|48.8809|2.3553|52.5251|13.3694|auto
カイロ→アレクサンドリア|30.0444|31.2357|31.2001|29.9187|auto
ナイロビ→カンパラ|-1.2921|36.8219|0.3476|32.5825|auto
アムステルダム 中央駅→国立美術館|52.3791|4.9003|52.3600|4.8852|bicycle
R
docker run -d --name vtest --user root -p 127.0.0.1:8002:8002 -v "$W/data:/data" "$IMG" valhalla_service /data/valhalla.json 1 > /dev/null
for i in $(seq 1 60); do curl -fs localhost:8002/status > /dev/null && break; sleep 2; done
fail=0; first=1
while IFS='|' read -r nm la1 lo1 la2 lo2 co; do
  [ -z "$nm" ] && continue
  body="{\"locations\":[{\"lat\":$la1,\"lon\":$lo1},{\"lat\":$la2,\"lon\":$lo2}],\"costing\":\"$co\",\"directions_options\":{\"units\":\"kilometers\"}}"
  if [ $first = 1 ]; then echo "$body" > data/test.json; first=0; fi
  curl -s localhost:8002/route -H 'Content-Type: application/json' -d "$body" > r.json
  if out=$(python3 -c "import json; t=json.load(open('r.json'))['trip']['summary']; print(f'{t[\"length\"]:.1f}km {t[\"time\"]/60:.0f}分')" 2>/dev/null); then
    say "$nm（$co）: $out"
  else
    say "$nm（$co）: 失敗 $(head -c 200 r.json)"; fail=1
  fi
done < routes.txt
docker rm -f vtest > /dev/null

# メモリ・ディスクの最大
say "メモリの最大 $(awk 'm<$2{m=$2}END{print m}' "$W/usage.log")MB ／ $(free -m | awk '/Mem:/{print $2}')MB"
say "ディスクの最大 $(awk 'm<$3{m=$3}END{print m}' "$W/usage.log")MB ／ $(df -Pm / | awk 'NR==2{print $2}')MB"

if [ $fail = 1 ]; then say "失敗したルートがあるので、サーバーには送らない"; exit 1; fi
if [ "$SEND" != 1 ]; then say "SEND=0 なので送らずに終わり"; exit 0; fi

# ── 5. 送って入れ替える（valhalla-deploy.yml と同じ容量の確認）──
D="$VPS:/srv/valhalla/incoming/$G"
echo "$IMG" > data/image.txt
SEND_MB=$(du -cm data/valhalla_tiles.tar data/valhalla_tiles/*.sqlite | tail -1 | cut -f1)
NEED_MB=$(( SEND_MB * 11 / 10 + 3072 ))
$S "$VPS" "rm -rf /srv/valhalla/incoming/*"
FREE=$($S "$VPS" "df -Pm /srv/valhalla | awk 'NR==2{print \$4}'")
say "送る量 ${SEND_MB}MB ／ 要る量 ${NEED_MB}MB ／ 空き ${FREE}MB"
if [ "$FREE" -lt "$NEED_MB" ]; then say "空きが足りないので送らずに止めた"; exit 1; fi
$S "$VPS" "mkdir -p /srv/valhalla/incoming/$G/valhalla_tiles"
start=$(date +%s)
rsync -e "$S" --partial data/valhalla_tiles.tar data/valhalla.json data/image.txt data/test.json "$D/"
rsync -e "$S" --partial data/valhalla_tiles/*.sqlite "$D/valhalla_tiles/"
say "送る時間 $(( ($(date +%s) - start) / 60 ))分"
$S "$VPS" "/srv/valhalla/bin/swap.sh $G" | tee -a "$LOG"
say "== 終わり $(date '+%F %T')"
