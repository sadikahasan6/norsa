import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const body = readFileSync(join(process.cwd(), 'fixtures', 'index.html'));

export function GET() {
  return new Response(body, {
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-cache',
      'x-content-type-options': 'nosniff'
    }
  });
}
