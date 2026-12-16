import { NextResponse, type NextRequest } from "next/server";
import { getThunderbaseAuthEndpoint, getThunderbaseConfig } from "@/lib/thunderbaseConfig";

function safeRedirectPath(value: string | null) {
  return value && value.startsWith("/") && !value.startsWith("//")
    ? value
    : "/dashboard";
}

function publicAppUrl(request: NextRequest) {
  if (process.env.NEXT_PUBLIC_SITE_URL) {
    return new URL(process.env.NEXT_PUBLIC_SITE_URL).origin;
  }
  const host = request.headers.get("x-forwarded-host");
  if (host) return `${request.headers.get("x-forwarded-proto") ?? "https"}://${host}`;
  return request.nextUrl.origin;
}

// GET /api/auth/signin/google — starts Google sign-in through Thunderbase Auth.
export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ provider: string }> }
) {
  const { provider } = await params;
  const { searchParams } = new URL(request.url);
  const appUrl = publicAppUrl(request);
  const fail = (message: string) =>
    NextResponse.redirect(`${appUrl}/login?error=${encodeURIComponent(message)}`);

  if (provider !== "google") {
    return fail("Google is the only configured sign-in provider.");
  }

  try {
    const config = getThunderbaseConfig();
    if (!config.isThunderbase) {
      throw new Error("Set the Thunderbase project settings before using this sign-in route.");
    }
    const authorizeUrl = new URL(getThunderbaseAuthEndpoint("authorize"));
    authorizeUrl.searchParams.set("provider", "google");
    authorizeUrl.searchParams.set("apikey", config.anonKey);
    authorizeUrl.searchParams.set("redirect_to", `${appUrl}/auth/callback`);

    const response = NextResponse.redirect(authorizeUrl);
    response.cookies.set("oauth_redirect", safeRedirectPath(searchParams.get("redirectTo")), {
      httpOnly: true,
      sameSite: "lax",
      secure: appUrl.startsWith("https://"),
      path: "/",
      maxAge: 600,
    });
    return response;
  } catch (err) {
    return fail(err instanceof Error ? err.message : "Google sign-in is not configured.");
  }
}
