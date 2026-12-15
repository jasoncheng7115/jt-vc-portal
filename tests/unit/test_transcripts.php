<?php
/**
 * 逐字稿與摘要（v1.12.0）單元測試。項目 T01–T12、T32–T35、T38、T51–T53 ↔ TEST_CHECKLIST 3.12 節。
 * 不連任何外部服務：JTLW 呼叫以 mock 整合測試（tests/run-transcribe.sh）涵蓋。
 */
require __DIR__ . '/../bootstrap.php';
require_once '/app/lib/transcripts.php';
require_once '/app/lib/layout.php';

reset_data();

test('T01 三層以 seq 對齊：時間取 raw、文字優先 final、發言者取 speakers；final 缺段用 raw', function () {
  $raw = [['seq' => 1, 'start_ms' => 0, 'end_ms' => 1000, 'text' => '大家好'], ['seq' => 2, 'start_ms' => 1200, 'end_ms' => 3000, 'text' => '今天開會'],
          ['seq' => 3, 'start_ms' => 3100, 'end_ms' => 3200, 'text' => '  ']];
  $final = [['seq' => 1, 'text' => '大家好。'], ['seq' => 2, 'text' => '']];
  $spk = [['seq' => 1, 'speaker_id' => 'S1'], ['seq' => 2, 'speaker_id' => 'S2']];
  $m = Transcripts::mergeSegments($raw, $final, $spk);
  eq(count($m['segments']), 2, '空白段落要略過');
  eq($m['segments'][0], ['seq' => 1, 'start_ms' => 0, 'end_ms' => 1000, 'speaker' => 'S1', 'text' => '大家好。']);
  eq($m['segments'][1]['text'], '今天開會', 'final 空的段落改用 raw');
  eq($m['uncorrected'], false);
});

test('T01 final 整層沒有（校正失敗）→ 標記 uncorrected、沒有 speakers 也能合併', function () {
  $m = Transcripts::mergeSegments([['seq' => 5, 'start_ms' => 10, 'end_ms' => 20, 'text' => 'x']], [], []);
  eq($m['uncorrected'], true);
  eq($m['segments'][0]['speaker'], '');
});

test('T02 webhook 驗簽：正確簽章通過；錯的密鑰、竄改內容、過期時間戳拒絕', function () {
  $body = '{"event_id":"evt_1","type":"job.succeeded"}'; $ts = (string)time();
  $sig = 'v1=' . hash_hmac('sha256', "$ts.$body", 'whsec_A');
  ok(Jtlw::verifyWebhook($body, ['x-jtlw-timestamp' => $ts, 'x-jtlw-signature' => $sig], ['whsec_A']));
  ok(!Jtlw::verifyWebhook($body, ['x-jtlw-timestamp' => $ts, 'x-jtlw-signature' => $sig], ['whsec_B']), '錯密鑰');
  ok(!Jtlw::verifyWebhook($body . ' ', ['x-jtlw-timestamp' => $ts, 'x-jtlw-signature' => $sig], ['whsec_A']), '竄改');
  $old = (string)(time() - 301);
  ok(!Jtlw::verifyWebhook($body, ['x-jtlw-timestamp' => $old, 'x-jtlw-signature' => 'v1=' . hash_hmac('sha256', "$old.$body", 'whsec_A')], ['whsec_A']), '超過 300 秒');
  ok(!Jtlw::verifyWebhook($body, ['x-jtlw-timestamp' => 'abc', 'x-jtlw-signature' => $sig], ['whsec_A']), '非數字時間戳');
  ok(!Jtlw::verifyWebhook($body, ['x-jtlw-timestamp' => $ts, 'x-jtlw-signature' => base64_encode(hash_hmac('sha256', "$ts.$body", 'whsec_A', true))], ['whsec_A']), '8x8 格式（base64）不可混用');
});

test('T02 webhook 換密鑰期間兩組簽章，任一組符合即通過', function () {
  $body = '{}'; $ts = (string)time();
  $h = ['x-jtlw-timestamp' => $ts, 'x-jtlw-signature' => 'v1=' . hash_hmac('sha256', "$ts.$body", 'old') . ',v1=' . hash_hmac('sha256', "$ts.$body", 'new')];
  ok(Jtlw::verifyWebhook($body, $h, ['new']));
});

