-- 光明教务 · Supabase 建表脚本
-- 新项目先执行本文件，再执行 supabase/migrations/20261201_teacher_access.sql。
-- 连接云端向导可复制已填入首位管理员 UID 的完整安装脚本。

create extension if not exists "pgcrypto";

create table if not exists students (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  en_name text,
  grade text,
  gender text,
  birth_date date,
  school text,
  parent_name text,
  phone text,
  wechat text,
  notes text,
  status text not null default 'active',
  created_at timestamptz not null default now()
);

create table if not exists courses (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  color text default '#3b82f6',
  created_at timestamptz not null default now()
);

create table if not exists packages (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references students(id) on delete cascade,
  course_id uuid not null references courses(id) on delete cascade,
  kind text not null default 'formal',          -- formal 正式池 / gift 赠送池
  bundle_id uuid,                               -- 同一次缴费的正式+赠送归为一组
  total_hours numeric not null default 0,
  used_hours numeric not null default 0,
  price numeric not null default 0,             -- 赠送池为 0
  purchased_at date not null default current_date,
  note text,
  created_at timestamptz not null default now()
);

create table if not exists class_groups (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  course_id uuid references courses(id) on delete set null,
  type text not null default 'recurring',       -- recurring 长期 / limited 限时 / single 单次
  weekdays jsonb,                               -- ISO 周几数组，如 [4] 或 [5,6]
  start_date date,
  end_date date,
  start_time text,
  end_time text,
  hours numeric default 2,
  default_pool text default 'formal',
  location text,
  notes text,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists class_group_students (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references class_groups(id) on delete cascade,
  student_id uuid not null references students(id) on delete cascade,
  unique(group_id, student_id)
);

create table if not exists sessions (
  id uuid primary key default gen_random_uuid(),
  group_id uuid references class_groups(id) on delete set null,
  course_id uuid references courses(id) on delete set null,
  date date not null,
  start_time text not null default '18:00',
  end_time text not null default '20:00',
  hours numeric not null default 2,
  content text,
  location text,
  pool text,                                    -- 为空时用班课的 default_pool
  status text not null default 'scheduled',     -- scheduled / completed / cancelled
  created_at timestamptz not null default now()
);

create table if not exists attendance (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references sessions(id) on delete cascade,
  student_id uuid not null references students(id) on delete cascade,
  status text not null default 'present',       -- present / leave / absent / makeup
  package_id uuid references packages(id) on delete set null,
  hours numeric default 0,
  amount numeric default 0,
  marked boolean not null default true,
  marked_at timestamptz,
  unique(session_id, student_id)
);

create table if not exists settings (
  key text primary key,
  value jsonb
);

-- 初始拒绝所有客户端数据访问。角色迁移会添加管理员策略及老师接口。
alter table students enable row level security;
alter table courses enable row level security;
alter table packages enable row level security;
alter table class_groups enable row level security;
alter table class_group_students enable row level security;
alter table sessions enable row level security;
alter table attendance enable row level security;
alter table settings enable row level security;

-- ============================================================
-- v1.4.3 消课加速函数：整个点名保存 / 撤销在数据库端一次完成
-- （1 次网络往返 + 事务原子性，替代前端逐条往返）
-- 角色迁移会将以下实现移入私有 schema，经管理员入口调用。
-- ============================================================

create or replace function apply_attendance(p jsonb)
returns void
language plpgsql
security invoker
as $$
declare
  r jsonb;
begin
  -- 1. 课次补丁（白名单列，JSON 缺省即保持原值）
  if p->'sessionPatch' is not null then
    update sessions set
      status     = coalesce((p->'sessionPatch'->>'status'), status),
      hours      = coalesce((p->'sessionPatch'->>'hours')::numeric, hours),
      date       = coalesce((p->'sessionPatch'->>'date')::date, date),
      start_time = coalesce((p->'sessionPatch'->>'start_time'), start_time),
      end_time   = coalesce((p->'sessionPatch'->>'end_time'), end_time),
      content    = coalesce((p->'sessionPatch'->>'content'), content),
      location   = coalesce((p->'sessionPatch'->>'location'), location),
      pool       = coalesce((p->'sessionPatch'->>'pool'), pool)
    where id = (p->>'sessionId')::uuid;
  end if;

  -- 2. 点名行批量 upsert
  for r in select * from jsonb_array_elements(coalesce(p->'upserts', '[]'::jsonb))
  loop
    insert into attendance (session_id, student_id, status, package_id, hours, amount, marked, marked_at)
    values (
      (r->>'session_id')::uuid,
      (r->>'student_id')::uuid,
      coalesce(r->>'status', 'present'),
      (r->>'package_id')::uuid,
      coalesce((r->>'hours')::numeric, 0),
      coalesce((r->>'amount')::numeric, 0),
      coalesce((r->>'marked')::boolean, true),
      coalesce((r->>'marked_at')::timestamptz, now())
    )
    on conflict (session_id, student_id) do update set
      status     = excluded.status,
      package_id = excluded.package_id,
      hours      = excluded.hours,
      amount     = excluded.amount,
      marked     = excluded.marked,
      marked_at  = excluded.marked_at;
  end loop;

  -- 3. 课包余额增减（正数消课 / 负数回冲）
  for r in select * from jsonb_array_elements(coalesce(p->'deltas', '[]'::jsonb))
  loop
    update packages
    set used_hours = round((used_hours + (r->>'hours')::numeric) * 100) / 100
    where id = (r->>'id')::uuid;
  end loop;
end;
$$;

create or replace function reset_attendance(p jsonb)
returns void
language plpgsql
security invoker
as $$
declare
  r jsonb;
begin
  delete from attendance where session_id = (p->>'sessionId')::uuid;
  update sessions set status = 'scheduled' where id = (p->>'sessionId')::uuid;
  for r in select * from jsonb_array_elements(coalesce(p->'deltas', '[]'::jsonb))
  loop
    update packages
    set used_hours = round((used_hours + (r->>'hours')::numeric) * 100) / 100
    where id = (r->>'id')::uuid;
  end loop;
end;
$$;
