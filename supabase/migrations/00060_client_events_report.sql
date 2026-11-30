-- Every failure the apps write to client_events reaches the ops responder (Jared's incident system,
-- health/responder/README.md in his health repo). Nothing in this public repo holds its credential: the
-- token is the vault secret `ops_token`, written from his machines by the health repo's
-- responder/bin/setup-fly.sh, the same token the status hub uses to report.
--
-- The path is event-driven: an AFTER INSERT trigger posts each failure row with pg_net the moment it is
-- written. A row is a failure when the app marks it (`level = 'error'`, ClientEventLogger's `.error`) or
-- when its event name says so (ends in failed / error / crashed / broken), so a new failure the apps log
-- is reported without anything here naming it.
--
-- docs/FAILURE_REPORTING.md is the whole design: coalescing, delivery checks, the dry path, the heartbeat.

create extension if not exists pg_net;

alter table public.client_events add column if not exists level text;
alter table public.client_events add column if not exists build text;
alter table public.client_events drop constraint if exists client_events_level_check;
alter table public.client_events add constraint client_events_level_check check (level is null or level = 'error');

-- Kept out of the API: no grants to anon or authenticated, and `ops` is not an exposed schema.
create schema if not exists ops;
revoke all on schema ops from public, anon, authenticated;

-- The responder's address and token. One place, so a test or a rotation changes one thing.
create or replace function ops.responder_url() returns text language sql immutable
as $$ select 'https://ops-responder.fly.dev' $$;

create or replace function ops.auth_headers() returns jsonb language sql stable security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'Content-Type', 'application/json',
    'Authorization', 'Bearer ' || coalesce((select decrypted_secret from vault.decrypted_secrets where name = 'ops_token'), ''))
$$;

-- Every request sent to the responder, kept until its answer is seen, so one that never arrived is sent
-- again (ops.settle). `kind`: 'error' (a failure row), 'meta' (this path reporting its own delivery
-- failure), 'dry' (a test row: sent to the responder's authenticated read-only /tally instead of /error,
-- which proves the network path and the token without opening an incident).
create table if not exists ops.forwards (
  id bigserial primary key,
  kind text not null check (kind in ('error', 'meta', 'dry')),
  body jsonb not null,
  request_id bigint,
  attempts int not null default 1,
  sent_at timestamptz not null default now(),
  delivered_at timestamptz,
  status int,
  last_error text,
  gave_up_at timestamptz
);
create index if not exists forwards_pending on ops.forwards (sent_at) where delivered_at is null and gave_up_at is null;

