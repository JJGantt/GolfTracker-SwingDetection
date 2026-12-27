#!/usr/bin/env bash
# What each kind of user may do with playgroups, their members' rounds, names
# and the live-position channel (migration 00062), asserted against the live
# project with throwaway users (lib.sh). A hosts, B joins, C is a stranger.
#
#   supabase/tests/playgroups_rls.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
# json <key> <value> ...: an object. Never written inline: bash 3.2 brace-expands
# a {a,b} inside a nested $(...). Numbers stay numbers.
json() { python3 -c 'import json,sys
a=sys.argv[1:]
def v(x):
    for t in (int, float):
        try: return t(x)
        except ValueError: pass
    return x
print(json.dumps({k:v(x) for k,x in zip(a[::2],a[1::2])}))' "$@"; }
new_id() { uuidgen | tr 'A-Z' 'a-z'; }
count() { body "$(call "$1" "$U/rest/v1/$2")" | jq 'if type == "array" then length else "error" end'; }
post() { status "$(call "$1" -X POST "$U/rest/v1/$2" -d "$3")"; }
patch() { status "$(call "$1" -X PATCH "$U/rest/v1/$2" -d "$3")"; }

COURSE=$(new_id); TEMP_COURSES+=("$COURSE")
admin -X POST "$U/rest/v1/courses" -d "$(json id "$COURSE" name 'rls test' created_by "$A_ID")" >/dev/null
round() { # round <token> <user id>: a round with one hole, stroke and target; prints its id
    local r; r=$(new_id)
    call "$1" -X POST "$U/rest/v1/rounds" -d "$(json id "$r" user_id "$2" course_id "$COURSE" course_name 'rls test' date '2026-01-01T00:00:00Z')" >/dev/null
    call "$1" -X POST "$U/rest/v1/round_holes" -d "$(json id "$(new_id)" round_id "$r" number '1')" >/dev/null
    call "$1" -X POST "$U/rest/v1/strokes" -d "$(json id "$(new_id)" round_id "$r" hole_number '1' stroke_number '1' latitude '30' longitude '-81' club_id "$(new_id)" timestamp '2026-01-01T00:00:00Z')" >/dev/null
    call "$1" -X POST "$U/rest/v1/targets" -d "$(json id "$(new_id)" round_id "$r" hole_number '1' latitude '30' longitude '-81')" >/dev/null
    echo "$r"
}
A_ROUND=$(round "$A_TOKEN" "$A_ID"); B_ROUND=$(round "$B_TOKEN" "$B_ID")
sees() { # sees <token> <round id>: rounds, holes, strokes, targets visible
    echo "$(count "$1" "rounds?id=eq.$2&select=id") $(count "$1" "round_holes?round_id=eq.$2&select=id") $(count "$1" "strokes?round_id=eq.$2&select=id") $(count "$1" "targets?round_id=eq.$2&select=id")"
}
check "a player sees all of their own round" "$(sees "$A_TOKEN" "$A_ROUND")" "1 1 1 1"
check "and none of a stranger's" "$(sees "$B_TOKEN" "$A_ROUND")" "0 0 0 0"

echo "-- hosting and finding"
PG=$(new_id)
check "a player hosts a group" "$(post "$A_TOKEN" playgroups "$(json id "$PG" host_id "$A_ID" course_name 'rls test' host_lat '12.5' host_lon '-140.5')")" 201
check "and joins it with their round" "$(post "$A_TOKEN" playgroup_members "$(json playgroup_id "$PG" user_id "$A_ID" round_id "$A_ROUND")")" 201
near() { body "$(call "$1" -X POST "$U/rest/v1/rpc/nearby_playgroups" -d "$(json p_lat "$2" p_lon "$3")")"; }
check "someone standing there finds it" "$(near "$B_TOKEN" 12.5005 -140.5 | jq -c 'map(.id)')" "[\"$PG\"]"
check "without the host's position" "$(near "$B_TOKEN" 12.5005 -140.5 | jq '.[0] | has("host_lat")')" false
check "someone 200 m away does not" "$(near "$B_TOKEN" 12.5018 -140.5)" "[]"
check "nor does the host, already in it" "$(near "$A_TOKEN" 12.5 -140.5)" "[]"
check "the table shows a stranger no open groups" "$(count "$B_TOKEN" "playgroups?select=id")" 0

echo "-- joining"
check "a stranger cannot add themselves" "$(post "$B_TOKEN" playgroup_members "$(json playgroup_id "$PG" user_id "$B_ID")")" 403
check "a host cannot add someone who has not asked" "$(post "$A_TOKEN" playgroup_members "$(json playgroup_id "$PG" user_id "$C_ID")")" 403
check "a player asks to join" "$(status "$(call "$B_TOKEN" -X POST "$U/rest/v1/playgroup_join_requests?on_conflict=playgroup_id,requester_id" -H 'Prefer: resolution=merge-duplicates' -d "$(json playgroup_id "$PG" requester_id "$B_ID")")")" 201
check "the host sees the request" "$(count "$A_TOKEN" "playgroup_join_requests?playgroup_id=eq.$PG&status=eq.pending")" 1
patch "$A_TOKEN" "playgroup_join_requests?playgroup_id=eq.$PG" "$(json requester_id "$C_ID")" >/dev/null
check "a host cannot rewrite who asked" "$(admin "$U/rest/v1/playgroup_join_requests?playgroup_id=eq.$PG&select=requester_id" | jq -r '.[0].requester_id')" "$B_ID"
check "a host cannot set the new player's round" "$(post "$A_TOKEN" playgroup_members "$(json playgroup_id "$PG" user_id "$B_ID" round_id "$B_ROUND")")" 403
check "the host accepts" "$(post "$A_TOKEN" playgroup_members "$(json playgroup_id "$PG" user_id "$B_ID")")" 201
check "and marks the request accepted" "$(patch "$A_TOKEN" "playgroup_join_requests?playgroup_id=eq.$PG" "$(json status 'accepted')")" 204
check "the new player attaches their own round" "$(patch "$B_TOKEN" "playgroup_members?playgroup_id=eq.$PG&user_id=eq.$B_ID" "$(json round_id "$B_ROUND")")" 204

echo "-- sharing"
check "each member sees the other's whole round" "$(sees "$A_TOKEN" "$B_ROUND") / $(sees "$B_TOKEN" "$A_ROUND")" "1 1 1 1 / 1 1 1 1"
check "a stranger sees neither" "$(sees "$C_TOKEN" "$A_ROUND") / $(sees "$C_TOKEN" "$B_ROUND")" "0 0 0 0 / 0 0 0 0"
r=$(call "$B_TOKEN" -X PATCH "$U/rest/v1/strokes?round_id=eq.$A_ROUND" -H 'Prefer: return=representation' -d "$(json hole_number '2')")
check "a member cannot change another's strokes" "$(body "$r")" "[]"
r=$(call "$A_TOKEN" -X PATCH "$U/rest/v1/playgroup_members?user_id=eq.$B_ID" -H 'Prefer: return=representation' -d "$(json color 'x')")
check "a host cannot change another member's row" "$(body "$r")" "[]"
check "a member cannot move their row to another group" "$(patch "$B_TOKEN" "playgroup_members?user_id=eq.$B_ID" "$(json playgroup_id "$(new_id)")")" 403
C_PG=$(new_id)
post "$C_TOKEN" playgroups "$(json id "$C_PG" host_id "$C_ID" course_name 'rls test')" >/dev/null
post "$C_TOKEN" playgroup_members "$(json playgroup_id "$C_PG" user_id "$C_ID" round_id "$A_ROUND")" >/dev/null
check "naming someone else's round in your own row shows you nothing" "$(sees "$C_TOKEN" "$A_ROUND")" "0 0 0 0"

echo "-- names"
for u in "$A_TOKEN $A_ID" "$B_TOKEN $B_ID"; do set -- $u; post "$1" profiles "$(json user_id "$2" first_name 'T')" >/dev/null; done
check "members see each other's names" "$(count "$B_TOKEN" "profiles?user_id=eq.$A_ID") $(count "$A_TOKEN" "profiles?user_id=eq.$B_ID")" "1 1"
check "a stranger does not see a member's" "$(count "$C_TOKEN" "profiles?user_id=eq.$B_ID")" 0

echo "-- live positions"
join() { REF=$REF PK=$PK TOKEN=$1 TOPIC=$2 node "$(dirname "$0")/join_private_channel.mjs"; }
check "a member joins the live channel" "$(join "$B_TOKEN" "playgroup:$PG")" ok
check "a stranger is refused" "$(join "$C_TOKEN" "playgroup:$PG")" refused

echo "-- afterwards"
check "the host closes the group" "$(patch "$A_TOKEN" "playgroups?id=eq.$PG" "$(json status 'closed')")" 204
check "and members stop seeing each other's rounds" "$(sees "$A_TOKEN" "$B_ROUND") / $(sees "$B_TOKEN" "$A_ROUND")" "0 0 0 0 / 0 0 0 0"
check "the live channel closes to them" "$(join "$B_TOKEN" "playgroup:$PG")" refused
finish
