import React, { useCallback, useEffect, useState } from 'react'
import { Link, NavLink, Route, Routes, useParams } from 'react-router-dom'
import { getApi } from '../api'
import { STATUS_LABEL, hhmm, todayStr } from '../lib/core'
import { useApp } from '../store'
import { Button, Card, Field, Input, Select, Spinner } from '../ui'
import { Logo } from '../components/Layout'

function useResource(load) {
  const [revision, setRevision] = useState(0)
  const [result, setResult] = useState(null)
  useEffect(() => {
    let current = true
    load().then(
      (data) => { if (current) setResult({ load, revision, data }) },
      (error) => { if (current) setResult({ load, revision, error: error.message }) },
    )
    return () => { current = false }
  }, [load, revision])
  return {
    ...(result?.load === load && result.revision === revision ? result : { loading: true }),
    reload: () => setRevision((value) => value + 1),
  }
}

function Resource({ result, children }) {
  if (result.loading) return <Spinner className="h-6 w-6" />
  if (result.error) return (
    <Card className="space-y-3 p-4">
      <p role="alert">{result.error}</p>
      <Button variant="outline" onClick={result.reload}>重新加载</Button>
    </Card>
  )
  return children(result.data)
}

function Lessons({ history = false }) {
  const [day, setDay] = useState(todayStr)
  const [pages, setPages] = useState([])
  const cursor = pages.at(-1)
  const load = useCallback(() => getApi().listTeacherSessions(
    history ? { before: cursor?.date || todayStr(), cursor: cursor?.id } : { day },
  ), [history, cursor, day])
  const result = useResource(load)
  return (
    <section className="space-y-4">
      <h1 className="text-xl font-bold">{history ? '点名记录' : '我的课表'}</h1>
      {!history && <Field label="查看日期"><Input type="date" value={day} onChange={(event) => setDay(event.target.value || todayStr())} /></Field>}
      <Resource result={result}>{(lessons) => <>
        {!lessons.length && <Card className="p-4 text-slate-500">没有符合条件的课次。</Card>}
        {(history ? lessons : [...lessons].sort((a, b) => a.start_time.localeCompare(b.start_time))).map((lesson) => (
          <Link className="block rounded-xl border border-slate-200 bg-white p-4 hover:border-blue-300" key={lesson.id} to={'/session/' + lesson.id}>
            <div className="font-semibold">{lesson.group_name} {lesson.course_name && '· ' + lesson.course_name}</div>
            <div className="mt-1 text-sm text-slate-600">{lesson.date} {hhmm(lesson.start_time)}–{hhmm(lesson.end_time)} {lesson.location}</div>
            <div className="mt-1 text-sm text-blue-700">{lesson.status === 'completed' ? '查看点名' : '去点名'}</div>
          </Link>
        ))}
        {history && <div className="flex gap-2">
          <Button variant="outline" disabled={!pages.length} onClick={() => setPages(pages.slice(0, -1))}>上一页</Button>
          <Button variant="outline" disabled={lessons.length < 100} onClick={() => setPages([...pages, lessons.at(-1)])}>下一页</Button>
        </div>}
      </>}</Resource>
    </section>
  )
}

const loadGroups = () => getApi().listAssignedGroups()

function Groups() {
  const result = useResource(loadGroups)
  return (
    <section className="space-y-4">
      <h1 className="text-xl font-bold">我的班级</h1>
      <Resource result={result}>{(groups) => <>
        {!groups.length && <Card className="p-4 text-slate-500">暂未分班，请联系管理员。</Card>}
        {groups.map((group) => (
          <Card key={group.id} className="p-4">
            <h2 className="font-semibold">{group.name} {group.course_name && '· ' + group.course_name}</h2>
            <details className="mt-2 text-sm text-slate-600">
              <summary className="cursor-pointer">学员名单（{group.students.length} 人）{!group.active && ' · 已停用'}</summary>
              <ul className="mt-2 grid gap-1 sm:grid-cols-2">
                {group.students.map((student) => <li key={student.id}>{student.name}</li>)}
              </ul>
            </details>
          </Card>
        ))}
      </>}</Resource>
    </section>
  )
}

