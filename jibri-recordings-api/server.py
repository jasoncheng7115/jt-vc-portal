#!/usr/bin/env python3
# 錄影調閱 API：只服務 jt-vc-portal（Bearer token + 來源 IP 允許清單）。
# 提供：列表 / 串流播放(Range) / 下載 / 波形（v1.21.0）/ 容量統計 / 刪除 / 保留政策設定與自動清理。
# 設定與清理紀錄存於 REC_DIR 下的點開頭檔（list 只掃資料夾，故不影響列表）。
import os, json, re, hmac, time, shutil, threading, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REC_DIR  = os.environ.get("REC_DIR", "/srv/recordings")
TOKEN    = os.environ.get("API_TOKEN", "")
ALLOW    = set(x.strip() for x in os.environ.get("ALLOW_IPS", "").split(",") if x.strip())
PORT     = int(os.environ.get("PORT", "9080"))
CONF_FILE   = os.path.join(REC_DIR, ".api-config.json")
CLEAN_LOG   = os.path.join(REC_DIR, ".api-cleanup.log")
CLEAN_EVERY = int(os.environ.get("CLEAN_INTERVAL", "3600"))   # 自動清理間隔（秒）

RECORDING_GRACE = 300          # mp4 在 5 分鐘內仍被寫入 → 視為錄製中，永不清理
MIN_OK_SIZE     = 256 * 1024   # 小於 256KB 視為未完成（會議瞬間結束殘留）
GB = 1024 ** 3

DEFAULT_CONF = {
    "time_enabled": False, "time_days": 30,
    "cap_enabled": False, "cap_mode": "min_free_gb", "cap_value_gb": 10,
    "orphan_auto": False, "orphan_age_hours": 24,
}

# ---------- 設定 ----------
def load_conf():
    c = dict(DEFAULT_CONF)
    try:
        with open(CONF_FILE) as f:
            c.update({k: v for k, v in json.load(f).items() if k in DEFAULT_CONF})
    except Exception:
        pass
    return c

def save_conf(body):
    c = load_conf()
    c["time_enabled"]   = bool(body.get("time_enabled", c["time_enabled"]))
    c["time_days"]      = max(1, int(body.get("time_days", c["time_days"])))
    c["cap_enabled"]    = bool(body.get("cap_enabled", c["cap_enabled"]))
    c["cap_mode"]       = body.get("cap_mode", c["cap_mode"]) if body.get("cap_mode") in ("min_free_gb", "max_used_gb") else c["cap_mode"]
    c["cap_value_gb"]   = max(1, int(body.get("cap_value_gb", c["cap_value_gb"])))
    c["orphan_auto"]    = bool(body.get("orphan_auto", c["orphan_auto"]))
    c["orphan_age_hours"] = max(1, int(body.get("orphan_age_hours", c["orphan_age_hours"])))
    with open(CONF_FILE, "w") as f:
        json.dump(c, f, ensure_ascii=False, indent=2)
    return c

def clean_log(entry):
    entry["ts"] = int(time.time())
    try:
        with open(CLEAN_LOG, "a") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")
    except Exception:
        pass

def tail_log(n=200):
    if not os.path.isfile(CLEAN_LOG):
        return []
    try:
        lines = open(CLEAN_LOG, encoding="utf-8").read().splitlines()[-n:]
        return [json.loads(x) for x in lines if x.strip()]
    except Exception:
        return []

# ---------- 掃描 ----------
def _dir_size(d):
    s = 0
    for f in os.listdir(d):
        p = os.path.join(d, f)
        if os.path.isfile(p):
            s += os.path.getsize(p)
    return s

def _mp4_duration(path):
    """讀 mp4 mvhd box 取得長度（秒）；純標準庫、不需 ffprobe。失敗回 0。"""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2); filesize = f.tell(); f.seek(0)
            pos = 0
            while pos < filesize:
                f.seek(pos)
                hdr = f.read(8)
                if len(hdr) < 8:
                    break
                size = int.from_bytes(hdr[:4], "big"); typ = hdr[4:8]; hs = 8
                if size == 1:
                    size = int.from_bytes(f.read(8), "big"); hs = 16
                elif size == 0:
                    size = filesize - pos
                if typ == b"moov":
                    end = pos + size; inner = pos + hs
                    while inner < end:
                        f.seek(inner)
                        ih = f.read(8)
                        if len(ih) < 8:
                            break
                        isize = int.from_bytes(ih[:4], "big"); ityp = ih[4:8]; ihs = 8
                        if isize == 1:
                            isize = int.from_bytes(f.read(8), "big"); ihs = 16
                        elif isize == 0:
                            isize = end - inner
                        if ityp == b"mvhd":
                            f.seek(inner + ihs)
                            ver = f.read(1)[0]; f.read(3)
                            if ver == 1:
                                f.read(16); timescale = int.from_bytes(f.read(4), "big"); duration = int.from_bytes(f.read(8), "big")
                            else:
                                f.read(8); timescale = int.from_bytes(f.read(4), "big"); duration = int.from_bytes(f.read(4), "big")
                            return int(duration / timescale) if timescale else 0
                        if isize <= 0:
                            break
                        inner += isize
                    return 0
                if size <= 0:
                    break
                pos += size
    except Exception:
        return 0
    return 0

