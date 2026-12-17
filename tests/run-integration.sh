#!/bin/bash
# 整合測試：以 app/ 建立拋棄式映像與容器（暫存資料卷、測試用 RSA 金鑰），用 curl 走真實 HTTP 流程。
# 不連正式機、不碰正式資料。用法：tests/run-integration.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PORT=${PORT:-58190}
NAME=jtvc-itest
IMG=jtvc-itest:latest
DATA=$(mktemp -d); KEYS=$(mktemp -d); JAR=$(mktemp -d)
ADMIN_PW='Itest-Admin-Pass-123'
MAILD=$(mktemp -d); chmod 777 "$MAILD"
cleanup() { docker rm -f $NAME jtvc-itest-smtp >/dev/null 2>&1; rm -rf "$DATA" "$KEYS" "$JAR" "$MAILD"; }
trap cleanup EXIT
openssl genrsa -out "$KEYS/private.key" 2048 2>/dev/null; chmod 644 "$KEYS/private.key"
chown 33:33 "$DATA"
docker build --pull -q -t $IMG "${SRC:-$ROOT/app}" >/dev/null || { echo "build failed"; exit 1; }
docker run -d --name $NAME -p 127.0.0.1:$PORT:58189 -e JTVC_ADMIN_PASSWORD="$ADMIN_PW" \
  -v "$KEYS":/var/www/html/keys:ro -v "$DATA":/var/jaas-data $IMG >/dev/null
B="http://127.0.0.1:$PORT"
for i in $(seq 1 30); do curl -s -o /dev/null "$B/" && break; sleep 1; done

PASS=0; FAIL=0
chk() { if [ "$2" = "$3" ]; then echo "  ok   $1"; PASS=$((PASS+1)); else echo "  FAIL $1 (expected [$3] got [$2])"; FAIL=$((FAIL+1)); fi; }
has() { if printf '%s' "$2" | grep -q -- "$3"; then echo "  ok   $1"; PASS=$((PASS+1)); else echo "  FAIL $1 (missing [$3])"; FAIL=$((FAIL+1)); fi; }
hasnt() { if printf '%s' "$2" | grep -q -- "$3"; then echo "  FAIL $1 (found [$3])"; FAIL=$((FAIL+1)); else echo "  ok   $1"; PASS=$((PASS+1)); fi; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
loc()  { curl -s -o /dev/null -w '%{redirect_url}' "$@"; }
csrf() { curl -s -b "$1" -c "$1" "$B$2" | grep -o 'name="_csrf" value="[^"]*"' | head -1 | sed 's/.*value="//;s/"//'; }
login() { # jar user pass [ip]
  local t; t=$(csrf "$1" /jt-login)
  curl -s -o /dev/null -w '%{redirect_url}' -b "$1" -c "$1" -H "X-Real-IP: ${4:-10.0.0.1}" \
    --data-urlencode "_csrf=$t" --data-urlencode "email=$2" --data-urlencode "password=$3" "$B/verify"; }

# 視訊服務健康檢查（v1.16.0）：測試環境不連外，先寫一筆「正常」的快取（時間設在未來，永遠命中）；
# 故障情境在後面另外測（清掉快取、指到連不上的位址）
hcache() { docker exec -u www-data $NAME php -r '$l=$argv[1]; file_put_contents("/var/jaas-data/health-cache.json", json_encode(["jitsi"=>["level"=>$l,"msg"=>"t","at"=>time()+86400]]));' "$1"; }
hcache ok

echo "== 基本 / 標頭"
chk "首頁 200" "$(code $B/)" 200
H=$(curl -sI $B/)
has "X-Frame-Options" "$H" "X-Frame-Options: SAMEORIGIN"
has "nosniff" "$H" "X-Content-Type-Options: nosniff"
# T86：PHP 安全公告（2026-10 / 2026-11）緩解——關閉 session.upload_progress（本系統用不到）
chk "T86 session.upload_progress 已關閉" "$(docker exec $NAME php -r 'echo ini_get("session.upload_progress.enabled") ? "on" : "off";')" off
chk "T86 PHP 為 2026-12-17 安全修補版以上（8.4.29 / 8.3.38）" "$(docker exec $NAME php -r 'echo (PHP_VERSION_ID >= 80429 || (PHP_VERSION_ID >= 80338 && PHP_VERSION_ID < 80400)) ? "ok" : PHP_VERSION;')" ok
# T98：CVE-2026-151113（mod_php 在內部轉址時重入）緩解——Apache 可能在 PHP 執行中產生的錯誤一律用靜態頁
EDOC=$(docker exec $NAME grep -E '^ErrorDocument' /var/www/html/.htaccess | tr '\n' ' ')
for c in 400 500 502 503; do has "T98 ErrorDocument $c 用靜態頁（不經過 PHP）" "$EDOC" "ErrorDocument $c /assets/error.html"; done
has "T98 ErrorDocument 404 仍是套主題的錯誤頁" "$EDOC" 'ErrorDocument 404 /error'
R98=$(python3 - "$PORT" <<'PYEOF'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10)
body = b"--x\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nhello\r\n"
s.sendall(b"POST /jt-login HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
          + b"%x\r\n" % len(body) + body + b"\r\nZZZZ-not-a-chunk-size\r\n")
out = b""
try:
    while True:
        d = s.recv(65536)
        if not d: break
        out += d
except Exception: pass
print(out.split(b"\r\n", 1)[0].decode("latin-1"), "|", "static" if b"jtvc-static-error" in out else "other")
PYEOF
)
has "T98 格式錯誤的 chunked 上傳 → 400" "$R98" ' 400 '
has "T98 400 回的是靜態錯誤頁" "$R98" '| static'
chk "T98 之後網站仍正常" "$(curl -s -o /dev/null -w '%{http_code}' $B/)" 200
has "T98 404 仍是套主題頁面（PHP 產生）" "$(curl -s $B/no-such-page-98/x)" 'class="container narrow"'
has "CSP" "$H" "Content-Security-Policy"
CSP=$(printf '%s' "$H" | grep -i '^Content-Security-Policy' )
has "CSP script-src 用 nonce" "$CSP" "script-src 'self' 'nonce-"
hasnt "CSP script-src 無 unsafe-inline" "$(printf '%s' "$CSP" | grep -o "script-src [^;]*")" "unsafe-inline"
hasnt "CSP style-src 無 unsafe-inline" "$(printf '%s' "$CSP" | grep -o "style-src [^;]*")" "unsafe-inline"
R=$(curl -s -D - $B/ | tr -d '\r')
N=$(printf '%s' "$R" | grep -i '^Content-Security-Policy' | grep -o "nonce-[A-Za-z0-9_-]*" | head -1 | sed 's/nonce-//')
has "頁面 script 帶與標頭相同的 nonce" "$R" "nonce=\"$N\""
chk "lib/ 拒絕存取" "$(code $B/lib/store.php)" 403
chk "*.json 拒絕存取" "$(code $B/settings.json)" 403
chk "lang/ 字典目錄拒絕存取" "$(code $B/lang/en/auth.php)" 403

