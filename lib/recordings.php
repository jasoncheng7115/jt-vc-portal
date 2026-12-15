<?php
/**
 * jibri-recordings-api 用戶端：portal 以 Bearer token 連到自建 Jibri 主機的錄影服務。
 * 服務端僅接受本 portal 來源 IP + token；本類別再在 portal 端強制管理者登入。
 */
require_once __DIR__ . '/settings.php';
require_once __DIR__ . '/rooms.php';

class Recordings {
  public static function configured(): bool { return Settings::hasJibri(); }

  /**
   * 該錄影所屬會議的主持人 user id。
   *   1) 先依 meetings.jsonl 以「房名 + 錄影結束時間落在該場 session 內」對應（最精準）。
   *   2) 對不到時，才看房間「目前」擁有者，且錄影必須發生在這個房間建立之後——
   *      房名過期後可被他人重新建立，不能讓新擁有者調閱舊場次的錄影（A01）。
   */
  public static function ownerOf(array $rec): string {
    $room = (string)($rec['room'] ?? '');
    if ($room === '') return '';
    $end   = (int)($rec['mtime'] ?? 0);
    $start = $end - max(0, (int)($rec['duration'] ?? 0));
    $best = null; $bd = PHP_INT_MAX;
    foreach (self::sessions() as $s) {
      if ((string)($s['room'] ?? '') !== $room) continue;
      $ss = (int)($s['start'] ?? 0); $se = (int)($s['end'] ?? 0);
      if ($end >= $ss - 120 && $end <= $se + 300) { $d = abs($se - $end); if ($d < $bd) { $bd = $d; $best = $s; } }
    }
    if ($best) return (string)($best['owner'] ?? '');
    $r = self::rooms()[$room] ?? null;
    if (!empty($r['owner']) && $start >= (int)($r['created_at'] ?? PHP_INT_MAX) - 60) return (string)$r['owner'];
    return '';
  }

  /** 每個請求只讀一次會議記錄 / 房間資料（列表逐筆判斷擁有權時避免重複讀檔）。 */
  private static ?array $sessCache = null;
  private static ?array $roomCache = null;
  private static function sessions(): array {
    return self::$sessCache ??= Rooms::meetingSessions(0, time() + 86400);
  }
  private static function rooms(): array {
    return self::$roomCache ??= Rooms::pruneAndGet();
  }

  /** 管理者看全部；主持人只能存取自己主持的會議錄影。 */
  public static function canAccess(array $rec, array $me): bool {
    if (($me['role'] ?? '') === 'admin') return true;
    $o = self::ownerOf($rec);
    return $o !== '' && $o === ($me['id'] ?? '');
  }

  /** 發 JSON 請求；回傳 ['ok'=>bool,'code'=>int,'data'=>array|null]。 */
  private static function req(string $method, string $path, ?array $body = null, int $timeout = 8): array {
    $j = Settings::getJibri();
    if ($j['url'] === '' || $j['token'] === '') return ['ok' => false, 'code' => 0, 'data' => null];
    $ch = curl_init($j['url'] . $path);
    $headers = ['Authorization: Bearer ' . $j['token']];
    curl_setopt_array($ch, [
      CURLOPT_CUSTOMREQUEST  => $method,
      CURLOPT_RETURNTRANSFER => true,
      CURLOPT_CONNECTTIMEOUT => 4,
      CURLOPT_TIMEOUT        => $timeout,
    ]);
    if ($body !== null) {
      $headers[] = 'Content-Type: application/json';
      curl_setopt($ch, CURLOPT_POSTFIELDS, json_encode($body, JSON_UNESCAPED_UNICODE));
    }
    curl_setopt($ch, CURLOPT_HTTPHEADER, $headers);
    $raw  = curl_exec($ch);
    $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    $data = is_string($raw) ? json_decode($raw, true) : null;
    return ['ok' => $code >= 200 && $code < 300, 'code' => $code, 'data' => is_array($data) ? $data : null];
  }

  public static function ping(): bool {
    return self::req('GET', '/api/ping')['ok'];
  }

  /** 容量與統計；失敗回傳 null。 */
  public static function stats(): ?array {
    $r = self::req('GET', '/api/stats');
    return $r['ok'] ? ($r['data'] ?? null) : null;
  }

