#!/usr/bin/env bash
# The table and function privileges behind the row policies (migration 00062):
# nothing for a request with no session, no table-wide powers for a signed-in
# user, and nothing at all on the server-only tables. Uses lib.sh's users.
#
#   supabase/tests/grants.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
anon() { curl -s -o /dev/null -w '%{http_code}' -H "apikey: $PK" -H "Authorization: Bearer $PK" -H 'Content-Type: application/json' "$@"; }

echo "-- no session"
# Every table the API serves, from its own description of itself.
TABLES=$(admin "$U/rest/v1/" | jq -r '.definitions | keys[]')
[ "$(echo "$TABLES" | wc -l)" -gt 20 ] || { echo "table list looks wrong" >&2; exit 2; }
open=""
for t in $TABLES; do [ "$(anon "$U/rest/v1/$t?limit=1")" = 401 ] || open="$open $t"; done
check "no table answers a request with no session" "$open" ""
check "nor accepts a write from one" "$(anon -X PATCH "$U/rest/v1/strokes?id=eq.$A_ID" -d '{"hole_number":1}')" 401
for f in is_playgroup_member is_co_member_round nearby_playgroups detector_config_for_me upsert_course_height_cells; do
    s=$(anon -X POST "$U/rest/v1/rpc/$f" -d '{}')
    case $s in 401|404) s=refused;; esac
    check "$f is refused with no session" "$s" refused
done

for f in golfcourse-search course-height-field resolve-hole-heights register-osm-course delete-my-data; do
    check "the $f function is refused with no session" \
        "$(anon -X POST "$U/functions/v1/$f" -d '{"courseId":"00000000-0000-4000-8000-000000000000"}')" 401
done

echo "-- signed in"
check "a user reads a course's height field" \
    "$(status "$(call "$A_TOKEN" -X POST "$U/functions/v1/course-height-field" -d '{"courseId":"00000000-0000-4000-8000-000000000000"}')")" 200
check "a user reaches the scorecard search" \
    "$(status "$(call "$A_TOKEN" -X POST "$U/functions/v1/golfcourse-search" -d '{}')")" 400
check "a user cannot read detector_config" "$(status "$(call "$A_TOKEN" "$U/rest/v1/detector_config?limit=1")")" 403
check "a user reads scorecards" "$(status "$(call "$A_TOKEN" "$U/rest/v1/course_tees?limit=1")")" 200
check "but cannot add one" "$(status "$(call "$A_TOKEN" -X POST "$U/rest/v1/course_tees" -d '{"external_course_id":"rls","tee_name":"x"}')")" 403
check "or change a yardage" "$(status "$(call "$A_TOKEN" -X PATCH "$U/rest/v1/course_tee_holes?hole_number=eq.99" -d '{"yardage":1}')")" 403
for t in rounds strokes targets round_holes courses holes clubs club_types club_sets club_set_type_selections round_altitude_readings swing_events client_events user_test_state course_hole_picks; do
    check "a user reads $t" "$(status "$(call "$A_TOKEN" "$U/rest/v1/$t?limit=1")")" 200
done
finish
