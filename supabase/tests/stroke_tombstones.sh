#!/usr/bin/env bash
# A deleted stroke can never come back (migration 00061): an insert or upsert of a deleted stroke's id
# is skipped and still answers success, a stroke the user never deleted inserts normally, and deleting
# the round takes its tombstones with it. Runs against the live project with throwaway users (lib.sh).
#
#   supabase/tests/stroke_tombstones.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"

new_id() { uuidgen | tr 'A-Z' 'a-z'; }
COURSE=$(new_id); ROUND=$(new_id); S1=$(new_id); S2=$(new_id)
call "$A_TOKEN" -X POST "$U/rest/v1/courses" -H 'Prefer: return=minimal' -d "{\"id\":\"$COURSE\",\"name\":\"$TAG\"}" >/dev/null
call "$A_TOKEN" -X POST "$U/rest/v1/rounds" -H 'Prefer: return=minimal' \
    -d "{\"id\":\"$ROUND\",\"user_id\":\"$A_ID\",\"course_id\":\"$COURSE\",\"course_name\":\"t\",\"date\":\"2026-12-16T00:00:00Z\"}" >/dev/null
stroke() { # stroke <id> <number>: the stroke as the app upserts it
    echo "{\"id\":\"$1\",\"round_id\":\"$ROUND\",\"hole_number\":1,\"stroke_number\":$2,\"latitude\":30,\"longitude\":-81,\"club_id\":\"$(new_id)\",\"timestamp\":\"2026-12-16T15:00:00Z\"}"; }
upsert() { call "$A_TOKEN" -X POST "$U/rest/v1/strokes" -H 'Prefer: resolution=merge-duplicates,return=minimal' -d "$1"; }
count() { admin "$U/rest/v1/strokes?round_id=eq.$ROUND&select=id" | jq length; }

check "a new stroke inserts" "$(status "$(upsert "$(stroke "$S1" 1)")") $(count)" "201 1"
check "it is deleted" "$(status "$(call "$A_TOKEN" -X DELETE "$U/rest/v1/strokes?id=eq.$S1")") $(count)" "204 0"
check "the retried insert of the deleted stroke succeeds and adds nothing" \
    "$(status "$(upsert "$(stroke "$S1" 1)")") $(count)" "201 0"
check "another stroke with the same number still inserts" "$(status "$(upsert "$(stroke "$S2" 1)")") $(count)" "201 1"
check "the user cannot read the tombstones" "$(body "$(call "$A_TOKEN" "$U/rest/v1/deleted_strokes?select=id")" | jq 'if type=="array" then length else "refused" end')" '"refused"'
check "the round has one tombstone" "$(admin "$U/rest/v1/deleted_strokes?round_id=eq.$ROUND&select=id" | jq length)" 1

call "$A_TOKEN" -X DELETE "$U/rest/v1/rounds?id=eq.$ROUND" >/dev/null
check "deleting the round removes its strokes and tombstones" \
    "$(count) $(admin "$U/rest/v1/deleted_strokes?round_id=eq.$ROUND&select=id" | jq length)" "0 0"
call "$A_TOKEN" -X DELETE "$U/rest/v1/courses?id=eq.$COURSE" >/dev/null

finish