// ---- 共用：假的使用者、會議紀錄與錄影 ----
$admin = Users::create(['username' => 'adm', 'email' => 'adm@example.com', 'password' => 'Admin-Pass-12345', 'role' => 'admin']);
$none  = Users::create(['username' => 'h0', 'email' => 'h0@example.com', 'password' => 'Host-Pass-123456', 'role' => 'host']);
$man   = Users::create(['username' => 'h1', 'email' => 'h1@example.com', 'password' => 'Host-Pass-123456', 'role' => 'host']);
$auto  = Users::create(['username' => 'h2', 'email' => 'h2@example.com', 'password' => 'Host-Pass-123456', 'role' => 'host']);
Users::update($man['id'], ['transcribe' => 'manual']);
Users::update($auto['id'], ['transcribe' => 'auto']);
[$none, $man, $auto] = [Users::find($none['id']), Users::find($man['id']), Users::find($auto['id'])];
$now = time();
$sess = function (string $room, string $owner, ?bool $flag) use ($now) {
  Store::appendLine(Rooms::MEETINGS_FILE, ['ts' => $now - 60, 'room' => $room, 'start' => $now - 3600, 'end' => $now - 60, 'dur' => 3540,
    'owner' => $owner, 'owner_name' => 'x', 'attendees' => 2, 'peak' => 2, 'participants' => [['name' => 'Amy', 'in' => $now - 3500, 'out' => $now - 70]], 'transcribe' => $flag]);
};
$rec = fn(string $room, string $id = 'rec-0001') => ['id' => $id, 'room' => $room, 'file' => "$room.mp4", 'mtime' => $now - 30, 'duration' => 3500, 'status' => 'ok', 'size' => 1000];
$sess('r-none', $none['id'], null); $sess('r-man', $man['id'], null); $sess('r-auto', $auto['id'], null);
$sess('r-auto-off', $auto['id'], false); $sess('r-man-on', $man['id'], true); $sess('r-none-on', $none['id'], true);

test('T03 權限：none 不可使用；manual / auto / 管理員可使用', function () use ($none, $man, $auto, $admin) {
  ok(!Transcripts::canUse($none)); ok(Transcripts::canUse($man)); ok(Transcripts::canUse($auto)); ok(Transcripts::canUse($admin));
  eq(Transcripts::perm(['transcribe' => 'bogus']), 'none', '非法值視為 none');
});

test('T04 手動產生：只能對自己主持的場次；管理員任何場次；none 一律不行', function () use ($none, $man, $admin, $rec) {
  ok(Transcripts::canRequest($rec('r-man'), $man), '自己的場次');
  ok(!Transcripts::canRequest($rec('r-auto'), $man), '別人的場次');
  ok(!Transcripts::canRequest($rec('r-none'), $none), 'none 自己的也不行');
  ok(Transcripts::canRequest($rec('r-none'), $admin), '管理員');
  ok(!Transcripts::canView($rec('r-none'), $none), 'none 不可檢視');
  ok(Transcripts::canView($rec('r-man'), $man) && !Transcripts::canView($rec('r-auto'), $man));
});

test('T05 自動產生：帳號 auto → 是；manual / none → 否', function () use ($rec) {
  ok(Transcripts::autoEligible($rec('r-auto')));
  ok(!Transcripts::autoEligible($rec('r-man')));
  ok(!Transcripts::autoEligible($rec('r-none')));
});

test('T06 單場開關覆蓋帳號預設：auto 帳號關掉 → 否；manual 帳號打開 → 是；none 帳號打開仍然否（不能繞過權限）', function () use ($rec) {
  ok(!Transcripts::autoEligible($rec('r-auto-off')));
  ok(Transcripts::autoEligible($rec('r-man-on')));
  ok(!Transcripts::autoEligible($rec('r-none-on')));
});

test('T06 停用的帳號不自動產生', function () use ($auto, $rec) {
  Users::update($auto['id'], ['disabled' => true]);
  ok(!Transcripts::autoEligible($rec('r-auto')));
  Users::update($auto['id'], ['disabled' => false]);
});

