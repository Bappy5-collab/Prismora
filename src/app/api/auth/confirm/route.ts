import { NextResponse, type NextRequest } from "next/server";
import type { EmailOtpType } from "@supabase/supabase-js";
import { createSupabaseAdminClient, createSupabaseServerClient } from "@/lib/supabaseServer";
import { welcomeEmail, sendMail } from "@/lib/email";

// GET /api/auth/confirm?token_hash=...&type=signup&redirectTo=/dashboard
//
// Target of the link in our custom confirmation email. Verifies the one-time
// token, which confirms the email AND establishes a session, then sends the
// branded welcome email and drops the user into the app (which routes first-run
// users through onboarding).
export async function GET(request: NextRequest) {
  const base = process.env.NEXT_PUBLIC_SITE_URL || new URL(request.url).origin;
  const { searchParams } = new URL(request.url);
  const tokenHash = searchParams.get("token_hash");
  const type = (searchParams.get("type") ?? "signup") as EmailOtpType;
  const redirectTo = searchParams.get("redirectTo") || "/dashboard";

  const fail = (message: string) =>
    NextResponse.redirect(`${base}/login?error=${encodeURIComponent(message)}`);

  if (!tokenHash) return fail("Invalid or missing confirmation link.");

  const response = NextResponse.redirect(`${base}${redirectTo}`);
  const supabase = await createSupabaseServerClient();

  const { data, error } = await supabase.auth.verifyOtp({ token_hash: tokenHash, type });
  if (error) {
    return fail("This confirmation link is invalid or has expired. Please sign up again.");
  }

  const user = data.user;
  if (user?.email) {
    const admin = createSupabaseAdminClient();
    const email = user.email.toLowerCase();
    const metadata = (user.user_metadata ?? {}) as Record<string, unknown>;

    const { error: profileError } = await admin.from("profiles").upsert(
      {
        id: user.id,
        email,
        full_name:
          (typeof metadata.full_name === "string" && metadata.full_name) ||
          (typeof metadata.name === "string" && metadata.name) ||
          null,
        avatar_url:
          (typeof metadata.avatar_url === "string" && metadata.avatar_url) ||
          (typeof metadata.picture === "string" && metadata.picture) ||
          null,
      },
      { onConflict: "id", ignoreDuplicates: true }
    );
    if (profileError) {
      return fail("Your account was confirmed, but its profile could not be created.");
    }

    // Best-effort: link any pending workspace invites for this email.
    await admin
      .from("workspace_members")
      .update({ user_id: user.id, status: "accepted" })
      .eq("invited_email", email)
      .neq("status", "accepted")
      .then(() => {}, () => {});

    // Branded welcome email now that the account is active.
    const name =
      (user.user_metadata?.full_name as string | undefined)?.trim() || email.split("@")[0];
    const { subject, html } = welcomeEmail({ name, appUrl: `${base}/dashboard` });
    await sendMail({ to: email, subject, html }).catch(() => {});
  }

  return response;
}
