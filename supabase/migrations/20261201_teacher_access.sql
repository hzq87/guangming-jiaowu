-- After BEGIN, set gm.bootstrap_admin_uid to the confirmed Auth user's UUID
-- with SELECT set_config('gm.bootstrap_admin_uid', '<UUID>', true).
begin;

create schema if not exists gm_access;
revoke all on schema gm_access from public, anon, authenticated;

create table gm_access.members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('admin', 'teacher')),
  display_name text not null default '',
  active boolean not null default true
);

create table gm_access.teacher_groups (
  user_id uuid not null references gm_access.members(user_id) on delete cascade,
  group_id uuid not null references public.class_groups(id) on delete cascade,
  primary key (user_id, group_id)
);
create index teacher_groups_by_group on gm_access.teacher_groups(group_id);
create index gm_sessions_by_group_and_day on public.sessions(group_id, date desc, id desc);

create table gm_access.attendance_audit (
  id bigint generated always as identity primary key,
  actor_id uuid not null,
  session_id uuid not null,
  action text not null,
  detail jsonb not null,
  created_at timestamptz not null default now()
);

alter table public.sessions add column attendance_version bigint not null default 0;

do $$
declare
  uid uuid := nullif(current_setting('gm.bootstrap_admin_uid', true), '')::uuid;
begin
  if not exists (select 1 from auth.users where id = uid and email_confirmed_at is not null) then
    raise exception '请先指定已确认邮箱的首位管理员 UID';
  end if;
  insert into gm_access.members(user_id, role) values (uid, 'admin');
end;
$$;

create function public.gm_my_role()
returns text language sql stable security definer
set search_path = pg_catalog
as $$
  select role from gm_access.members where user_id = auth.uid() and active;
$$;

revoke all on function public.gm_my_role() from public, anon;
grant execute on function public.gm_my_role() to authenticated;

do $$
declare
  t record;
begin
  for t in select * from (values
    ('students', 'auth_all_students'),
    ('courses', 'auth_all_courses'),
    ('packages', 'auth_all_packages'),
    ('class_groups', 'auth_all_groups'),
    ('class_group_students', 'auth_all_group_students'),
    ('sessions', 'auth_all_sessions'),
    ('attendance', 'auth_all_attendance'),
    ('settings', 'auth_all_settings')
  ) as t(table_name, policy_name)
  loop
    execute format('alter table public.%I enable row level security', t.table_name);
    execute format('drop policy if exists %I on public.%I', t.policy_name, t.table_name);
    execute format('revoke all on table public.%I from public, anon, authenticated', t.table_name);
    execute format('grant select, insert, update, delete on table public.%I to authenticated', t.table_name);
    execute format('create policy gm_admin_only on public.%I for all to authenticated using ((select public.gm_my_role()) = %L) with check ((select public.gm_my_role()) = %L)', t.table_name, 'admin', 'admin');
    execute format('create policy gm_admin_required on public.%I as restrictive for all to authenticated using ((select public.gm_my_role()) = %L) with check ((select public.gm_my_role()) = %L)', t.table_name, 'admin', 'admin');
  end loop;
end;
$$;

create function public.gm_list_teachers()
returns table(user_id uuid, display_name text, active boolean, group_ids uuid[])
language plpgsql stable security definer set search_path = pg_catalog
as $$
begin
  if public.gm_my_role() is distinct from 'admin' then
    raise exception '需要管理员权限' using errcode = '42501';
  end if;
  return query
    select m.user_id, m.display_name, m.active, array(
      select tg.group_id from gm_access.teacher_groups tg where tg.user_id = m.user_id order by tg.group_id
    )
    from gm_access.members m where m.role = 'teacher' order by m.display_name, m.user_id;
end;
$$;

create function public.gm_save_teacher(p_uid uuid, p_name text, p_active boolean, p_groups uuid[])
returns void language plpgsql security definer set search_path = pg_catalog
as $$
begin
  if public.gm_my_role() is distinct from 'admin' then
    raise exception '需要管理员权限' using errcode = '42501';
  end if;
  if p_uid is null or nullif(btrim(p_name), '') is null or length(p_name) > 100 or p_active is null then
    raise exception '请填写有效的老师姓名和账号 UID';
  end if;
  if not exists (select 1 from auth.users where id = p_uid and email_confirmed_at is not null) then
    raise exception '该 UID 对应的登录账号不存在或邮箱未确认';
  end if;
  insert into gm_access.members(user_id, role, display_name, active)
  values (p_uid, 'teacher', btrim(p_name), p_active)
  on conflict (user_id) do update set display_name = excluded.display_name, active = excluded.active
    where gm_access.members.role = 'teacher';
  if not found then raise exception '管理员账号不能设为老师'; end if;

  delete from gm_access.teacher_groups where user_id = p_uid;
  insert into gm_access.teacher_groups(user_id, group_id)
  select distinct p_uid, group_id from unnest(p_groups) as g(group_id);
