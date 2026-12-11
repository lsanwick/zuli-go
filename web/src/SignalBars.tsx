// Signal strength indicator: 4 bars driven by the last RSSI reading, like
// the phone-style cellular icon. A connected plug always shows full bars.
interface Props {
  /** RSSI in dBm from the latest scan sighting; 0 = never seen. */
  rssi: number
  connected?: boolean
}

// dBm thresholds for 4..1 bars. Beyond the last threshold: no bars.
function levelFor(rssi: number): number {
  if (rssi >= -60) return 4
  if (rssi >= -70) return 3
  if (rssi >= -80) return 2
  if (rssi >= -90) return 1
  return 0
}

const HEIGHTS = [7, 11, 15, 19] // px, shortest bar first

export default function SignalBars({ rssi, connected = false }: Props) {
  const level = connected ? 4 : rssi === 0 ? 0 : levelFor(rssi)
  return (
    <span
      className="inline-flex items-end gap-[2px]"
      role="img"
      aria-label={connected ? 'connected' : level === 0 ? 'no signal' : `signal ${level} of 4`}
      title={connected ? 'connected' : rssi === 0 ? 'never seen' : `rssi ${rssi} dBm`}
    >
      {HEIGHTS.map((h, i) => (
        <span
          key={i}
          className={`w-[3px] rounded-sm ${i < level ? 'bg-grape-400' : 'bg-zinc-700'}`}
          style={{ height: h }}
        />
      ))}
    </span>
  )
}