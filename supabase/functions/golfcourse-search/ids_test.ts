import { assertEquals, assertThrows } from "https://deno.land/std@0.224.0/assert/mod.ts"
import { toAppId, toProviderId } from "./ids.ts"

Deno.test("an app id turns back into the provider id it came from", () => {
  for (const id of ["tee0222m", "v4kjt9cm", "eww661v5", "1kxk9a4a", "00000001", "zzzzzzzzz", "a"]) {
    const n = toAppId(id)
    assertEquals(Number.isSafeInteger(n), true)
    assertEquals(toProviderId(n), id)
    assertEquals(toProviderId(String(n)), id)
  }
})

Deno.test("leading zeros are kept", () => {
  assertEquals(toProviderId(toAppId("0abc")), "0abc")
})

Deno.test("an id the provider never issued in this form is refused loudly", () => {
  assertThrows(() => toAppId(29970))
  assertThrows(() => toAppId("TEE0222M"))
  assertThrows(() => toAppId("abcdefghij"))
})

Deno.test("an old numeric id is not mistaken for a new one", () => {
  assertEquals(toProviderId(29970), null) // base 36 "n46"
  assertEquals(toProviderId(0), null)
  assertEquals(toProviderId("not a number"), null)
})
