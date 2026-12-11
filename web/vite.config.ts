import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'

// https://vite.dev/config/
export default defineConfig({
  plugins: [react(), tailwindcss()],
  server: {
    // Dev: talk to a locally running zuliserver.
    proxy: {
      '/api': 'http://localhost:8737',
    },
  },
})