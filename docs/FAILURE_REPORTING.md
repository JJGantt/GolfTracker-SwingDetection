# Failure reporting

Every failure the apps record reaches the ops responder, the incident system that runs beside
StrokeSaver (`JJGantt/health`, `responder/README.md`). An incident there starts an agent that
investigates. Nothing in this repo holds the responder's credential; it lives in this project's vault.

```
app ── ClientEventLogger ──> ClientEventOutbox ──upsert──> client_events
                                                             │ AFTER INSERT trigger (failure rows only)
                                                             ▼
                                    ops.send_coalesced ──pg_net──> ops-responder /error
                                             │                          ▲
                                       ops.forwards ── ops.settle ──────┘ resend what did not arrive
```

## In the app: write the failure as a row

A failure is reported by writing it to `client_events`, never by `dprint` alone (`dprint` prints only
in debug builds). A row is a failure when either:

- it is logged with `level: .error` (`ClientEventLogger.log("x", level: .error, detail: …)`), stored
  as `client_events.level = 'error'`, or
- its event name ends in `failed`, `error`, `crashed` or `broken` (case-insensitive:
  `swing.upload.raw.failed`, `blob.serverCache.fetchError`, `app.crashed`, `sdk.error`).

So a new `*.failed` row is reported with nothing else to change. Use `.error` for a failure whose name
says something else (`detectorConfig.rejected`, `stroke.record.noClub`). Put what went wrong in
`detail.error` (`ClientEventLogger.describe(error)`): the report's message is the device, the event and
`detail.error` (else `detail.message`, else `detail.reason`), cut at `UserInfo=` so one NSURLError is one
incident rather than one per request.

A failure that a retry or a fallback already handles is still a row, but not a failure row: an event
name that does not end in a failure word, at the default level. A `SupabaseSync` write that did not
land is `supabaseSync.write.retrying` on every attempt (table, kind, attempt, `retryInS`, error) and
`supabaseSync.write.recovered` once it lands. What the retry cannot fix is the error: a write the
server refuses (`supabaseSync.write.rejected`, by the same `WriteRetry` rule as the outbox below).
`SupabaseSync` writes are never given up on; a queue still failing once the backoff reaches its
5-minute cap is the error `supabaseSync.write.stuck` (attempts, `oldestAgeS`, last error), on the 7th
failed attempt and each time the count doubles after it, until a write lands.

WatchConnectivity works the same way. A live `sendMessage` that fails is `wc.liveSend.fellBack`
(`kind`, error), not a failure, because the application context written beside it or the fallback it
runs (`transferUserInfo` for relayed round rows) carries it. What nothing resends is an error:
`wc.fileTransfer.failed` and `wc.userInfoTransfer.failed` (from the `didFinish` delegate callbacks),
`wc.context.update.failed`, and `wc.holeDetectionFile.read.failed` for a received file the watch
cannot read.

`sdk.error` rows are the Supabase SDK's own error log (`ForwardingSupabaseLogger`), which includes every
failed HTTP request. The logger's own requests to `client_events` are left out of it: the outbox keeps
those rows and reports a refusal itself. So is the transport failure of a queued `SupabaseSync` write
(`SupabaseSync.sendingQueuedWrite`, a task-local set while one is in flight), which that write's own
`retrying` row records; an auth refresh failing inside such a request is left out with it.
The SDK's "Failed to retrieve session: errSecItemNotFound" (an empty keychain, logged on every auth
call while signed out) is written as `auth.noStoredSession`, which is not a failure: signed out is a
state, and what it stops reports itself (`watchAuth.setSession.failed`, `testmode.bootstrap.bail.noAuth`).
The rule is `SDKLogEvent`; any other keychain error is still `sdk.error`.

The watch's swing uploads wait in `UploadOutbox`. Each ends as `<name>.ok`, `<name>.alreadyStored` (the
server has it from an attempt whose answer was lost) or `<name>.failed` (refused outright, dropped). A
queue still failing at the backoff's cap is `swing.upload.stuck`, one over its size limit is
`swing.upload.dropped`. The path samples behind the height map work the same way:
`altitude.flush.retrying`, then `altitude.flush.stuck`.

Sensors and messages that go quiet report themselves: `rawAccel.noSource` (no 800 Hz accelerometer to
open), `rawAccel.stream.restart.failed` (the stream is still silent at its fourth restart),
`location.update.failed` (Core Location's own errors), `wc.payload.decode.failed` (a message or context
entry from the other device this build cannot read) and `elevation.resolve.failed` (the course re-solve
answered anything but success or 422, which means too little data to solve yet).