test('T07 enqueue：建立 pending；進行中 / 已完成不可重複；id 格式檢查', function () use ($rec, $man) {
  ok(Transcripts::enqueue($rec('r-man', 'rec-aaaa1'), 'manual', $man, 'en'));
  $e = Transcripts::get('rec-aaaa1');
  eq($e['status'], 'pending'); eq($e['language'], 'en'); eq($e['trigger'], 'manual'); eq($e['gen'], 1); eq($e['owner'], $man['id']);
  ok(!Transcripts::enqueue($rec('r-man', 'rec-aaaa1'), 'manual', $man), '進行中不可重複');
  ok(!Transcripts::enqueue($rec('r-man', '../../etc'), 'manual', $man), '非法 id');
  ok(!Transcripts::enqueue($rec('r-man', 'rec-aaaa2'), 'manual', $man, 'xx-bad') === false);
  eq(Transcripts::get('rec-aaaa2')['language'], Settings::getTranscribe()['language'], '非法語言改用預設');
});

test('T08 hints.meeting：會議室、主持人顯示名稱、起訖時間與參與者（ISO 8601 UTC）', function () use ($rec, $man) {
  Users::update($man['id'], ['display_name' => '王經理']);
  $h = Transcripts::meetingHints($rec('r-man'));
  eq($h['room'], 'r-man'); eq($h['host'], '王經理');
  ok(preg_match('/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/', $h['started_at']) === 1);
  eq($h['participants'][0]['name'], 'Amy');
  ok(!isset($h['title']), '沒有標題就不放 title');
});

test('T09 webhook 事件：只接受自己送出的那件、終態才標記、event_id 去重', function () {
  Store::update(Transcripts::INDEX_FILE, function ($d) { $d['rec-bbbb1'] = ['rec_id' => 'rec-bbbb1', 'status' => 'running', 'job_id' => 'job_X', 'room' => 'r']; return $d; }, []);
  $ev = ['event_id' => 'evt_1', 'type' => 'job.progress', 'job_id' => 'job_X', 'external_ref' => ['system' => 'jtvc', 'job_id' => 'rec-bbbb1']];
  ok(Transcripts::handleEvent($ev)); ok(empty(Transcripts::get('rec-bbbb1')['notify_due']), '非終態不標記');
  ok(Transcripts::handleEvent(['event_id' => 'evt_2', 'type' => 'job.succeeded', 'job_id' => 'job_OTHER', 'external_ref' => ['system' => 'jtvc', 'job_id' => 'rec-bbbb1']]));
  ok(empty(Transcripts::get('rec-bbbb1')['notify_due']), 'job_id 不符（別人的作業）不標記');
  ok(Transcripts::handleEvent(['event_id' => 'evt_3', 'type' => 'job.succeeded', 'job_id' => 'job_X', 'external_ref' => ['system' => 'jtdt', 'job_id' => 'rec-bbbb1']]));
  ok(empty(Transcripts::get('rec-bbbb1')['notify_due']), 'system 不是 jtvc 不標記');
  $ok = ['event_id' => 'evt_4', 'type' => 'job.succeeded', 'job_id' => 'job_X', 'external_ref' => ['system' => 'jtvc', 'job_id' => 'rec-bbbb1']];
  ok(Transcripts::handleEvent($ok)); ok(!empty(Transcripts::get('rec-bbbb1')['notify_due']), '終態 → 待取回');
  Store::update(Transcripts::INDEX_FILE, function ($d) { $d['rec-bbbb1']['notify_due'] = false; return $d; }, []);
  ok(Transcripts::handleEvent($ok)); ok(empty(Transcripts::get('rec-bbbb1')['notify_due']), '同一 event_id 第二次不處理（去重）');
});

test('T10 發言者改名：代號 S\\d、段號為數字、去控制字元、上限 40 字', function () {
  @mkdir(Transcripts::DIR . '/rec-cccc1', 0750, true);
  file_put_contents(Transcripts::DIR . '/rec-cccc1/transcript.json', json_encode(['segments' => [['seq' => 1, 'start_ms' => 0, 'end_ms' => 1, 'speaker' => 'S1', 'text' => 'a']]]));
  Transcripts::saveSpeakers('rec-cccc1', ['S1' => "王\x07經理" . str_repeat('長', 60), 'bad' => 'x', 'S2' => '  '], ['7' => 'Amy', 'x' => 'no']);
  $r = Transcripts::result('rec-cccc1');
  eq(array_keys($r['speaker_names']), ['S1']);
  eq(mb_strlen($r['speaker_names']['S1']), 40); ok(!str_contains($r['speaker_names']['S1'], "\x07"));
  eq($r['speaker_overrides'], ['7' => 'Amy']);
});

