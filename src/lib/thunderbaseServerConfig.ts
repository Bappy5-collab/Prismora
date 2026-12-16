import "server-only";

/** Privileged key used only by server routes; it bypasses row security. */
export function getThunderbaseServiceRoleKey() {
  const isThunderbase = Boolean(process.env.NEXT_PUBLIC_THUNDERBASE_URL);
  const key = isThunderbase
    ? process.env.THUNDERBASE_SERVICE_ROLE_KEY
    : process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!key) throw new Error("Missing THUNDERBASE_SERVICE_ROLE_KEY.");
  return key;
}
