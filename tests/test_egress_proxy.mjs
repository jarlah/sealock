import assert from 'node:assert/strict';
import http from 'node:http';
import net from 'node:net';
import test from 'node:test';

import {
  canonicalizeIp,
  classifyIp,
  createEgressProxy,
  matchAllowlist,
  normalizeHost,
  parseAllowlist,
  parseConnectAuthority,
  parseRule,
} from '../egress/proxy.mjs';

test('normalizeHost lowercases, trims, unbrackets IPv6, and strips trailing dots', () => {
  assert.equal(normalizeHost('  API.Anthropic.COM.  '), 'api.anthropic.com');
  assert.equal(normalizeHost('repo1.maven.org...'), 'repo1.maven.org');
  assert.equal(normalizeHost('[::1]'), '::1');
});

test('parseRule and matchAllowlist handle exact, wildcard, domain, port, and IP rules', () => {
  const rules = parseAllowlist([
    'api.anthropic.com',
    '*.maven.org',
    '.hex.pm',
    'nexus.internal.example:8443',
    '10.20.30.40:8081',
    '[2001:db8::1]:443',
  ].join(','));

  // Exact host: default ports 80 and 443 only
  assert.ok(matchAllowlist(rules, 'API.Anthropic.COM.', 443));
  assert.ok(matchAllowlist(rules, 'api.anthropic.com', 80));
  assert.equal(matchAllowlist(rules, 'api.anthropic.com', 22), null);
  assert.equal(matchAllowlist(rules, 'api.anthropic.com', 8443), null);
  assert.equal(matchAllowlist(rules, 'sub.api.anthropic.com', 443), null);

  // Wildcard *.maven.org: subdomains only, never apex or suffix spoof
  assert.ok(matchAllowlist(rules, 'repo1.maven.org', 443));
  assert.ok(matchAllowlist(rules, 'a.b.maven.org', 443));
  assert.equal(matchAllowlist(rules, 'maven.org', 443), null);
  assert.equal(matchAllowlist(rules, 'evilmaven.org', 443), null);

  // Leading-dot .hex.pm: apex + subdomains, never suffix spoof
  assert.ok(matchAllowlist(rules, 'hex.pm', 443));
  assert.ok(matchAllowlist(rules, 'repo.hex.pm', 443));
  assert.equal(matchAllowlist(rules, 'evilhex.pm', 443), null);

  // Explicit port rule: only that port
  assert.ok(matchAllowlist(rules, 'nexus.internal.example', 8443));
  assert.equal(matchAllowlist(rules, 'nexus.internal.example', 443), null);

  // Explicit IP rules (including IPv4-mapped IPv6 matching canonical IPv4)
  assert.ok(matchAllowlist(rules, '10.20.30.40', 8081));
  assert.ok(matchAllowlist(rules, '::ffff:10.20.30.40', 8081));
  assert.equal(matchAllowlist(rules, '10.20.30.40', 443), null);
  assert.ok(matchAllowlist(rules, '2001:db8::1', 443));
  assert.ok(matchAllowlist(rules, '2001:0db8:0000:0000:0000:0000:0000:0001', 443));
});

test('parseRule rejects overly broad or malformed rules', () => {
  for (const bad of [
    '*',
    '*.',
    '.',
    'https://repo1.maven.org',
    'repo1.maven.org/maven2',
    'user@repo1.maven.org',
    'repo*.maven.org',
    'repo1.maven.org:0',
    'repo1.maven.org:70000',
    'repo1.maven.org:abc',
    '[::1',
    'bad host.com',
  ]) {
    assert.throws(() => parseRule(bad), `expected parseRule(${JSON.stringify(bad)}) to throw`);
  }
});

