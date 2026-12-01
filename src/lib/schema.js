import baseSql from '../../supabase-schema.sql?raw'
import accessSql from '../../supabase/migrations/20261201_teacher_access.sql?raw'

export const isAdminUid = (uid) => /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(uid.trim())

export function buildSchemaSql(adminUid) {
  if (!isAdminUid(adminUid)) return ''
  const bootstrap = "select set_config('gm.bootstrap_admin_uid', '" + adminUid.trim() + "', true);"
  return accessSql.replace('begin;', () => ['begin;', bootstrap, baseSql].join('\n'))
}
