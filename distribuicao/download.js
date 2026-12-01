const { createHash, timingSafeEqual } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

const script = readFileSync(join(__dirname, 'Diagnostico-PC.ps1'));

module.exports = function download(request, response) {
  response.setHeader('Cache-Control', 'private, no-store');
  response.setHeader('Vercel-CDN-Cache-Control', 'no-store');
  response.setHeader('X-Content-Type-Options', 'nosniff');

  if (request.method !== 'GET') {
    response.statusCode = 405;
    response.setHeader('Allow', 'GET');
    response.end();
    return;
  }

  const expectedHash = process.env.DIAGNOSTICO_SHA256;
  if (!/^[0-9a-f]{64}$/i.test(expectedHash ?? '')) {
    response.statusCode = 503;
    response.end();
    return;
  }

  const key = request.headers.d;
  if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{22}$/.test(key)) {
    response.statusCode = 401;
    response.end();
    return;
  }

  const incomingHash = createHash('sha256').update(key, 'ascii').digest();
  if (!timingSafeEqual(incomingHash, Buffer.from(expectedHash, 'hex'))) {
    response.statusCode = 401;
    response.end();
    return;
  }

  response.statusCode = 200;
  response.setHeader('Content-Type', 'application/octet-stream');
  response.setHeader('Content-Disposition', 'attachment; filename="Diagnostico-PC.ps1"');
  response.setHeader('Content-Length', script.length);
  response.end(script);
};
