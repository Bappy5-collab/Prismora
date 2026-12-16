import { createServerClient, type CookieOptions } from "@supabase/ssr";
import { NextResponse, type NextRequest } from "next/server";
import { getThunderbaseConfig, thunderbaseFetch } from "@/lib/thunderbaseConfig";
import { getPublicSiteOrigin } from "@/lib/siteUrl";

type CookieToSet = { name: string; value: string; options?: CookieOptions };

function safeRedirectPath(value: string | null) {
  return value && value.startsWith("/") && !value.startsWith("//")
    ? value
    : "/dashboard";
}

export async function GET(request: NextRequest) {
  const requestUrl = new URL(request.url);
  const siteOrigin = getPublicSiteOrigin(request);
  const callbackUrl = new URL("/auth/callback", siteOrigin);
  const redirectPath = safeRedirectPath(requestUrl.searchParams.get("redirectTo"));

  const cookiesToSet: CookieToSet[] = [];

  try {
    const config = getThunderbaseConfig();
    const { url, anonKey } = config;
    const supabase = createServerClient(url, anonKey, {
      global: { fetch: thunderbaseFetch },
      auth: { flowType: "pkce" },
      cookies: {
        getAll() {
          return request.cookies.getAll();
        },
        setAll(cookies) {
          cookiesToSet.push(...cookies);
        },
      },
    });

    const { data, error } = await supabase.auth.signInWithOAuth({
      provider: "google",
      options: {
        redirectTo: callbackUrl.toString(),
        skipBrowserRedirect: true,
      },
    });

    if (error) throw error;
    if (!data.url) throw new Error("Google sign-in could not start.");

    // Thunderbase scopes Auth endpoints by project path. The Supabase client
    // builds /auth/v1/authorize from the shared host, so add the project ref
    // to the browser redirect as well as to API fetches.
    const authorizationUrl = new URL(data.url);
    if (
      config.isThunderbase &&
      config.projectRef &&
      authorizationUrl.origin === new URL(url).origin
    ) {
      // Unlike a Supabase project subdomain, Thunderbase's shared host also
      // needs the public project key on browser navigations (there is no
      // apikey request header during a top-level redirect).
      authorizationUrl.searchParams.set("apikey", anonKey);

      const authPrefix = "/auth/v1";
      const projectPrefix = `${authPrefix}/${config.projectRef}`;
      if (
        authorizationUrl.pathname.startsWith(`${authPrefix}/`) &&
        !authorizationUrl.pathname.startsWith(`${projectPrefix}/`)
      ) {
        authorizationUrl.pathname = `${projectPrefix}${authorizationUrl.pathname.slice(authPrefix.length)}`;
      }
    }

    const response = NextResponse.redirect(authorizationUrl);
    cookiesToSet.forEach(({ name, value, options }) =>
      response.cookies.set(name, value, options)
    );
    response.cookies.set("oauth_redirect", redirectPath, {
      httpOnly: true,
      secure: siteOrigin.startsWith("https://"),
      sameSite: "lax",
      path: "/",
      maxAge: 10 * 60,
    });
    return response;
  } catch (error) {
    const loginUrl = new URL("/login", siteOrigin);
    loginUrl.searchParams.set(
      "error",
      error instanceof Error ? error.message : "Google sign-in could not start."
    );
    return NextResponse.redirect(loginUrl);
  }
}
