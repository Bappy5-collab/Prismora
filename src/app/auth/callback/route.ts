import { NextResponse } from "next/server";
import { createSupabaseAdminClient, createSupabaseServerClient } from "@/lib/supabaseServer";
import { getThunderbaseAuthEndpoint, getThunderbaseConfig } from "@/lib/thunderbaseConfig";
import { cookies } from "next/headers";

function safeRedirectPath(value: string | null) {
  return value && value.startsWith("/") && !value.startsWith("//")
    ? value
    : "/dashboard";
}

// Thunderbase sends a one-time code here. Exchange it for a session and store
// that session in the cookies used by the rest of the app.
export async function GET(request: Request) {
  const { searchParams, origin } = new URL(request.url);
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
    const config = getThunderbaseConfig();
    const supabase = await createSupabaseServerClient();
    let userId: string | undefined;
    let email: string | undefined;
    let userMetadata: Record<string, unknown> = {};

    if (config.isThunderbase) {
      const tokenResponse = await fetch(
        `${getThunderbaseAuthEndpoint("token")}?grant_type=authorization_code`,
        {
          method: "POST",
          headers: {
            apikey: config.anonKey,
            "content-type": "application/json",
          },
          body: JSON.stringify({ code }),
        }
      );
      const session = (await tokenResponse.json().catch(() => ({}))) as {
        access_token?: string;
        refresh_token?: string;
        user?: { id?: string; email?: string; user_metadata?: Record<string, unknown> };
        message?: string;
        error?: string;
        error_description?: string;
      };
      if (!tokenResponse.ok || !session.access_token || !session.refresh_token) {
        throw new Error(
          session.error_description || session.message || session.error || "Could not create a session."
        );
      }

      const { data, error } = await supabase.auth.setSession({
        access_token: session.access_token,
        refresh_token: session.refresh_token,
      });
      if (error) throw error;
      userId = data.user?.id || session.user?.id;
      email = data.user?.email || session.user?.email;
      userMetadata = data.user?.user_metadata || session.user?.user_metadata || {};
    } else {
      // Keep the original backend available until the Thunderbase settings are set.
      const { data, error } = await supabase.auth.exchangeCodeForSession(code);
      if (error) throw error;
      userId = data.user?.id;
      email = data.user?.email;
      userMetadata = data.user?.user_metadata || {};
    }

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