test('T11 刪除（purge）：移除本地檔案與索引', function () {
  Store::update(Transcripts::INDEX_FILE, function ($d) { $d['rec-cccc1'] = ['rec_id' => 'rec-cccc1', 'status' => 'done', 'job_id' => '', 'room' => 'r']; return $d; }, []);
  Transcripts::purge('rec-cccc1', 'test');
  ok(!is_dir(Transcripts::DIR . '/rec-cccc1')); ok(Transcripts::get('rec-cccc1') === null);
});

test('T12 錯誤說明：已知代碼有對應文字、未知代碼帶代碼', function () {
  ok(Jtlw::describe('unauthorized') !== Jtlw::describe('queue_full'));
  ok(str_contains(Jtlw::describe('weird_code'), 'weird_code'));
  ok(!str_contains(Jtlw::describe('empty_transcript'), 'empty_transcript'), '沒有說話內容有專屬說明');
});

test('T12 設定：金鑰與 webhook 密鑰留空沿用；首次啟用記下 auto_since；網址去掉 /api/v1', function () {
  Settings::setTranscribe(['enabled' => false, 'jtlw_url' => 'https://10.0.0.5:8790/api/v1', 'jtlw_key' => 'jtlw_x_secret', 'webhook_secret' => 'whsec_1']);
  Settings::setTranscribe(['enabled' => true, 'jtlw_url' => 'https://10.0.0.5:8790', 'jtlw_key' => '', 'webhook_secret' => '']);
  $c = Settings::getTranscribe();
  eq($c['jtlw_key'], 'jtlw_x_secret'); eq($c['webhook_secret'], 'whsec_1'); eq($c['jtlw_url'], 'https://10.0.0.5:8790');
  ok((int)(Settings::getSection('transcribe')['auto_since'] ?? 0) > 0);
  ok(in_array('transcribe', Settings::EXPORTABLE_KEYS, true));
});

test('T32 發言時間軸清理：去控制字元、名稱上限、無名稱 / 結束早於開始 / 未來時間丟棄、依開始排序', function () {
  $now = 1790000000000;
  $c = Rooms::cleanTalk([['n' => "B\x07ob", 's' => $now - 5000, 'e' => $now - 1000], ['n' => 'Amy', 's' => $now - 9000, 'e' => null],
    ['n' => '', 's' => $now - 100, 'e' => null], ['n' => 'X', 's' => $now - 100, 'e' => $now - 200], ['n' => 'Y', 's' => $now + 3600000, 'e' => null], 'bad'], $now);
  eq(array_column($c, 'n'), ['Amy', 'Bob']);
  eq($c[0]['e'], null);
});

test('T33 心跳帶時間軸 → 散會時寫進 meetings.jsonl（剪進 session 範圍、最後一段算到散會）', function () {
  Rooms::upsert('talk-room', ['owner' => 'u1', 'owner_name' => 'u1']);
  Rooms::recordHostHeartbeat('talk-room', [['name' => 'Amy', 'in' => time() - 30, 'out' => null]],
    [['n' => 'Amy', 's' => (time() - 3600) * 1000, 'e' => (time() - 20) * 1000], ['n' => 'Bob', 's' => (time() - 20) * 1000, 'e' => null]]);
  ok(!empty(Rooms::get('talk-room')['talk']), '心跳存下時間軸');
  Store::update(AUTO_ALLOW_FILE, function ($d) { $d["talk-room"]["host_joined_at"] = time() - 600; return $d; }, []);   // 讓 session 有長度
  Rooms::setHostLeft('talk-room');
  $sess = null; foreach (Rooms::meetingSessions(0, time() + 60) as $x) if ($x['room'] === 'talk-room') $sess = $x;
  ok($sess && count($sess['talk']) === 2, '寫進會議紀錄');
  ok($sess['talk'][0]['s'] >= $sess['start'] * 1000, '開始剪到 session 起點');
  ok($sess['talk'][1]['e'] === $sess['end'] * 1000, '未結束的算到散會');
  ok(empty(Rooms::get('talk-room')['talk']), '散會後房間暫存清掉');
});

