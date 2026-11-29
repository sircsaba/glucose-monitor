<?php
// Monitor Glucose server: records a "Sensor Start" when the LibreLinkUp data shows a new sensor
// (its serial "sn" or start time "a" changed), in this server and in the main Nightscout, so the
// sensor age (SAGE, the Sensor box in MG / MG Plus / MG Lite) is right without anyone entering it.
// Called by the LibreLinkUp job (libre.php) every minute; does nothing unless the sensor changed.
// Optional: delete this file to turn it off, or set 'sensor_start_from_libre' => false in config.php.

declare(strict_types=1);

final class SensorStart
{
    /** Returns a log line when something was recorded, else null. */
    public static function run(array $cfg, PDO $db, array $graph): ?string
    {
        if (($cfg['sensor_start_from_libre'] ?? true) === false) return null;
        $conn = $graph['data']['connection'] ?? [];
        $sensor = $conn['sensor'] ?? ($graph['data']['activeSensors'][0]['sensor'] ?? null);
        if (!is_array($sensor)) return null;
        $sn = trim((string)($sensor['sn'] ?? ''));
        $a = (int)($sensor['a'] ?? 0);   // start time, Unix seconds
        if ($sn === '' || $a < 1500000000 || $a > time() + 3600) return null;

        $state = __DIR__ . '/.libre-sensor.json';
        $old = is_file($state) ? (json_decode((string)file_get_contents($state), true) ?: []) : [];
        if (($old['sn'] ?? '') === $sn && (int)($old['a'] ?? 0) === $a && !empty($old['main_done'])) return null;

        $ms = $a * 1000;
        $note = 'Libre sensor ' . $sn . ' (from LibreLinkUp)';
        $lines = [];

        // 1) This server: unless a Sensor Start / Change is already there within 15 minutes.
        if (empty($old['local_done']) || ($old['sn'] ?? '') !== $sn || (int)($old['a'] ?? 0) !== $a) {
            $st = $db->prepare("SELECT 1 FROM treatments WHERE event_type IN ('Sensor Start', 'Sensor Change') AND created_ms BETWEEN ? AND ?");
            $st->execute([$ms - 900000, $ms + 900000]);
            if (!$st->fetchColumn()) {
                $doc = [
                    '_id' => bin2hex(random_bytes(12)),
                    'eventType' => 'Sensor Start',
                    'created_at' => gmdate('Y-m-d\TH:i:s.000\Z', $a),
                    'notes' => $note,
                    'enteredBy' => 'Monitor Glucose (LibreLinkUp)',
                    'sensorSerial' => $sn,
                ];
                $db->prepare('INSERT INTO treatments (id, created_ms, event_type, sync_id, doc) VALUES (?, ?, ?, ?, ?)')
                    ->execute([$doc['_id'], $ms, 'Sensor Start', 'libre-sensor:' . $sn . ':' . $a, json_encode($doc, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE)]);
                $lines[] = 'here';
            }
            $old = ['sn' => $sn, 'a' => $a, 'local_done' => true, 'main_done' => false];
            @file_put_contents($state, json_encode($old), LOCK_EX);
        }

        // 2) The main Nightscout (the one in config.php), same check; retried next minute if it is down.
        $base = rtrim(trim((string)($cfg['main_nightscout_url'] ?? '')), '/');
        $secret = trim((string)($cfg['main_nightscout_secret'] ?? ''));
        if ($base === '' || $secret === '' || !function_exists('curl_init')) {
            $old['main_done'] = true;   // no Nightscout set: nothing more to do
        } else {
            if (!preg_match('#^https?://#i', $base)) $base = 'https://' . $base;
            $from = gmdate('Y-m-d\TH:i:s.000\Z', $a - 900);
            $to = gmdate('Y-m-d\TH:i:s.000\Z', $a + 900);
            [$code, $have] = self::call($base, $secret, 'GET', '/api/v1/treatments.json?count=10'
                . '&find[created_at][$gte]=' . rawurlencode($from) . '&find[created_at][$lte]=' . rawurlencode($to));
            if ($code === 200 && is_array($have)) {
                $found = false;
                foreach ($have as $t) {
                    if (in_array($t['eventType'] ?? '', ['Sensor Start', 'Sensor Change'], true)) $found = true;
                }
                if (!$found) {
                    [$c2] = self::call($base, $secret, 'POST', '/api/v1/treatments', [[
                        'eventType' => 'Sensor Start',
                        'created_at' => gmdate('Y-m-d\TH:i:s.000\Z', $a),
                        'notes' => $note,
                        'enteredBy' => 'Monitor Glucose (LibreLinkUp)',
                    ]]);
                    if ($c2 >= 200 && $c2 < 300) { $lines[] = 'in Nightscout'; $old['main_done'] = true; }
                } else {
                    $old['main_done'] = true;
                }
            }
        }
        @file_put_contents($state, json_encode($old), LOCK_EX);
        if (!$lines) return null;
        return 'New sensor ' . $sn . ' started ' . date('Y-m-d H:i', $a) . ': Sensor Start recorded ' . implode(' and ', $lines);
    }

    private static function call(string $base, string $secret, string $method, string $path, $body = null): array
    {
        $ch = curl_init($base . $path);
        $h = ['Accept: application/json', 'api-secret: ' . sha1($secret)];
        if ($body !== null) $h[] = 'Content-Type: application/json';
        curl_setopt_array($ch, [
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_CUSTOMREQUEST => $method,
            CURLOPT_TIMEOUT => 15,
            CURLOPT_CONNECTTIMEOUT => 5,
            CURLOPT_HTTPHEADER => $h,
        ]);
        if ($body !== null) curl_setopt($ch, CURLOPT_POSTFIELDS, json_encode($body, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE));
        $res = curl_exec($ch);
        $code = $res === false ? 0 : (int)curl_getinfo($ch, CURLINFO_HTTP_CODE);
        curl_close($ch);
        return [$code, is_string($res) ? json_decode($res, true) : null];
    }
}