end;
$$;

create function public.gm_teacher_groups()
returns table(id uuid, name text, course_name text, active boolean, students jsonb)
language plpgsql stable security definer set search_path = pg_catalog
as $$
begin
  if public.gm_my_role() is distinct from 'teacher' then
    raise exception '需要已启用的老师账号' using errcode = '42501';
  end if;
  return query select g.id, g.name, c.name, g.active,
    (select coalesce(jsonb_agg(jsonb_build_object('id', st.id, 'name', st.name) order by st.name, st.id), '[]'::jsonb)
     from public.class_group_students r join public.students st on st.id = r.student_id where r.group_id = g.id)
    from gm_access.teacher_groups a
    join public.class_groups g on g.id = a.group_id
    left join public.courses c on c.id = g.course_id
    where a.user_id = auth.uid() order by g.name, g.id;
end;
$$;

create function public.gm_teacher_sessions(p_day date, p_before date, p_cursor uuid default null)
returns table(id uuid, group_id uuid, group_name text, date date, start_time text, end_time text,
  course_name text, location text, status text)
language plpgsql stable security definer set search_path = pg_catalog
as $$
begin
  if public.gm_my_role() is distinct from 'teacher' then
    raise exception '需要已启用的老师账号' using errcode = '42501';
  end if;
  return query select s.id, s.group_id, g.name, s.date, s.start_time, s.end_time, c.name, s.location, s.status
    from public.sessions s
    join gm_access.teacher_groups a on a.group_id = s.group_id and a.user_id = auth.uid()
    join public.class_groups g on g.id = s.group_id
    left join public.courses c on c.id = coalesce(s.course_id, g.course_id)
    where (p_day is not null and s.date = p_day and s.status <> 'cancelled')
       or (p_day is null and p_before is not null and s.status = 'completed'
           and (s.date < p_before or (s.date = p_before and (p_cursor is null or s.id < p_cursor))))
    order by s.date desc, s.id desc limit 100;
end;
$$;

create function public.gm_teacher_sheet(p_session uuid)
returns jsonb language plpgsql stable security definer set search_path = pg_catalog
as $$
declare
  lesson record;
  roster jsonb;
begin
  if public.gm_my_role() is distinct from 'teacher' then
    raise exception '需要已启用的老师账号' using errcode = '42501';
  end if;
  select s.id, g.name as group_name, s.date, s.start_time, s.end_time, s.status into lesson
    from public.sessions s join gm_access.teacher_groups a on a.group_id = s.group_id
    join public.class_groups g on g.id = s.group_id
    where s.id = p_session and a.user_id = auth.uid();
  if not found then raise exception '课次不存在或你没有该班权限' using errcode = '42501'; end if;

  select coalesce(jsonb_agg(jsonb_build_object('id', st.id, 'name', st.name, 'status', att.status)
    order by st.name, st.id), '[]'::jsonb) into roster
    from public.students st
    left join public.attendance att on att.student_id = st.id and att.session_id = p_session
    where (lesson.status = 'completed' and att.id is not null)
       or (lesson.status = 'scheduled' and exists (
         select 1 from public.class_group_students gs join public.sessions s on s.group_id = gs.group_id
         where s.id = p_session and gs.student_id = st.id
       ));
  return jsonb_build_object('session', to_jsonb(lesson), 'students', roster);
end;
$$;

create function public.gm_submit_attendance(p_session uuid, p_entries jsonb)
returns void language plpgsql security definer set search_path = pg_catalog
as $$
declare
  teacher uuid := auth.uid();
  lesson public.sessions%rowtype;
  class public.class_groups%rowtype;
  item record;
  chosen public.packages%rowtype;
  course uuid;
  pool text;
  lesson_hours numeric;
  charge_hours numeric;
  charge_amount numeric;
  deduct_leave boolean;
  deduct_absent boolean;
  roster_count integer;