def _room_of(d, mp4):
    meta = os.path.join(d, "metadata.json")
    if os.path.isfile(meta):
        try:
            url = (json.load(open(meta)).get("meeting_url") or "").rstrip("/")
            if url:
                return urllib.parse.unquote(url.split("/")[-1])
        except Exception:
            pass
    if mp4:
        return re.sub(r"_\d{4}-\d{2}-\d{2}.*$", "", mp4)
    return ""

def scan():
    return scan_checked(strict=False)[0]

def scan_checked(strict=True):
    """回 (錄影清單, 清單是否完整)。v4 起給 /api/recordings 用：portal 只在「完整」時才把清單裡沒有的錄影
    當成已刪除（才會清掉對應的逐字稿）。錄影目錄不存在或讀不到 → strict 時丟 OSError（API 回 503）；
    個別錄影資料夾讀不到 → 仍列出 id（status=unreadable）並標成不完整。"""
    out = []
    complete = True
    if not os.path.isdir(REC_DIR):
        if strict:
            raise OSError("rec_dir_unavailable")
        return out, False
    now = time.time()
    names = os.listdir(REC_DIR)          # 讀不到目錄 → OSError（strict 時由 API 回 503）
    for rid in names:
        d = os.path.join(REC_DIR, rid)
        try:
            if not os.path.isdir(d):
                continue
            item = _scan_one(rid, d, now)
        except OSError:
            complete = False
            item = {"id": rid, "room": None, "file": None, "size": 0, "mtime": 0, "status": "unreadable"}
        out.append(item)
    out.sort(key=lambda x: x["mtime"], reverse=True)
    return out, complete

def _scan_one(rid, d, now):
    mp4 = next((f for f in sorted(os.listdir(d)) if f.lower().endswith(".mp4")), None)
    has_meta = os.path.isfile(os.path.join(d, "metadata.json"))
    if not mp4:
        # 無 mp4：會議異常結束殘留（只剩 metadata 或 .part）
        st = os.stat(d)
        return {"id": rid, "room": _room_of(d, None), "file": None,
                "size": _dir_size(d), "mtime": int(st.st_mtime), "status": "orphan"}
    mp4path = os.path.join(d, mp4)
    st = os.stat(mp4path)
    age = now - st.st_mtime
    # Jibri 會在「停止錄影並 finalize」後才寫 metadata.json；它一旦存在就代表已結束。
    # 不能只靠 mtime（剛停的檔 mtime 也很新，會誤判為錄製中）。
    # 完成與否以「能否解析出 mp4 時長(mvhd)」判定，不用檔案大小（短/靜態畫面也可能很小但完整）。
    dur = 0
    if has_meta:
        dur = _mp4_duration(mp4path)
        status = "ok" if dur > 0 else "incomplete"   # 已 finalize 且可解析時長 → 正常
    elif age < RECORDING_GRACE:
        status = "recording"      # 還在寫、尚未 finalize（無 metadata.json）
    else:
        dur = _mp4_duration(mp4path)
        status = "incomplete"     # 無 metadata 又久未變動 → 中斷殘留
    return {"id": rid, "room": _room_of(d, mp4), "file": mp4,
            "size": st.st_size, "mtime": int(st.st_mtime), "status": status,
            "duration": dur}

def _jibri_health(name):
    """問 Jibri 自己的健康 API（容器內 127.0.0.1:2222）：忙碌狀態與健康狀態。取不到就標 UNKNOWN。"""
    import subprocess
    out = {"name": name, "busy": "UNKNOWN", "health": "UNKNOWN"}
    if not re.fullmatch(r"[A-Za-z0-9._-]+", name):
        return out
    try:
        r = subprocess.run(["docker", "exec", name, "curl", "-s", "-m", "3", "http://127.0.0.1:2222/jibri/api/v1.0/health"],
                           capture_output=True, text=True, timeout=6)
        st = (json.loads(r.stdout or "{}").get("status") or {})
        out["busy"] = str(st.get("busyStatus") or "UNKNOWN")
        out["health"] = str((st.get("health") or {}).get("healthStatus") or "UNKNOWN")
    except Exception:
        pass
    return out

