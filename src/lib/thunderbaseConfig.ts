/** Public Thunderbase configuration shared by browser, server and middleware. */
export function getThunderbaseConfig() {
  const thunderbaseUrl = process.env.NEXT_PUBLIC_THUNDERBASE_URL;
  const url = thunderbaseUrl || process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = thunderbaseUrl
    ? process.env.NEXT_PUBLIC_THUNDERBASE_ANON_KEY
    : process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  const projectRef = process.env.NEXT_PUBLIC_THUNDERBASE_PROJECT_REF;

  if (!url || !anonKey) {
    throw new Error(
      "Missing backend settings. Set NEXT_PUBLIC_THUNDERBASE_URL and " +
        "NEXT_PUBLIC_THUNDERBASE_ANON_KEY in .env.local."
    );
  }

  if (thunderbaseUrl && !projectRef) {
    throw new Error("Missing NEXT_PUBLIC_THUNDERBASE_PROJECT_REF in .env.local.");
  }

  return {
    url: url.replace(/\/$/, ""),
    anonKey,
    projectRef,
    isThunderbase: Boolean(thunderbaseUrl),
  };
}

/**
 * Thunderbase scopes its Auth and data APIs by project reference. Keep the
 * existing Supabase client surface for the app and add the reference to API
 * paths as requests leave the client.
 */
export const thunderbaseFetch: typeof fetch = (input, init) => {
  const { url, projectRef, isThunderbase } = getThunderbaseConfig();
  if (!isThunderbase || !projectRef) return globalThis.fetch(input, init);

  const target = new URL(input instanceof Request ? input.url : String(input), url);
  if (target.origin === new URL(url).origin) {
    const match = target.pathname.match(
      /^\/(auth|rest|storage|realtime|functions)\/v1(?=\/|$)(.*)$/
    );
    if (match && !match[2].startsWith(`/${projectRef}/`)) {
      target.pathname = `/${match[1]}/v1/${projectRef}${match[2]}`;
    }
  }

  if (input instanceof Request) {
    return globalThis.fetch(new Request(target, input), init);
  }
  return globalThis.fetch(target, init);
};

export function getThunderbaseAuthEndpoint(path: string) {
  const { url, projectRef, isThunderbase } = getThunderbaseConfig();
  const prefix = isThunderbase && projectRef ? `/auth/v1/${projectRef}` : "/auth/v1";
  return `${url}${prefix}/${path.replace(/^\/+/, "")}`;
}
