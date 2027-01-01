// Opens the editor on the page and passes its requests to the app, which holds the key to the Mac.
// Works with access to one page at a time. With access to all sites the round button also comes back by
// itself on every site that was edited before, see `launcher.js`.

const load = (tabId) => browser.scripting.executeScript({
  target: { tabId },
  files: ['editor-core.js', 'editor-kit.js', 'editor-voice.js', 'editor.js'],
});

browser.action.onClicked.addListener(async (tab) => {
  await load(tab.id);
  await browser.scripting.executeScript({
    target: { tabId: tab.id },
    func: () => { globalThis.AGWEditor.toggle(); },
  });
});

const NATIVE_KINDS = new Set(['edit', 'projects', 'code', 'voice', 'chats', 'send']);

browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message && message.kind === 'load' && sender.tab) {
    load(sender.tab.id);
    return false;
  }
  if (!message || !NATIVE_KINDS.has(message.kind)) return false;
  // Safari on iPadOS ignores the name and always asks the app this extension ships in.
  browser.runtime
    .sendNativeMessage('com.solotounicorn.AntigravityRemote', message)
    .then((reply) => sendResponse(reply || { ok: false, error: 'No answer from the app' }))
    .catch((error) => sendResponse({ ok: false, error: String((error && error.message) || error) }));
  return true;
});