  /**
   * 錄影的波形（v1.21.0）：錄影主機算好的 1200 段最大振幅（0–1）。第一次要算，長錄影可能要十幾秒，之後讀快取。
   * 舊版錄影服務沒有這個端點、或主機解不開時回 null（頁面退回瀏覽器自己解碼或時間軸）。
   */
  public static function peaks(string $id): ?array {
    if (!preg_match('/^[A-Za-z0-9._-]+$/', $id)) return null;
    $r = self::req('GET', '/api/recordings/' . rawurlencode($id) . '/peaks', null, 170);
    $p = $r['ok'] ? ($r['data']['peaks'] ?? null) : null;
    if (!is_array($p) || !$p || count($p) > 5000) return null;
    return array_map(fn($v) => max(0.0, min(1.0, (float)$v)), array_values($p));
  }

  /** 每小時錄影的預設大小（位元組）：正式機實測 1080p 版面約 160 MB / 小時；已完成的錄影不足 10 分鐘時用它估算。 */
  const DEFAULT_BYTES_PER_HOUR = 160000000;

  /**
   * 預估還能錄多少小時（單一場；同時錄 N 場時約為 1 / N）。v1.26.0
   * $disk = stats() 的 disk（total / used / free，位元組）、$conf = 保留政策設定、$recs = listRecordings()。
   * 速率用已完成錄影的「總大小 ÷ 總長度」；容量上限依保留政策：
   *   cap 停用 → 磁碟剩餘空間（扣 1 GB 安全餘量）；min_free_gb → 剩餘空間 − 保留量；max_used_gb → 上限 − 錄影已用量。
   * 有容量政策時，到達上限後服務會自動刪最舊的錄影，所以 until='policy'；沒有政策則是磁碟會滿（until='disk'）。
   */
  public static function estimateHours(array $disk, array $conf, array $recs): ?array {
    if (empty($disk['total'])) return null;
    $bytes = 0; $secs = 0; $recBytes = 0;
    foreach ($recs as $r) {
      $recBytes += (int)($r['size'] ?? 0);
      if (($r['status'] ?? '') === 'ok' && (float)($r['duration'] ?? 0) >= 60) { $bytes += (int)$r['size']; $secs += (float)$r['duration']; }
    }
    $measured = $secs >= 600;
    $rate = $measured ? $bytes / $secs * 3600 : self::DEFAULT_BYTES_PER_HOUR;
    if ($rate <= 0) $rate = self::DEFAULT_BYTES_PER_HOUR;
    $gb = 1024 ** 3;
    $free = (float)($disk['free'] ?? 0);
    $cap = !empty($conf['cap_enabled']);
    $val = (float)($conf['cap_value_gb'] ?? 0) * $gb;
    if ($cap && ($conf['cap_mode'] ?? '') === 'max_used_gb') $room = min($val - $recBytes, $free - $gb);
    elseif ($cap) $room = $free - $val;
    else $room = $free - $gb;
    return ['hours' => round(max(0.0, $room) / $rate, 1), 'rate_mb' => (int)round($rate / 1e6),
            'basis' => $measured ? 'measured' : 'default', 'until' => $cap ? 'policy' : 'disk'];
  }

  /**
   * 錄影清單與可信度（v1.26.1）。ok＝請求成功且有清單；complete＝錄影服務明確回報清單完整
   * （jibri-recordings-api v4 起；舊版沒有這個欄位 → false）。只有 ok 且 complete 時，
   * 「清單裡沒有」才可能代表錄影已刪；其他情況一律當成「不知道」，不可據此刪任何東西。
   */
  public static function listState(): array {
    $r = self::req('GET', '/api/recordings');
    $list = $r['ok'] && is_array($r['data']['recordings'] ?? null) ? $r['data']['recordings'] : null;
    return ['ok' => $list !== null, 'complete' => $list !== null && (($r['data']['complete'] ?? null) === true), 'recs' => $list ?? []];
  }

  /** 錄影服務清理記錄裡「確定已刪除」的錄影 id（最近 200 筆）；查不到回 []。 */
  public static function deletedIds(): array {
    $ids = [];
    foreach (self::cleanupLog() as $e) {
      if (is_array($e) && ($e['action'] ?? '') === 'delete' && !empty($e['id'])) $ids[(string)$e['id']] = true;
    }
    return $ids;
  }