Crashes are `app.crashed` at the next launch (an uncaught exception, or on the phone MetricKit's
report), `app.endedMidRound` when it ended while recording a round (with its last
memory, processor share, heat and whether it was on screen: `RecordingVitals`, saved every 30 s),
`app.endedInFront` when it ended on screen outside a round and left no record, and `app.hung`
(phone only) for a frozen screen (`CrashReporter`).

## The outbox: nothing lost to a dead network

`ClientEventOutbox` (`GolfTracker/Services/ClientEventLogger.swift`) holds every row until Supabase has
accepted it:

- one batch (up to 500 rows) in flight; rows leave only once the upsert returns;
- each row has a client-made `id` and is sent with ignore-duplicates, so a batch resent after a lost
  answer is neither stored nor reported twice;
- a failed send backs off (`WriteRetry`: 5 s doubling to 5 min, reset by a success) and is tried
  again at that moment, when
  `NWPathMonitor` sees the network return, and when the app comes to the front
  (`ClientEventLogger.flush()` from each app's `scenePhase`);
- while anything waits, the outbox is saved to Application Support (`client_events_outbox.json`) and
  read back at launch;
- without a signed-in user nothing is sent; rows are stamped with the user when they go. A watch
  that never gets a session (its `watchAuth.setSession.failed`) holds its rows until it does;
- capped at 2,000 rows, oldest dropped, the count sent as `clientEvents.outbox.dropped`.

Its own failures are error rows: a batch the server refuses outright (`WriteRetry.isPermanent`, a
schema or policy error, or `WriteRetry.isRefused`, a 4xx with no PostgREST body) is dropped and replaced by `clientEvents.write.rejected`; an outbox that cannot
be saved logs `clientEvents.outbox.saveFailed`.

## In the database: migration 00060

- **The trigger.** `client_events_report`, AFTER INSERT, fires only for failure rows (the rule above,
  written inline in its `WHEN`) and runs `ops.client_event_trigger` (security definer). The report is
  `{machine: 'client', service: 'strokesaver:<device>', message, at: occurred_at, context}`, the context
  carrying the event, build, detail (clipped), user id and row id.
- **Coalescing** (`ops.recent`). The same report (by fingerprint: kind, service, message with digits
  removed) within 30 s is held and counted; the run goes out as one report with `count` and
  `(xN more in Ms)` when it next comes round or from `ops.settle`. A round with no signal drains
  thousands of identical network errors at once.
- **Delivery is checked** (`ops.forwards`, `ops.settle`). Every request is kept with its pg_net id.
  `ops.settle` (after every failure row, and every 5 minutes from the heartbeat below) reads the answer
  from `net._http_response`: 2xx marks it delivered; a failure, or no answer within an hour, sends it
  again (up to 20 times) and reports that resend as `supabase/strokesaver-postgres` "failure report did
  not reach the responder", coalesced like any other report. Delivered rows are pruned after 7 days.
- **The heartbeat.** pg_cron `ops-heartbeat` beats `supabase/strokesaver-postgres` every 5 minutes
  (`every_s` 300, `info.pending_forwards`), sent from inside Postgres, so a dead database, a dropped
  pg_net or a wrong token shows as silence at the responder. `cron-history-trim` keeps
  `cron.job_run_details` to two days.
- **The token** is the vault secret `ops_token`, the same one the status hub uses to report. It is
  written from Jared's machines by `health/responder/bin/setup-fly.sh`, which also rotates it.
  `ops.auth_headers()` reads it.
- **Kept off the API.** The `ops` schema is not exposed and grants nothing to `anon` or
  `authenticated`; `client_events.level` accepts only `null` or `'error'`.

## Testing without opening an incident

A failure row whose `detail` has `ops_dry` goes through the same trigger, coalescing and delivery
checks, but is sent as an authenticated `GET /tally` (read-only) instead of `POST /error`: it proves
pg_net, the vault token and the network path, and opens nothing. A resend of a dry report is reported
dry too. `supabase/tests/client_events_report.sh` exercises all of it with a throwaway user. Never
insert a failure row without `ops_dry` to test: it opens a real incident.

## Reading a report

An incident names `client_events` in its context. Read the rows around it with the service-role key
(`supabase projects api-keys --project-ref oumnicnvayqrbfbljgyl`) or `supabase db query --linked` from
this repo: `select * from client_events where user_id = '<user_id>' and occurred_at between … order by
occurred_at`. `ops.forwards` shows what was sent and what the responder answered.
