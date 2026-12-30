import react from '@vitejs/plugin-react';
import { defineConfig } from 'vite';

const daemon = `http://127.0.0.1:${process.env.POD_PORT ?? 7717}`;

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5273,
    strictPort: true,
    host: '127.0.0.1',
    // The daemon only accepts requests addressed to hosts it serves, so the
    // dev proxy rewrites the Host and drops the browser Origin.
    proxy: {
      '/api': {
        target: daemon,
        changeOrigin: true,
        configure: (proxy) => proxy.on('proxyReq', (req) => req.removeHeader('origin')),
      },
      '/ws': {
        target: daemon,
        ws: true,
        changeOrigin: true,
        configure: (proxy) => proxy.on('proxyReqWs', (req) => req.removeHeader('origin')),
      },
    },
  },
  build: {
    outDir: 'dist',
    sourcemap: false,
    chunkSizeWarningLimit: 1600,
  },
});
