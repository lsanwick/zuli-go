// Devices tab: one compact card per plug. Tap a card to open its details
// (schedules, desired config, rename); the card itself carries the on/off
// switch and an info popover.
import { useState } from 'react'
import { Modal } from '@mantine/core'
import type { Plug, Snapshot } from './api'
import PlugCard from './PlugCard'
import PlugDetail from './PlugDetail'

interface Props {
  plugs: Plug[]
  snap: Snapshot | null
  busy: boolean
  run: (fn: () => Promise<unknown>) => Promise<void>
}

export default function PlugList({ plugs, snap, busy, run }: Props) {
  const [detailKey, setDetailKey] = useState<string | null>(null)
  const detail = plugs.find((p) => p.key === detailKey) ?? null

  if (plugs.length === 0) {
    return (
      <section className="rounded-lg border border-zinc-800 p-6 text-center text-zinc-500">
        No plugs seen yet. The server is scanning — a plug appears here the
        first time it advertises. (Plugs only advertise while disconnected.)
      </section>
    )
  }

  return (
    <section className="flex flex-col gap-2">
      {plugs.map((p) => (
        <PlugCard
          key={p.key}
          plug={p}
          snap={snap}
          busy={busy}
          run={run}
          onDetails={() => setDetailKey(p.key)}
        />
      ))}

      <Modal
        opened={detail !== null}
        onClose={() => setDetailKey(null)}
        title={detail?.name}
        size="lg"
        >
        {detail && <PlugDetail plug={detail} snap={snap} busy={busy} run={run} />}
      </Modal>
    </section>
  )
}