echo "== 登入路徑不外洩"
chk "GET /verify → 404" "$(code $B/verify)" 404
chk "GET /twofa → 404" "$(code $B/twofa)" 404
chk "GET /twofa-verify → 404" "$(code $B/twofa-verify)" 404
chk "未登入 /logout → 導回 /" "$(loc $B/logout)" "$B/"
chk "未登入 /dashboard → 404" "$(code $B/dashboard)" 404
chk "T80 未登入 /recordings-peaks → 404" "$(code "$B/recordings-peaks?id=rec1")" 404

echo "== 登入"
A="$JAR/admin"
chk "admin 登入成功" "$(login $A jtvc-admin "$ADMIN_PW")" "$B/dashboard"
chk "已登入 /dashboard 200" "$(code -b $A $B/dashboard)" 200
T=$(csrf $A /accounts)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d "username=hostb&display_name=HostB&email=hostb@example.com&password=Itest-HostB-Pass-1&role=host" $B/account-save
HB="$JAR/hostb"
chk "hostb 登入成功" "$(login $HB hostb Itest-HostB-Pass-1 10.0.0.2)" "$B/dashboard"

echo "== 建立會議室 / start 僅 POST"
T=$(csrf $A /dashboard)
chk "POST 建立會議室" "$(loc -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-room&mode=create' $B/start)" "$B/dashboard?created=itest-room"
chk "GET /start 不做事、回儀表板" "$(loc -b $A "$B/start?room=itest-room&mode=host")" "$B/dashboard"
has "GET 後主持人仍未在線" "$(curl -s -b $A "$B/room-status?room=itest-room")" '"host_joined":false'
chk "POST /start 無 CSRF → 403" "$(code -b $A -d 'room=itest-x&mode=create' $B/start)" 403
chk "enter=1 不存在房間 → 回儀表板" "$(loc -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=no-such-room&enter=1' $B/start)" "$B/dashboard"
chk "建立表單同名 → 擋下回儀表板" "$(loc -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-room&mode=create' $B/start)" "$B/dashboard"

