import { useCallback, useEffect, useRef, useState } from 'react'
import { Loader, Notification, Title, Badge, Switch, Tabs } from '@mantine/core'
import { api, subscribeSSE, type State } from './api'
import PlugList from './PlugList'
import Groups from './Groups'
import HomeKit from './HomeKit'
import Matter from './Matter'

export default function App() {
  const [state, setState] = useState<State | null>(null)
  const [busy, setBusy] = useState(false)
  const [notice, setNotice] = useState<string | null>(null)
  const noticeTimer = useRef<number | undefined>(undefined)

  useEffect(() => {
    let alive = true
    api
      .getState()
      .then((s) => alive && setState(s))
      .catch((e: Error) => setNotice(e.message))
    const unsub = subscribeSSE((s) => alive && setState(s))
    return () => {
      alive = false
      unsub()
    }
  }, [])

  const flash = useCallback((msg: string | null) => {
    setNotice(msg)
    window.clearTimeout(noticeTimer.current)
    if (msg) noticeTimer.current = window.setTimeout(() => setNotice(null), 5000)
  }, [])

  // run: invoke an action, surface errors, let SSE refresh the UI.
  const run = useCallback(
    async (fn: () => Promise<unknown>) => {
      setBusy(true)
      try {
        await fn()
        flash(null)
      } catch (e) {
        flash((e as Error).message)
      } finally {
        setBusy(false)
      }
    },
    [flash],
  )

  const snap = state?.snapshot

  return (
    <div className="mx-auto flex min-h-dvh max-w-2xl flex-col gap-4 p-4">
      <header className="flex items-center justify-between">
        <Title order={1} className="!text-xl">
          Zuli
        </Title>
        <div className="flex items-center gap-3">
          {snap?.scanning && (
            <Badge variant="light" color="gray">
              scanning…
            </Badge>
          )}
          {snap?.connected && (
            <Badge variant="light" color="grape">
              {Object.keys(snap.live ?? {}).length} linked
            </Badge>
          )}
          {busy && <Loader size="xs" />}
          <Switch
            size="md"
            label="auto"
            checked={state?.auto ?? false}
            disabled={state === null}
            onChange={(e) => void run(() => api.setAuto(e.currentTarget.checked))}
          />
        </div>
      </header>

      {state?.auto_note && (
        <div className="-mt-2 text-xs text-zinc-500">{state.auto_note}</div>
      )}

      {notice && (
        <Notification color="red" onClose={() => flash(null)} withCloseButton>
          {notice}
        </Notification>
      )}

      {state === null ? (
        <div className="flex justify-center py-16">
          <Loader />
        </div>
      ) : (
        <Tabs defaultValue="devices" keepMounted={false}>
          <Tabs.List>
            <Tabs.Tab value="devices">All Devices</Tabs.Tab>
            <Tabs.Tab value="groups">Groups</Tabs.Tab>
            <Tabs.Tab value="homekit">HomeKit</Tabs.Tab>
            <Tabs.Tab value="matter">Google Home</Tabs.Tab>
          </Tabs.List>

          <Tabs.Panel value="devices" pt="md">
            <PlugList plugs={state.plugs} snap={snap ?? null} busy={busy} run={run} />
          </Tabs.Panel>

          <Tabs.Panel value="groups" pt="md">
            <Groups groups={state.groups ?? []} plugs={state.plugs} busy={busy} run={run} />
          </Tabs.Panel>

          <Tabs.Panel value="homekit" pt="md">
            <HomeKit />
          </Tabs.Panel>

          <Tabs.Panel value="matter" pt="md">
            <Matter />
          </Tabs.Panel>
        </Tabs>
      )}
    </div>
  )
}