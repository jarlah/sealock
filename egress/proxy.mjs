#!/usr/bin/env node
// Minimal zero-dependency allowlisting HTTP/HTTPS CONNECT egress proxy.
//
// Security properties:
// - Default-deny: only explicitly allowlisted host[:port] targets are permitted.
// - Port restriction: rules without an explicit port only permit TCP 80 and 443.
// - SSRF / DNS-rebinding protection: resolves DNS first, validates every returned
//   IP (judging IPv4-mapped, IPv4-compatible, NAT64 and 6to4 IPv6 by the IPv4
//   address they embed), blocks loopback/link-local/metadata/multicast always
//   (unless literally allowlisted by IP), blocks RFC1918/CGNAT/ULA and other
//   non-global ranges unless EGRESS_ALLOW_PRIVATE=1, and connects directly to
//   the verified IP.
// - Host header normalization on plain HTTP requests to prevent Host-header smuggling.
// - Optional upstream corporate proxy chaining via UPSTREAM_HTTP_PROXY / UPSTREAM_HTTPS_PROXY.

import dns from 'node:dns';
import http from 'node:http';
import net from 'node:net';
import { pathToFileURL } from 'node:url';

const DEFAULT_PORTS = new Set([80, 443]);

export function normalizeHost(raw) {
  if (typeof raw !== 'string') return '';
  let host = raw.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.slice(1, -1);
  }
  while (host.endsWith('.')) {
    host = host.slice(0, -1);
  }
  return host;
}

export function parseRule(rawRule) {
  if (typeof rawRule !== 'string') {
    throw new Error(`Invalid rule type: ${typeof rawRule}`);
  }
  const trimmed = rawRule.trim();
  if (!trimmed) return null;
  if (/[\s/@]/.test(trimmed)) {
    throw new Error(`Invalid allowlist rule (unexpected whitespace, path, or userinfo): ${trimmed}`);
  }

  let hostPart = trimmed;
  let port = null;

  if (trimmed.startsWith('[')) {
    const closeIdx = trimmed.indexOf(']');
    if (closeIdx === -1) {
      throw new Error(`Invalid IPv6 allowlist rule: ${trimmed}`);
    }
    hostPart = trimmed.slice(1, closeIdx);
    const rest = trimmed.slice(closeIdx + 1);
    if (rest) {
      if (!rest.startsWith(':')) {
        throw new Error(`Invalid IPv6 allowlist rule: ${trimmed}`);
      }
      port = parsePort(rest.slice(1), trimmed);
    }
  } else {
    const firstColon = trimmed.indexOf(':');
    const lastColon = trimmed.lastIndexOf(':');
    if (firstColon !== -1 && firstColon === lastColon) {
      hostPart = trimmed.slice(0, firstColon);
      port = parsePort(trimmed.slice(firstColon + 1), trimmed);
    } else if (firstColon !== -1) {
      // Bare IPv6 literal without brackets and without port.
      hostPart = trimmed;
    }
  }

  const host = normalizeHost(hostPart);
  if (!host || host === '*' || host === '*.' || host === '.') {
    throw new Error(`Overly broad or empty allowlist rule rejected: ${trimmed}`);
  }

  if (net.isIP(host)) {
    return {
      raw: trimmed,
      type: 'ip',
      host: canonicalizeIp(host),
      port,
    };
  }

  if (host.startsWith('*.')) {
    const suffix = host.slice(2);
    if (!suffix || suffix.includes('*') || !isValidHostname(suffix)) {
      throw new Error(`Invalid wildcard allowlist rule: ${trimmed}`);
    }
    return {
      raw: trimmed,
      type: 'wildcard',
      suffix,
      port,
    };
  }

  if (host.startsWith('.')) {
    const domain = host.slice(1);
    if (!domain || domain.includes('*') || !isValidHostname(domain)) {
      throw new Error(`Invalid domain allowlist rule: ${trimmed}`);
    }
    return {
      raw: trimmed,
      type: 'domain',
      domain,
      port,
    };
  }

  if (host.includes('*') || !isValidHostname(host)) {
    throw new Error(`Invalid hostname in allowlist rule: ${trimmed}`);
  }

  return {
    raw: trimmed,
    type: 'exact',
    host,
    port,
  };
}

