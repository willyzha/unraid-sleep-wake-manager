<?PHP
$docroot = $docroot ?? $_SERVER['DOCUMENT_ROOT'] ?: '/usr/local/emhttp';
header('Content-Type: application/json');

$plg    = "$docroot/plugins/sleep.wake.manager";
$bin    = "$plg/scripts/sleepwake";
$oldCfg = '/boot/config/plugins/dynamix.s3.sleep/dynamix.s3.sleep.cfg';
$newCfg = '/boot/config/plugins/sleep.wake.manager/sleep.wake.manager.cfg';

function reply($arr) { echo json_encode($arr); exit; }

/* CSRF is enforced platform-wide by Unraid's auto_prepend_file
 * (webGui/include/local_prepend.php): it validates csrf_token on every POST,
 * terminates the request when missing or wrong, and then unsets the field.
 * A request that reaches this point has therefore already been verified -
 * re-checking here is impossible, because the token is deliberately gone.
 * The callers must still SEND csrf_token, or the prepend rejects them. */

switch ($_POST['action'] ?? '') {
  case 'sleep_now':
    exec("nohup $bin sleep-now >/dev/null 2>&1 &");
    reply(['ok'=>true]);
  case 'inhibit':
    $m = (int)($_POST['minutes'] ?? 0);
    if ($m < 1 || $m > 1440) reply(['ok'=>false,'error'=>'minutes must be 1-1440']);
    exec("$bin inhibit ".escapeshellarg((string)$m)." 2>&1", $o, $rc);
    reply(['ok'=>$rc===0]);
  case 'inhibit_hold':
    exec("$bin inhibit hold 2>&1", $o, $rc);
    reply(['ok'=>$rc===0]);
  case 'release':
    exec("$bin inhibit release 2>&1", $o, $rc);
    reply(['ok'=>$rc===0]);
  case 'import_legacy':
    if (!is_file($oldCfg)) reply(['ok'=>false,'error'=>'old plugin config not found']);
    @mkdir(dirname($newCfg), 0755, true);
    exec("$plg/scripts/import-legacy ".escapeshellarg($oldCfg).' '.escapeshellarg($newCfg).' 2>&1', $o, $rc);
    // human-readable summary of the notable imported settings
    $summary = [];
    if ($rc === 0) {
      $c = @parse_ini_file($newCfg) ?: [];
      $modes = ['0'=>'Disabled','1'=>'Sleep','2'=>'Shutdown'];
      $summary[] = 'Mode: '.($modes[$c['service'] ?? '0'] ?? 'Disabled');
      $summary[] = 'Idle time before sleep: '.($c['idleMinutes'] ?? '30').' min';
      $summary[] = 'Sleep windows: '.($c['sleepWindows'] !== '' ? $c['sleepWindows'] : 'always allowed');
      $summary[] = 'Wait for array disks: '.($c['checkArray'] ?? 'yes');
      if (($c['netThresholdKB'] ?? '') !== '') $summary[] = 'Network threshold: '.$c['netThresholdKB'].' KB/s on '.($c['netInterface'] ?? 'eth0');
      if (($c['pingHosts'] ?? '') !== '') $summary[] = 'Ping hosts: '.$c['pingHosts'];
      if (($c['wolOptions'] ?? '') !== '') $summary[] = 'WOL options: '.$c['wolOptions'];
      if (($c['preScript'] ?? '') !== '') $summary[] = 'Pre-sleep script: imported';
      if (($c['postScript'] ?? '') !== '') $summary[] = 'Post-wake script: imported';
    }
    // warning lines from the importer are those starting with WARN:
    $warnings = array_values(array_filter($o, function($l){ return strpos($l, 'WARN:') === 0; }));
    reply(['ok'=>$rc===0,'warnings'=>$warnings,'summary'=>$summary]);
  case 'start_service':
    exec("$docroot/plugins/sleep.wake.manager/scripts/rc.sleepwake start 2>&1", $o, $rc);
    reply(['ok'=>$rc===0,'output'=>$o]);
  case 'reset_savings':
    $f = '/boot/config/plugins/sleep.wake.manager/savings.cfg';
    @file_put_contents($f, "sleptSeconds=\"0\"\nsince=\"".time()."\"\n");
    reply(['ok'=>is_file($f)]);
  case 'preflight':
    // read-only: report what is currently true so the UI can warn before sleeping
    exec("$bin check 2>/dev/null", $o);
    $j = json_decode(implode('', $o), true);
    if (!is_array($j)) reply(['ok'=>false,'error'=>'could not evaluate the current conditions']);
    reply(['ok'=>true,'blocked'=>!empty($j['blocked']),'checks'=>$j['checks'] ?? []]);
  case 'ready':
    exec("$bin ready 2>/dev/null", $o);
    $j = json_decode(implode('', $o), true);
    if (!is_array($j)) reply(['ok'=>false,'error'=>'could not run the readiness check']);
    reply(['ok'=>true,'checks'=>$j['checks'] ?? []]);
  case 'media_test':
    $type = preg_replace('/[^a-z]/', '', $_POST['type'] ?? '');
    $url  = $_POST['url'] ?? '';
    $tok  = $_POST['token'] ?? '';
    if (!in_array($type, ['plex','emby','jellyfin'], true) || $url === '')
      reply(['ok'=>false,'error'=>'missing server type or URL']);
    exec("$bin media-test ".escapeshellarg($type).' '.escapeshellarg($url).' '.escapeshellarg($tok).' 2>/dev/null', $o);
    $r = trim($o[0] ?? 'ERR');
    if ($r === 'ERR' || !preg_match('/^\d+$/', $r))
      reply(['ok'=>false,'error'=>'could not reach the server or the token was rejected']);
    reply(['ok'=>true,'count'=>(int)$r]);
  case 'gate_test':
    $raw = str_replace("\r", '', (string)($_POST['script'] ?? ''));
    if (trim($raw) === '') reply(['ok'=>true,'blocked'=>false,'reason'=>'no script entered']);
    $enc = urlencode($raw);
    $to  = (int)($_POST['timeout'] ?? 15);
    if ($to < 1) $to = 15;
    if ($to > 60) $to = 60;
    exec("$bin gate-test ".escapeshellarg($enc).' '.escapeshellarg((string)$to).' 2>/dev/null', $o);
    $j = json_decode(implode('', $o), true);
    if (!is_array($j)) reply(['ok'=>false,'error'=>'could not run the gate script']);
    reply($j);
  case 'mqtt_test':
    $host = trim(str_replace(['"', "'", "\n", "\r"], '', (string)($_POST['host'] ?? '')));
    $port = (int)($_POST['port'] ?? 1883);
    if ($port < 1 || $port > 65535) $port = 1883;
    $user = trim(str_replace(['"', "'", "\n", "\r"], '', (string)($_POST['user'] ?? '')));
    $pass = str_replace(["\n", "\r"], '', (string)($_POST['pass'] ?? ''));
    if ($host === '') reply(['ok'=>false,'error'=>'broker host is required']);
    $env = array_merge($_ENV, ['SWM_MQTT_PASS' => $pass, 'PATH' => getenv('PATH') ?: '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin']);
    $cmd = "$bin mqtt-test ".escapeshellarg($host).' '.escapeshellarg((string)$port).' '.escapeshellarg($user);
    $desc = [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']];
    $proc = @proc_open($cmd, $desc, $pipes, null, $env);
    if (!is_resource($proc)) reply(['ok'=>false,'error'=>'could not start MQTT test']);
    fclose($pipes[0]);
    $out = (string)stream_get_contents($pipes[1]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    proc_close($proc);
    $j = json_decode(trim($out), true);
    if (!is_array($j)) reply(['ok'=>false,'error'=>'could not test MQTT connection']);
    reply($j);
  default:
    reply(['ok'=>false,'error'=>'unknown action']);
}
?>