test('parseConnectAuthority parses valid targets and rejects smuggling attempts', () => {
  assert.deepEqual(parseConnectAuthority('Repo1.Maven.Org.:443'), { host: 'repo1.maven.org', port: 443 });
  assert.deepEqual(parseConnectAuthority('[2001:db8::1]:443'), { host: '2001:db8::1', port: 443 });
  for (const bad of [
    '',
    'repo1.maven.org',
    'allowed.com@evil.com:443',
    'allowed.com/path:443',
    'allowed.com:0',
    'allowed.com:99999',
    'allowed.com:abc',
    '[::1]',
    // Only IP literals and plain DNS names may reach the egress log / exit summary
    'a,b.example:443',
    'a;b.example:443',
    'a(b).example:443',
    'evil\x1b[2Jhost.example:443',
    'evil\x07.example:443',
    'caf\u00e9.example:443',
    `${'a'.repeat(254)}:443`,
  ]) {
    assert.equal(parseConnectAuthority(bad), null, `expected null for ${JSON.stringify(bad)}`);
  }
  assert.deepEqual(parseConnectAuthority('_srv.a-b.example:8443'), { host: '_srv.a-b.example', port: 8443 });
});

test('classifyIp judges tunnel/translation IPv6 by the embedded IPv4 and always blocks metadata endpoints', () => {
  for (const blocked of [
    // IPv4-compatible (::/96), NAT64 (64:ff9b::/96, 64:ff9b:1::/48) and 6to4 (2002::/16)
    '::127.0.0.1',
    '::7f00:1',
    '::a9fe:a9fe',
    '64:ff9b::127.0.0.1',
    '64:ff9b::a9fe:a9fe',
    '64:ff9b:1::a9fe:a9fe',
    // Local-use NAT64 (64:ff9b:1::/48): the prefix length is operator-chosen,
    // so the embedded IPv4 is unknowable (here 168.63.129.16 under a /64,
    // 8.8.8.8 under a /96) and the whole /48 fails closed
    '64:ff9b:1:0:a8:3f81:1000:0',
    '64:ff9b:1::808:808',
    '64:ff9b:1:fffe::808:808',
    '2002:7f00:1::1',
    '2002:a9fe:a9fe::1',
    // Teredo and discard-only prefixes
    '2001:0:4136:e378:8000:63bf:3fff:fdd2',
    '100::1',
    // Cloud metadata endpoints that live inside private or public ranges
    '100.100.100.200',
    '168.63.129.16',
    '192.0.0.192',
    'fd00:ec2::254',
    'fd20:ce::254',
    '::ffff:100.100.100.200',
    '64:ff9b::6464:64c8',
  ]) {
    assert.equal(classifyIp(blocked), 'always_blocked', `expected always_blocked for ${blocked}`);
  }

  for (const priv of [
    '::10.0.0.1',
    '64:ff9b::10.0.0.1',
    '2002:c0a8:101::1',
    'fec0::1',
    '2001:db8::1',
    '198.18.0.1',
    '198.19.255.254',
    '192.0.2.10',
    '198.51.100.10',
    '203.0.113.10',
    '100.100.100.201',
  ]) {
    assert.equal(classifyIp(priv), 'private', `expected private for ${priv}`);
  }

  for (const pub of ['64:ff9b::808:808', '2002:808:808::1', '168.63.129.17', '192.0.1.1', '198.20.0.1', '2001:4860:4860::8888']) {
    assert.equal(classifyIp(pub), 'public', `expected public for ${pub}`);
  }
});

test('classifyIp and canonicalizeIp block loopback, metadata, link-local, and IPv4-mapped IPv6 bypasses', () => {
  assert.equal(classifyIp('1.1.1.1'), 'public');
  assert.equal(classifyIp('172.15.255.255'), 'public');
  assert.equal(classifyIp('172.32.0.1'), 'public');
  assert.equal(classifyIp('2606:4700::1111'), 'public');

  for (const blocked of [
    '0.0.0.0',
    '127.0.0.1',
    '127.255.255.254',
    '169.254.169.254',
    '224.0.0.1',
    '255.255.255.255',
    '::',
    '::1',
    'fe80::1',
    'ff02::1',
    '::ffff:127.0.0.1',
    '::ffff:7f00:1',
    '::ffff:169.254.169.254',
    '::ffff:a9fe:a9fe',
  ]) {
    assert.equal(classifyIp(blocked), 'always_blocked', `expected always_blocked for ${blocked}`);
  }

  for (const priv of [
    '10.0.0.1',
    '172.16.0.1',
    '172.31.255.254',
    '192.168.1.10',
    '100.64.0.1',
    'fc00::1',
    'fd12:3456::1',
    '::ffff:10.0.0.5',
    '::ffff:192.168.1.1',
  ]) {
    assert.equal(classifyIp(priv), 'private', `expected private for ${priv}`);
  }

  assert.equal(canonicalizeIp('::ffff:127.0.0.1'), '127.0.0.1');
  assert.equal(canonicalizeIp('::ffff:7f00:1'), '127.0.0.1');
});