function parsePort(str, context) {
  if (!/^\d+$/.test(str)) {
    throw new Error(`Invalid port in "${context}": ${str}`);
  }
  const n = Number(str);
  if (!Number.isInteger(n) || n < 1 || n > 65535) {
    throw new Error(`Port out of range in "${context}": ${str}`);
  }
  return n;
}

function isValidHostname(host) {
  if (!host || host.length > 253) return false;
  const labels = host.split('.');
  return labels.every(
    (label) =>
      label.length >= 1 &&
      label.length <= 63 &&
      /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/.test(label),
  );
}

export function parseAllowlist(raw) {
  if (!raw) return [];
  const rules = [];
  for (const token of raw.split(/[\n,]+/)) {
    const parsed = parseRule(token);
    if (parsed) rules.push(parsed);
  }
  return rules;
}

export function matchAllowlist(rules, rawHost, port) {
  const host = normalizeHost(rawHost);
  if (!host || !Number.isInteger(port) || port < 1 || port > 65535) {
    return null;
  }
  const ipCanonical = net.isIP(host) ? canonicalizeIp(host) : null;

  for (const rule of rules) {
    const portAllowed = rule.port !== null ? rule.port === port : DEFAULT_PORTS.has(port);
    if (!portAllowed) continue;

    if (rule.type === 'ip') {
      if (ipCanonical && ipCanonical === rule.host) return rule;
    } else if (rule.type === 'exact') {
      if (!ipCanonical && host === rule.host) return rule;
    } else if (rule.type === 'wildcard') {
      if (!ipCanonical && host.length > rule.suffix.length + 1 && host.endsWith(`.${rule.suffix}`)) {
        return rule;
      }
    } else if (rule.type === 'domain') {
      if (!ipCanonical && (host === rule.domain || host.endsWith(`.${rule.domain}`))) {
        return rule;
      }
    }
  }
  return null;
}

function ipv4ToInt(ip) {
  const parts = ip.split('.').map(Number);
  if (parts.length !== 4 || parts.some((p) => !Number.isInteger(p) || p < 0 || p > 255)) {
    return null;
  }
  return (((parts[0] << 24) >>> 0) | (parts[1] << 16) | (parts[2] << 8) | parts[3]) >>> 0;
}

function expandIpv6(ip) {
  // Strip zone ID if present (e.g., fe80::1%eth0)
  const zoneIdx = ip.indexOf('%');
  const clean = zoneIdx === -1 ? ip.toLowerCase() : ip.slice(0, zoneIdx).toLowerCase();

  // Convert trailing dotted-quad IPv4 (e.g., ::ffff:127.0.0.1) into two 16-bit groups
  let normalized = clean;
  const lastColon = clean.lastIndexOf(':');
  if (lastColon !== -1 && clean.slice(lastColon + 1).includes('.')) {
    const v4 = ipv4ToInt(clean.slice(lastColon + 1));
    if (v4 === null) return null;
    const hi = ((v4 >>> 16) & 0xffff).toString(16);
    const lo = (v4 & 0xffff).toString(16);
    normalized = `${clean.slice(0, lastColon + 1)}${hi}:${lo}`;
  }

  const halves = normalized.split('::');
  if (halves.length > 2) return null;

  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - (left.length + right.length);
  if (halves.length === 1 && missing !== 0) return null;
  if (halves.length === 2 && missing < 0) return null;

  const groups = [...left, ...Array(Math.max(missing, 0)).fill('0'), ...right];
  if (groups.length !== 8) return null;

  const nums = groups.map((g) => (/^[0-9a-f]{1,4}$/.test(g) ? parseInt(g, 16) : NaN));
  if (nums.some((n) => Number.isNaN(n))) return null;
  return nums;
}

