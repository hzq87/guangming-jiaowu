\set ON_ERROR_STOP on
-- Disposable PostgreSQL database only. Mimic Supabase's Auth roles and auth.uid().
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
end $$;
create schema auth;
create table auth.users(id uuid primary key, email_confirmed_at timestamptz);
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;
grant usage on schema auth to anon, authenticated;

insert into auth.users values
 ('00000000-0000-0000-0000-000000000001', now()),
 ('00000000-0000-0000-0000-000000000002', now()),
 ('00000000-0000-0000-0000-000000000003', now()),
 ('00000000-0000-0000-0000-000000000004', now());

\ir ../../supabase-schema.sql
create policy auth_all_students on public.students for all to authenticated using(true) with check(true);
create policy custom_legacy_students on public.students for select to authenticated using(true);
set gm.bootstrap_admin_uid = '00000000-0000-0000-0000-000000000001';
\ir ../migrations/20261201_teacher_access.sql

insert into public.students(id, name, phone) values
 ('10000000-0000-0000-0000-000000000001', '虚构学员甲', '测试联系方式'),
 ('10000000-0000-0000-0000-000000000002', '虚构学员乙', '测试联系方式'),
 ('10000000-0000-0000-0000-000000000003', '虚构学员丙', '测试联系方式');
insert into public.courses(id, name) values ('20000000-0000-0000-0000-000000000001', '测试课程');
insert into public.class_groups(id, name, course_id) values
 ('30000000-0000-0000-0000-000000000001', '虚构甲班', '20000000-0000-0000-0000-000000000001'),
 ('30000000-0000-0000-0000-000000000002', '虚构乙班', '20000000-0000-0000-0000-000000000001');
insert into public.class_group_students(group_id, student_id) values
 ('30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001'),
 ('30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000003'),
 ('30000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002');
insert into public.sessions(id, group_id, date, hours) values
 ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', current_date, 2),
 ('40000000-0000-0000-0000-000000000002', '30000000-0000-0000-0000-000000000002', current_date, 2),
 ('40000000-0000-0000-0000-000000000003', null, current_date, 2);
insert into public.packages(id, student_id, course_id, kind, total_hours, used_hours, price) values
 ('50000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'formal', 3, 0, 10),
 ('50000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'gift', 10, 0, 0);

set role authenticated;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select public.gm_save_teacher('00000000-0000-0000-0000-000000000002', '测试老师甲', true, array['30000000-0000-0000-0000-000000000001']::uuid[]);
select public.gm_save_teacher('00000000-0000-0000-0000-000000000003', '测试老师乙', true, array['30000000-0000-0000-0000-000000000002']::uuid[]);

set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
do $$
declare
  lesson uuid := '40000000-0000-0000-0000-000000000001';
  other uuid := '40000000-0000-0000-0000-000000000002';
  detached uuid := '40000000-0000-0000-0000-000000000003';
  entries jsonb := '[{"student_id":"10000000-0000-0000-0000-000000000001","status":"present"},{"student_id":"10000000-0000-0000-0000-000000000003","status":"leave"}]';
  bad boolean;
  sheet jsonb;
begin
  if public.gm_my_role() is distinct from 'teacher' then raise exception 'teacher role missing'; end if;
  if exists(select 1 from public.students) or exists(select 1 from public.packages) or exists(select 1 from public.attendance)
    then raise exception 'teacher raw data exposed'; end if;
  if (select count(*) from public.gm_teacher_groups()) <> 1 or
     (select count(*) from public.gm_teacher_sessions(current_date, null)) <> 1 then raise exception 'incorrect class scope'; end if;
  sheet := public.gm_teacher_sheet(lesson);
  if jsonb_array_length(sheet->'students') <> 2 or sheet::text ~ 'phone|amount|package|测试联系方式' then raise exception 'unsafe sheet'; end if;
  foreach other in array array[other, detached] loop
    begin
      perform public.gm_teacher_sheet(other);
      raise exception 'unassigned sheet accessible';
    exception when insufficient_privilege then null;
    end;
    begin
      perform public.gm_submit_attendance(other, entries);
      raise exception 'unassigned write accessible';
    exception when insufficient_privilege then null;
    end;
  end loop;
  begin
    perform public.apply_attendance(jsonb_build_object('sessionId', lesson));
    raise exception 'legacy write accessible';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.gm_list_teachers();
    raise exception 'teacher management accessible';
  exception when insufficient_privilege then null;
  end;
  bad := false;
  begin
    perform public.gm_submit_attendance(lesson, jsonb_set(entries, '{1,status}', '"present"'));
  exception when raise_exception then
    if sqlerrm not like '%没有可用课包%' then raise; end if;
    bad := true;
  end;
  if not bad then raise exception 'missing package did not roll back'; end if;
  bad := false;
  begin
    perform public.gm_submit_attendance(lesson, jsonb_set(entries, '{0,hours}', '20'));
  exception when raise_exception then
    if sqlerrm not like '%格式无效%' then raise; end if;
    bad := true;
  end;
  if not bad then raise exception 'extra hours were accepted'; end if;
  perform public.gm_submit_attendance(lesson, entries);
  bad := false;
  begin
    perform public.gm_submit_attendance(lesson, entries);
  exception when raise_exception then
    if sqlerrm not like '%已处理%' then raise; end if;
    bad := true;
  end;
  if not bad then raise exception 'duplicate submit charged again'; end if;
end;
$$;

set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
do $$
declare
  lesson uuid := '40000000-0000-0000-0000-000000000001';
  pkg uuid := '50000000-0000-0000-0000-000000000001';
begin
  if (select count(*) from public.students) <> 3 then raise exception 'admin lost access'; end if;
  if (select used_hours from public.packages where id = pkg) <> 2
    or (select amount from public.attendance where package_id = pkg) <> 6.66
    then raise exception 'amount differs or rollback failed'; end if;
  begin
    perform public.reset_attendance(jsonb_build_object('sessionId', lesson, 'expectedVersion', 0, 'deltas', '[]'::jsonb));
    raise exception 'stale admin session accepted';
  exception when raise_exception then
    if sqlerrm not like '%已被其他人修改%' then raise; end if;
  end;
  perform public.reset_attendance(jsonb_build_object('sessionId', lesson, 'expectedVersion', 1, 'deltas',
    jsonb_build_array(jsonb_build_object('id', pkg, 'hours', -2))));
  if (select used_hours from public.packages where id = pkg) <> 0 or exists(select 1 from public.attendance where session_id = lesson)
    then raise exception 'admin reset failed'; end if;
end;
$$;
select public.gm_save_teacher('00000000-0000-0000-0000-000000000002', '测试老师甲', false, array[]::uuid[]);
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
do $$ begin
  if public.gm_my_role() is not null then raise exception 'disabled role still active'; end if;
  begin
    perform public.gm_teacher_groups();
    raise exception 'disabled teacher still has access';
  exception when insufficient_privilege then null;
  end;
end $$;
set request.jwt.claim.sub = '00000000-0000-0000-0000-000000000004';
do $$ begin
  if public.gm_my_role() is not null or exists(select 1 from public.students) then raise exception 'unassigned access'; end if;
end $$;
reset role;
set role anon;
do $$ begin
  begin
    perform public.gm_teacher_groups();
    raise exception 'anonymous RPC accessible';
  exception when insufficient_privilege then null;
  end;
  begin
    perform id from public.students;
    raise exception 'anonymous table accessible';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;
select 'teacher authorization and attendance checks passed' as result;
