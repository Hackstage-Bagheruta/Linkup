// LinkUp organizer desk — static file server for CT120.
//
// Why this exists: CT100 (nginx-zuik-node) must be a pure reverse proxy. The desk's static
// assets therefore live and are served by the project container (CT120), not by the proxy's
// own docroot. CT100 proxies / -> 192.168.100.38:8789 (this server) and /org/v1, /device/v1 ->
// 192.168.100.38:8788 (the org service).
//
// Deliberately dependency-free: node stdlib only, no framework, no directory listing, no
// symlink following, no path traversal, no writes. Read-only over one directory.
//
// Env: SITE_ROOT (default /opt/linkup-org/current/site), PORT (default 8789), BIND (default 0.0.0.0).
// Bound to a container IP and firewalled to loopback + the proxy address by linkup-org.nft.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const ROOT = path.resolve(process.env.SITE_ROOT ?? '/opt/linkup-org/current/site');
const PORT = Number(process.env.PORT ?? 8789);
const BIND = process.env.BIND ?? '0.0.0.0';

const TYPES = new Map(Object.entries({
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
  '.map': 'application/json; charset=utf-8',
}));

// One resolved path per request, always inside ROOT. Anything that escapes is refused, not
// clamped: a request for ../../etc/passwd must be a 404, never a redirect to something inside.
function resolve(urlPath) {
  let decoded;
  try {
    decoded = decodeURIComponent(urlPath.split('?')[0].split('#')[0]);
  } catch {
    return null; // malformed percent-encoding
  }
  if (decoded.includes('\0')) return null;
  const rel = decoded.replace(/^\/+/, '');
  const abs = path.resolve(ROOT, rel);
  if (abs !== ROOT && !abs.startsWith(`${ROOT}${path.sep}`)) return null;
  return abs;
}

function statSafe(p) {
  try {
    const st = fs.statSync(p); // stat, not lstat: never follow a symlinked entry
    if (fs.lstatSync(p).isSymbolicLink()) return null;
    return st;
  } catch {
    return null;
  }
}

const server = http.createServer((req, res) => {
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { allow: 'GET, HEAD', 'content-type': 'text/plain; charset=utf-8' });
    res.end('method not allowed\n');
    return;
  }

  const target = resolve(req.url ?? '/');
  if (!target) {
    res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('not found\n');
    return;
  }

  let file = target;
  let st = statSafe(file);
  if (st?.isDirectory()) {
    file = path.join(file, 'index.html');
    st = statSafe(file);
  }
  if (!st?.isFile()) {
    res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('not found\n');
    return;
  }

  const ext = path.extname(file).toLowerCase();
  const type = TYPES.get(ext) ?? 'application/octet-stream';
  // index.html is the shell that points at ?v=<sha> assets: never cache it, or a redeploy is
  // invisible. Everything else may be cached hard because its name carries the version token.
  const cache = file.endsWith('index.html') ? 'no-cache' : 'public, max-age=300';

  res.writeHead(200, {
    'content-type': type,
    'content-length': st.size,
    'cache-control': cache,
    'x-content-type-options': 'nosniff',
    'referrer-policy': 'no-referrer',
  });
  if (req.method === 'HEAD') {
    res.end();
    return;
  }
  fs.createReadStream(file).pipe(res);
});

server.listen(PORT, BIND, () => {
  console.log(`linkup-org-site listening on ${BIND}:${PORT}, root ${ROOT}`);
});
