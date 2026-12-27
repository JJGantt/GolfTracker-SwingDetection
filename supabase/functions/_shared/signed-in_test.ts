import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts"
import { signedInUser } from "./signed-in.ts"

const admin = {
  auth: {
    getUser: (token: string) =>
      Promise.resolve(token === "good"
        ? { data: { user: { id: "u1" } }, error: null }
        : { data: { user: null }, error: "invalid JWT" }),
  },
}
const req = (auth?: string) => new Request("https://x", { headers: auth ? { Authorization: auth } : {} })

Deno.test("a user's token names the user", async () => assertEquals(await signedInUser(req("Bearer good"), admin), "u1"))
Deno.test("the publishable key is nobody", async () => assertEquals(await signedInUser(req("Bearer sb_publishable_x"), admin), null))
Deno.test("no header is nobody", async () => assertEquals(await signedInUser(req(), admin), null))
