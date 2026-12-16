"use client";

import { createBrowserClient } from "@supabase/ssr";
import type { Database } from "./database.types";
import { getThunderbaseConfig, thunderbaseFetch } from "./thunderbaseConfig";
import { ThunderbaseWebSocket } from "./thunderbaseRealtimeTransport";

// Browser-side backend client. Safe to import in client components.
// Uses the anon key + cookie-based session managed by @supabase/ssr so the
// session is shared with the server (middleware + server components).
let client: ReturnType<typeof createBrowserClient<Database>> | undefined;

export function getSupabaseBrowserClient() {
  if (client) return client;

  const { url, anonKey } = getThunderbaseConfig();
  client = createBrowserClient<Database>(url, anonKey, {
    auth: { flowType: "pkce" },
    global: { fetch: thunderbaseFetch },
    realtime: { transport: ThunderbaseWebSocket },
  });
  return client;
}