test('T34 對齊建議：每個代號對到重疊最多的人；錄影時間有幾秒誤差也對得上', function () {
  $R = 1790000000000;
  $segs = [['speaker' => 'S1', 'start_ms' => 0, 'end_ms' => 10000], ['speaker' => 'S2', 'start_ms' => 10000, 'end_ms' => 20000], ['speaker' => 'S1', 'start_ms' => 20000, 'end_ms' => 30000]];
  $shift = 4000;   // Jitsi 時間軸比錄影推算的開始晚 4 秒
  $talk = [['n' => 'Amy', 's' => $R + $shift, 'e' => $R + $shift + 10000], ['n' => 'Bob', 's' => $R + $shift + 10000, 'e' => $R + $shift + 20000], ['n' => 'Amy', 's' => $R + $shift + 20000, 'e' => $R + $shift + 30000]];
  $r = Transcripts::suggestSpeakers($segs, $talk, $R);
  $sp = (array)$r['speakers'];
  eq($r['offset_ms'], 4000, '找到偏移');
  eq($sp['S1']['names'][0], ['name' => 'Amy', 'pct' => 100]);
  eq($sp['S2']['names'][0]['name'], 'Bob');
});

test('T35 對齊建議：分不清時列出多人；沒有時間軸或覆蓋不足時不建議', function () {
  $R = 1790000000000;
  $segs = [['speaker' => 'S1', 'start_ms' => 0, 'end_ms' => 20000]];
  $mix = [['n' => 'Amy', 's' => $R, 'e' => $R + 11000], ['n' => 'Bob', 's' => $R + 11000, 'e' => $R + 20000]];
  $n = (array)Transcripts::suggestSpeakers($segs, $mix, $R)['speakers'];
  eq(array_column($n['S1']['names'], 'name'), ['Amy', 'Bob'], '兩人都列出，較多的在前');
  eq((array)Transcripts::suggestSpeakers($segs, [], $R)['speakers'], [], '沒有時間軸');
  $tiny = [['n' => 'Amy', 's' => $R + 60000, 'e' => $R + 61000]];
  eq((array)Transcripts::suggestSpeakers($segs, $tiny, $R)['speakers'], [], '重疊太少不建議');
  eq(Transcripts::participantNames(['participants' => [['name' => 'Amy'], ['name' => 'Amy'], ['name' => ' ']], 'talk' => [['n' => 'Bob']]]), ['Amy', 'Bob']);
});

test('T38 已送件後連不上 JTLW：24 小時內繼續等；超過 24 小時標失敗（jtlw_unreachable）', function () {
  Jtlw::$cfgOverride = array_merge(Settings::getTranscribe(), ['jtlw_url' => 'http://127.0.0.1:9', 'jtlw_key' => 'k']);
  Store::update(Transcripts::INDEX_FILE, function ($d) {
    $d['rec-dddd1'] = ['rec_id' => 'rec-dddd1', 'status' => 'running', 'job_id' => 'job_Z', 'room' => 'r', 'attempts' => 0, 'last_ok_poll_at' => time() - 3600];
    $d['rec-dddd2'] = ['rec_id' => 'rec-dddd2', 'status' => 'running', 'job_id' => 'job_Y', 'room' => 'r', 'attempts' => 0, 'last_ok_poll_at' => time() - 90000];
    return $d; }, []);
  ok(!Transcripts::poll('rec-dddd1')); eq(Transcripts::get('rec-dddd1')['status'], 'running', '1 小時：繼續等');
  ok(Transcripts::poll('rec-dddd2')); eq(Transcripts::get('rec-dddd2')['status'], 'failed'); eq(Transcripts::get('rec-dddd2')['error_code'], 'jtlw_unreachable');
  ok(!str_contains(Jtlw::describe('jtlw_unreachable'), 'jtlw_unreachable'), '有白話說明');
  Jtlw::$cfgOverride = null;
});


// ---- 會議主要語言（v1.16.0）----
test('T51 依語言決定辨識模式：台語用台語專用模式、不做發言者分離；其他語言用設定的模式並分發言者', function () {
  $cfg = ['profile_id' => 'meeting.detailed'];
  eq(Transcripts::jobPlan('nan-Hant', $cfg), ['profile_id' => Transcripts::TAIWANESE_PROFILE, 'tasks' => ['transcribe', 'correct'], 'hints' => []]);
  foreach (['zh-Hant', 'en', 'ja', 'ko', 'auto'] as $l) eq(Transcripts::jobPlan($l, $cfg), ['profile_id' => 'meeting.detailed', 'tasks' => ['transcribe', 'diarize', 'correct'], 'hints' => ['diarize_engine' => 'auto']], $l);
  eq(array_keys(Transcripts::meetingLanguages()), Transcripts::MEETING_LANGS, '選單與允許值一致');
  ok(!in_array('auto', Transcripts::MEETING_LANGS, true), '建立會議室不提供「自動判斷」');
  eq(Transcripts::languageLabel('nan-Hant'), t('台語（閩南語）為主'));
  eq(Transcripts::languageLabel(null), '—');
});

