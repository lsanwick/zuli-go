// Plug details, shown in a modal from a plug card: rename, connection
// controls, and the desired-config editor. Power is toggled from the
// card's switch, not here.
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