import { describe, expect, it, vi, beforeEach } from 'vitest'
import { render, screen, waitFor } from '@testing-library/react'
import { MantineProvider } from '@mantine/core'
import App from './App'

function TestApp() {
  return (
    <MantineProvider defaultColorScheme="dark">
      <App />
    </MantineProvider>
  )
}

// jsdom has no EventSource; stub the SSE stream with a no-op.
class FakeEventSource {  static CONNECTING = 0
  static OPEN = 1
  readyState = 1
  onopen: unknown = null
  onerror: unknown = null
  onmessage: unknown = null
  addEventListener() {}
  removeEventListener() {}
  close() {}
}

const emptyState = {
  plugs: [],
  snapshot: { connected: false, on: false, brightness: 0, mode: 0, scanning: true },
}

describe('App', () => {
  beforeEach(() => {
    vi.stubGlobal('EventSource', FakeEventSource)
    // Mantine needs matchMedia, which jsdom lacks.
    if (!window.matchMedia) {
      window.matchMedia = ((query: string) => ({
        matches: false,
        media: query,
        onchange: null,
        addListener: () => {},
        removeListener: () => {},
        addEventListener: () => {},
        removeEventListener: () => {},
        dispatchEvent: () => false,
      })) as unknown as typeof window.matchMedia
    }
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response(JSON.stringify(emptyState), { status: 200 })),
    )
  })

  it('renders the header and the empty-plugs message', async () => {
    render(<TestApp />)
    expect(screen.getByText('Zuli')).toBeTruthy()
    await waitFor(() => {
      expect(screen.getByText(/No plugs seen yet/i)).toBeTruthy()
    })
  })
})
