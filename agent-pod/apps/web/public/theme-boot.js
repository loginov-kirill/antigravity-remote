// Apply the saved theme before first paint to avoid a flash. "system" follows the device.
try {
  var saved = localStorage.getItem('pod.theme');
  if (saved === 'system') {
    saved = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  }
  if (saved === 'light' || saved === 'dark') document.documentElement.dataset.theme = saved;
} catch (error) {
  // Storage can be blocked. The default theme stays.
}
