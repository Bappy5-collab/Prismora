/** Public origin used for auth redirects behind Thunderbase's internal proxy. */
export function getPublicSiteOrigin(request: Request) {
  const configuredUrl =
    process.env.NEXT_PUBLIC_SITE_URL?.trim() || process.env.FRONTEND_URL?.trim();

  if (configuredUrl) {
    try {
      return new URL(configuredUrl).origin;
    } catch {
      // Fall back to forwarded request headers if the configured URL is invalid.
    }
  }

  const forwardedHost = request.headers
    .get("x-forwarded-host")
    ?.split(",")[0]
    .trim();
  const forwardedProto = request.headers
    .get("x-forwarded-proto")
    ?.split(",")[0]
    .trim();

  if (forwardedHost) {
    return new URL(`${forwardedProto || "https"}://${forwardedHost}`).origin;
  }

  return new URL(request.url).origin;
}
