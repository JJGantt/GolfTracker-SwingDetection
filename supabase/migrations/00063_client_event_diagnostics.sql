-- A failure row's `detail.diagnostic` (the app's CrashReport: a crash's threads, or a failure's errors, place and
-- last steps) goes to the responder whole, beside the context, instead of inside `detail`, which is cut to 2,000
-- characters. Any signed-in user can write such a row, so it goes untrusted: the responder rebuilds it field by field.

create or replace function ops.client_event_report(e public.client_events) returns jsonb language sql stable
set search_path = ''
as $$
  with why as (
    select left(regexp_replace(coalesce(e.detail->>'error', e.detail->>'message', e.detail->>'reason', ''),
                               '\s*UserInfo=.*$', ''), 200) as t,
           case when jsonb_typeof(e.detail) = 'object' then e.detail - 'diagnostic' else e.detail end as detail,
           case when jsonb_typeof(e.detail->'diagnostic') = 'object' and length((e.detail->'diagnostic')::text) <= 500000
                then e.detail->'diagnostic' end as diagnostic
  )
  select jsonb_build_object(
    'machine', 'client',
    'service', 'strokesaver:' || e.device,
    'message', 'strokesaver ' || e.device || ' ' || e.event || case when why.t <> '' then ': ' || why.t else '' end,
    'at', e.occurred_at,
    'context', jsonb_strip_nulls(jsonb_build_object(
      'event', e.event,
      'build', e.build,
      'detail', left(coalesce(why.detail::text, ''), 2000),
      'user_id', e.user_id,
      'row', e.id,
      'look', 'StrokeSaver Supabase project oumnicnvayqrbfbljgyl, table client_events, that user_id around that time '
              || '(GolfTracker-SwingDetection docs/FAILURE_REPORTING.md)')))
    || case when why.diagnostic is null then '{}'::jsonb else jsonb_build_object('diagnostic', why.diagnostic) end
  from why
$$;

-- Two crashes with the same message can be two different bugs, told apart only by their stacks, so each goes out on
-- its own: up to 5 a minute from one user, and coalesced like any other failure past that.
create or replace function ops.client_event_trigger() returns trigger language plpgsql security definer
set search_path = ''
as $$
declare
  v_kind text := case when new.detail ? 'ops_dry' then 'dry' else 'error' end;
  v_body jsonb := ops.client_event_report(new);
begin
  if v_body->'diagnostic'->>'kind' in ('crash', 'ended', 'hang', 'cpu', 'disk')
     and (select count(*) from ops.forwards
          where sent_at > now() - interval '1 minute' and body->'context'->>'user_id' = new.user_id::text
            and body->'diagnostic'->>'kind' in ('crash', 'ended', 'hang', 'cpu', 'disk')) < 5 then
    perform ops.forward(v_kind, v_body);
  else
    perform ops.send_coalesced(v_kind, v_body);
  end if;
  perform ops.settle();
  return null;
end $$;

revoke all on all functions in schema ops from public, anon, authenticated;
