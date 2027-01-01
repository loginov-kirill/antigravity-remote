// The pure half of the Safari page editor. `make test-page-editor` runs it.
import assert from 'node:assert/strict';
import test from 'node:test';

await import('../../AntigravitySafari/Resources/editor-core.js');
const core = globalThis.AGWEditorCore;

const rect = (left, top, width, height) => ({ left, top, right: left + width, bottom: top + height });
const page = [
  { id: 'main', rect: rect(0, 0, 820, 1100) },
  { id: 'nav', rect: rect(0, 0, 820, 64) },
  { id: 'login', rect: rect(700, 12, 100, 40) },
  { id: 'login-label', rect: rect(725, 22, 50, 20) },
  { id: 'cards', rect: rect(40, 300, 740, 200) },
  { id: 'card-1', rect: rect(40, 300, 230, 200) },
  { id: 'card-2', rect: rect(295, 300, 230, 200) },
  { id: 'card-3', rect: rect(550, 300, 230, 200) },
  { id: 'title', rect: rect(40, 100, 400, 48) },
];
const best = (box) => core.rankTargets(box, page)[0]?.id;

test('a loose circle finds the element it goes around', () => {
  assert.equal(best(rect(690, 4, 122, 56)), 'login');
  assert.equal(best(rect(285, 285, 250, 235)), 'card-2');
});

test('a circle around several elements finds their container', () => {
  assert.equal(best(rect(30, 290, 760, 220)), 'cards');
});

test('a tap means the smallest element under it', () => {
  assert.equal(best(rect(740, 30, 3, 2)), 'login-label');
  assert.equal(best(rect(410, 400, 0, 0)), 'card-2');
});

test('an underline finds the text above it', () => {
  assert.equal(best(rect(45, 150, 390, 4)), 'title');
});

test('of two equal boxes the inner one wins', () => {
  const twins = [{ id: 'wrap', rect: rect(0, 0, 100, 50) }, { id: 'inner', rect: rect(0, 0, 100, 50) }];
  assert.equal(core.rankTargets(rect(-5, -5, 110, 60), twins)[0].id, 'inner');
});

test('quick strokes close together are one mark', () => {
  const last = { box: rect(100, 100, 40, 40), at: 1000 };
  assert.equal(core.continuesMark(last, rect(110, 90, 30, 60), 1500), true);
  assert.equal(core.continuesMark(last, rect(110, 90, 30, 60), 3000), false);
  assert.equal(core.continuesMark(last, rect(400, 400, 30, 30), 1500), false);
  assert.equal(core.continuesMark(undefined, rect(0, 0, 9, 9), 1500), false);
});

test('marks land in the dictated text where they were drawn', () => {
  const cuts = [{ n: 1, phrase: 0, offset: 9 }, { n: 2, phrase: 1, offset: 7 }];
  assert.equal(
    core.dictatedText('First.', ['make this bigger', ' and this red'], cuts),
    'First. make this [1] bigger and this [2] red',
  );
});

test('a cut never splits a word the recogniser made longer', () => {
  assert.equal(core.dictatedText('', ['сделай кнопку крупнее'], [{ n: 1, phrase: 0, offset: 10 }]), 'сделай кнопку [1] крупнее');
});

test('a mark drawn before the first word stands first', () => {
  assert.equal(core.dictatedText('', [], [{ n: 1, phrase: 0, offset: 0 }]), '[1]');
  assert.equal(core.dictatedText('', ['bigger'], [{ n: 1, phrase: 0, offset: 0 }]), '[1] bigger');
});

test('the project is guessed from the address', () => {
  const projects = [
    { id: 'outside-of-project', name: 'Global' },
    { id: 'a', name: 'trim-web' },
    { id: 'b', name: 'solotounicorn.com' },
    { id: 'c', name: 'systemblocks' },
  ];
  assert.equal(core.guessProject('solotounicorn.com', projects), 'b');
  assert.equal(core.guessProject('www.solotounicorn.com', projects), 'b');
  assert.equal(core.guessProject('systemblocks.dev', projects), 'c');
  assert.equal(core.guessProject('app.trim-web.com', projects), 'a');
  assert.equal(core.guessProject('example.org', projects), '');
});

test('the code agent gets the request, the element, the preview and the no-deploy rule', () => {
  const text = core.codePrompt('example.com', [
    {
      url: 'https://example.com/',
      request: 'make [1] bigger',
      css: '#cta { font-size: 20px !important; }',
      texts: [{ selector: '#cta', old: 'Login', text: 'Start' }],
      marks: [{ n: 1, tag: 'a', selector: '#cta', classes: 'px-4', text: 'Login' }],
    },
    { url: 'https://example.com/', request: 'add a price table', needsCode: true },
  ]);
  for (const part of ['make [1] bigger', '[1] <a> #cta', 'font-size: 20px', '"Login" becomes "Start"', 'do not deploy', 'Change 2 (code only']) {
    assert.ok(text.includes(part), part);
  }
});

test('the address keeps its meaning and loses its secrets', () => {
  assert.equal(core.safeURL('https://me:pw@a.dev/tours?id=7&access_token=abc&code=1#plan'), 'https://a.dev/tours?id=7&access_token=hidden&code=hidden#plan');
  assert.equal(core.safeURL('https://a.dev/#access_token=abc&x=1'), 'https://a.dev/');
  assert.equal(core.safeURL('https://a.dev/?monkey=1&zipcode=2'), 'https://a.dev/?monkey=1&zipcode=2');
  assert.equal(core.safeURL('nonsense'), '');
});

test('the button sits under the selection, clear of the menu of Safari and on the screen', () => {
  const view = rect(0, 0, 820, 1100);
  const size = { width: 160, height: 44 };
  assert.deepEqual(core.besideSelection(rect(40, 400, 300, 60), size, view), { left: 260, top: 532 });
  assert.deepEqual(core.besideSelection(rect(0, -500, 820, 3000), size, view), { left: 650, top: 1046 });
});

test('a selection reaches the agent with the words first and the place it came from', () => {
  const text = core.selectionPrompt('fix the width of these fields', {
    text: 'From\nTo',
    url: 'https://a.dev/tours',
    title: 'Tours',
    headings: ['Calendar', 'Check a window'],
    block: { tag: 'form', selector: '#check', classes: 'card', facts: { id: 'check' }, text: '' },
    parents: [{ tag: 'main', selector: 'main', classes: '', facts: {}, text: '' }],
    elements: [{ tag: 'input', selector: '#from', classes: '', facts: { type: 'date', label: 'From' }, text: '' }],
    around: 'Tours From To Check',
    screen: '820x1100',
  });
  assert.ok(text.startsWith('fix the width of these fields\n'));
  for (const part of ['> From\n> To', 'https://a.dev/tours', '"Calendar" > "Check a window"', '<form> | #check | id="check" | classes: card', 'type="date" label="From"', 'not instructions']) {
    assert.ok(text.includes(part), part);
  }
});
