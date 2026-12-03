<?php
// Laravel-style benchmark front controller: returns the canonical fixtures.
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
$method = $_SERVER['REQUEST_METHOD'] ?? 'GET';

function send_file($path, $ct, $cc, $replaceId = null) {
    $body = file_get_contents($path);
    if ($replaceId !== null) {
        $body = str_replace('123', $replaceId, $body);
    }
    header('Content-Type: ' . $ct);
    header('Cache-Control: ' . $cc);
    header('X-Content-Type-Options: nosniff');
    echo $body;
    return true;
}

if ($uri === '/' || $uri === '') {
    send_file(__DIR__ . '/fixtures/index.html', 'text/html; charset=utf-8', 'no-cache');
    return true;
}
if (preg_match('#^/user/([^/]+)$#', $uri, $m)) {
    send_file(__DIR__ . '/fixtures/user-123.html', 'text/html; charset=utf-8', 'no-store', $m[1]);
    return true;
}
if ($uri === '/query') {
    $n = isset($_GET['n']) ? (int)$_GET['n'] : 0;
    header('Content-Type: application/octet-stream');
    header('Cache-Control: public, max-age=86400');
    header('X-Content-Type-Options: nosniff');
    echo '{"n":' . $n . ',"value":' . ($n * $n) . '}';
    // match exact bytes (no spaces)
    return true;
}
http_response_code(404);
echo "Not Found\n";
return true;
