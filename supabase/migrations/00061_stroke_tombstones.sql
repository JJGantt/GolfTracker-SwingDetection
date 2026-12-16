-- A deleted stroke can never come back.
--
-- Every device sends its writes one at a time, oldest first, and retries a write until it lands. A
-- stroke's insert whose response is lost (the request reached the server, the answer never reached the
-- watch) is retried after the delete that followed it, and the retry put the deleted stroke back. That
-- is how practice-replaced strokes made offline came back as duplicate stroke numbers
-- (docs/V1_PUNCHLIST.md Part 7, D1).
--
-- So every deleted stroke id is remembered, and an insert or upsert of a remembered id is skipped (the
-- request still succeeds, so the device's queue moves on). The tombstone belongs to the round: deleting
-- the round removes its tombstones, which keeps Delete My Data complete without changing it.

create table if not exists public.deleted_strokes (
    id uuid primary key,
    round_id uuid not null references public.rounds(id) on delete cascade,
    deleted_at timestamptz not null default now()
);
create index if not exists deleted_strokes_round on public.deleted_strokes (round_id);

-- Nothing reads or writes it through the API; only the triggers below touch it.
alter table public.deleted_strokes enable row level security;
revoke all on public.deleted_strokes from anon, authenticated;

create or replace function public.remember_deleted_stroke() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
    -- A stroke removed because its round is being deleted needs no tombstone, and its round row is
    -- already gone, so one could not reference it.
    if exists (select 1 from public.rounds where id = old.round_id) then
        insert into public.deleted_strokes (id, round_id) values (old.id, old.round_id)
        on conflict (id) do nothing;
    end if;
    return old;
end $$;

drop trigger if exists strokes_remember_deleted on public.strokes;
create trigger strokes_remember_deleted after delete on public.strokes
    for each row execute function public.remember_deleted_stroke();

create or replace function public.refuse_deleted_stroke() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
    if exists (select 1 from public.deleted_strokes where id = new.id) then
        return null;   -- skip the row; the statement still succeeds
    end if;
    return new;
end $$;

drop trigger if exists strokes_refuse_deleted on public.strokes;
create trigger strokes_refuse_deleted before insert on public.strokes
    for each row execute function public.refuse_deleted_stroke();