def recorder_count():
    """本機已註冊的錄製器數：先數執行中的 jibri 容器，後援用 snd-aloop loopback 卡數。"""
    try:
        import subprocess
        out = subprocess.run(["docker", "ps", "--format", "{{.Names}}"],
                             capture_output=True, text=True, timeout=4)
        if out.returncode == 0:
            names = [ln.strip() for ln in out.stdout.splitlines() if "jibri" in ln.lower()]
            if names:
                return {"recorders": len(names), "source": "docker", "detail": [_jibri_health(n) for n in names]}
    except Exception:
        pass
    try:
        with open("/proc/asound/cards") as f:
            return {"recorders": f.read().lower().count("loopback"), "source": "loopback"}
    except Exception:
        return {"recorders": 0, "source": "unknown"}

def stats():
    du = shutil.disk_usage(REC_DIR if os.path.isdir(REC_DIR) else "/")
    recs = scan()
    by = {}
    for r in recs:
        by[r["status"]] = by.get(r["status"], 0) + 1
    return {
        "disk": {"total": du.total, "used": du.used, "free": du.free},
        "recordings": {"count": len(recs), "size": sum(r["size"] for r in recs), "by_status": by},
        "jibri": recorder_count(),
        "config": load_conf(),
    }

# ---------- 刪除 / 清理 ----------
def _safe_dir(rid):
    """錄影 id → 錄影目錄。只接受 REC_DIR 底下實際存在的一般目錄：
    名稱取自目錄列表（不直接拼接使用者輸入），拒絕 . / .. / 隱藏檔與符號連結，杜絕路徑穿越。"""
    if not rid or rid.startswith(".") or not re.fullmatch(r"[A-Za-z0-9._-]+", rid):
        return None
    base = os.path.realpath(REC_DIR)
    try:
        names = os.listdir(base)
    except OSError:
        return None
    for name in names:
        if name == rid:
            d = os.path.join(base, name)
            if os.path.islink(d) or not os.path.isdir(d):
                return None
            return d
    return None

def delete_rec(rid, reason="manual"):
    d = _safe_dir(rid)
    if not d:
        return False
    recs = {r["id"]: r for r in scan()}
    r = recs.get(rid)
    if r and r["status"] == "recording":   # 錄製中永不刪
        return False
    shutil.rmtree(d, ignore_errors=True)
    clean_log({"action": "delete", "id": rid, "room": r["room"] if r else "",
               "size": r["size"] if r else 0, "reason": reason})
    return True

def run_cleanup():
    """套用保留政策（時間 / 容量 / 殘留），預設全停用。回傳刪除清單。"""
    c = load_conf()
    removed = []
    now = time.time()
    recs = [r for r in scan() if r["status"] not in ("recording", "unreadable")]   # 錄製中、讀不到的都不動

    if c["time_enabled"]:
        cutoff = now - c["time_days"] * 86400
        for r in list(recs):
            if r["status"] in ("ok", "incomplete") and r["mtime"] < cutoff:
                if delete_rec(r["id"], "retention_time"):
                    removed.append(r); recs.remove(r)

    if c["orphan_auto"]:
        cutoff = now - c["orphan_age_hours"] * 3600
        for r in list(recs):
            if r["status"] in ("orphan", "incomplete") and r["mtime"] < cutoff:
                if delete_rec(r["id"], "orphan_auto"):
                    removed.append(r); recs.remove(r)

    if c["cap_enabled"]:
        order = sorted(recs, key=lambda x: x["mtime"])   # 由舊到新
        if c["cap_mode"] == "max_used_gb":
            total = sum(r["size"] for r in recs)
            limit = c["cap_value_gb"] * GB
            for r in order:
                if total <= limit:
                    break
                if delete_rec(r["id"], "retention_cap_used"):
                    removed.append(r); total -= r["size"]
        else:  # min_free_gb
            limit = c["cap_value_gb"] * GB
            for r in order:
                if shutil.disk_usage(REC_DIR).free >= limit:
                    break
                if delete_rec(r["id"], "retention_cap_free"):
                    removed.append(r)
    return removed

def cleanup_loop():
    while True:
        time.sleep(CLEAN_EVERY)
        try:
            run_cleanup()
        except Exception as e:
            clean_log({"action": "error", "detail": str(e)})