export function canonicalizeIp(ip) {
  const family = net.isIP(ip);
  if (family === 4) return ip;
  if (family !== 6) return ip.toLowerCase();
  const groups = expandIpv6(ip);
  if (!groups) return ip.toLowerCase();
  // Unwrap IPv4-mapped IPv6 (::ffff:a.b.c.d) to canonical IPv4 string
  if (
    groups[0] === 0 &&
    groups[1] === 0 &&
    groups[2] === 0 &&
    groups[3] === 0 &&
    groups[4] === 0 &&
    groups[5] === 0xffff
  ) {
    return `${(groups[6] >>> 8) & 0xff}.${groups[6] & 0xff}.${(groups[7] >>> 8) & 0xff}.${groups[7] & 0xff}`;
  }
  return groups.map((g) => g.toString(16).padStart(4, '0')).join(':');
}

// Cloud metadata / platform control-plane endpoints that sit inside otherwise
// "private" or "public" ranges. Never reachable through a hostname rule, even
// with EGRESS_ALLOW_PRIVATE=1.
const METADATA_IPV4 = new Set([
  '100.100.100.200', // Alibaba Cloud metadata (inside CGNAT 100.64.0.0/10)
  '168.63.129.16', // Azure WireServer / health probe (publicly numbered)
]);
const METADATA_IPV6 = new Set([
  'fd00:0ec2:0000:0000:0000:0000:0000:0254', // AWS IMDS (inside ULA)
  'fd20:00ce:0000:0000:0000:0000:0000:0254', // GCP metadata server (inside ULA)
]);

function classifyIpv4(ip) {
  const n = ipv4ToInt(ip);
  if (n === null) return 'always_blocked';
  const a = (n >>> 24) & 0xff;
  const b = (n >>> 16) & 0xff;
  const c = (n >>> 8) & 0xff;

  if (METADATA_IPV4.has(`${a}.${b}.${c}.${n & 0xff}`)) {
    return 'always_blocked';
  }
  // Unspecified (0.0.0.0/8), Loopback (127.0.0.0/8), Link-local / Cloud IMDS (169.254.0.0/16),
  // IETF protocol assignments (192.0.0.0/24, includes further metadata endpoints),
  // Multicast (224.0.0.0/4), Reserved/Broadcast (240.0.0.0/4)
  if (a === 0 || a === 127 || (a === 169 && b === 254) || (a === 192 && b === 0 && c === 0) || a >= 224) {
    return 'always_blocked';
  }
  // RFC1918 private (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16), CGNAT (100.64.0.0/10),
  // benchmarking (198.18.0.0/15), and the documentation ranges (192.0.2.0/24,
  // 198.51.100.0/24, 203.0.113.0/24), none of which are globally routable.
  if (
    a === 10 ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 100 && b >= 64 && b <= 127) ||
    (a === 198 && (b === 18 || b === 19)) ||
    (a === 192 && b === 0 && c === 2) ||
    (a === 198 && b === 51 && c === 100) ||
    (a === 203 && b === 0 && c === 113)
  ) {
    return 'private';
  }
  return 'public';
}

function embeddedIpv4(hi, lo) {
  return `${(hi >>> 8) & 0xff}.${hi & 0xff}.${(lo >>> 8) & 0xff}.${lo & 0xff}`;
}

// Only IP literals and plain DNS names may be used as a destination: the host
// is echoed into the egress log and the exit summary (comma-separated), so a
// name carrying separators or control bytes could forge entries there.
export function isPlainHost(host) {
  if (typeof host !== 'string' || !host) return false;
  if (net.isIP(host)) return true;
  return host.length <= 253 && /^[a-z0-9._-]+$/.test(host);
}