-- The same failure repeated inside 30 seconds is sent once, and the repeats go out as one report with a
-- count when it next comes round (the same rule as the responder's own reporters). A round with no
-- signal writes thousands of identical network errors when the outbox drains.
create table if not exists ops.recent (
  fp text primary key,
  sent_at timestamptz not null,
  held int not null default 0,
  held_last timestamptz,
  body jsonb not null,
  kind text not null
);

create or replace function ops.post(p_kind text, p_body jsonb) returns bigint language plpgsql security definer
set search_path = ''
as $$
begin
  if p_kind = 'dry' then
    return net.http_get(url := ops.responder_url() || '/tally', headers := ops.auth_headers(), timeout_milliseconds := 10000);
  end if;
  return net.http_post(url := ops.responder_url() || '/error', body := p_body, headers := ops.auth_headers(), timeout_milliseconds := 10000);
end $$;

create or replace function ops.forward(p_kind text, p_body jsonb) returns void language plpgsql security definer
set search_path = ''
as $$
begin
  insert into ops.forwards (kind, body, request_id) values (p_kind, p_body, ops.post(p_kind, p_body));
end $$;

-- The report for one failure row, as the responder's POST /error takes it.
create or replace function ops.client_event_report(e public.client_events) returns jsonb language sql stable
set search_path = ''
as $$
  with why as (
    select left(regexp_replace(coalesce(e.detail->>'error', e.detail->>'message', e.detail->>'reason', ''),
                               '\s*UserInfo=.*$', ''), 200) as t
  )
  select jsonb_build_object(
    'machine', 'client',
    'service', 'strokesaver:' || e.device,
    'message', 'strokesaver ' || e.device || ' ' || e.event || case when why.t <> '' then ': ' || why.t else '' end,
    'at', e.occurred_at,
    'context', jsonb_strip_nulls(jsonb_build_object(
      'event', e.event,
      'build', e.build,
      'detail', left(coalesce(e.detail::text, ''), 2000),
      'user_id', e.user_id,
      'row', e.id,
      'look', 'StrokeSaver Supabase project oumnicnvayqrbfbljgyl, table client_events, that user_id around that time '
              || '(GolfTracker-SwingDetection docs/FAILURE_REPORTING.md)')))
  from why
$$;

-- Send one report, or hold it as a repeat of the last one with its fingerprint. A held run goes out with
-- the next report of the same fingerprint, or from ops.settle once the window has passed.
create or replace function ops.send_coalesced(p_kind text, p_body jsonb) returns void language plpgsql security definer
set search_path = ''
as $$
declare
  v_fp text := p_kind || '|' || (p_body->>'service') || '|' || left(regexp_replace(split_part(p_body->>'message', E'\n', 1), '[0-9]+', 'N', 'g'), 200);
  r ops.recent;
begin
  select * into r from ops.recent where fp = v_fp for update;
  if found and now() - r.sent_at < interval '30 seconds' then
    update ops.recent set held = held + 1, held_last = coalesce((p_body->>'at')::timestamptz, now()) where fp = v_fp;
    return;
  end if;
  if found and r.held > 0 then perform ops.forward(r.kind, ops.tail(r)); end if;
  insert into ops.recent (fp, sent_at, held, held_last, body, kind) values (v_fp, now(), 0, null, p_body, p_kind)
  on conflict (fp) do update set sent_at = now(), held = 0, held_last = null, body = excluded.body, kind = excluded.kind;
  perform ops.forward(p_kind, p_body);
end $$;

create or replace function ops.tail(r ops.recent) returns jsonb language sql immutable
as $$
  select r.body || jsonb_build_object(
    'message', (r.body->>'message') || ' (x' || r.held || ' more in '
               || greatest(0, round(extract(epoch from (r.held_last - (r.body->>'at')::timestamptz))))::int || 's)',
    'count', r.held,
    'at', r.held_last)
$$;

create or replace function ops.client_event_trigger() returns trigger language plpgsql security definer
set search_path = ''
as $$
begin
  perform ops.send_coalesced(case when new.detail ? 'ops_dry' then 'dry' else 'error' end, ops.client_event_report(new));
  perform ops.settle();
  return null;
end $$;

drop trigger if exists client_events_report on public.client_events;
create trigger client_events_report after insert on public.client_events
  -- Inline rather than a function: a function in WHEN is checked for EXECUTE as the inserting user.
  for each row when (new.level = 'error' or new.event ~* '(failed|error|crashed|broken)$')
  execute function ops.client_event_trigger();

-- Check what was sent against the answers pg_net recorded (net._http_response, kept 6 hours), resend what
-- did not arrive, and send held repeats whose window has passed. Runs after every failure row and from the
-- heartbeat below, so a report that failed is retried within minutes even when no further failure comes.
-- A resend is itself reported ('meta'), because a report that did not arrive is a failure of this path.
create or replace function ops.settle() returns void language plpgsql security definer
set search_path = ''
as $$
declare
  f ops.forwards;
  resp record;
  why text;
  r ops.recent;
begin
  for f in select * from ops.forwards
           where delivered_at is null and gave_up_at is null and sent_at < now() - interval '20 seconds'
           order by id for update skip locked loop
    select status_code, error_msg, timed_out into resp from net._http_response where id = f.request_id;
    if found and resp.status_code between 200 and 299 then
      update ops.forwards set delivered_at = now(), status = resp.status_code where id = f.id;
      continue;
    end if;
    -- No answer yet: still in flight unless it has been an hour (the answer was lost, or pg_net is down).
    if not found and f.sent_at > now() - interval '1 hour' then continue; end if;
    why := case when not found then 'no answer recorded'
                when resp.timed_out then 'timed out'
                when resp.status_code is not null then 'HTTP ' || resp.status_code
                else coalesce(resp.error_msg, 'failed') end;
    if f.attempts >= 20 then
      update ops.forwards set gave_up_at = now(), status = resp.status_code, last_error = why where id = f.id;
      continue;
    end if;
    update ops.forwards set request_id = ops.post(f.kind, f.body), attempts = attempts + 1, sent_at = now(),
                            status = resp.status_code, last_error = why
     where id = f.id;
    -- Not for a report that is itself one of these, so a dead path does not breed reports about reports.
    -- A test row's resend is reported dry, like the row.
    if not coalesce(f.body->'context' ? 'forward', false) then
      perform ops.send_coalesced(case when f.kind = 'dry' then 'dry' else 'meta' end, jsonb_build_object(
        'machine', 'supabase', 'service', 'strokesaver-postgres',
        'message', 'StrokeSaver failure report did not reach the responder and was sent again: ' || why,
        'context', jsonb_build_object('forward', f.id, 'attempts', f.attempts + 1, 'kind', f.kind,
                                      'look', 'ops.forwards in StrokeSaver Supabase project oumnicnvayqrbfbljgyl')));
    end if;
  end loop;

  for r in select * from ops.recent where held > 0 and sent_at < now() - interval '30 seconds' for update skip locked loop
    perform ops.forward(r.kind, ops.tail(r));
    update ops.recent set held = 0, held_last = null where fp = r.fp;
  end loop;

  delete from ops.forwards where coalesce(delivered_at, gave_up_at) < now() - interval '7 days';
  delete from ops.recent where sent_at < now() - interval '1 day' and held = 0;
end $$;

revoke all on all functions in schema ops from public, anon, authenticated;

-- This database's own heartbeat to the responder, every 5 minutes, sent from inside Postgres: its silence
-- is how a dead database, a dropped pg_net or a revoked token shows. The same pass settles the forwards
-- above, as the slow backstop behind the trigger.
select cron.unschedule('ops-heartbeat') where exists (select 1 from cron.job where jobname = 'ops-heartbeat');
select cron.schedule('ops-heartbeat', '*/5 * * * *', $$
  select ops.settle();
  select net.http_post(
    url := ops.responder_url() || '/beat',
    headers := ops.auth_headers(),
    body := jsonb_build_object('machine', 'supabase', 'service', 'strokesaver-postgres', 'every_s', 300,
      'info', jsonb_build_object('pending_forwards',
        (select count(*) from ops.forwards where delivered_at is null and gave_up_at is null))));
$$);

-- pg_cron records every run; nothing reads them.
select cron.unschedule('cron-history-trim') where exists (select 1 from cron.job where jobname = 'cron-history-trim');
select cron.schedule('cron-history-trim', '17 4 * * *', $$
  delete from cron.job_run_details where end_time < now() - interval '2 days'
$$);