# ---------- 波形（v1.21.0）----------
# 逐字稿頁畫波形用：整段錄影切成 PEAKS_N 段，每段取最大振幅（0–1，與 jtdt audio_peaks.wav_peaks 同格式；
# 正規化與開根號在瀏覽器做）。大錄影在瀏覽器解碼會拖垮分頁，所以在這裡算一次、存在錄影資料夾的 .peaks.json。
# 解碼用 ffmpeg：主機有就用主機的；沒有就借執行中 Jibri 容器裡的 ffmpeg（docker-jitsi-meet 的 Jibri 映像內建，
# 錄影目錄也掛在容器裡），一律最低優先權（nice 19），不影響正在錄影的 Jibri。降成 1 kHz 單聲道：只看音量起伏。
PEAKS_N    = 1200
PEAKS_RATE = 1000
PEAKS_FILE = ".peaks.json"
_peaks_lock = threading.Lock()

def _decode_cmd(mp4path):
    tail = ["-nostdin", "-v", "error", "-i", "{IN}", "-vn", "-ac", "1", "-ar", str(PEAKS_RATE), "-f", "s16le", "-"]
    ff = shutil.which("ffmpeg")
    if ff:
        return (["nice", "-n", "19"] if shutil.which("nice") else []) + [ff] + [mp4path if x == "{IN}" else x for x in tail]
    import subprocess
    try:
        names = [n.strip() for n in subprocess.run(["docker", "ps", "--format", "{{.Names}}"], capture_output=True, text=True, timeout=4).stdout.splitlines() if "jibri" in n.lower()]
    except Exception:
        return None
    real = os.path.realpath(mp4path)
    for n in names:
        if not re.fullmatch(r"[A-Za-z0-9._-]+", n):
            continue
        try:
            mounts = json.loads(subprocess.run(["docker", "inspect", "-f", "{{json .Mounts}}", n], capture_output=True, text=True, timeout=4).stdout or "[]")
        except Exception:
            continue
        for m in mounts or []:
            src = os.path.realpath(m.get("Source") or "")
            if src and real.startswith(src.rstrip("/") + "/"):
                inner = (m.get("Destination") or "").rstrip("/") + real[len(src.rstrip("/")):]
                return ["docker", "exec", n, "nice", "-n", "19", "ffmpeg"] + [inner if x == "{IN}" else x for x in tail]
    return None

