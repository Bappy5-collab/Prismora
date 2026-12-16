import "server-only";

import { createServerClient, type CookieOptions } from "@supabase/ssr";
import { createClient } from "@supabase/supabase-js";
import { cookies } from "next/headers";
import type { Database } from "./database.types";
import {
  getThunderbaseConfig,
  thunderbaseFetch,
} from "./thunderbaseConfig";
import { getThunderbaseServiceRoleKey } from "./thunderbaseServerConfig";

type CookieToSet = { name: string; value: string; options?: CookieOptions };

/**
 * Server-side Supabase client bound to the request cookies.
 * Use inside Server Components, Route Handlers and Server Actions.
 * Respects RLS because it carries the user's session.
 */
export async function createSupabaseServerClient() {
  const cookieStore = await cookies();

  const config = getThunderbaseConfig();

  return createServerClient<Database>(config.url, config.anonKey, {
    global: { fetch: thunderbaseFetch },
    auth: { flowType: "pkce" },
    cookies: {
        getAll() {
          return cookieStore.getAll();
        },
        setAll(cookiesToSet: CookieToSet[]) {
          try {
            cookiesToSet.forEach(({ name, value, options }) =>
              cookieStore.set(name, value, options)
            );
          } catch {
            // `setAll` is called from a Server Component where cookies are
            // read-only. Safe to ignore — middleware refreshes the session.
          }
        },
      },
  });
}

/**
 * Privileged client using the service-role key. BYPASSES RLS.
 * SERVER ONLY. Use sparingly — e.g. resolving invites across tenants.
 */
export function createSupabaseAdminClient() {
  return createClient<Database>(
    getThunderbaseConfig().url,
    getThunderbaseServiceRoleKey(),
    {
      global: { fetch: thunderbaseFetch },
      auth: { autoRefreshToken: false, persistSession: false },
    }
  );
}
