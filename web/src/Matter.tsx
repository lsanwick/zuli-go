// Google Home tab: pairing details of the Matter bridge (matter/, a separate
// process next to zuliserver). Shows the QR code and manual pairing code
// while the bridge is not commissioned; once it is, new controllers are
// added by sharing from one that has it.
import { useEffect, useState } from 'react'
import { Anchor, Badge, Code, Loader, Text } from '@mantine/core'
import { api, type MatterStatus } from './api'

// How often to re-read the status, so "commissioned" flips once Google Home
// finishes.
const POLL_MS = 5000

export default function Matter() {
  const [status, setStatus] = useState<MatterStatus | null>(null)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let alive = true
    const load = () =>
      api
        .getMatter()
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
        The Matter bridge is not running{status.error ? ` (${status.error})` : ''}. Start{' '}
        <Code>zuli-matter</Code> next to zuliserver to add the plugs to Google Home; see{' '}
        <Anchor
          href="https://github.com/lsanwick/zuli-go/blob/main/docs/google-home.md"
          target="_blank"
          size="sm"
        >
          docs/google-home.md
        </Anchor>
        .
      </Text>
    )
  }

  return (
    <div className="flex flex-col gap-4">
      <div className="flex items-center gap-2">
        <Text fw={600}>{status.name}</Text>
        {status.commissioned ? (
          <Badge color="teal" variant="light">
            commissioned
          </Badge>
        ) : (
          <Badge color="yellow" variant="light">
            not commissioned
          </Badge>
        )}
        <Text c="dimmed" size="sm">
          {status.plugs} {status.plugs === 1 ? 'plug' : 'plugs'}
        </Text>
      </div>

      {status.commissioned ? (
        <Text size="sm" c="dimmed">
          The bridge is in {status.fabrics} {status.fabrics === 1 ? 'controller' : 'controllers'}.
          To add it to another one (Apple Home, Alexa, Home Assistant), open the bridge in Google
          Home, choose Linked Matter apps &amp; services and use the code it shows.
        </Text>
      ) : (
        <>
          <div>
            <Text size="sm" c="dimmed">
              Manual pairing code
            </Text>
            <Text className="font-mono !text-3xl tracking-wider" data-testid="matter-code">
              {status.manual_code}
            </Text>
          </div>
          <img
            src="/api/matter/qr.svg"
            alt={`Matter setup QR code ${status.qr_payload ?? ''}`}
            className="w-56 max-w-full rounded-md bg-white p-2"
          />
          <Text size="sm" c="dimmed">
            In the Google Home app, tap Add, then Matter-enabled device, and scan the code (or set
            up without a QR code and enter the pairing code). Accept the uncertified device
            warning. The vendor and product ID must be registered in your Google Home Developer
            Console first.
          </Text>
        </>
      )}
    </div>
  )
}