function listenServer(server) {
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      resolve(server.address().port);
    });
  });
}

function closeServer(server) {
  return new Promise((resolve) => {
    server.close(() => resolve());
    server.closeAllConnections?.();
  });
}

function httpViaProxy(proxyPort, targetUrl, extraHeaders = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1',
      port: proxyPort,
      method: 'GET',
      path: targetUrl,
      headers: extraHeaders,
    });
    req.on('response', (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { body += c; });
      res.on('end', () => resolve({ statusCode: res.statusCode, body }));
    });
    req.on('error', reject);
    req.end();
  });
}

function connectViaProxy(proxyPort, authority) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1',
      port: proxyPort,
      method: 'CONNECT',
      path: authority,
      headers: { Host: authority },
    });
    req.on('connect', (res, socket, head) => {
      resolve({ statusCode: res.statusCode, socket, head });
    });
    req.on('error', reject);
    req.end();
  });
}

test('live proxy enforces allowlist, Host header normalization, CONNECT tunneling, and SSRF protection', async () => {
  // Local HTTP target echoing received Host header and path
  const httpTarget = http.createServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ host: req.headers.host, url: req.url }));
  });
  const targetPort = await listenServer(httpTarget);

  // Local TCP echo target for CONNECT tunnel verification
  const tcpTarget = net.createServer((sock) => {
    sock.on('data', (chunk) => sock.write(Buffer.concat([Buffer.from('ECHO:'), chunk])));
  });
  const tcpPort = await listenServer(tcpTarget);

  const logs = [];
  const rules = parseAllowlist([
    `127.0.0.1:${targetPort}`,
    `127.0.0.1:${tcpPort}`,
    `ssrf-loopback.example:${targetPort}`,
    `ssrf-imds.example:${targetPort}`,
    `ssrf-private.example:${targetPort}`,
  ].join(','));

  const proxy = createEgressProxy({
    rules,
    allowPrivate: false,
    logAllowed: true,
    logger: (line) => logs.push(line),
    lookupFn: async (host) => {
      if (host === 'ssrf-loopback.example') return [{ address: '127.0.0.1', family: 4 }];
      if (host === 'ssrf-imds.example') return [{ address: '::ffff:169.254.169.254', family: 6 }];
      if (host === 'ssrf-private.example') return [{ address: '10.10.10.10', family: 4 }];
      throw Object.assign(new Error('ENOTFOUND'), { code: 'ENOTFOUND' });
    },
  });
  const proxyPort = await listenServer(proxy);

  try {
    // 1. /healthz works
    const health = await httpViaProxy(proxyPort, '/healthz');
    assert.equal(health.statusCode, 200);
    assert.equal(health.body.trim(), 'ok');

    // 2. Allowed HTTP target succeeds & Host header smuggling is overwritten
    const ok = await httpViaProxy(proxyPort, `http://127.0.0.1:${targetPort}/hello?x=1`, {
      Host: 'evil.example.com',
    });
    assert.equal(ok.statusCode, 200);
    const parsed = JSON.parse(ok.body);
    assert.equal(parsed.host, `127.0.0.1:${targetPort}`);
    assert.equal(parsed.url, '/hello?x=1');

    // 3. Disallowed host is blocked with 403 and logged
    const denied = await httpViaProxy(proxyPort, 'http://blocked.example.com/secret');
    assert.equal(denied.statusCode, 403);
    assert.ok(logs.some((l) => l.includes('EGRESS_BLOCKED GET blocked.example.com:80 reason=not_in_allowlist')));

    // 3b. Host names the URL parser accepts but that could forge summary
    // entries ("a,b.example") are rejected before anything is logged
    const logCount = logs.length;
    for (const forged of ['http://a,b.example/', 'http://a!b.example/', "http://a'b.example/"]) {
      const res = await httpViaProxy(proxyPort, forged);
      assert.equal(res.statusCode, 400, `expected 400 for ${forged}`);
    }
    assert.equal(logs.length, logCount);

    // 4. Disallowed port on allowed IP is blocked
    const deniedPort = await httpViaProxy(proxyPort, 'http://127.0.0.1:9999/');
    assert.equal(deniedPort.statusCode, 403);

    // 5. SSRF protection blocks loopback, IPv4-mapped metadata, and private IPs
    const ssrfLoop = await httpViaProxy(proxyPort, `http://ssrf-loopback.example:${targetPort}/`);
    assert.equal(ssrfLoop.statusCode, 403);
    assert.ok(logs.some((l) => l.includes('ssrf-loopback.example') && l.includes('reason=blocked_ip')));

    const ssrfImds = await httpViaProxy(proxyPort, `http://ssrf-imds.example:${targetPort}/latest/meta-data/`);
    assert.equal(ssrfImds.statusCode, 403);
    assert.ok(logs.some((l) => l.includes('ssrf-imds.example') && l.includes('reason=blocked_ip')));

    const ssrfPriv = await httpViaProxy(proxyPort, `http://ssrf-private.example:${targetPort}/`);
    assert.equal(ssrfPriv.statusCode, 403);
    assert.ok(logs.some((l) => l.includes('ssrf-private.example') && l.includes('reason=private_ip')));

    // 6. Allowed CONNECT tunnel relays TCP bytes cleanly
    const conn = await connectViaProxy(proxyPort, `127.0.0.1:${tcpPort}`);
    assert.equal(conn.statusCode, 200);
    const echoed = await new Promise((resolve, reject) => {
      conn.socket.once('data', (d) => resolve(d.toString('utf8')));
      conn.socket.once('error', reject);
      conn.socket.write('ping');
    });
    conn.socket.destroy();
    assert.equal(echoed, 'ECHO:ping');

    // 7. Disallowed CONNECT target is rejected with 403
    const badConn = await connectViaProxy(proxyPort, 'evil.example.com:443');
    assert.equal(badConn.statusCode, 403);
    badConn.socket.destroy();
  } finally {
    await closeServer(proxy);
    await closeServer(httpTarget);
    await closeServer(tcpTarget);
  }
});