export function classifyIp(ip) {
  const family = net.isIP(ip);
  if (family === 4) return classifyIpv4(ip);
  if (family !== 6) return 'always_blocked';

  const groups = expandIpv6(ip);
  if (!groups) return 'always_blocked';

  // Unspecified ::/128 or Loopback ::1/128
  if (groups.slice(0, 7).every((g) => g === 0) && (groups[7] === 0 || groups[7] === 1)) {
    return 'always_blocked';
  }
  if (METADATA_IPV6.has(groups.map((g) => g.toString(16).padStart(4, '0')).join(':'))) {
    return 'always_blocked';
  }

  // Addresses that embed an IPv4 destination are judged by that IPv4 address,
  // so a translator or tunnel can never be used to reach a blocked IPv4 range:
  // IPv4-mapped (::ffff:0:0/96), deprecated IPv4-compatible (::/96), and
  // NAT64 well-known prefix (64:ff9b::/96).
  const highZero = groups.slice(0, 5).every((g) => g === 0);
  if (
    (highZero && (groups[5] === 0xffff || groups[5] === 0)) ||
    (groups[0] === 0x64 && groups[1] === 0xff9b && groups.slice(2, 6).every((g) => g === 0))
  ) {
    return classifyIpv4(embeddedIpv4(groups[6], groups[7]));
  }
  // Local-use NAT64 (64:ff9b:1::/48, RFC 8215). The operator picks the
  // translation prefix length inside it (/48, /56, /64 or /96, RFC 6052
  // section 2.2), and RFC 8215 section 5 says a node must not assume where an
  // embedded IPv4 address sits. Without that length the destination (which
  // may be a metadata endpoint) cannot be judged, and decoding under every
  // layout hits 0.0.0.0/8 for nearly every address, so fail closed.
  if (groups[0] === 0x64 && groups[1] === 0xff9b && groups[2] === 1) {
    return 'always_blocked';
  }
  // 6to4 (2002::/16) embeds the IPv4 address right after the prefix.
  if (groups[0] === 0x2002) {
    return classifyIpv4(embeddedIpv4(groups[1], groups[2]));
  }
  // Teredo tunnelling (2001::/32) and the discard-only prefix (100::/64)
  if ((groups[0] === 0x2001 && groups[1] === 0) || (groups[0] === 0x100 && groups.slice(1, 4).every((g) => g === 0))) {
    return 'always_blocked';
  }
  // Link-local fe80::/10
  if ((groups[0] & 0xffc0) === 0xfe80) {
    return 'always_blocked';
  }
  // Multicast ff00::/8
  if ((groups[0] & 0xff00) === 0xff00) {
    return 'always_blocked';
  }
  // Unique Local Address fc00::/7, deprecated site-local fec0::/10, and the
  // documentation prefix 2001:db8::/32
  if (
    (groups[0] & 0xfe00) === 0xfc00 ||
    (groups[0] & 0xffc0) === 0xfec0 ||
    (groups[0] === 0x2001 && groups[1] === 0xdb8)
  ) {
    return 'private';
  }
  return 'public';
}

export function parseConnectAuthority(authority) {
  if (typeof authority !== 'string' || !authority || /[\s/@]/.test(authority)) {
    return null;
  }
  let host;
  let portStr;
  if (authority.startsWith('[')) {
    const closeIdx = authority.indexOf(']');
    if (closeIdx === -1 || authority[closeIdx + 1] !== ':') return null;
    host = authority.slice(1, closeIdx);
    portStr = authority.slice(closeIdx + 2);
  } else {
    const colonIdx = authority.lastIndexOf(':');
    if (colonIdx <= 0 || authority.indexOf(':') !== colonIdx) return null;
    host = authority.slice(0, colonIdx);
    portStr = authority.slice(colonIdx + 1);
  }
  if (!/^\d+$/.test(portStr)) return null;
  const port = Number(portStr);
  if (!Number.isInteger(port) || port < 1 || port > 65535) return null;
  const normalizedHost = normalizeHost(host);
  if (!isPlainHost(normalizedHost)) return null;
  return { host: normalizedHost, port };
}

function parseUpstreamProxy(raw) {
  if (!raw || !raw.trim()) return null;
  const u = new URL(raw.trim());
  if (u.protocol !== 'http:') {
    throw new Error(`Unsupported upstream proxy protocol (only http:// is supported): ${u.protocol}`);
  }
  const auth =
    u.username || u.password
      ? `Basic ${Buffer.from(`${decodeURIComponent(u.username)}:${decodeURIComponent(u.password)}`).toString('base64')}`
      : null;
  return {
    host: normalizeHost(u.hostname),
    port: u.port ? Number(u.port) : 80,
    auth,
  };
}