  public static function listRecordings(): array {
    $r = self::req('GET', '/api/recordings');
    return $r['ok'] ? (array)($r['data']['recordings'] ?? []) : [];
  }

  public static function getConfig(): ?array {
    $r = self::req('GET', '/api/config');
    return $r['ok'] ? ($r['data']['config'] ?? null) : null;
  }

  public static function setConfig(array $conf): ?array {
    $r = self::req('POST', '/api/config', $conf);
    return $r['ok'] ? ($r['data']['config'] ?? null) : null;
  }

  public static function cleanupLog(): array {
    $r = self::req('GET', '/api/cleanup-log');
    return $r['ok'] ? (array)($r['data']['log'] ?? []) : [];
  }

  public static function runCleanup(): ?array {
    $r = self::req('POST', '/api/cleanup-run', []);
    return $r['ok'] ? ($r['data'] ?? null) : null;
  }

  public static function delete(string $id): bool {
    return self::req('DELETE', '/api/recordings/' . rawurlencode($id))['ok'];
  }

  /** 把錄影檔下載到本機暫存（送逐字稿用）；成功回 true。不整個讀進記憶體。 */
  public static function downloadTo(string $id, string $dest): bool {
    $j = Settings::getJibri();
    if ($j['url'] === '' || $j['token'] === '') return false;
    $fh = @fopen($dest, 'wb');
    if (!$fh) return false;
    $ch = curl_init($j['url'] . '/api/recordings/' . rawurlencode($id) . '/file');
    curl_setopt_array($ch, [
      CURLOPT_HTTPHEADER => ['Authorization: Bearer ' . $j['token']],
      CURLOPT_FILE => $fh, CURLOPT_CONNECTTIMEOUT => 5, CURLOPT_TIMEOUT => 0,
      CURLOPT_LOW_SPEED_LIMIT => 1024, CURLOPT_LOW_SPEED_TIME => 60, CURLOPT_FOLLOWLOCATION => false,
    ]);
    $ok = curl_exec($ch) !== false;
    $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch); fclose($fh);
    if (!$ok || $code !== 200 || filesize($dest) === 0) { @unlink($dest); return false; }
    @chmod($dest, 0640);
    return true;
  }

  /**
   * 串流代理：把錄影檔（支援 Range）原樣轉給瀏覽器；$dl=true 為下載。
   * 直接輸出 header 與內容，呼叫端不應再輸出任何東西。
   */
  public static function streamFile(string $id, bool $dl = false): void {
    $j = Settings::getJibri();
    if ($j['url'] === '' || $j['token'] === '') { http_response_code(502); echo 'service not configured'; return; }
    $url = $j['url'] . '/api/recordings/' . rawurlencode($id) . '/file' . ($dl ? '?dl=1' : '');
    $headers = ['Authorization: Bearer ' . $j['token']];
    if (!empty($_SERVER['HTTP_RANGE'])) $headers[] = 'Range: ' . $_SERVER['HTTP_RANGE'];

    $ch = curl_init($url);
    curl_setopt_array($ch, [
      CURLOPT_HTTPHEADER     => $headers,
      CURLOPT_CONNECTTIMEOUT => 4,
      CURLOPT_TIMEOUT        => 0,
      CURLOPT_HEADERFUNCTION => function ($c, $h) {
        $l = trim($h);
        if (stripos($l, 'HTTP/') === 0) {
          if (preg_match('#\s(\d{3})\s#', $l . ' ', $mm)) http_response_code((int)$mm[1]);
          return strlen($h);
        }
        foreach (['Content-Type', 'Content-Length', 'Content-Range', 'Accept-Ranges', 'Content-Disposition'] as $name) {
          if (stripos($l, $name . ':') === 0) { header($l); break; }
        }
        return strlen($h);
      },
      CURLOPT_WRITEFUNCTION  => function ($c, $chunk) {
        echo $chunk;
        return strlen($chunk);
      },
    ]);
    curl_exec($ch);
    $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    if ($code === 0) http_response_code(502);
  }
}