test('live proxy chains HTTP and CONNECT through upstream proxy when configured', async () => {
  const upstreamSeen = [];
  const upstream = http.createServer((req, res) => {
    upstreamSeen.push(`HTTP ${req.url}`);
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end(`upstream-http:${req.url}`);
  });
  upstream.on('connect', (req, clientSocket) => {
    upstreamSeen.push(`CONNECT ${req.url}`);
    clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
    clientSocket.on('data', (d) => clientSocket.write(Buffer.concat([Buffer.from('UP:'), d])));
    clientSocket.on('end', () => clientSocket.end());
  });
  const upstreamPort = await listenServer(upstream);

  const proxy = createEgressProxy({
    rules: parseAllowlist('repo1.maven.org'),
    upstreamHttpProxy: `http://127.0.0.1:${upstreamPort}`,
    upstreamHttpsProxy: `http://127.0.0.1:${upstreamPort}`,
    logger: () => {},
  });
  const proxyPort = await listenServer(proxy);

  try {
    // Disallowed host never reaches upstream proxy
    const blocked = await httpViaProxy(proxyPort, 'http://evil.example.com/');
    assert.equal(blocked.statusCode, 403);
    assert.equal(upstreamSeen.length, 0);

    // Allowed HTTP request chains to upstream proxy
    const okHttp = await httpViaProxy(proxyPort, 'http://repo1.maven.org/maven2/');
    assert.equal(okHttp.statusCode, 200);
    assert.equal(okHttp.body, 'upstream-http:http://repo1.maven.org/maven2/');

    // Allowed CONNECT chains to upstream proxy
    const okConn = await connectViaProxy(proxyPort, 'repo1.maven.org:443');
    assert.equal(okConn.statusCode, 200);
    const reply = await new Promise((resolve, reject) => {
      okConn.socket.once('data', (d) => resolve(d.toString('utf8')));
      okConn.socket.once('error', reject);
      okConn.socket.write('hello');
    });
    okConn.socket.destroy();
    assert.equal(reply, 'UP:hello');

    assert.deepEqual(upstreamSeen, [
      'HTTP http://repo1.maven.org/maven2/',
      'CONNECT repo1.maven.org:443',
    ]);
  } finally {
    await closeServer(proxy);
    await closeServer(upstream);
  }
});