export function createEgressProxy(options = {}) {
  const rules = options.rules ?? [];
  const allowPrivate = Boolean(options.allowPrivate);
  const logAllowed = Boolean(options.logAllowed);
  const connectTimeoutMs = options.connectTimeoutMs ?? 15000;
  const lookupFn = options.lookupFn ?? ((host) => dns.promises.lookup(host, { all: true, verbatim: true }));
  const upstreamHttpProxy = options.upstreamHttpProxy ? parseUpstreamProxy(options.upstreamHttpProxy) : null;
  const upstreamHttpsProxy = options.upstreamHttpsProxy
    ? parseUpstreamProxy(options.upstreamHttpsProxy)
    : upstreamHttpProxy;
  const logger = options.logger ?? ((line) => process.stdout.write(`${line}\n`));

  function logBlocked(method, host, port, reason) {
    logger(`EGRESS_BLOCKED ${method} ${host}:${port} reason=${reason}`);
  }

  function logAllow(method, host, port) {
    if (logAllowed) {
      logger(`EGRESS_ALLOWED ${method} ${host}:${port}`);
    }
  }

  async function resolveAndValidate(host, matchedRule) {
    if (matchedRule.type === 'ip') {
      const family = net.isIP(host);
      return { address: host, family };
    }

    let records;
    if (net.isIP(host)) {
      records = [{ address: host, family: net.isIP(host) }];
    } else {
      try {
        records = await lookupFn(host);
      } catch (err) {
        const e = new Error(`DNS lookup failed for ${host}: ${err.code || err.message}`);
        e.statusCode = 502;
        e.reason = 'dns_error';
        throw e;
      }
    }

    if (!records || records.length === 0) {
      const e = new Error(`DNS returned no addresses for ${host}`);
      e.statusCode = 502;
      e.reason = 'dns_empty';
      throw e;
    }

    for (const rec of records) {
      const cls = classifyIp(rec.address);
      if (cls === 'always_blocked') {
        const e = new Error(`Blocked destination IP ${rec.address} for ${host} (loopback/link-local/metadata)`);
        e.statusCode = 403;
        e.reason = 'blocked_ip';
        throw e;
      }
      if (cls === 'private' && !allowPrivate) {
        const e = new Error(
          `Blocked private IP ${rec.address} for ${host} (pass --allow-private to permit internal hosts)`,
        );
        e.statusCode = 403;
        e.reason = 'private_ip';
        throw e;
      }
    }

    // Prefer IPv4 when both IPv4 and IPv6 are returned, since many container
    // bridge networks have IPv4-only outbound routing.
    return records.find((r) => r.family === 4) ?? records[0];
  }

  function openUpstreamConnectTunnel(proxyCfg, targetHost, targetPort) {
    return new Promise((resolve, reject) => {
      const target = net.isIP(targetHost) === 6 ? `[${targetHost}]:${targetPort}` : `${targetHost}:${targetPort}`;
      const headers = { Host: target };
      if (proxyCfg.auth) headers['Proxy-Authorization'] = proxyCfg.auth;

      const req = http.request({
        host: proxyCfg.host,
        port: proxyCfg.port,
        method: 'CONNECT',
        path: target,
        headers,
        timeout: connectTimeoutMs,
      });

      req.on('connect', (res, socket, head) => {
        if (res.statusCode !== 200) {
          socket.destroy();
          const e = new Error(`Upstream proxy rejected CONNECT with HTTP ${res.statusCode}`);
          e.statusCode = 502;
          reject(e);
          return;
        }
        resolve({ socket, head });
      });

      req.on('timeout', () => {
        req.destroy(new Error('Upstream proxy CONNECT timed out'));
      });

      req.on('error', (err) => {
        err.statusCode = 502;
        reject(err);
      });

      req.end();
    });
  }

  function openDirectTcp(address, family, port) {
    return new Promise((resolve, reject) => {
      const socket = net.connect({ host: address, port, family });
      socket.setTimeout(connectTimeoutMs);

      const onError = (err) => {
        cleanup();
        err.statusCode = 502;
        reject(err);
      };
      const onTimeout = () => {
        cleanup();
        socket.destroy();
        const err = new Error(`Connection timed out to ${address}:${port}`);
        err.statusCode = 504;
        reject(err);
      };
      const onConnect = () => {
        cleanup();
        socket.setTimeout(0);
        resolve(socket);
      };
      const cleanup = () => {
        socket.off('error', onError);
        socket.off('timeout', onTimeout);
        socket.off('connect', onConnect);
      };

      socket.once('error', onError);
      socket.once('timeout', onTimeout);
      socket.once('connect', onConnect);
    });
  }

  const server = http.createServer(async (req, res) => {
    if (req.url === '/healthz') {
      res.writeHead(200, { 'Content-Type': 'text/plain' });
      res.end('ok\n');
      return;
    }

    let targetUrl;
    try {
      targetUrl = new URL(req.url);
    } catch {
      res.writeHead(400, { 'Content-Type': 'text/plain' });
      res.end('400 Bad Request: absolute HTTP URL required\n');
      return;
    }

    if (targetUrl.protocol !== 'http:') {
      res.writeHead(400, { 'Content-Type': 'text/plain' });
      res.end('400 Bad Request: only http:// URLs are supported without CONNECT\n');
      return;
    }

    const host = normalizeHost(targetUrl.hostname);
    const port = targetUrl.port ? Number(targetUrl.port) : 80;
    // The URL parser accepts names such as "a,b.example"; never let one reach
    // the log (same rule as CONNECT targets).
    if (!isPlainHost(host)) {
      res.writeHead(400, { 'Content-Type': 'text/plain' });
      res.end('400 Bad Request: invalid target host\n');
      return;
    }

    const matchedRule = matchAllowlist(rules, host, port);
    if (!matchedRule) {
      logBlocked(req.method, host, port, 'not_in_allowlist');
      res.writeHead(403, { 'Content-Type': 'text/plain' });
      res.end(`403 Forbidden: outbound host not in allowlist: ${host}:${port}\n`);
      return;
    }

    const forwardHeaders = {};
    for (const [k, v] of Object.entries(req.headers)) {
      const lk = k.toLowerCase();
      if (
        lk === 'proxy-connection' ||
        lk === 'proxy-authorization' ||
        lk === 'connection' ||
        lk === 'keep-alive' ||
        lk === 'host'
      ) {
        continue;
      }
      forwardHeaders[k] = v;
    }
    const hostHeader =
      net.isIP(host) === 6
        ? port === 80
          ? `[${host}]`
          : `[${host}]:${port}`
        : port === 80
          ? host
          : `${host}:${port}`;
    forwardHeaders.host = hostHeader;

    try {
      let proxyReq;
      if (upstreamHttpProxy) {
        if (upstreamHttpProxy.auth) {
          forwardHeaders['proxy-authorization'] = upstreamHttpProxy.auth;
        }
        logAllow(req.method, host, port);
        proxyReq = http.request({
          host: upstreamHttpProxy.host,
          port: upstreamHttpProxy.port,
          method: req.method,
          path: targetUrl.toString(),
          headers: forwardHeaders,
        });
      } else {
        const resolved = await resolveAndValidate(host, matchedRule);
        logAllow(req.method, host, port);
        proxyReq = http.request({
          host: resolved.address,
          family: resolved.family,
          port,
          method: req.method,
          path: `${targetUrl.pathname}${targetUrl.search}`,
          headers: forwardHeaders,
        });
      }

      proxyReq.on('response', (proxyRes) => {
        res.writeHead(proxyRes.statusCode || 502, proxyRes.headers);
        proxyRes.pipe(res);
      });

      proxyReq.on('error', (err) => {
        if (!res.headersSent) {
          res.writeHead(502, { 'Content-Type': 'text/plain' });
        }
        res.end(`502 Bad Gateway: ${err.message}\n`);
      });

      req.on('aborted', () => proxyReq.destroy());
      req.pipe(proxyReq);
    } catch (err) {
      const status = err.statusCode || 502;
      if (status === 403) {
        logBlocked(req.method, host, port, err.reason || 'blocked_ip');
      }
      if (!res.headersSent) {
        res.writeHead(status, { 'Content-Type': 'text/plain' });
      }
      res.end(`${status} ${err.message}\n`);
    }
  });

  server.on('connect', async (req, clientSocket, head) => {
    clientSocket.on('error', () => {});

    const parsed = parseConnectAuthority(req.url);
    if (!parsed) {
      clientSocket.end('HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nInvalid CONNECT target\n');
      return;
    }

    const { host, port } = parsed;
    const matchedRule = matchAllowlist(rules, host, port);
    if (!matchedRule) {
      logBlocked('CONNECT', host, port, 'not_in_allowlist');
      clientSocket.end(
        `HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nOutbound host not in allowlist: ${host}:${port}\n`,
      );
      return;
    }

    try {
      let upstreamSocket;
      let upstreamHead = Buffer.alloc(0);

      if (upstreamHttpsProxy) {
        logAllow('CONNECT', host, port);
        const res = await openUpstreamConnectTunnel(upstreamHttpsProxy, host, port);
        upstreamSocket = res.socket;
        upstreamHead = res.head || Buffer.alloc(0);
      } else {
        const resolved = await resolveAndValidate(host, matchedRule);
        logAllow('CONNECT', host, port);
        upstreamSocket = await openDirectTcp(resolved.address, resolved.family, port);
      }

      if (clientSocket.destroyed) {
        upstreamSocket.destroy();
        return;
      }

      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      if (upstreamHead.length > 0) clientSocket.write(upstreamHead);
      if (head && head.length > 0) upstreamSocket.write(head);

      upstreamSocket.pipe(clientSocket);
      clientSocket.pipe(upstreamSocket);

      const closeBoth = () => {
        if (!upstreamSocket.destroyed) upstreamSocket.destroy();
        if (!clientSocket.destroyed) clientSocket.destroy();
      };
      upstreamSocket.on('error', closeBoth);
      clientSocket.on('error', closeBoth);
      upstreamSocket.on('close', () => {
        if (!clientSocket.destroyed) clientSocket.end();
      });
      clientSocket.on('close', () => {
        if (!upstreamSocket.destroyed) upstreamSocket.end();
      });
    } catch (err) {
      const status = err.statusCode || 502;
      if (status === 403) {
        logBlocked('CONNECT', host, port, err.reason || 'blocked_ip');
      }
      const statusText = status === 403 ? 'Forbidden' : status === 504 ? 'Gateway Timeout' : 'Bad Gateway';
      if (!clientSocket.destroyed) {
        clientSocket.end(
          `HTTP/1.1 ${status} ${statusText}\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n${err.message}\n`,
        );
      }
    }
  });

  server.on('clientError', (err, socket) => {
    if (socket.writable) {
      socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
    }
  });

  return server;
}