echo "== 心跳 / 離開：POST + CSRF + 擁有權"
chk "GET /host-heartbeat → 405" "$(code -b $A "$B/host-heartbeat?room=itest-room")" 405
chk "未登入心跳 → 403" "$(code -X POST "$B/host-heartbeat?room=itest-room")" 403
chk "心跳無 CSRF → 403" "$(code -b $A -X POST "$B/host-heartbeat?room=itest-room")" 403
TB=$(csrf $HB /dashboard)
chk "非擁有者心跳 → 403" "$(code -b $HB -H "X-CSRF-Token: $TB" -X POST "$B/host-heartbeat?room=itest-room")" 403
chk "非擁有者離開 → 403" "$(code -b $HB --data-urlencode "_csrf=$TB" -d room=itest-room $B/host-left)" 403
T=$(csrf $A /dashboard)
chk "擁有者心跳 → 204" "$(code -b $A -H "X-CSRF-Token: $T" -H 'Content-Type: application/json' -d '{"roster":[]}' -X POST "$B/host-heartbeat?room=itest-room")" 204
has "心跳後主持人在線" "$(curl -s -b $A "$B/room-status?room=itest-room")" '"host_joined":true'
NOWMS=$(( $(date +%s) * 1000 ))
chk "心跳帶主要發言者時間軸 → 204" "$(code -b $A -H "X-CSRF-Token: $T" -H 'Content-Type: application/json' -d "{\"roster\":[],\"talk\":[{\"n\":\"Amy\",\"s\":$((NOWMS-5000)),\"e\":null}]}" -X POST "$B/host-heartbeat?room=itest-room")" 204
has "時間軸存進房間暫存（v1.13.0）" "$(docker exec $NAME cat /var/jaas-data/auto-allow.json)" '"n": "Amy"'
chk "擁有者離開 → 204" "$(code -b $A --data-urlencode "_csrf=$T" -d room=itest-room $B/host-left)" 204
chk "擁有者從清單進入 → /meeting" "$(loc -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-room&enter=1' $B/start)" "$B/meeting"
has "會議頁帶心跳 CSRF token" "$(curl -s -b $A $B/meeting)" "X-CSRF-Token"
has "會議頁記錄 Jitsi 主要發言者事件（v1.13.0）" "$(curl -s -b $A $B/meeting)" "dominantSpeakerChanged"
has "T79 會議頁的離開通知帶名冊（v1.20.0）" "$(curl -s -b $A $B/meeting)" "fd.append('roster'"
code -b $A --data-urlencode "_csrf=$T" -d room=itest-room $B/host-left >/dev/null
echo "== T79 主持人離開通知帶名冊（v1.20.0）"
msess() { docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/rooms.php"; $n = 0; $last = null; foreach (Rooms::meetingSessions(0, time() + 60) as $s) if (($s["room"] ?? "") === "itest-room") { $n++; $last = $s; } echo $n, " ", (int)($last["attendees"] ?? 0), " ", implode("/", array_column($last["participants"] ?? [], "name"));'; }
NOW=$(date +%s)
code -b $A -H "X-CSRF-Token: $T" -H 'Content-Type: application/json' -d "{\"roster\":[{\"name\":\"Host\",\"in\":$((NOW-60)),\"out\":null}]}" -X POST "$B/host-heartbeat?room=itest-room" >/dev/null
docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/rooms.php"; Store::update(AUTO_ALLOW_FILE, function ($d) { $d["itest-room"]["host_joined_at"] = time() - 60; return $d; });'
set -- $(msess); N0=$1
RJ="[{\"name\":\"Host\",\"in\":$((NOW-60)),\"out\":null},{\"name\":\"LateGuest\",\"in\":$((NOW-3)),\"out\":null}]"
chk "T79 離開通知帶名冊 → 204" "$(code -b $A --data-urlencode "_csrf=$T" -d room=itest-room --data-urlencode "roster=$RJ" $B/host-left)" 204
set -- $(msess)
chk "T79 會議記錄多一段" "$1" "$((N0+1))"
chk "T79 離開前剛進場、還沒被心跳回報的人也記到（與會 2 人）" "$2 $3" "2 Host/LateGuest"
code -b $A --data-urlencode "_csrf=$T" -d room=itest-room --data-urlencode "roster=$RJ" $B/host-left >/dev/null
set -- $(msess)
chk "T79 重複的離開通知不多記一段" "$1" "$((N0+1))"
chk "hostb 進入他人房間 → 擋下" "$(loc -b $HB -c $HB --data-urlencode "_csrf=$TB" -d 'room=itest-room&enter=1' $B/start)" "$B/dashboard"

echo "== 設定頁不回填密鑰"
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&host=smtp.example.com&port=587&security=starttls&username=u&password=SMTP-SECRET-XYZ&from_email=a@example.com' $B/save-settings
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=jaas&mode=selfhosted&sh_domain=meet.example.com&sh_auth=jwt&sh_secret=JWT-SECRET-XYZ' $B/save-settings
P=$(curl -s -b $A $B/settings)
hasnt "頁面不含 SMTP 密碼" "$P" "SMTP-SECRET-XYZ"
hasnt "頁面不含 JWT 共享密鑰" "$P" "JWT-SECRET-XYZ"
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&host=smtp.example.com&port=587&security=starttls&username=u&password=&from_email=a@example.com' $B/save-settings
has "留空送出保留 SMTP 密碼" "$(docker exec $NAME cat /var/jaas-data/settings.json)" "SMTP-SECRET-XYZ"
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=jaas&mode=selfhosted&sh_domain=meet.example.com&sh_auth=jwt&sh_secret=' $B/save-settings
has "留空送出保留 JWT 密鑰" "$(docker exec $NAME cat /var/jaas-data/settings.json)" "JWT-SECRET-XYZ"

echo "== 帳號層鎖定（不同 IP 各 1 次，共 10 次）"
V="$JAR/victim"
for i in $(seq 1 10); do login $V hostb wrong-password-$i 10.9.0.$i >/dev/null; done
login $V hostb Itest-HostB-Pass-1 10.9.1.1 >/dev/null
has "正確密碼也被帳號層鎖定擋下" "$(curl -s -b $V $B/jt-login)" "temporarily locked"
chk "admin 不受 hostb 鎖定影響" "$(login "$JAR/a2" jtvc-admin "$ADMIN_PW" 10.9.2.1)" "$B/dashboard"
echo "== IP 層鎖定畫面：只顯示、沒有可送出的登入表單（v1.12.0，ZAP Anti-CSRF）"
for i in $(seq 1 5); do login "$JAR/ipl" nobody-$i wrong-password 10.9.8.8 >/dev/null; done
LP=$(curl -s -H "X-Real-IP: 10.9.8.8" $B/jt-login)
has "被鎖定的來源看到鎖定訊息" "$LP" 'login-locked'
hasnt "鎖定畫面沒有送往 /verify 的表單" "$LP" 'action="/verify"'

echo "== 來賓"
G="$JAR/guest"
chk "邀請連結 → /guest" "$(loc -c $G -b $G $B/room/itest-room)" "$B/guest"
has "等候主持人頁" "$(curl -s -b $G $B/guest)" "spinner"
has "未持邀請查 room-status 得 unknown" "$(curl -s "$B/room-status?room=itest-room")" '"status":"unknown"'

echo "== 多語系"
CJK='[一-鿿]'
nocjk() { # name body（排除語言名稱「繁體中文」與 JSON \u 跳脫）
  local b; b=$(printf '%s' "$2" | sed 's/繁體中文//g; s/简体中文//g; s/日本語//g; s/한국어//g')
  if printf '%s' "$b" | grep -qP '[\x{4e00}-\x{9fff}]'; then echo "  FAIL $1 (含中文: $(printf '%s' "$b" | grep -oP '.{0,20}[\x{4e00}-\x{9fff}]+.{0,10}' | head -2 | tr '\n' ' '))"; FAIL=$((FAIL+1)); else echo "  ok   $1"; PASS=$((PASS+1)); fi; }
EN="Accept-Language: en-US,en;q=0.9"
ZH="Accept-Language: zh-TW,zh;q=0.9"
nocjk "英文瀏覽器：首頁無中文" "$(curl -s -H "$EN" $B/)"
nocjk "英文瀏覽器：登入頁無中文" "$(curl -s -H "$EN" $B/jt-login)"
nocjk "英文瀏覽器：404 頁無中文" "$(curl -s -H "$EN" $B/no-such-page-xyz)"
has "中文瀏覽器：登入頁為中文" "$(curl -s -H "$ZH" $B/jt-login)" "主持人登入"
has "html lang=en" "$(curl -s -H "$EN" $B/)" '<html lang="en"'
has "html lang=zh-Hant-TW" "$(curl -s -H "$ZH" $B/)" '<html lang="zh-Hant-TW"'
has "?lang=zh-TW 覆寫英文瀏覽器" "$(curl -s -H "$EN" "$B/?lang=zh-TW")" '<html lang="zh-Hant-TW"'
L="$JAR/lang"
curl -s -o /dev/null -c $L -b $L "$B/set-lang?l=en&r=/"
has "切換語言寫入 cookie" "$(cat $L)" "jtvc_lang"
has "cookie 優先於瀏覽器語言" "$(curl -s -b $L -H "$ZH" $B/)" '<html lang="en"'
chk "/lang 拒絕外部轉址（//evil）" "$(loc "$B/set-lang?l=en&r=//evil.example.com/")" "$B/"
chk "/lang 拒絕絕對網址" "$(loc "$B/set-lang?l=en&r=https://evil.example.com/")" "$B/"
chk "/lang 站內路徑正常導回" "$(loc "$B/set-lang?l=en&r=/jt-login")" "$B/jt-login"
# 登入後英文逐頁巡查（admin）
curl -s -o /dev/null -b $A -c $A "$B/set-lang?l=en&r=/"
for pg in dashboard accounts audit-log usage settings profile; do nocjk "英文：/$pg 無中文" "$(curl -s -b $A $B/$pg)"; done
has "登入者語言存到個人設定" "$(docker exec $NAME cat /var/jaas-data/users.json)" '"lang": "en"'
curl -s -o /dev/null -b $A -c $A "$B/set-lang?l=zh-TW&r=/"
has "切回中文：儀表板為中文" "$(curl -s -b $A $B/dashboard)" "會議室管理"
JA="Accept-Language: ja-JP,ja;q=0.9"
# 日文頁面：html lang=ja、含假名、不含繁體中文專用字（會錄帳號們這與儀刪頁輸擇關顯）
jacheck() { # name body
  local b; b=$(printf '%s' "$2" | sed 's/繁體中文//g; s/简体中文//g')
  if ! printf '%s' "$b" | grep -qP '[\x{3040}-\x{30ff}]'; then echo "  FAIL $1 (沒有假名)"; FAIL=$((FAIL+1)); return; fi
  if printf '%s' "$b" | grep -qP '[會錄帳號們這與儀刪頁輸擇關顯]'; then echo "  FAIL $1 (含繁中字: $(printf '%s' "$b" | grep -oP '.{0,12}[會錄帳號們這與儀刪頁輸擇關顯].{0,8}' | head -2 | tr '\n' ' '))"; FAIL=$((FAIL+1)); else echo "  ok   $1"; PASS=$((PASS+1)); fi; }
has "日文瀏覽器：html lang=ja" "$(curl -s -H "$JA" $B/)" '<html lang="ja"'
jacheck "日文瀏覽器：登入頁為日文" "$(curl -s -H "$JA" $B/jt-login)"
curl -s -o /dev/null -b $A -c $A "$B/set-lang?l=ja&r=/"
for pg in dashboard accounts audit-log usage settings profile; do jacheck "日文：/$pg" "$(curl -s -b $A $B/$pg)"; done
curl -s -o /dev/null -b $A -c $A "$B/set-lang?l=zh-TW&r=/"
GJ="$JAR/guest-ja"
curl -s -o /dev/null -c $GJ -b $GJ -H "$JA" $B/room/itest-room
jacheck "日文來賓等候頁" "$(curl -s -b $GJ -H "$JA" $B/guest)"
GE="$JAR/guest-en"
curl -s -o /dev/null -c $GE -b $GE -H "$EN" $B/room/itest-room
nocjk "英文來賓等候頁無中文" "$(curl -s -b $GE -H "$EN" $B/guest)"

echo "== v1.8.0：登出 / session 失效 / 刪除會議室"
chk "GET /logout 不登出（導回儀表板）" "$(loc -b $A $B/logout)" "$B/dashboard"
chk "GET /logout 後仍登入" "$(code -b $A $B/dashboard)" 200
chk "POST /logout 無 CSRF → 403" "$(code -b $A -X POST $B/logout)" 403
# 管理員重設 hostb 密碼 → hostb 既有 session 失效
T=$(csrf $A /accounts)
HBID=$(docker exec $NAME php -r 'require "/var/www/html/lib/users.php"; echo Users::findByLogin("hostb")["id"];')
HB2="$JAR/hostb2"
docker exec -u www-data $NAME php -r 'require "/var/www/html/lib/ratelimit.php"; RateLimit::resetAccount("hostb");'   # 解除前面帳號鎖定測試留下的鎖
chk "hostb 重新登入" "$(login $HB2 hostb Itest-HostB-Pass-1 10.0.5.1)" "$B/dashboard"
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d "id=$HBID&role=host&disabled=0&password=Itest-HostB-Pass-2" $B/account-save
chk "改密碼後 hostb 舊 session 失效" "$(code -b $HB2 $B/dashboard)" 404
chk "hostb 用新密碼登入" "$(login $HB2 hostb Itest-HostB-Pass-2 10.0.5.2)" "$B/dashboard"
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d "id=$HBID&role=host&disabled=0&revoke=1" $B/account-save
chk "強制登出後 hostb session 失效" "$(code -b $HB2 $B/dashboard)" 404
chk "admin 自己不受影響" "$(code -b $A $B/dashboard)" 200
# 刪除會議室：非擁有者不可、擁有者可
chk "hostb 重新登入（刪除測試）" "$(login $HB2 hostb Itest-HostB-Pass-2 10.0.5.3)" "$B/dashboard"
TB=$(csrf $HB2 /dashboard)
echo "== T87 已建立的會議室補寄邀請（Email + .ics）"
mails() { ls "$MAILD" | wc -l | tr -d ' '; }
# 信件內文與 .ics 是 base64，解開後再比對
mailtxt() { python3 -c 'import email,glob,sys
for f in sorted(glob.glob(sys.argv[1]+"/*.eml")):
    m=email.message_from_bytes(open(f,"rb").read()); print("To:",m["To"])
    for p in m.walk():
        b=p.get_payload(decode=True)
        if b: print(b.decode("utf-8","replace"))' "$MAILD"; }
inv() { local j=$1; shift; local t; t=$(csrf $j /dashboard); curl -s -o /dev/null -b $j -c $j --data-urlencode "_csrf=$t" "$@" $B/room-invite; }
hasnt "T87 SMTP 未啟用 → 清單沒有邀請按鈕" "$(curl -s -b $A $B/dashboard)" 'data-invite-room="itest-room"'
inv $A -d 'room=itest-room' --data-urlencode 'emails=a@example.com'
has "T87 SMTP 未啟用 → 端點擋下並說明" "$(curl -s -b $A $B/dashboard)" 'SMTP 未啟用，無法寄出邀請信'
docker run -d --name jtvc-itest-smtp --network container:$NAME -v "$MAILD":/out -v "$ROOT/tests/stub":/stub:ro php:8.4-cli php /stub/smtp-sink.php 2525 /out >/dev/null
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&enabled=1&host=127.0.0.1&port=2525&security=none&username=&password_clear=1&from_email=noreply@example.com' $B/save-settings
sleep 1
D=$(curl -s -b $A $B/dashboard)
has "T87 SMTP 啟用 → 擁有者看得到邀請按鈕" "$D" 'data-invite-room="itest-room"'
has "T87 邀請對話框（填 email、送到 /room-invite）" "$D" 'action="/room-invite"'
chk "T87 /room-invite 無 CSRF → 403" "$(code -b $A -d 'room=itest-room&emails=a@example.com' $B/room-invite)" 403
chk "T87 GET /room-invite 不做事（導回儀表板）" "$(loc -b $A $B/room-invite)" "$B/dashboard"
inv $HB2 -d 'room=itest-room' --data-urlencode 'emails=x@example.com'
chk "T87 非擁有者（其他主持人）不能寄 → 沒有寄信" "$(mails)" 0
inv $A -d 'room=itest-room' --data-urlencode 'emails=a@example.com, not-an-email'
chk "T87 有格式不對的 email → 整批不寄" "$(mails)" 0
inv $A -d 'room=itest-room' --data-urlencode "emails=$(seq -f 'u%g@example.com' 1 51 | tr '\n' ' ')"
chk "T87 超過 50 位 → 不寄" "$(mails)" 0
inv $A -d 'room=itest-room' --data-urlencode $'emails=a@example.com, b@example.com\nB@example.com'
has "T87 寄出後顯示成功訊息" "$(curl -s -b $A $B/dashboard)" '的邀請給 2 位（含行事曆邀請）'
chk "T87 兩位各收到一封（大小寫不同視為同一人）" "$(mails)" 2
M=$(mailtxt)
has "T87 信件附 .ics 行事曆邀請（METHOD:REQUEST）" "$M" 'METHOD:REQUEST'
has "T87 信件含會議室邀請連結" "$M" '/room/itest-room'
has "T87 收件者正確" "$M" 'To: <a@example.com>'
AA=$(docker exec $NAME cat /var/jaas-data/auto-allow.json)
has "T87 受邀者寫進會議室名單" "$AA" '"b@example.com"'
has "T87 寫入稽核 invite_sent" "$(docker exec $NAME cat /var/jaas-data/audit-log.jsonl)" '"action":"invite_sent"'
inv $A -d 'room=itest-room' --data-urlencode 'emails=a@example.com'
chk "T87 重寄給已邀請的人 → 照寄" "$(mails)" 3
chk "T87 受邀名單不重複" "$(docker exec $NAME php -r 'echo count(json_decode(file_get_contents("/var/jaas-data/auto-allow.json"),true)["itest-room"]["attendees"]);')" 2
docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/rooms.php"; Store::update(AUTO_ALLOW_FILE, function ($d) { $d["itest-room"]["ends_at"] = time() - 60; return $d; });'
hasnt "T87 已結束的會議 → 沒有邀請按鈕" "$(curl -s -b $A $B/dashboard)" 'data-invite-room="itest-room"'
inv $A -d 'room=itest-room' --data-urlencode 'emails=c@example.com'
chk "T87 已結束的會議 → 端點也擋下" "$(mails)" 3
docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/rooms.php"; Store::update(AUTO_ALLOW_FILE, function ($d) { $d["itest-room"]["ends_at"] = null; return $d; });'
echo "== T88 會議主題（可中文；邀請信 / 行事曆 / 來賓頁 / Jitsi 標題）"
# 只解開最新一封信（含解碼後的主旨）
lastmail() { python3 -c 'import email,glob,sys
from email.header import decode_header, make_header
f=sorted(glob.glob(sys.argv[1]+"/*.eml"))[-1]; m=email.message_from_bytes(open(f,"rb").read())
print("To:",m["To"]); print("Subject:",str(make_header(decode_header(m["Subject"]))))
for p in m.walk():
    b=p.get_payload(decode=True)
    if b: print(b.decode("utf-8","replace"))' "$MAILD"; }
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-topic&mode=create' --data-urlencode $'title=  第四季產品規劃\t<b>會議</b> ' $B/start
chk "T88 主題存入（整理空白與控制字元）" "$(docker exec $NAME php -r 'echo json_decode(file_get_contents("/var/jaas-data/auto-allow.json"),true)["itest-topic"]["title"];')" '第四季產品規劃 <b>會議</b>'
D=$(curl -s -b $A $B/dashboard)
has "T88 近期清單顯示主題（HTML 跳脫）" "$D" 'class="room-title">第四季產品規劃 &lt;b&gt;會議&lt;/b&gt;'
hasnt "T88 主題不會變成 HTML 標籤" "$D" '<b>會議</b>'
has "T88 邀請按鈕帶主題給對話框" "$D" 'data-invite-title="第四季產品規劃 &lt;b&gt;會議&lt;/b&gt;"'
G=$(curl -s -L -c "$JAR/g88" -b "$JAR/g88" $B/room/itest-topic)
has "T88 來賓頁顯示主題" "$G" '第四季產品規劃 &lt;b&gt;會議&lt;/b&gt;'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-topic&mode=host&enter=1' $B/start
MP=$(curl -s -b $A $B/meeting)
has "T88 主持人會議頁把主題設成 Jitsi 會議標題（< > 以 u003C 編碼，不會跳出 script）" "$MP" 'subject: "第四季產品規劃 .u003Cb.u003E會議.u003C..b.u003E"'
inv $A -d 'room=itest-topic' --data-urlencode 'emails=t88@example.com' --data-urlencode 'title=第四季產品規劃會議'
LM=$(lastmail)
has "T88 主持人會議頁的分頁標題用主題" "$MP" '<title>第四季產品規劃 &lt;b&gt;會議&lt;/b&gt; · 主持會議</title>'
has "T88 邀請信主旨用主題" "$LM" 'Subject: 會議邀請：第四季產品規劃會議'
has "T88 邀請信內文用主題" "$LM" '線上視訊會議「第四季產品規劃會議」'
has "T88 行事曆標題（SUMMARY）用主題" "$LM" 'SUMMARY:會議邀請：第四季產品規劃會議'
has "T88 對話框修改的主題寫回會議室" "$(docker exec $NAME php -r 'echo json_decode(file_get_contents("/var/jaas-data/auto-allow.json"),true)["itest-topic"]["title"];')" '第四季產品規劃會議'
curl -s -o /dev/null -b $HB2 -c $HB2 --data-urlencode "_csrf=$TB" -d 'room=itest-room' $B/room-delete
has "非擁有者刪除 → 房間仍在" "$(docker exec $NAME cat /var/jaas-data/auto-allow.json)" '"itest-room"'
chk "room-delete 無 CSRF → 403" "$(code -b $A -d 'room=itest-room' $B/room-delete)" 403
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-room' $B/room-delete
hasnt "擁有者刪除 → 房間已移除" "$(docker exec $NAME cat /var/jaas-data/auto-allow.json)" '"itest-room"'
has "刪除寫入稽核" "$(docker exec $NAME cat /var/jaas-data/audit-log.jsonl)" '"action":"room_delete"'
chk "T87 刪除會議室 → 兩位受邀者收到取消通知" "$(mailtxt | grep -c '^METHOD:CANCEL')" 2
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-topic' $B/room-delete
has "T88 取消通知主旨也用主題" "$(lastmail)" 'Subject: 會議已取消：第四季產品規劃會議'
echo "== T91 寄信失敗看得到原因（畫面、稽核記錄、容器 log）"
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-fail&mode=create' $B/start
inv $A -d 'room=itest-fail' --data-urlencode 'emails=ok91@example.com, reject@example.com'
has "T91 畫面顯示失敗原因（收件伺服器拒收）" "$(curl -s -b $A $B/dashboard)" '成功 1 封、失敗 1 封。原因：收件伺服器拒收這個地址'
AL=$(docker exec $NAME sh -c 'grep "\"invite_fail\"" /var/jaas-data/audit-log.jsonl | tail -1')
has "T91 稽核記下失敗的收件者" "$AL" '"to":"reject@example.com"'
has "T91 稽核記下錯誤代碼與伺服器原始回應" "$AL" '"reason":"rejected"'
has "T91 原始回應（550 user unknown）" "$AL" '550 5.1.1'
has "T91 稽核記錄頁以白話顯示原因並附原始回應" "$(curl -s -b $A "$B/audit-log?q=reject@example.com")" '收件伺服器拒收這個地址（rcpt: 550 5.1.1'
SL=$(docker exec $NAME sh -c 'grep "\"invite_sent\"" /var/jaas-data/audit-log.jsonl | tail -1')
has "T91 寄出成功的記錄只列成功的人" "$SL" 'ok91@example.com'
hasnt "T91 寄出成功的記錄不含失敗的人" "$SL" 'reject@example.com'
has "T91 容器 log 也有一行（docker logs）" "$(docker logs $NAME 2>&1 | grep 'invite mail failed' | tail -1)" 'to=reject@example.com code=rejected'
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&enabled=1&host=127.0.0.1&port=2599&security=none&username=&from_email=noreply@example.com' $B/save-settings
inv $A -d 'room=itest-fail' --data-urlencode 'emails=ok91b@example.com'
has "T91 連不上 SMTP 主機 → 畫面說明原因" "$(curl -s -b $A $B/dashboard)" '原因：連不上 SMTP 主機'
has "T91 連線失敗也記到稽核" "$(docker exec $NAME sh -c 'grep "\"invite_fail\"" /var/jaas-data/audit-log.jsonl | tail -1')" '"reason":"connect"'
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&enabled=1&host=127.0.0.1&port=2525&security=none&username=&from_email=noreply@example.com' $B/save-settings
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-fail' $B/room-delete
has "T91 刪除會議室：取消通知寄送失敗也說明原因" "$(curl -s -b $A $B/dashboard)" '取消通知有 1 封寄送失敗：收件伺服器拒收這個地址'
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=smtp&host=smtp.example.com&port=587&security=starttls&from_email=a@example.com' $B/save-settings
echo "== 視訊服務健康檢查與故障頁（v1.16.0）"
chk "未登入 /health → 404" "$(code $B/health)" 404
HJ=$(curl -s -b $A $B/health)
has "管理員 /health 回 JSON（Jitsi 狀態）" "$HJ" '"jitsi":{"level":"ok"'
hasnt "/health 不洩漏內部細節" "$HJ" '"detail"'
has "管理員儀表板有系統狀態列" "$(curl -s -b $A $B/dashboard)" 'id="sysHealth"'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=jaas&mode=selfhosted&sh_domain=127.0.0.1:9&sh_auth=none' $B/save-settings
docker exec $NAME rm -f /var/jaas-data/health-cache.json
HJ=$(curl -s -b $A "$B/health?force=1")
has "Jitsi 連不上 → /health 回報 error" "$HJ" '"jitsi":{"level":"error"'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-down&mode=host' $B/start
chk "Jitsi 故障：主持人進會議 → 503" "$(code -b $A $B/meeting)" 503
has "Jitsi 故障：主持人看到友善的故障頁" "$(curl -s -b $A $B/meeting)" 'id="svcDown"'
GD="$JAR/guest-down"
curl -s -o /dev/null -c $GD -b $GD $B/room/itest-down
GDP=$(curl -s -b $GD $B/guest)
has "Jitsi 故障：來賓看到友善的故障頁（主持人在線）" "$GDP" 'id="svcDown"'
hasnt "故障頁不顯示內部位址" "$GDP" '127.0.0.1:9'
hasnt "故障頁不載入會議畫面" "$GDP" 'JitsiMeetExternalAPI('
hcache ok
chk "Jitsi 正常 + 自建不需 JWT：主持人可進會議（v1.16.0 修正：jwt 為空字串時被導回儀表板）" "$(code -b $A $B/meeting)" 200
# T74 會議室自訂「小畫面的接收畫質」：預設＝Jitsi 自動（不帶設定）；較高＝300px 起 720p；高＝190px 起 720p（手機 4 人並排）；主持人與來賓頁都帶
MP=$(curl -s -b $A $B/meeting)
hasnt "T74 預設：會議頁不帶小畫面畫質門檻" "$MP" "minHeightForQualityLvl"
has "T74 預設：關閉省頻寬自動降載（既有預設）" "$MP" "enableAdaptiveMode: false"
has "T84 預設：共用畫面每秒 5 格（Jitsi 標成 detail，頻寬不足時保解析度）" "$MP" "desktopSharingFrameRate: { min: 5, max: 5 }"
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=meeting_custom&bw_save_off=1&small_tile_q=mid&share_mode=motion&resolution=1080&default_view=tile' $B/save-settings
MP=$(curl -s -b $A $B/meeting)
has "T84 選「動態流暢」→ 每秒 15–30 格" "$MP" "desktopSharingFrameRate: { min: 15, max: 30 }"
has "T74 較高：門檻 300（小方格 360p、300px 以上 720p）" "$MP" "minHeightForQualityLvl: { 100: 'standard', 300: 'high' }"
has "T74 較高：不限全畫質人數" "$MP" "maxFullResolutionParticipants: -1"
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=meeting_custom&bw_save_off=1&small_tile_q=high&resolution=1080&default_view=tile' $B/save-settings
MP=$(curl -s -b $A $B/meeting)
has "T74 高：門檻 190（手機 4 人並排也 720p）" "$MP" "minHeightForQualityLvl: { 100: 'standard', 190: 'high' }"
hasnt "T74 門檻不可用 Jitsi 內建的 180 / 360 / 720（會被 Jitsi 原地更新、被後面的值蓋掉）" "$MP" "180: 'high'"
GQ="$JAR/guest-hq"
curl -s -o /dev/null -c $GQ -b $GQ $B/room/itest-down
curl -s -o /dev/null -c $GQ -b $GQ -d 'guest_name=HQ' $B/guest
GP=$(curl -s -b $GQ $B/guest)
has "T74 高：來賓頁同樣帶 190 門檻" "$GP" "190: 'high'"
has "T84 沒送共用畫面設定 → 回到「文字清晰」，來賓頁同樣每秒 5 格" "$GP" "desktopSharingFrameRate: { min: 5, max: 5 }"
has "T84 系統設定頁有共用畫面選項" "$(curl -s -b $A $B/settings)" 'name="share_mode"'
has "T74 系統設定頁三個等級、目前選「高」" "$(curl -s -b $A $B/settings)" '<option value="high" selected'
T=$(csrf $A /settings)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=meeting_custom&bw_save_off=1&small_tile_q=bogus&share_mode=bogus&resolution=1080&default_view=tile' $B/save-settings
has "T84 不認得的共用畫面值 → 文字清晰" "$(curl -s -b $A $B/meeting)" "desktopSharingFrameRate: { min: 5, max: 5 }"
hasnt "T74 不認得的值 → 回到預設（不帶門檻）" "$(curl -s -b $A $B/meeting)" "minHeightForQualityLvl"
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-down' $B/room-delete

echo "== T92 JTVC_TRUSTED_PROXIES 未設定的警告（測試容器沒有設定）"
SP=$(curl -s -b $A $B/settings)
has "T92 系統設定頁顯示未設定可信任反代的警告" "$SP" 'id="proxyWarn"'
has "T92 沒有轉送標頭 → 建議 127.0.0.1" "$SP" 'JTVC_TRUSTED_PROXIES=127.0.0.1'
SP2=$(curl -s -b $A -H 'X-Real-IP: 203.0.113.77' $B/settings)
has "T92 有轉送標頭 → 視為經過反代並說明" "$SP2" '偵測到請求經過反向代理'
hasnt "T92 建議值不會拿用戶端送來的 IP" "$SP2" 'JTVC_TRUSTED_PROXIES=203.0.113.77'
has "T92 Docker 內設定後就不會警告" "$(docker exec -e JTVC_TRUSTED_PROXIES=10.0.0.1 $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/auth.php"; var_export(Auth::proxyAdvice());')" 'NULL'
echo "== T90 建立會議室的稽核記錄不會出現 Array"
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-t90&mode=create&lobby=1' $B/start
L90=$(docker exec $NAME sh -c 'grep "\"room_create\"" /var/jaas-data/audit-log.jsonl | grep itest-t90 | tail -1')
hasnt "T90 room_create 說明沒有 Array" "$L90" 'Array'
has "T90 附註存成代碼（顯示時才翻譯）" "$L90" '"opts":"lobby"'
has "T90 稽核記錄頁顯示「（大廳模式）」" "$(curl -s -b $A "$B/audit-log?q=itest-t90")" '（大廳模式）'
T=$(csrf $A /dashboard); curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-t90' $B/room-delete
echo "== T89 兩人以上自動開始錄影（需自建 Jibri）"
roomv() { docker exec $NAME php -r 'echo json_encode(json_decode(file_get_contents("/var/jaas-data/auto-allow.json"),true)[$argv[1]][$argv[2]] ?? null);' "$1" "$2"; }
hasnt "T89 沒設定 Jibri → 建立表單沒有自動錄影選項" "$(curl -s -b $A $B/dashboard)" 'name="auto_record"'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-ar0&mode=create&auto_record=1' $B/start
chk "T89 沒有 Jibri 時硬送 auto_record=1 也不會存成開啟" "$(roomv itest-ar0 auto_record)" false
docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/settings.php"; Settings::setJibri("http://127.0.0.1:9", "itest-token");'
D=$(curl -s -b $A $B/dashboard)
has "T89 有 Jibri → 建立表單出現自動錄影選項" "$D" 'name="auto_record" id="autoRecChk" value="1"'
echo "== T94 建立會議室時預設勾選自動錄影（系統設定可關）"
has "T94 預設勾選" "$D" 'id="autoRecChk" value="1" checked'
has "T94 系統設定有「預設勾選自動錄影」且已勾" "$(curl -s -b $A $B/settings)" 'id="autoRecDefault" value="1" checked'
T=$(csrf $A /settings); curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d section=autorec $B/save-settings
hasnt "T94 關閉後建立表單不勾" "$(curl -s -b $A $B/dashboard)" 'id="autoRecChk" value="1" checked'
hasnt "T94 關閉後系統設定也顯示未勾" "$(curl -s -b $A $B/settings)" 'id="autoRecDefault" value="1" checked'
has "T94 稽核記錄「預設不勾自動錄影」" "$(docker exec $NAME tail -n 5 /var/jaas-data/audit-log.jsonl)" '預設不勾自動錄影'
T=$(csrf $A /settings); curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d "section=autorec&auto_record_default=1" $B/save-settings
has "T94 重新開啟後又預設勾選" "$(curl -s -b $A $B/dashboard)" 'id="autoRecChk" value="1" checked'
T=$(csrf $A /settings); curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'section=recording&recorder_name=' $B/save-settings
has "T94 只改錄製者名稱不會動到預設勾選" "$(curl -s -b $A $B/dashboard)" 'id="autoRecChk" value="1" checked'
has "T95 儀表板系統狀態有「錄影空間」" "$D" 'id="shRecCap"'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-ar&mode=create&auto_record=1' $B/start
chk "T89 勾選後存成開啟" "$(roomv itest-ar auto_record)" true
has "T89 近期清單顯示「自動錄影」標籤" "$(curl -s -b $A $B/dashboard)" '自動錄影</span>'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-ar&mode=host&enter=1' $B/start
has "T89 主持人會議頁帶自動錄影邏輯（兩人以上、只請求一次）" "$(curl -s -b $A $B/meeting)" 'presentCount() < 2'
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-ar2&mode=create' $B/start
chk "T89 沒勾 → 存成關閉" "$(roomv itest-ar2 auto_record)" false
T=$(csrf $A /dashboard)
curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d 'room=itest-ar2&mode=host&enter=1' $B/start
hasnt "T89 沒勾的會議室不帶自動錄影邏輯" "$(curl -s -b $A $B/meeting)" 'presentCount() < 2'
G=$(curl -s -L -c "$JAR/g89" -b "$JAR/g89" $B/room/itest-ar)
hasnt "T89 來賓頁不帶自動錄影（只有主持人端會發出錄影請求）" "$G" 'startRecording'
docker exec -u www-data $NAME php -r 'require "/var/www/html/config.php"; require_once "/var/www/html/lib/settings.php"; Settings::setJibri("", "");'
for r in itest-ar0 itest-ar itest-ar2; do T=$(csrf $A /dashboard); curl -s -o /dev/null -b $A -c $A --data-urlencode "_csrf=$T" -d "room=$r" $B/room-delete; done

T=$(csrf $A /dashboard)
chk "POST /logout 帶 CSRF → 登出" "$(loc -b $A -c $A --data-urlencode "_csrf=$T" $B/logout)" "$B/jt-login"
chk "登出後 /dashboard → 404" "$(code -b $A $B/dashboard)" 404

echo
echo "$PASS passed, $FAIL failed"
[ $FAIL -eq 0 ]
