// Opens the editor on the page and passes its requests to the app, which holds the key to the Mac.
// `activeTab` is enough: Safari gives access to the page the button was tapped on and to no other.

browser.action.onClicked.addListener(async (tab) => {
  await browser.scripting.executeScript({
    target: { tabId: tab.id },
    files: ['editor-core.js', 'editor.js'],
  });
});

const NATIVE_KINDS = new Set(['edit', 'projects', 'code', 'voice']);

browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (!message || !NATIVE_KINDS.has(message.kind)) return false;
  // Safari on iPadOS ignores the name and always asks the app this extension ships in.
  browser.runtime
    .sendNativeMessage('com.solotounicorn.AntigravityRemote', message)
    .then((reply) => sendResponse(reply || { ok: false, error: 'No answer from the app' }))
    .catch((error) => sendResponse({ ok: false, error: String((error && error.message) || error) }));
  return true;
});