function Session() {
  const { id } = useParams()
  const load = useCallback(() => getApi().getTeacherSheet(id), [id])
  const result = useResource(load)
  return <Resource result={result}>{(sheet) => <Sheet key={id} sheet={sheet} reload={result.reload} />}</Resource>
}

function Sheet({ sheet: { session, students }, reload }) {
  const [statuses, setStatuses] = useState(() => Object.fromEntries(students.map((student) => [student.id, student.status || 'present'])))
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)
  const { confirm, toast } = useApp()
  const canSubmit = session.status === 'scheduled' && students.length > 0

  async function submit(event) {
    event.preventDefault()
    if (saving || !canSubmit) return
    setSaving(true)
    setError('')
    try {
      if (!await confirm('提交点名', '提交后会按本节课消课。如需更正，请联系管理员。')) return
      await getApi().submitTeacherAttendance(session.id,
        students.map((student) => ({ student_id: student.id, status: statuses[student.id] })))
      toast('点名已提交')
      reload()
    } catch (err) {
      setError(err.message)
    } finally {
      setSaving(false)
    }
  }

  return (
    <form className="space-y-4" onSubmit={submit}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h1 className="text-xl font-bold">{session.group_name} · 点名</h1>
        <Button type="button" variant="outline" disabled={saving} onClick={reload}>重新加载名单</Button>
      </div>
      <p className="text-sm text-slate-600">{session.date} {hhmm(session.start_time)}–{hhmm(session.end_time)}</p>
      <Card className="space-y-3 p-4">
        {!students.length && <p className="text-slate-500">{session.status === 'cancelled' ? '本节课已取消。' : '本节课没有可点名的学生。'}</p>}
        {students.map((student) => (
          <label className="flex items-center justify-between gap-3" key={student.id}>
            <span>{student.name}</span>
            {canSubmit ? (
              <Select className="max-w-32" disabled={saving} value={statuses[student.id]}
                onChange={(event) => setStatuses({ ...statuses, [student.id]: event.target.value })}>
                {['present', 'leave', 'absent', 'makeup'].map((status) => <option key={status} value={status}>{STATUS_LABEL[status]}</option>)}
              </Select>
            ) : <span className="text-slate-500">{STATUS_LABEL[student.status] || '未登记'}</span>}
          </label>
        ))}
      </Card>
      {error && <p role="alert" className="text-red-700">{error}</p>}
      {canSubmit && <Button type="submit" disabled={saving}>{saving ? '提交中…' : '提交点名'}</Button>}
    </form>
  )
}

export default function TeacherPortal() {
  const { signOut, toast } = useApp()
  return (
    <main className="mx-auto min-h-full max-w-3xl space-y-5 p-4 sm:p-7">
      <div className="flex items-center justify-between"><Logo /><Button variant="outline" onClick={() => signOut().catch((error) => toast(error.message, 'error'))}>退出登录</Button></div>
      <nav aria-label="老师导航" className="flex flex-wrap gap-4 border-b border-slate-200 pb-3">
        {[['/', '我的课表'], ['/groups', '我的班级'], ['/records', '点名记录']].map(([path, label]) => (
          <NavLink key={path} end to={path} className={({ isActive }) => isActive ? 'font-semibold text-blue-700' : 'text-slate-600'}>{label}</NavLink>
        ))}
      </nav>
      <Routes>
        <Route path="/" element={<Lessons />} />
        <Route path="/groups" element={<Groups />} />
        <Route path="/records" element={<Lessons key="history" history />} />
        <Route path="/session/:id" element={<Session />} />
        <Route path="*" element={<p role="alert">你没有权限访问此页面。</p>} />
      </Routes>
    </main>
  )
}
