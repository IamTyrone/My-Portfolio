// Health check for the self-hosted site (see deploy/README.md). The deploy
// script on the server only counts a release as live once this answers with
// the commit it just shipped.
export const dynamic = "force-dynamic";

export function GET() {
  return Response.json(
    { ok: true, sha: process.env.BUILD_SHA ?? "unknown" },
    { headers: { "Cache-Control": "no-store" } },
  );
}
