import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const fixture = readFileSync(join(process.cwd(), 'fixtures', 'user-123.html'));

export function GET({ params }) {
  const body = Buffer.from(fixture.toString('utf8').replaceAll('123', params.id));
  return new Response(body, {
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff'
    }
  });
}