test('T52 送件語言：明確指定 > 會議建立時選的主要語言 > 系統預設', function () use ($now, $man, $rec) {
  Settings::setTranscribe(['enabled' => true, 'language' => 'zh-Hant'], true);
  Store::appendLine(Rooms::MEETINGS_FILE, ['ts' => $now - 60, 'room' => 'r-lang', 'start' => $now - 3600, 'end' => $now - 60, 'dur' => 3540,
    'owner' => $man['id'], 'owner_name' => 'x', 'attendees' => 1, 'peak' => 1, 'participants' => [], 'transcribe' => true, 'tx_lang' => 'nan-Hant']);
  eq(Transcripts::languageOf($rec('r-lang', 'rec-l1')), 'nan-Hant');
  ok(Transcripts::enqueue($rec('r-lang', 'rec-l1'), 'auto'));
  eq(Transcripts::get('rec-l1')['language'], 'nan-Hant', '用會議選的語言');
  ok(Transcripts::enqueue($rec('r-lang', 'rec-l2'), 'manual', $man, 'en'));
  eq(Transcripts::get('rec-l2')['language'], 'en', '明確指定優先');
  ok(Transcripts::enqueue($rec('r-man', 'rec-l3'), 'manual', $man));
  eq(Transcripts::get('rec-l3')['language'], 'zh-Hant', '會議沒選語言 → 系統預設');
  ok(Transcripts::enqueue($rec('r-man', 'rec-l4'), 'manual', $man, 'bogus'));
  eq(Transcripts::get('rec-l4')['language'], 'zh-Hant', '非法值不採用');
  eq(Transcripts::displayLanguage($rec('r-lang', 'rec-x'), null), 'nan-Hant', '還沒送件：顯示會議選的語言');
  eq(Transcripts::displayLanguage($rec('r-lang', 'rec-x'), ['language' => 'en']), 'en', '已送件：顯示送件時的語言');
});

test('T53 會議室記下主要語言，散會時寫進 meetings.jsonl；取消勾選逐字稿會清掉語言', function () use ($man) {
  Rooms::upsert('r-langroom', ['owner' => $man['id'], 'owner_name' => 'h1', 'host_joined' => true, 'transcribe' => true, 'tx_lang' => 'en']);
  eq(Rooms::get('r-langroom')['tx_lang'], 'en');
  Store::update(AUTO_ALLOW_FILE, function ($d) { $d['r-langroom']['host_joined_at'] = time() - 600; return $d; }, []);   // 讓 session 有長度
  Rooms::setHostLeft('r-langroom');
  $last = null; foreach (Rooms::meetingSessions(0, time() + 10) as $m) if (($m['room'] ?? '') === 'r-langroom') $last = $m;
  ok($last !== null, '有寫進 session');
  eq($last['tx_lang'] ?? null, 'en');
  Rooms::upsert('r-langroom', ['transcribe' => false, 'tx_lang' => null]);
  eq(Rooms::get('r-langroom')['tx_lang'], null);
});


test('T62 meeting.detailed 已由 JTLW 停用：設定成 detailed 一律改用 balanced', function () {
  Settings::setTranscribe(['profile_id' => 'meeting.detailed'], true);
  eq(Settings::getTranscribe()['profile_id'], 'meeting.balanced');
  Settings::setTranscribe(['profile_id' => 'meeting.balanced'], true);
  eq(Transcripts::jobPlan('zh-Hant', Settings::getTranscribe())['profile_id'], 'meeting.balanced');
});

