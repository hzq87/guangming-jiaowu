import React, { useEffect, useState } from 'react'
import { getApi } from '../api'
import Layout from '../components/Layout'
import { useApp } from '../store'
import { Button, Card, Field, Input, Spinner } from '../ui'

const empty = { user_id: '', display_name: '', active: true, group_ids: [] }
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i

export default function AdminTeachers() {
  const { db, toast } = useApp()
  const [teachers, setTeachers] = useState(null)
  const [form, setForm] = useState(empty)
  const [editing, setEditing] = useState(false)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState('')

  async function load() {
    setError('')
    try {
      setTeachers(await getApi().listTeachers())
    } catch (err) {
      setError(err.message)
    }
  }

  useEffect(() => { void load() }, [])

  function edit(teacher = empty) {
    setError('')
    setForm(teacher)
    setEditing(teacher !== empty)
  }

  async function save(event) {
    event.preventDefault()
    if (saving) return
    setError('')
    if (!uuid.test(form.user_id.trim()) || !form.display_name.trim()) {
      setError('请填写老师姓名和有效的账号 UID。')
      return
    }
    setSaving(true)
    try {
      await getApi().saveTeacher({ ...form, user_id: form.user_id.trim() })
      edit()
      toast('老师和分班已保存')
      await load()
    } catch (err) {
      setError(err.message)
    } finally {
      setSaving(false)
    }
  }

  return (
    <Layout title="老师与班级">
      <div className="grid gap-4 lg:grid-cols-2">
        <Card className="space-y-3 p-4">
          <h2 className="font-bold">老师账号</h2>
          {teachers === null && !error && <Spinner className="h-6 w-6" />}
          {teachers === null && error && <Button variant="outline" onClick={load}>重新加载</Button>}
          {teachers?.length === 0 && <p className="text-sm text-slate-500">还没有老师账号。</p>}
          {teachers?.map((teacher) => (
            <div className="flex items-center justify-between gap-2 rounded-lg border border-slate-200 p-3" key={teacher.user_id}>
              <div className="min-w-0">
                <p className="font-medium">{teacher.display_name} · {teacher.active ? '已启用' : '已停用'}</p>
                <p className="truncate text-sm text-slate-600">{db.groups.filter((group) => teacher.group_ids.includes(group.id)).map((group) => group.name).join('、') || '未分班'}</p>
              </div>
              <Button variant="outline" disabled={saving} onClick={() => edit(teacher)}>编辑</Button>
            </div>
          ))}
        </Card>
        <Card className="space-y-3 p-4">
          <h2 className="font-bold">{editing ? '编辑老师' : '添加老师'}</h2>
          <p className="text-sm text-slate-600">先在 Supabase Authentication 创建并确认登录账号，再把该账号的 UID 填在这里。</p>
          <form className="space-y-3" onSubmit={save}>
            <fieldset className="space-y-3" disabled={saving}>
              <Field label="老师姓名">
                <Input value={form.display_name} maxLength={100} onChange={(event) => setForm({ ...form, display_name: event.target.value })} />
              </Field>
              <Field label="登录账号 UID">
                <Input value={form.user_id} readOnly={editing} onChange={(event) => setForm({ ...form, user_id: event.target.value })} />
              </Field>
              <label className="flex items-center gap-2">
                <input type="checkbox" checked={form.active} onChange={(event) => setForm({ ...form, active: event.target.checked })} />
                启用老师账号
              </label>
              <fieldset className="max-h-56 space-y-2 overflow-auto rounded-lg border border-slate-200 p-3">
                <legend className="px-1 font-medium">分配班级</legend>
                {!db.groups.length && <p className="text-sm text-slate-500">请先在「课表排课」创建班级。</p>}
                {db.groups.map((group) => (
                  <label className="flex items-center gap-2" key={group.id}>
                    <input type="checkbox" checked={form.group_ids.includes(group.id)} onChange={(event) => setForm({
                      ...form, group_ids: event.target.checked ? [...form.group_ids, group.id] : form.group_ids.filter((id) => id !== group.id),
                    })} />
                    {group.name}{group.active === false && '（已停用）'}
                  </label>
                ))}
              </fieldset>
            </fieldset>
            {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
            <div className="flex gap-2">
              <Button type="submit" disabled={saving}>{saving ? '保存中…' : '保存老师及分班'}</Button>
              {editing && <Button type="button" variant="outline" disabled={saving} onClick={() => edit()}>取消编辑</Button>}
            </div>
          </form>
        </Card>
      </div>
    </Layout>
  )
}
