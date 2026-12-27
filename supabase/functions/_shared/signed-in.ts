// The signed-in user behind a request, or null. The gateway also lets through
// the publishable key, which is in every copy of the app and in this repo, so
// a function that costs something or reads user-built data asks here.

interface AuthClient {
  auth: { getUser(token: string): Promise<{ data: { user: { id: string } | null } | null; error: unknown }> }
}

export async function signedInUser(req: Request, admin: AuthClient): Promise<string | null> {
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "")
  if (!token) return null
  const { data, error } = await admin.auth.getUser(token)
  return error ? null : data?.user?.id ?? null
}
