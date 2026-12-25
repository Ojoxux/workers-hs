// The Worker behind the SERVICE binding in test/wrangler.toml, for
// scripts/check-wrangler.mjs. Started together with test-worker by wrangler
// dev (-c test/wrangler.toml -c test/service-wrangler.toml).
export default {
  async fetch(request) {
    const url = new URL(request.url);
    return Response.json({
      method: request.method,
      path: url.pathname,
      search: url.search,
      xtest: request.headers.get("x-test"),
      body: await request.text(),
    });
  },
};
