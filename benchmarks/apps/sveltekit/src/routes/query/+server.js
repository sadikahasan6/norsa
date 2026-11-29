export function GET({ url }) {
  const parsed = Number.parseInt(url.searchParams.get('n') ?? '0', 10);
  const n = Number.isFinite(parsed) ? parsed : 0;
  return new Response(`{"n":${n},"value":${n * n}}`, {
    headers: {
      // Match Norsa's extensionless public/ file content type exactly.
      'content-type': 'application/octet-stream',
      'cache-control': 'public, max-age=86400',
      'x-content-type-options': 'nosniff'
    }
  });
}
