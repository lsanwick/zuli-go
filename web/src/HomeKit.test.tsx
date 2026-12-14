import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import { MantineProvider } from '@mantine/core'
import HomeKit from './HomeKit'

function renderWith(status: unknown) {
  vi.stubGlobal(
    'fetch',
    vi.fn(async () => new Response(JSON.stringify(status), { status: 200 })),
  )
  return render(
    <MantineProvider>
      <HomeKit />
    </MantineProvider>,
  )
}

describe('HomeKit', () => {
  afterEach(() => cleanup())

  beforeEach(() => {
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
  })

  it('shows the code and QR while unpaired', async () => {
    renderWith({
      enabled: true,
      name: 'Zuli Bridge',
      paired: false,
      setup_code: '508-82-128',
      setup_uri: 'X-HM://0024B8500QTC5',
      accessories: 3,
    })
    await waitFor(() => expect(screen.getByTestId('homekit-code').textContent).toBe('508-82-128'))
    expect(screen.getByText('not paired')).toBeTruthy()
    expect(screen.getByRole('img').getAttribute('src')).toBe('/api/homekit/qr.svg')
  })

  it('hides the QR once paired', async () => {
    renderWith({ enabled: true, name: 'Zuli Bridge', paired: true, setup_code: '508-82-128', accessories: 3 })
    await waitFor(() => expect(screen.getByText('paired')).toBeTruthy())
    expect(screen.queryByRole('img')).toBeNull()
  })

  it('explains how to enable the bridge', async () => {
    renderWith({ enabled: false, paired: false, accessories: 0 })
    await waitFor(() => expect(screen.getByText(/HomeKit bridge is off/)).toBeTruthy())
  })
})
