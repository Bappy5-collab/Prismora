import { NextResponse } from "next/server";
import { createSupabaseAdminClient, createSupabaseServerClient } from "@/lib/supabaseServer";
import { cookies } from "next/headers";
import { getPublicSiteOrigin } from "@/lib/siteUrl";

function safeRedirectPath(value: string | null) {
  return value && value.startsWith("/") && !value.startsWith("//")
    ? value
    : "/dashboard";
}

// Thunderbase sends a one-time code here. Exchange it for a session and store
// that session in the cookies used by the rest of the app.
export async function GET(request: Request) {
  const { searchParams } = new URL(request.url);
  const origin = getPublicSiteOrigin(request);
  const cookieStore = await cookies();
  const redirectTo = safeRedirectPath(
    cookieStore.get("oauth_redirect")?.value ?? searchParams.get("redirectTo")
  );

  const fail = (message: string) => {
    const response = NextResponse.redirect(
      `${origin}/login?error=${encodeURIComponent(message)}`
    );
    response.cookies.delete("oauth_redirect");
    return response;
  };

  const providerError = searchParams.get("error_description") || searchParams.get("error");
  if (providerError) return fail(providerError);

  const code = searchParams.get("code");
  if (!code) return fail("Sign-in could not be completed. Please try again.");

  try {
    const supabase = await createSupabaseServerClient();
    // The SSR client reads the PKCE verifier from the browser's auth cookies,
    // exchanges the one-time code, and writes the resulting session cookies.
    const { data, error } = await supabase.auth.exchangeCodeForSession(code);
    if (error) throw error;
    const userId = data.user?.id;
    const email = data.user?.email;
    const userMetadata = data.user?.user_metadata || {};

    if (userId && email) {
      const admin = createSupabaseAdminClient();
      const { error: profileError } = await admin.from("profiles").upsert(
        {
          id: userId,
          email: email.toLowerCase(),
          full_name:
            (typeof userMetadata.full_name === "string" && userMetadata.full_name) ||
            (typeof userMetadata.name === "string" && userMetadata.name) ||
            null,
          avatar_url:
            (typeof userMetadata.avatar_url === "string" && userMetadata.avatar_url) ||
            (typeof userMetadata.picture === "string" && userMetadata.picture) ||
            null,
        },
        { onConflict: "id", ignoreDuplicates: true }
      );
      if (profileError) throw profileError;

      try {
        await admin
          .from("workspace_members")
          .update({ user_id: userId, status: "accepted" })
          .eq("invited_email", email.toLowerCase())
          .neq("status", "accepted");
      } catch {
        // A missed invite claim should not interrupt sign-in.
      }
    }

    const response = NextResponse.redirect(`${origin}${redirectTo}`);
    response.cookies.delete("oauth_redirect");
    return response;
  } catch (error) {
    return fail(error instanceof Error ? error.message : "Google sign-in failed.");
  }
}
