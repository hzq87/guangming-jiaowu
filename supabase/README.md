# 教务角色迁移

现有项目只执行 `migrations/20261201_teacher_access.sql`。首次安装可在网站「连接云端」向导填写管理员 UID 后复制完整脚本。

1. 在 Supabase 确认关闭公开注册。备份现有业务库，核对已确认邮箱的首位管理员 UID，并确认哪些现有账号还应获得访问权。
2. 在迁移的 `begin;` 后加入 `select set_config('gm.bootstrap_admin_uid', '<已确认的 UUID>', true);`，整份在同一 SQL 查询里执行。管理员不存在或邮箱未确认时，事务整体失败。
3. 迁移成功后发布新前端，管理员重新登录。旧账号若没有角色记录将无权访问教务数据。
4. 在 Supabase Authentication 创建并确认老师登录账号，再到教务「老师与班级」填 UID、绑定班级。停用账号或移除分班会立刻影响后续请求。

老师端故障时优先在管理页停用老师账号。紧急情况下由项目管理员在 SQL Editor 执行 `update gm_access.members set active = false where role = 'teacher';`。业务数据和历史点名保留，管理员仍可工作。不要恢复旧的 `auth_all_*` 策略。

本地回归只在可丢弃的 PostgreSQL 数据库上运行 `psql -X -d <database> -f supabase/tests/teacher_access.sql`。脚本使用虚构账号和数据，不得在正式项目运行。