const isMain = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;

if (isMain) {
  const listenHost = process.env.EGRESS_LISTEN_HOST || '0.0.0.0';
  const listenPort = Number(process.env.EGRESS_LISTEN_PORT || '3128');
  const allowPrivate = /^(1|true|yes)$/i.test(process.env.EGRESS_ALLOW_PRIVATE || '');
  const logAllowed = /^(1|true|yes)$/i.test(process.env.EGRESS_LOG_ALLOWED || '');
  const upstreamHttpProxy = process.env.UPSTREAM_HTTP_PROXY || '';
  const upstreamHttpsProxy = process.env.UPSTREAM_HTTPS_PROXY || '';

  let rules;
  try {
    rules = parseAllowlist(process.env.EGRESS_ALLOWLIST || '');
  } catch (err) {
    process.stderr.write(`EGRESS_PROXY_ERROR: ${err.message}\n`);
    process.exit(2);
  }

  let server;
  try {
    server = createEgressProxy({
      rules,
      allowPrivate,
      logAllowed,
      upstreamHttpProxy,
      upstreamHttpsProxy,
    });
  } catch (err) {
    process.stderr.write(`EGRESS_PROXY_ERROR: ${err.message}\n`);
    process.exit(2);
  }

  server.listen(listenPort, listenHost, () => {
    process.stdout.write(
      `EGRESS_PROXY_READY listening=${listenHost}:${listenPort} rules=${rules.length} allow_private=${allowPrivate}\n`,
    );
  });

  const shutdown = () => {
    server.close(() => process.exit(0));
    server.closeAllConnections?.();
    setTimeout(() => process.exit(0), 1000).unref();
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}
