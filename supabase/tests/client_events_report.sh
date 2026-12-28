#!/usr/bin/env bash
# Which client_events rows reach the ops responder, and how (migration 00060,
# docs/FAILURE_REPORTING.md). Every failure row here carries `ops_dry`, so the
# trigger sends it to the responder's authenticated read-only /tally instead
# of /error: the real trigger, pg_net, vault token and network path, and no
# incident. Needs the linked supabase CLI for the `ops` schema, which the API
# does not expose.
set -euo pipefail
cd "$(dirname "$0")"
source ./lib.sh

sql() { (cd ../.. && supabase db query --linked "$1" 2>/dev/null) | jq -c '.rows'; }
forwards() { # forwards <user id>: the reports sent for that user's rows, oldest first
    sql "select kind, body->>'service' as service, body->>'message' as message, (body->>'count')::int as count,
                attempts, status, last_error, body->'context'->>'build' as build
           from ops.forwards where body->'context'->>'user_id' = '$1' order by id"; }

cleanup_ops() {
    sql "delete from ops.forwards where body->'context'->>'user_id' = '$A_ID'
            or (body->'context'->>'forward')::bigint in (select id from ops.forwards where body->'context'->>'user_id' = '$A_ID');
         delete from ops.recent where body->'context'->>'user_id' = '$A_ID' or fp like 'dry|strokesaver-postgres|%'" >/dev/null || true
    cleanup
}
trap cleanup_ops EXIT

row() { # row <event> <extra json fields>: one client_events row from A, as the app sends it
    local id; id=$(uuidgen | tr 'A-Z' 'a-z')
    echo "{\"id\":\"$id\",\"user_id\":\"$A_ID\",\"device\":\"watch\",\"event\":\"$1\",\"occurred_at\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\"${2:+,$2}}"
}
upsert() { call "$A_TOKEN" -X POST "$U/rest/v1/client_events?on_conflict=id" \
    -H 'Prefer: resolution=ignore-duplicates,return=minimal' -d "$1"; }

r=$(upsert "[$(row "opstest.lifecycle")]")
check "a plain row is stored" "$(status "$r")" "201"
check "a plain row is not reported" "$(forwards "$A_ID")" "[]"

r=$(upsert "[$(row "opstest.marked" '"level":"error","build":"77","detail":{"ops_dry":true,"error":"Code=-1009 \"offline\" UserInfo={x=1}"}')]")
check "a row marked error is stored" "$(status "$r")" "201"
f=$(forwards "$A_ID")
check "a row marked error is reported" "$(echo "$f" | jq length)" "1"
check "it is reported dry" "$(echo "$f" | jq -r '.[0].kind')" "dry"
check "service names the app and the device" "$(echo "$f" | jq -r '.[0].service')" "strokesaver:watch"
check "message carries the event and the error, without UserInfo" "$(echo "$f" | jq -r '.[0].message')" \
    'strokesaver watch opstest.marked: Code=-1009 "offline"'
check "context carries the build" "$(echo "$f" | jq -r '.[0].build')" "77"

DUP=$(row "opstest.named.failed" '"detail":{"ops_dry":true}')
upsert "[$DUP]" >/dev/null
check "a row whose name says failed is reported" "$(forwards "$A_ID" | jq length)" "2"
r=$(upsert "[$DUP]")
check "the same row sent again is accepted" "$(status "$r")" "201"
check "the same row sent again is not reported again" "$(forwards "$A_ID" | jq length)" "2"

upsert "[$(row "opstest.burst.failed" '"detail":{"ops_dry":true}'),$(row "opstest.burst.failed" '"detail":{"ops_dry":true}'),$(row "opstest.burst.failed" '"detail":{"ops_dry":true}')]" >/dev/null
check "a burst of one failure is sent once" "$(forwards "$A_ID" | jq '[.[] | select(.message | test("burst"))] | length')" "1"
check "its repeats are held" \
    "$(sql "select held from ops.recent where body->'context'->>'user_id' = '$A_ID' and body->>'message' like '%burst%'" | jq '.[0].held')" "2"

# What the app knew goes whole beside the context, and is not in the clipped detail.
sent_body() { sql "select body from ops.forwards where body->'context'->>'user_id' = '$A_ID' and body->'context'->>'event' = '$1' order by id" | jq -c '.[].body'; }
KNOWN='"detail":{"ops_dry":true,"error":"lost","diagnostic":{"kind":"error","at":"'$(printf 'x%.0s' $(seq 5000))'"}}'
upsert "[$(row "opstest.known.failed" "$KNOWN")]" >/dev/null
check "a failure's diagnostic is not cut" "$(sent_body opstest.known.failed | jq '.diagnostic.at | length')" "5000"
check "the detail beside it is the rest" "$(sent_body opstest.known.failed | jq -r '.context.detail | fromjson | keys | join(",")')" "error,ops_dry"
check "it is not called trusted" "$(sent_body opstest.known.failed | jq 'has("trusted")')" "false"
CRASH='"detail":{"ops_dry":true,"error":"signal 5","diagnostic":{"kind":"crash","signal":5}}'
upsert "[$(row "opstest.crashed" "$CRASH"),$(row "opstest.crashed" "$CRASH")]" >/dev/null
check "two crashes with one message are two reports" "$(sent_body opstest.crashed | jq -s length)" "2"
upsert "[$(for _ in 1 2 3 4 5 6; do row "opstest.crashed" "$CRASH"; echo ,; done | sed '$d')]" >/dev/null
check "a flood of them is held after 5" "$(sent_body opstest.crashed | jq -s length)" "6"
# Asked of the function alone: a row with no object in `detail` cannot say `ops_dry`, so writing one would be a real report.
check "a detail that is not an object still makes a report" \
    "$(sql "select ops.client_event_report(jsonb_populate_record(null::client_events, '{\"device\":\"watch\",\"event\":\"odd.failed\",\"detail\":\"words\"}')) as r" | jq -r '.[0].r.message')" \
    "strokesaver watch odd.failed"

r=$(upsert "[$(row "opstest.bad" '"level":"bogus"')]")
check "an unknown level is refused" "$(status "$r")" "400"

# A report whose answer never came is sent again, and that resend is itself reported.
LOST=$(sql "insert into ops.forwards (kind, body, request_id, sent_at)
              values ('dry', jsonb_build_object('machine','client','service','strokesaver:watch','message','opstest lost',
                        'context', jsonb_build_object('user_id','$A_ID')), -1, now() - interval '2 hours') returning id" | jq '.[0].id')

echo "waiting for the responder's answers..."
# Twice: the first pass sends the held repeats, the second sees their answer.
sleep 35; sql "select ops.settle()" >/dev/null
sleep 25; sql "select ops.settle()" >/dev/null
f=$(forwards "$A_ID")
check "every report reached the responder" "$(echo "$f" | jq '[.[] | select(.message != "opstest lost") | select(.status == null and .attempts == 1)] | length')" "0"
check "held repeats went out as one count" "$(echo "$f" | jq -c '[.[] | select(.count != null) | .count]')" "[2,2]"
check "the lost report was sent again" \
    "$(sql "select attempts, last_error from ops.forwards where id = $LOST" | jq -c '.[0]')" '{"attempts":2,"last_error":"no answer recorded"}'
check "the resend was reported" \
    "$(sql "select count(*) as n from ops.forwards where (body->'context'->>'forward')::bigint = $LOST and kind = 'dry'" | jq '.[0].n')" "1"
check "answers were 200" "$(echo "$f" | jq -c '[.[] | select(.status != null) | .status] | unique')" "[200]"

finish