begin
  perform 1 from gm_access.members where user_id = teacher and role = 'teacher' and active for share;
  if not found then raise exception '需要已启用的老师账号' using errcode = '42501'; end if;

  select s.* into lesson from public.sessions s
    join gm_access.teacher_groups a on a.group_id = s.group_id and a.user_id = teacher
    where s.id = p_session for update of s for share of a;
  if not found then raise exception '课次不存在或你没有该班权限' using errcode = '42501'; end if;
  if lesson.status <> 'scheduled' then raise exception '课次已处理，请刷新'; end if;

  if p_entries is null or jsonb_typeof(p_entries) <> 'array' then raise exception '点名数据格式无效'; end if;
  select * into strict class from public.class_groups where id = lesson.group_id for update;
  perform 1 from public.class_group_students where group_id = lesson.group_id for share;
  select count(*) into roster_count from public.class_group_students where group_id = lesson.group_id;
  if roster_count = 0 or jsonb_array_length(p_entries) <> roster_count then raise exception '班级名单已变动，请重新加载'; end if;
  if exists (
    select 1 from jsonb_array_elements(p_entries) as e(item)
    where case when jsonb_typeof(e.item) = 'object' then
      (e.item - 'student_id' - 'status') <> '{}'::jsonb
      or coalesce(e.item->>'status', '') not in ('present', 'makeup', 'absent', 'leave')
      or e.item->>'student_id' is null
    else true end
  ) then raise exception '点名数据格式无效'; end if;
  if (select count(distinct e.student_id) from jsonb_to_recordset(p_entries) as e(student_id uuid, status text)) <> roster_count
    or exists (
      select 1 from jsonb_to_recordset(p_entries) as e(student_id uuid, status text)
      where not exists (select 1 from public.class_group_students gs where gs.group_id = lesson.group_id and gs.student_id = e.student_id)
    ) then raise exception '班级名单已变动，请重新加载'; end if;

  course := coalesce(lesson.course_id, class.course_id);
  pool := coalesce(nullif(lesson.pool, ''), nullif(class.default_pool, ''), 'formal');
  lesson_hours := coalesce(nullif(lesson.hours, 0), 2);
  if lesson_hours <= 0 or lesson_hours = 'NaN'::numeric then raise exception '课时有误，请联系管理员'; end if;
  select coalesce(value = 'true'::jsonb, false) into deduct_leave from public.settings where key = 'deductOnLeave';
  select coalesce(value = 'true'::jsonb, false) into deduct_absent from public.settings where key = 'deductOnAbsent';

  -- Lock current and previously charged packages in the same order before reading balances.
  perform 1 from public.packages p where
    (p.course_id = course and exists (select 1 from public.class_group_students gs where gs.group_id = lesson.group_id and gs.student_id = p.student_id))
    or exists (select 1 from public.attendance a where a.session_id = p_session and a.package_id = p.id)
    order by p.id for update;

  -- A scheduled lesson can already contain admin pre-registrations.
  -- Preserve registrations outside the teacher's current roster.
  update public.packages p set used_hours = round(p.used_hours - old.hours, 2)
    from (select a.package_id, sum(a.hours) as hours
      from public.attendance a join public.class_group_students gs on gs.student_id = a.student_id and gs.group_id = lesson.group_id
      where a.session_id = p_session and a.marked and a.package_id is not null group by a.package_id) old
    where p.id = old.package_id;

  for item in select * from jsonb_to_recordset(p_entries) as e(student_id uuid, status text)
  loop
    chosen := null;
    charge_hours := 0;
    charge_amount := 0;
    if item.status in ('present', 'makeup') or (item.status = 'leave' and deduct_leave)
      or (item.status = 'absent' and deduct_absent) then
      select p.* into chosen from public.packages p
        where p.student_id = item.student_id and p.course_id = course
        order by (p.kind = pool) desc, (p.total_hours > p.used_hours) desc,
          case when p.total_hours > p.used_hours then p.purchased_at end asc,
          case when p.total_hours <= p.used_hours then p.purchased_at end desc,
          case when p.total_hours > p.used_hours then p.created_at end asc,
          case when p.total_hours <= p.used_hours then p.created_at end desc, p.id
        limit 1;
      if not found then raise exception '名单中有学生没有可用课包，请联系管理员'; end if;
      charge_hours := lesson_hours;
      if chosen.kind = 'formal' and chosen.total_hours > 0 then
        charge_amount := round(round(chosen.price / chosen.total_hours, 2) * lesson_hours, 2);
      end if;
      update public.packages set used_hours = round(used_hours + charge_hours, 2) where id = chosen.id;
    end if;

    insert into public.attendance(session_id, student_id, status, package_id, hours, amount, marked, marked_at)
      values (p_session, item.student_id, item.status, chosen.id, charge_hours, charge_amount, true, now())
    on conflict (session_id, student_id) do update set status = excluded.status, package_id = excluded.package_id,
      hours = excluded.hours, amount = excluded.amount, marked = true, marked_at = excluded.marked_at;
  end loop;

  update public.sessions set status = 'completed', attendance_version = attendance_version + 1 where id = p_session;
  insert into gm_access.attendance_audit(actor_id, session_id, action, detail)
    values (teacher, p_session, 'teacher_submit', p_entries);
