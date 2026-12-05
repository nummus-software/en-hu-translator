// Invite secrets stay in the URL fragment, never in the HTTP request or storage.
export function invitationPath(value, origin) {
  if (typeof value !== "string" || value.length > 512) return null;
  try {
    const url = new URL(value.trim());
    if (url.origin !== origin || url.username || url.password || url.search) return null;
    if (!/^\/r\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(url.pathname)) return null;
    if (!/^#[A-Za-z0-9_-]{43}$/.test(url.hash)) return null;
    return url.pathname + url.hash;
  } catch { return null; }
}
