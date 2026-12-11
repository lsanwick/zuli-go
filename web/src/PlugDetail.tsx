// Plug details, shown in a modal from a plug card: rename, connection
// controls, the schedules stored on the plug, and the desired-config
// editor. Power is toggled from the card's switch, not here.
import { useState } from 'react'
import {
  ActionIcon,
  Badge,
  Button,
  Group,
  Modal,
  Text,
  TextInput,
} from '@mantine/core'
import { api, timeAgo, type Plug, type Snapshot } from './api'
import DesiredEditor from './DesiredEditor'

interface Props {
  plug: Plug
  snap: Snapshot | null
  busy: boolean
  run: (fn: () => Promise<unknown>) => Promise<void>
}

function actionLabel(a: number): string {
  return a === 1 ? 'on' : a === 2 ? 'off' : '?'
}

// weekdaysBitmaskToNames renders the Sunday-first bitmask as day labels.
function dayLabels(bits: number): string {
  const names = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
  const out: string[] = []
  for (let i = 0; i < 7; i++) if (bits & (1 << i)) out.push(names[i])
  return out.join(' ')
}

export default function PlugDetail({ plug, snap, busy, run }: Props) {
  const connected = snap?.connected && snap.key === plug.key
  const [renaming, setRenaming] = useState(false)
  const [name, setName] = useState(plug.name)

  const saveName = () =>
    void run(async () => {
      await api.rename(plug.key, name)
      setRenaming(false)
    })

  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-center gap-2">
        <Badge color={connected ? 'grape' : 'gray'} variant="light">
          {connected ? 'connected' : 'idle'}
        </Badge>
        <Text size="xs" c="dimmed">
          seen {timeAgo(plug.last_seen)}
        </Text>
        <div className="ml-auto flex items-center gap-1">
          <ActionIcon
            variant="subtle"
            aria-label="rename plug"
            onClick={() => {
              setName(plug.name)
              setRenaming(true)
            }}
          >
            ✎
          </ActionIcon>
          {connected ? (
            <>
              <Button size="xs" variant="light" disabled={busy} onClick={() => void run(() => api.refresh(plug.key))}>
                refresh
              </Button>
              <Button
                size="xs"
                variant="subtle"
                color="red"
                disabled={busy}
                onClick={() => void run(() => api.disconnect(plug.key))}
              >
                disconnect
              </Button>
            </>
          ) : (
            <Button
              size="xs"
              color="grape"
              variant="light"
              disabled={busy || snap?.connected === true}
              onClick={() => void run(() => api.connect(plug.key))}
            >
              connect
            </Button>
          )}
        </div>
      </div>

      {connected && snap?.last_error && (
        <div className="rounded border border-red-900 bg-red-950/50 p-2 text-xs text-red-300">
          {snap.last_error}
        </div>
      )}

      {connected && snap?.schedules && snap.schedules.length > 0 && (
        <section className="flex flex-col gap-2">
          <h3 className="text-sm font-semibold uppercase tracking-wide text-zinc-500">
            On the plug ({snap.schedules.length})
          </h3>
          <ul className="flex flex-col gap-1 text-sm">
            {snap.schedules.map((s, i) => (
              <li key={i} className="flex items-center gap-2">
                <Badge color={s.action === 1 ? 'teal' : 'gray'} variant="light">
                  {s.enabled ? actionLabel(s.action) : `${actionLabel(s.action)} (off)`}
                </Badge>
                <span>
                  {String(s.hour).padStart(2, '0')}:{String(s.minute).padStart(2, '0')}
                </span>
                <span className="text-xs text-zinc-500">{dayLabels(s.weekdays)}</span>
              </li>
            ))}
          </ul>
        </section>
      )}

      {!connected && (
        <Text size="sm" c="dimmed">
          Save &amp; sync below stores the desired config; press connect (or
          flip the card's switch) to push it to the plug.
        </Text>
      )}

      <DesiredEditor plugKey={plug.key} busy={busy} run={run} diverged={snap?.diverged ?? false} />

      <Modal opened={renaming} onClose={() => setRenaming(false)} title="rename plug" size="sm">
        <Group>
          <TextInput
            className="flex-1"
            value={name}
            onChange={(e) => setName(e.currentTarget.value)}
            onKeyDown={(e) => e.key === 'Enter' && saveName()}
            maxLength={60}
            autoFocus
          />
          <Button disabled={busy || name.trim() === ''} onClick={saveName}>
            save
          </Button>
        </Group>
      </Modal>
    </div>
  )
}