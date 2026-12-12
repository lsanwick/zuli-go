// Compact plug card: signal bars, name, on/off switch and an info popover
// with the details used to live in the plug detail panel. The switch drives
// the /power endpoint, which connects a plug without a link first and keeps
// the link afterwards — so the UI always treats the plug's state as current.
import { useState } from 'react'
import { ActionIcon, Popover, Switch, Tooltip } from '@mantine/core'
import { api, timeAgo, type Plug, type Snapshot } from './api'
import SignalBars from './SignalBars'

interface Props {
  plug: Plug
  snap: Snapshot | null
  busy: boolean
  run: (fn: () => Promise<unknown>) => Promise<void>
  onDetails: () => void
}

function InfoRow({ label, value }: { label: string; value: string }) {
  return (
    <div className="flex justify-between gap-3">
      <span className="text-zinc-500">{label}</span>
      <span className="truncate text-right">{value}</span>
    </div>
  )
}

export default function PlugCard({ plug, snap, busy, run, onDetails }: Props) {
  const [pending, setPending] = useState(false)
  const connected = plug.connected
  const live = connected ? snap?.live?.[plug.key] ?? null : null

  const toggle = (on: boolean) =>
    void run(async () => {
      setPending(true)
      try {
        await api.plugPower(plug.key, on)
      } finally {
        setPending(false)
      }
    })

  return (
    <div className="flex items-center gap-3 rounded-xl border border-zinc-800 bg-zinc-900/40 p-3">
      <SignalBars rssi={plug.rssi} connected={connected} />

      <button
        type="button"
        onClick={onDetails}
        className="min-w-0 flex-1 text-left"
        title="Open schedules & settings"
      >
        <div className="truncate font-medium">{plug.name}</div>
        <div className="truncate text-xs text-zinc-500">
          {pending ? 'working…' : connected ? 'connected' : `seen ${timeAgo(plug.last_seen)}`}
          {plug.power === true && !connected ? ' · was on' : ''}
          {plug.power === false && !connected ? ' · was off' : ''}
        </div>
      </button>

      <Popover width={280} position="bottom" withArrow shadow="md">
        <Popover.Target>
          <ActionIcon variant="subtle" color="gray" size="lg" aria-label="plug info">
            ⓘ
          </ActionIcon>
        </Popover.Target>
        <Popover.Dropdown className="!bg-zinc-900 text-xs">
          <div className="flex flex-col gap-1">
            <InfoRow label="status" value={connected ? 'connected' : plug.advertised ? 'advertising' : 'idle'} />
            <InfoRow label="seen" value={timeAgo(plug.last_seen)} />
            <InfoRow label="signal" value={plug.rssi !== 0 ? `${plug.rssi} dBm` : 'never scanned'} />
            {plug.serial && <InfoRow label="serial" value={plug.serial} />}
            <InfoRow label="address" value={plug.addr} />
            {live?.version && <InfoRow label="firmware" value={`v${live.version}`} />}
            {live?.power && (
              <InfoRow
                label="power"
                value={`${(live.power.power_mw / 1000).toFixed(1)} W · ${(live.power.current_ma / 1000).toFixed(2)} A`}
              />
            )}
            {live?.clock && <InfoRow label="plug clock" value={new Date(live.clock).toLocaleTimeString()} />}
            {live?.last_error && connected && <InfoRow label="last error" value={live.last_error} />}
          </div>
        </Popover.Dropdown>
      </Popover>

      <Tooltip label={plug.power === null ? 'Not connected yet — toggling will connect it' : ''}>
        <Switch
          size="md"
          checked={plug.power ?? false}
          disabled={busy || pending}
          onChange={(e) => toggle(e.currentTarget.checked)}
          aria-label={`turn ${plug.name} on or off`}
        />
      </Tooltip>
    </div>
  )
}