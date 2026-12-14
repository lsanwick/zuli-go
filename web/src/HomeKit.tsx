// HomeKit tab: pairing details of the server's Apple HomeKit bridge
// (zuliserver -homekit). Shows the setup code always and the QR code while
// the bridge is unpaired.
import { useEffect, useState } from 'react'
import { Badge, Code, Loader, Text } from '@mantine/core'
import { api, type HomeKitStatus } from './api'

// How often to re-read the status, so "paired" flips once the Home app
// finishes pairing.
const POLL_MS = 5000

export default function HomeKit() {
  const [status, setStatus] = useState<HomeKitStatus | null>(null)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let alive = true
    const load = () =>
      api
        .getHomeKit()
        .then((s) => {
          if (!alive) return
          setStatus(s)
          setError(null)
        })
        .catch((e: Error) => alive && setError(e.message))
    void load()
    const t = window.setInterval(() => void load(), POLL_MS)
    return () => {
      alive = false
      window.clearInterval(t)
    }
  }, [])

  if (error && !status) {
    return <Text c="red">{error}</Text>
  }
  if (!status) {
    return (
      <div className="flex justify-center py-8">
        <Loader size="sm" />
      </div>
    )
  }
  if (!status.enabled) {
    return (
      <Text c="dimmed" size="sm">
        The HomeKit bridge is off. Start zuliserver with <Code>-homekit</Code> to publish the plugs
        to the Apple Home app.
      </Text>
    )
  }

  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-center gap-2">
        <Text fw={600}>{status.name}</Text>
        {status.paired ? (
          <Badge color="teal" variant="light">
            paired
          </Badge>
        ) : (
          <Badge color="yellow" variant="light">
            not paired
          </Badge>
        )}
        <Text c="dimmed" size="sm">
          {status.accessories} {status.accessories === 1 ? 'plug' : 'plugs'}
        </Text>
      </div>

      <div>
        <Text size="sm" c="dimmed">
          Setup code
        </Text>
        <Text className="font-mono !text-3xl tracking-wider" data-testid="homekit-code">
          {status.setup_code}
        </Text>
      </div>

      {status.paired ? (
        <Text size="sm" c="dimmed">
          The bridge is paired. To pair it with another home or with Home Assistant, remove it from
          the Home app first.
        </Text>
      ) : (
        <>
          <img
            src="/api/homekit/qr.svg"
            alt={`HomeKit setup QR code ${status.setup_uri ?? ''}`}
            className="w-56 max-w-full rounded-md bg-white p-2"
          />
          <Text size="sm" c="dimmed">
            In the Home app, tap + then Add Accessory and scan the code. Or choose More options…,
            pick {status.name} and enter the setup code. Accept the uncertified accessory warning.
          </Text>
        </>
      )}
    </div>
  )
}
