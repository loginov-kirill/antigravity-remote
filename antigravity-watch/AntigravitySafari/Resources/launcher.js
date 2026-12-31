// Runs on every page Safari lets the extension see. It does one thing: on a site that was edited
// before, it brings the round button back. Everywhere else it reads one list and stops.
(async () => {
  const kept = await browser.storage.local.get('agw:sites').catch(() => ({}));
  if (!(kept['agw:sites'] || []).includes(location.origin) || globalThis.AGWEditor) return;
  await browser.runtime.sendMessage({ kind: 'load' });
})();
