// Groups tab: one card per group with member chips and all-on/all-off
// buttons. Tapping a card opens a modal for membership, schedules and
// deletion. The group is the source of truth for member schedules.
import { useEffect, useMemo, useState } from 'react'
import { ActionIcon, Badge, Button, Group as MGroup, Modal, Select, Text, TextInput } from '@mantine/core'
import { api, type Group, type GroupResult, type Plug, type Schedule } from './api'
import ScheduleEditor from './ScheduleEditor'

interface Props {
  groups: Group[]
  plugs: Plug[]
  busy: boolean
  run: (fn: () => Promise<unknown>) => Promise<void>
}

export default function Groups({ groups, plugs, busy, run }: Props) {
  const [editName, setEditName] = useState<string | null>(null)
  const [newName, setNewName] = useState('')
  const [draft, setDraft] = useState<Schedule[] | null>(null)
  const [savedAt, setSavedAt] = useState<string | undefined>(undefined)
  const [results, setResults] = useState<GroupResult[] | null>(null)

  // Server data is trusted, but normalize once so a stray null from any
  // source can't crash rendering (e.g. groups persisted before the fix).
  const safeGroups = useMemo(
    () =>
      groups.map((g) => ({
        ...g,
        members: g.members ?? [],
        schedules: g.schedules ?? [],
      })),
    [groups],
  )

  const sel = safeGroups.find((g) => g.name === editName) ?? null

  // Reset the draft when opening a group; also pick up server-side
  // schedule changes (SSE pushes after a group op).
  useEffect(() => {
    if (!sel) {
      setDraft(null)
      setSavedAt(undefined)
      return
    }
    if (sel.updated_at !== savedAt) {
      setDraft(sel.schedules.map((s) => ({ ...s, weekdays: [...s.weekdays] })))
      setSavedAt(sel.updated_at)
      setResults(null)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sel?.name, sel?.updated_at])

  // Keys already in some group.
  const assigned = useMemo(() => {
    const set = new Set<string>()
    for (const g of safeGroups) for (const m of g.members) set.add(m)
    return set
  }, [safeGroups])

  const unassigned = plugs.filter((p) => !assigned.has(p.key))
  const dirty = sel && draft ? JSON.stringify(draft) !== JSON.stringify(sel.schedules) : false
  const canSave = !busy && dirty
  const memberName = (key: string) => plugs.find((p) => p.key === key)?.name ?? key

  const powerAll = (name: string, on: boolean) =>
    void run(async () => {
      const r = await api.groupPower(name, on)
      setResults(r.results)
    })

  return (
    <section className="flex flex-col gap-3">
      {safeGroups.length === 0 && (
        <Text size="sm" c="dimmed">
          No groups yet — create one to share schedules across plugs and
          toggle them together.
        </Text>
      )}

      <div className="grid gap-2 sm:grid-cols-2">
        {safeGroups.map((g) => (
          <div
            key={g.name}
            className="flex flex-col gap-2 rounded-xl border border-zinc-800 bg-zinc-900/40 p-3"
          >
            <button
              type="button"
              onClick={() => setEditName(g.name)}
              className="min-w-0 text-left"
              title="Edit members & schedules"
            >
              <div className="truncate font-medium">{g.name}</div>
              <div className="truncate text-xs text-zinc-500">
                {g.members.length === 0
                  ? 'no members'
                  : g.members.map(memberName).join(', ')}
              </div>
            </button>
            <MGroup gap="xs">
              <Button
                size="xs"
                color="grape"
                disabled={busy || g.members.length === 0}
                onClick={() => powerAll(g.name, true)}
              >
                all on
              </Button>
              <Button
                size="xs"
                variant="light"
                disabled={busy || g.members.length === 0}
                onClick={() => powerAll(g.name, false)}
              >
                all off
              </Button>
            </MGroup>
          </div>
        ))}
      </div>

      {results && (
        <div className="rounded-lg border border-zinc-800 p-3 text-sm">
          <Text size="sm" fw={600}>
            last group operation
          </Text>
          {results.map((r) => (
            <Text key={r.member} size="sm" c={r.ok ? 'dimmed' : 'red'}>
              {r.name || r.member}: {r.ok ? 'ok' : r.error}
            </Text>
          ))}
        </div>
      )}

      <MGroup gap="xs" wrap="wrap">
        <TextInput
          size="xs"
          maw={200}
          placeholder="new group name"
          value={newName}
          onChange={(e) => setNewName(e.currentTarget.value)}
        />
        <Button
          size="xs"
          variant="light"
          disabled={busy || newName.trim() === ''}
          onClick={() =>
            void run(async () => {
              await api.createGroup(newName.trim())
              setNewName('')
            })
          }
        >
          + create group
        </Button>
      </MGroup>

      <Modal
        opened={sel !== null}
        onClose={() => setEditName(null)}
        title={sel?.name}
        size="lg"
      >
        {sel && draft && (
          <div className="flex flex-col gap-4">
            <div className="flex flex-col gap-2">
              <Text size="xs" c="dimmed">
                members — group power connects each plug without a link, then
                switches it (links are kept)
              </Text>
              {sel.members.length === 0 && (
                <Text size="sm" c="dimmed">
                  no members yet
                </Text>
              )}
              <MGroup gap="xs" wrap="wrap">
                {sel.members.map((m) => (
                  <Badge key={m} size="lg" variant="light" className="flex items-center gap-1">
                    {memberName(m)}
                    <ActionIcon
                      size="xs"
                      variant="subtle"
                      color="red"
                      onClick={() => void run(() => api.setPlugGroup(m, null))}
                    >
                      ✕
                    </ActionIcon>
                  </Badge>
                ))}
              </MGroup>
              <Select
                size="xs"
                w="fit"
                maw={260}
                placeholder="+ add plug"
                disabled={unassigned.length === 0}
                nothingFoundMessage="all plugs are in groups"
                data={unassigned.map((p) => ({ value: p.key, label: p.name }))}
                value={null}
                onChange={(v) => v && void run(() => api.setPlugGroup(v, sel.name))}
              />
            </div>

            <div className="flex flex-col gap-2">
              <Text size="xs" c="dimmed">
                schedules — saved here are pushed to every member
              </Text>
              <ScheduleEditor schedules={draft} onChange={setDraft} />
              <div>
                <Button
                  color="grape"
                  disabled={!canSave}
                  onClick={() =>
                    void run(async () => {
                      const r = await api.putGroupSchedules(sel.name, draft)
                      setResults(r.results)
                    })
                  }
                >
                  save &amp; push
                </Button>
              </div>
            </div>

            <div>
              <Button
                size="xs"
                variant="subtle"
                color="red"
                disabled={busy}
                onClick={() =>
                  void run(async () => {
                    await api.deleteGroup(sel.name)
                    setEditName(null)
                  })
                }
              >
                delete group
              </Button>
            </div>
          </div>
        )}
      </Modal>
    </section>
  )
}