test('T72 發言者辨識方式（JTLW api 2.5）：預設 auto 送 hints.diarize_engine；legacy 不送；台語不送；不送 num_speakers', function () {
  eq(Settings::getTranscribe()['diarize_engine'], 'auto', '預設自動');
  Settings::setTranscribe(['diarize_engine' => 'legacy'], true);
  eq(Transcripts::jobPlan('zh-Hant', Settings::getTranscribe())['hints'], [], 'legacy：不送欄位（與 2.4 以前相同）');
  Settings::setTranscribe(['diarize_engine' => 'nemotron'], true);
  eq(Settings::getTranscribe()['diarize_engine'], 'auto', '不認得的值（JTLW 會回 400）一律改回 auto');
  $p = Transcripts::jobPlan('en', Settings::getTranscribe());
  eq($p['hints'], ['diarize_engine' => 'auto']);
  ok(!array_key_exists('num_speakers', $p['hints']), '不送 num_speakers（與會者人數≠發言人數）');
  eq(Transcripts::jobPlan('nan-Hant', Settings::getTranscribe())['hints'], [], '台語模式不分發言者，不送');
  Settings::setTranscribe(['diarize_engine' => 'auto'], true);
  // 語音服務版本：2.5 以上才送（舊版 hints 不收不認得的欄位，整件會被拒）；查不到版本也不送
  $h = ['diarize_engine' => 'auto', 'meeting' => ['room' => 'r']];
  eq(Transcripts::hintsFor($h, '2.5'), $h);
  eq(Transcripts::hintsFor($h, '2.10'), $h, '版本用數字比較，不是字串');
  eq(Transcripts::hintsFor($h, '2.4'), ['meeting' => ['room' => 'r']]);
  eq(Transcripts::hintsFor($h, ''), ['meeting' => ['room' => 'r']]);
});

test('T78 會議室清單的逐字稿標籤：單場開關 > 帳號預設；權限不足或功能沒開不顯示；日文 / 韓文只有逐字稿', function () use ($none, $man, $auto) {
  Settings::setJibri('http://10.0.0.9:9080', 'jibri-token');
  Settings::setTranscribe(['enabled' => true, 'jtlw_url' => 'https://10.0.0.5:8790', 'jtlw_key' => 'jtlw_x_secret', 'language' => 'zh-Hant', 'summarize' => true], true);
  ok(Settings::transcribeReady(), '測試前提：逐字稿功能已設定');
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'zh-Hant']), ['lang' => 'zh-Hant', 'summary' => true]);
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'ja']), ['lang' => 'ja', 'summary' => false], '日文沒有摘要');
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'nan-Hant'])['summary'], true, '台語有摘要');
  eq(Transcripts::roomPlan(['owner' => $auto['id'], 'transcribe' => false, 'tx_lang' => null]), null, '單場取消勾選 → 不顯示（即使帳號是自動）');
  eq(Transcripts::roomPlan(['owner' => $auto['id'], 'transcribe' => null]), ['lang' => '', 'summary' => true], '沒設單場開關 → 依帳號「自動」，語言用系統預設');
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => null]), null, '沒設單場開關、帳號是手動 → 不顯示');
  eq(Transcripts::roomPlan(['owner' => $none['id'], 'transcribe' => true, 'tx_lang' => 'zh-Hant']), null, '沒有逐字稿權限的帳號不能用單場開關繞過');
  eq(Transcripts::roomPlan(['owner' => '', 'transcribe' => true]), null, '沒有擁有者的舊會議室不顯示');
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'xx']), ['lang' => '', 'summary' => true], '不認得的語言當成沒選');
  $b = tx_room_badge(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'zh-Hant']);
  ok(str_contains($b, 'tx-room-badge') && str_contains($b, htmlspecialchars(t('逐字稿與摘要'))) && str_contains($b, htmlspecialchars(Transcripts::languageLabel('zh-Hant'))), $b);   // 文字依目前語言（CLI 預設英文）
  ok(str_contains(tx_room_badge(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'ko']), '</svg>' . htmlspecialchars(t('逐字稿')) . '<span'), '韓文只寫逐字稿');
  eq(tx_room_badge(['owner' => $man['id'], 'transcribe' => false]), '');
  Settings::setTranscribe(['enabled' => false], true);
  eq(Transcripts::roomPlan(['owner' => $man['id'], 'transcribe' => true, 'tx_lang' => 'zh-Hant']), null, '系統沒開逐字稿 → 不顯示');
  Settings::setTranscribe(['enabled' => true], true);
});

