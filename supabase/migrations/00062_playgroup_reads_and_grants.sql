-- Who may read whose round in a playgroup, what a client may write, and the
-- table privileges behind the row policies. Asserted by
-- supabase/tests/playgroups_rls.sh and supabase/tests/grants.sh.

-- ---------------------------------------------------------------- co-members
-- A round, its holes, strokes and targets are readable by its owner, and by
-- everyone in the same OPEN playgroup as the member row that carries the round.
-- The row must belong to the round's owner, so pointing one's own row at
-- somebody's round id reveals nothing.
create or replace function public.is_co_member_round(p_round_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
    select exists (
        select 1
        from playgroup_members owner
        join rounds r on r.id = owner.round_id and r.user_id = owner.user_id
        join playgroups pg on pg.id = owner.playgroup_id and pg.status = 'open'
        join playgroup_members me on me.playgroup_id = pg.id and me.user_id = auth.uid()
        where owner.round_id = p_round_id
    );
$$;

drop policy if exists "rounds_read" on rounds;
create policy "rounds_read" on rounds for select to authenticated
    using (user_id = auth.uid() or is_co_member_round(id));

drop policy if exists "round_holes_read" on round_holes;
create policy "round_holes_read" on round_holes for select to authenticated
    using (exists (select 1 from rounds r where r.id = round_holes.round_id));
drop policy if exists "strokes_read" on strokes;
create policy "strokes_read" on strokes for select to authenticated
    using (exists (select 1 from rounds r where r.id = strokes.round_id));
drop policy if exists "targets_read" on targets;
create policy "targets_read" on targets for select to authenticated
    using (exists (select 1 from rounds r where r.id = targets.round_id));

-- ------------------------------------------------------- playgroup membership
-- A host adds themselves, or someone who asked to join, and never sets another
-- player's round. A member changes only their own row, and only these columns.
drop policy if exists "pm_insert_host_only" on playgroup_members;
create policy "pm_insert_host_only" on playgroup_members for insert to authenticated
    with check (
        exists (select 1 from playgroups pg
                where pg.id = playgroup_members.playgroup_id and pg.host_id = auth.uid())
        and (user_id = auth.uid()
             or (round_id is null
                 and exists (select 1 from playgroup_join_requests jr
                             where jr.playgroup_id = playgroup_members.playgroup_id
                               and jr.requester_id = playgroup_members.user_id)))
    );
drop policy if exists "pm_update_self_or_host" on playgroup_members;
drop policy if exists "pm_update_self" on playgroup_members;
create policy "pm_update_self" on playgroup_members for update to authenticated
    using (user_id = auth.uid()) with check (user_id = auth.uid());

-- A request keeps naming who made it and which group it is for, whoever updates it.
create or replace function public.keep_join_request_identity()
returns trigger language plpgsql set search_path = '' as $$
begin
    new.playgroup_id := old.playgroup_id;
    new.requester_id := old.requester_id;
    return new;
end $$;
drop trigger if exists keep_join_request_identity on playgroup_join_requests;
create trigger keep_join_request_identity before update on playgroup_join_requests
    for each row execute function public.keep_join_request_identity();

-- ----------------------------------------------------------------- discovery
-- Open groups are found through nearby_playgroups, which compares positions on
-- the server and never returns the host's. The table shows a group only to its
-- host, its members and those who have asked to join it.
create or replace function public.has_join_request(pg_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
    select exists (select 1 from playgroup_join_requests
                   where playgroup_id = pg_id and requester_id = auth.uid());
$$;
drop policy if exists "playgroups_read" on playgroups;
drop policy if exists "playgroups_read_member" on playgroups;
create policy "playgroups_read_member" on playgroups for select to authenticated
    using (host_id = auth.uid() or is_playgroup_member(id) or has_join_request(id));

create or replace function public.nearby_playgroups(p_lat double precision, p_lon double precision)
returns table (id uuid, host_id uuid, course_id uuid, course_name text,
               started_at timestamptz, closed_at timestamptz, ended_at timestamptz,
               status text, name text)
language sql stable security definer set search_path = public as $$
    select pg.id, pg.host_id, pg.course_id, pg.course_name,
           pg.started_at, pg.closed_at, pg.ended_at, pg.status, pg.name
    from playgroups pg
    where pg.status = 'open'
      and auth.uid() is not null
      -- Within 100 m, great-circle.
      and 2 * 6371000 * asin(least(1, sqrt(
            power(sin(radians(pg.host_lat - p_lat) / 2), 2)
            + cos(radians(p_lat)) * cos(radians(pg.host_lat))
              * power(sin(radians(pg.host_lon - p_lon) / 2), 2)))) <= 100
      and not exists (select 1 from playgroup_members m
                      where m.playgroup_id = pg.id and m.user_id = auth.uid())
    order by pg.started_at desc;
$$;

-- A name is visible to its owner, to people sharing a group with them, across a
-- join request, and for the host of an open group (shown in the nearby list).
create or replace function public.can_see_profile(p_user_id uuid)
returns boolean language sql stable security definer set search_path = public as $$
    select p_user_id = auth.uid()
        or exists (select 1 from playgroups where host_id = p_user_id and status = 'open')
        or exists (select 1 from playgroup_members a
                   join playgroup_members b on b.playgroup_id = a.playgroup_id
                   where a.user_id = p_user_id and b.user_id = auth.uid())
        or exists (select 1 from playgroup_join_requests jr
                   join playgroups pg on pg.id = jr.playgroup_id
                   where jr.requester_id = p_user_id and pg.host_id = auth.uid());
$$;
drop policy if exists "profiles_read_all" on profiles;
drop policy if exists "profiles_read" on profiles;
create policy "profiles_read" on profiles for select to authenticated
    using (can_see_profile(user_id));

-- ------------------------------------------------------------- live positions
-- The playgroup:<id> channel carries members' live GPS. It is a private
-- channel: only members of that open group may join it, to read or to publish.
create or replace function public.is_playgroup_topic(p_topic text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare pg_id uuid;
begin
    if p_topic is null or p_topic !~* '^playgroup:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
        return false;
    end if;
    pg_id := substr(p_topic, 11)::uuid;
    return exists (select 1 from playgroup_members m
                   join playgroups pg on pg.id = m.playgroup_id and pg.status = 'open'
                   where m.playgroup_id = pg_id and m.user_id = auth.uid());
end $$;
drop policy if exists "playgroup_channel_read" on realtime.messages;
create policy "playgroup_channel_read" on realtime.messages for select to authenticated
    using (public.is_playgroup_topic((select realtime.topic())));
drop policy if exists "playgroup_channel_write" on realtime.messages;
create policy "playgroup_channel_write" on realtime.messages for insert to authenticated
    with check (public.is_playgroup_topic((select realtime.topic())));

-- -------------------------------------------------------------- shared scorecards
-- Written only by the golfcourse-search edge function (service role).
drop policy if exists "course_tees_insert_authenticated" on course_tees;
drop policy if exists "course_tees_update_authenticated" on course_tees;
drop policy if exists "cth_insert_authenticated" on course_tee_holes;
drop policy if exists "cth_update_authenticated" on course_tee_holes;

-- --------------------------------------------------------------------- grants
-- Every request the app makes is signed in. With no privileges, a request that
-- goes out without a session is refused, rather than answered as if the user had
-- no data (which a client would mistake for the server's state).
revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;
revoke truncate, references, trigger on all tables in schema public from authenticated;
revoke all on detector_config from authenticated;
revoke insert, update, delete on course_tees, course_tee_holes from authenticated;
revoke update on playgroup_members, playgroups from authenticated;
grant update (round_id, color, left_at) on playgroup_members to authenticated;
grant update (status, closed_at, ended_at, name, host_lat, host_lon) on playgroups to authenticated;

revoke all on function public.is_playgroup_member(uuid) from public, anon;
revoke all on function public.refuse_deleted_stroke() from public, anon, authenticated;
revoke all on function public.remember_deleted_stroke() from public, anon, authenticated;
revoke all on function public.rounds_sync_current_hole() from public, anon, authenticated;
revoke all on function public.stamp_updated_at() from public, anon, authenticated;
revoke all on function public.keep_join_request_identity() from public, anon, authenticated;
revoke all on function public.is_co_member_round(uuid) from public, anon;
revoke all on function public.has_join_request(uuid) from public, anon;
revoke all on function public.nearby_playgroups(double precision, double precision) from public, anon;
revoke all on function public.can_see_profile(uuid) from public, anon;
revoke all on function public.is_playgroup_topic(text) from public, anon;
grant execute on function public.is_co_member_round(uuid), public.has_join_request(uuid),
    public.nearby_playgroups(double precision, double precision),
    public.can_see_profile(uuid), public.is_playgroup_topic(text) to authenticated;

-- New tables and functions start closed: a migration grants what it means to.
alter default privileges in schema public revoke all on tables from anon;
alter default privileges in schema public revoke all on sequences from anon;
alter default privileges in schema public revoke all on functions from anon;
alter default privileges revoke execute on functions from public;
alter default privileges in schema public revoke truncate, references, trigger on tables from authenticated;
