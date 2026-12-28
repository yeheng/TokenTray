<script setup lang="ts">
defineProps<{ name: string }>()
const paths: Record<string, string> = {
  logo: 'M5 19a10 10 0 1 1 14 0 M8 14v-3m4 3V8m4 6v-4',
  overview: 'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z',
  usage: 'M3 3v18h18M8 16v-5m5 5V5m5 11V9',
  prices: 'M3 4h9l9 9-8 8-10-10z M8 8h.1',
  accounts: 'M15 7a4 4 0 1 1-8 0 4 4 0 1 1 8 0M3 21v-1a7 6 0 0 1 7-6h2a7 6 0 0 1 7 6v1',
  settings:
    'M3 6h3m4 0h11M3 12h11m4 0h3M3 18h5m4 0h9M10 6a2 2 0 1 1-4 0 2 2 0 1 1 4 0M18 12a2 2 0 1 1-4 0 2 2 0 1 1 4 0M12 18a2 2 0 1 1-4 0 2 2 0 1 1 4 0',
  refresh: 'M20 10a8 8 0 1 0-2 8 M20 4v6h-6',
  plus: 'M5 12h14M12 5v14',
  down: 'M6 9l6 6 6-6',
  up: 'M6 15l6-6 6 6',
  pin: 'M8 3h8l-1 7 4 5H5l4-5zM12 15v7',
  close: 'M5 5l14 14M5 19L19 5',
}
</script>
<template>
  <svg
    viewBox="0 0 24 24"
    width="16"
    height="16"
    fill="none"
    stroke="currentColor"
    stroke-width="1.8"
    stroke-linecap="round"
    stroke-linejoin="round"
    aria-hidden="true"
  >
    <path :d="paths[name]" />
  </svg>
</template>