test('T82 swapCodes：只換已改名的代號；前後接英數字不換；一次換完（互換不連鎖）；AWS S3 / Amazon S3 不換', function () {
  $m = Transcripts::codeNames(['speaker_names' => ['S1' => '王經理', 'S2' => '陳工程師', 'S3' => 'S3', 'X' => '某人', 'S4' => '']]);
  eq($m, ['S1' => '王經理', 'S2' => '陳工程師'], '只收像代號、有名字、名字不等於代號的');
  eq(Transcripts::swapCodes('傳給S1確認', $m), '傳給王經理確認', '中文緊鄰也要換');
  eq(Transcripts::swapCodes('S1、S2 一起看', $m), '王經理、陳工程師 一起看');
  eq(Transcripts::swapCodes('S12 與 S1x 與 xS1', $m), 'S12 與 S1x 與 xS1', '前後接英數字不換');
  eq(Transcripts::swapCodes('s1 小寫不換', $m), 's1 小寫不換');
  eq(Transcripts::swapCodes('S3 沒改名', ['S1' => 'A']), 'S3 沒改名');
  eq(Transcripts::swapCodes('S1 與 S2', ['S1' => 'S2', 'S2' => 'S1']), 'S2 與 S1', '互換名字不會連鎖換錯');
  $m3 = ['S3' => '林小姐'];
  eq(Transcripts::swapCodes('備份到 AWS S3、AWS-S3、Amazon S3；S3 負責', $m3), '備份到 AWS S3、AWS-S3、Amazon S3；林小姐 負責', '雲端儲存的產品名不換');
  eq(Transcripts::swapCodes('', $m), '');
  eq(Transcripts::swapCodes('S1', []), 'S1');
});

test('T97 reconcileGone：清單不可信不刪、第一次不見只標記、30 分鐘後才刪、清理記錄確認立即刪、一次不見太多暫停', function () {
  $now = 1800000000;
  $idx = ['a' => ['status' => 'done'], 'b' => ['status' => 'done'], 'c' => ['status' => 'partial'], 'd' => ['status' => 'done'], 'e' => ['status' => 'done']];
  $r = Transcripts::reconcileGone($idx, null, ['a' => true], $now);
  ok(!$r['purge'] && !$r['mark'] && !$r['anomaly'], '清單不可信（null）→ 什麼都不做，連清理記錄也不採信');
  $r = Transcripts::reconcileGone($idx, ['b', 'c', 'd', 'e'], [], $now);
  ok($r['mark'] === ['a'] && !$r['purge'] && !$r['anomaly'], '可信清單第一次沒看到 → 只標記');
  $idx['a']['gone_seen_at'] = $now - 600;
  $r = Transcripts::reconcileGone($idx, ['b', 'c', 'd', 'e'], [], $now);
  ok(!$r['purge'] && !$r['mark'], '不見未滿 30 分鐘 → 不刪也不重新標記');
  $idx['a']['gone_seen_at'] = $now - Transcripts::GONE_GRACE;
  $r = Transcripts::reconcileGone($idx, ['b', 'c', 'd', 'e'], [], $now);
  ok($r['purge'] === ['a'], '連續 30 分鐘不見 → 刪');
  $r = Transcripts::reconcileGone($idx, ['a', 'b', 'c', 'd', 'e'], [], $now);
  ok($r['clear'] === ['a'] && !$r['purge'], '又出現了 → 取消標記');
  unset($idx['a']['gone_seen_at']);
  $r = Transcripts::reconcileGone($idx, ['b', 'c', 'd', 'e'], ['a' => true], $now);
  ok($r['purge'] === ['a'], '清理記錄確認已刪 → 不用等');
  $r = Transcripts::reconcileGone($idx, [], [], $now);
  ok($r['anomaly'] && !$r['purge'] && !$r['mark'], '清單是空的 → 異常，全部保留、不標記');
  $r = Transcripts::reconcileGone($idx, ['d', 'e'], ['a' => true], $now);
  ok($r['anomaly'] && $r['purge'] === ['a'] && !$r['mark'], '一次不見超過一半 → 異常；只有清理記錄確認的可以刪');
  $up = ['u' => ['status' => 'uploading'], 'v' => ['status' => 'done']];
  $r = Transcripts::reconcileGone($up, ['v'], [], $now);
  ok(!$r['mark'] && !$r['purge'], '上傳中的不動');
});

$t = $GLOBALS['__t'];
echo "\n{$t['pass']} passed, {$t['fail']} failed\n";
exit($t['fail'] ? 1 : 0);