end;
$$;

-- Preserve admin edit and rollback semantics, including pre-registration and package overrides.
alter function public.apply_attendance(jsonb) set schema gm_access;
alter function public.reset_attendance(jsonb) set schema gm_access;
revoke all on function gm_access.apply_attendance(jsonb), gm_access.reset_attendance(jsonb) from public, anon, authenticated;

create function gm_access.lock_admin_attendance(p jsonb)
returns uuid language plpgsql set search_path = pg_catalog
as $$
declare
  sid uuid := (p->>'sessionId')::uuid;
  current_version bigint;
begin
  if public.gm_my_role() is distinct from 'admin' then
    raise exception '需要管理员权限' using errcode = '42501';
  end if;
  select attendance_version into current_version from public.sessions where id = sid for update;
  if not found then raise exception '课次不存在，请刷新'; end if;
  if p ? 'expectedVersion' and current_version is distinct from (p->>'expectedVersion')::bigint then
    raise exception '点名记录已被其他人修改，请刷新再试';
  end if;
  perform 1 from public.packages pkg where pkg.id in (
    select (d->>'id')::uuid from jsonb_array_elements(coalesce(p->'deltas', '[]'::jsonb)) d
  ) order by pkg.id for update;
  return sid;
end;
$$;

create function public.apply_attendance(p jsonb)
returns void language plpgsql security definer set search_path = pg_catalog, public
as $$
declare sid uuid;
begin
  sid := gm_access.lock_admin_attendance(p);
  perform gm_access.apply_attendance(p);
  update public.sessions set attendance_version = attendance_version + 1 where id = sid;
  insert into gm_access.attendance_audit(actor_id, session_id, action, detail)
    values (auth.uid(), sid, 'admin_save', jsonb_build_object('rows', jsonb_array_length(coalesce(p->'upserts', '[]'::jsonb))));
end;
$$;

create function public.reset_attendance(p jsonb)
returns void language plpgsql security definer set search_path = pg_catalog, public
as $$
declare sid uuid;
begin
  sid := gm_access.lock_admin_attendance(p);
  perform gm_access.reset_attendance(p);
  update public.sessions set attendance_version = attendance_version + 1 where id = sid;
  insert into gm_access.attendance_audit(actor_id, session_id, action, detail)
    values (auth.uid(), sid, 'admin_reset', '{}'::jsonb);
end;
$$;

revoke all on function gm_access.lock_admin_attendance(jsonb) from public, anon, authenticated;
revoke all on function public.gm_list_teachers(), public.gm_save_teacher(uuid, text, boolean, uuid[]),
  public.gm_teacher_groups(), public.gm_teacher_sessions(date, date, uuid), public.gm_teacher_sheet(uuid),
  public.gm_submit_attendance(uuid, jsonb), public.apply_attendance(jsonb), public.reset_attendance(jsonb)
  from public, anon;
grant execute on function public.gm_list_teachers(), public.gm_save_teacher(uuid, text, boolean, uuid[]),
  public.gm_teacher_groups(), public.gm_teacher_sessions(date, date, uuid), public.gm_teacher_sheet(uuid),
  public.gm_submit_attendance(uuid, jsonb), public.apply_attendance(jsonb), public.reset_attendance(jsonb)
  to authenticated;

notify pgrst, 'reload schema';
commit;