def peaks(rid):
    """回 (HTTP 狀態, 內容)。只算已完成的錄影；算好就快取，錄影檔沒變就直接讀快取。"""
    import subprocess, sys
    from array import array
    d = _safe_dir(rid)
    mp4 = mp4_path(rid) if d else None
    if not mp4:
        return 404, {"ok": False, "error": "not_found"}
    st = os.stat(mp4)
    if not os.path.isfile(os.path.join(d, "metadata.json")) or _mp4_duration(mp4) <= 0:
        return 409, {"ok": False, "error": "not_finished"}    # 錄製中 / 中斷殘留：不算
    cache = os.path.join(d, PEAKS_FILE)
    def cached():
        try:
            if os.path.getmtime(cache) >= st.st_mtime:
                with open(cache) as f:
                    c = json.load(f)
                if isinstance(c.get("peaks"), list) and c["peaks"]:
                    return c
        except Exception:
            pass
        return None
    c = cached()
    if c:
        return 200, {"ok": True, **c}
    if not _peaks_lock.acquire(timeout=150):               # 一次只解一個檔；別人正在算同一個就等它算完
        return 503, {"ok": False, "error": "busy"}
    try:
        c = cached()
        if c:
            return 200, {"ok": True, **c}
        cmd = _decode_cmd(mp4)
        if not cmd:
            return 503, {"ok": False, "error": "no_decoder"}
        try:
            raw = subprocess.run(cmd, capture_output=True, timeout=600).stdout   # 6 小時錄影 ≈ 43 MB
        except Exception:
            return 503, {"ok": False, "error": "decode_failed"}
        a = array("h")
        a.frombytes(raw[: len(raw) // 2 * 2])
        if sys.byteorder != "little":
            a.byteswap()
        total = len(a)
        if total == 0:
            return 422, {"ok": False, "error": "no_audio"}
        n = min(PEAKS_N, total)
        out = []
        for i in range(n):
            seg = a[i * total // n: (i + 1) * total // n]
            out.append(round(min(1.0, max(max(seg), -min(seg)) / 32768.0), 4) if len(seg) else 0.0)
        c = {"n": n, "peaks": out, "duration": round(total / PEAKS_RATE, 1)}
        tmp = cache + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump(c, f)
            os.replace(tmp, cache)
        except OSError:
            pass                                              # 寫不進去就下次再算，不影響這次回應
        return 200, {"ok": True, **c}
    finally:
        _peaks_lock.release()

# ---------- HTTP ----------
def mp4_path(rid):
    d = _safe_dir(rid)
    if not d:
        return None
    f = next((x for x in sorted(os.listdir(d)) if x.lower().endswith(".mp4")), None)
    return os.path.join(d, f) if f else None

class H(BaseHTTPRequestHandler):
    def _ok_auth(self):
        if ALLOW and self.client_address[0] not in ALLOW:
            return False
        h = self.headers.get("Authorization", "")
        return bool(TOKEN) and h.startswith("Bearer ") and hmac.compare_digest(h[7:], TOKEN)

    def _json(self, obj, code=200):
        b = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _deny(self):
        self.send_response(403); self.end_headers(); self.wfile.write(b"forbidden")

    def do_GET(self):
        if not self._ok_auth():
            return self._deny()
        u = urllib.parse.urlparse(self.path)
        if u.path == "/api/ping":
            return self._json({"ok": True, "service": "jibri-recordings-api", "version": 4})
        if u.path == "/api/stats":
            return self._json({"ok": True, **stats()})
        if u.path == "/api/config":
            return self._json({"ok": True, "config": load_conf()})
        if u.path == "/api/cleanup-log":
            return self._json({"ok": True, "log": tail_log()})
        if u.path == "/api/recordings":
            try:
                recs, complete = scan_checked(strict=True)
            except OSError:
                return self._json({"ok": False, "error": "rec_dir_unavailable"}, 503)
            return self._json({"ok": True, "complete": complete, "recordings": recs})
        m = re.fullmatch(r"/api/recordings/([^/]+)/file", u.path)
        if m:
            return self._serve(urllib.parse.unquote(m.group(1)), urllib.parse.parse_qs(u.query))
        m = re.fullmatch(r"/api/recordings/([^/]+)/peaks", u.path)
        if m:
            code, obj = peaks(urllib.parse.unquote(m.group(1)))
            return self._json(obj, code)
        self.send_response(404); self.end_headers()

    def do_POST(self):
        if not self._ok_auth():
            return self._deny()
        u = urllib.parse.urlparse(self.path)
        body = {}
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if n:
                body = json.loads(self.rfile.read(n) or b"{}")
        except Exception:
            body = {}
        if u.path == "/api/config":
            return self._json({"ok": True, "config": save_conf(body)})
        if u.path == "/api/cleanup-run":
            removed = run_cleanup()
            return self._json({"ok": True, "removed": removed})
        self.send_response(404); self.end_headers()

    def do_DELETE(self):
        if not self._ok_auth():
            return self._deny()
        u = urllib.parse.urlparse(self.path)
        m = re.fullmatch(r"/api/recordings/([^/]+)", u.path)
        if m:
            ok = delete_rec(urllib.parse.unquote(m.group(1)), "manual")
            return self._json({"ok": ok}, 200 if ok else 404)
        self.send_response(404); self.end_headers()

    def _serve(self, rid, qs):
        p = mp4_path(rid)
        if not p:
            self.send_response(404); self.end_headers(); return
        size = os.path.getsize(p); start, end, status = 0, size - 1, 200
        rng = self.headers.get("Range")
        if rng:
            mm = re.fullmatch(r"bytes=(\d+)-(\d*)", rng.strip())
            if mm:
                start = int(mm.group(1)); end = int(mm.group(2)) if mm.group(2) else size - 1
                end = min(end, size - 1); status = 206
                # 起點超出檔案 / 範圍顛倒 → 416（不可送出負的 Content-Length）
                if start >= size or start > end:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
        length = end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        if qs.get("dl", ["0"])[0] == "1":
            # 檔名只留安全字元：磁碟上的檔名若含換行等控制字元，放進標頭會造成標頭注入
            fname = re.sub(r"[^A-Za-z0-9._-]", "_", os.path.basename(p)) or "recording.mp4"
            self.send_header("Content-Disposition", f"attachment; filename=\"{fname}\"")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(p, "rb") as f:
            f.seek(start); remaining = length
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    break
                remaining -= len(chunk)

    do_HEAD = do_GET
    def log_message(self, *a): pass

if __name__ == "__main__":
    threading.Thread(target=cleanup_loop, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
