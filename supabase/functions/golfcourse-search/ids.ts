// GolfCourseAPI course ids are short lowercase base-36 strings ("tee0222m").
// Every app build decodes a course id as an integer, and stores it as the
// decimal string in `external_course_id` (course_tees, scorecard picks), so
// this function speaks a number to the app: the string read as base 36 with a
// leading "1", which keeps any leading zeros and turns back into the exact
// string with no stored mapping. Up to 9 characters stays a safe integer.

const PROVIDER_ID = /^[0-9a-z]{1,9}$/

export function toAppId(providerId: unknown): number {
  if (typeof providerId !== "string" || !PROVIDER_ID.test(providerId)) {
    throw new Error(`GolfCourseAPI course id not in the expected form: ${JSON.stringify(providerId)}`)
  }
  return parseInt("1" + providerId, 36)
}

// The provider id for an app id, or null for one this encoding never made
// (an id from before GolfCourseAPI switched to string ids, which it no longer
// knows).
export function toProviderId(appId: number | string): string | null {
  const n = typeof appId === "number" ? appId : Number(appId)
  if (!Number.isSafeInteger(n) || n <= 0) return null
  const s = n.toString(36)
  if (s.length < 2 || s[0] !== "1") return null
  return s.slice(1)
}
