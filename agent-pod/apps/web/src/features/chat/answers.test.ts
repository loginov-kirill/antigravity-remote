import { describe, expect, it } from 'vitest';
import type { Question } from '@pod/protocol';
import { allAnswered, answerFor, buildAnswers, setCustomAnswer, toggleOption, EMPTY_QUESTION_DRAFT } from './answers.ts';

const single: Question = {
  question: 'Which rollout strategy should I use?',
  header: 'Rollout',
  multiSelect: false,
  options: [
    { label: 'Canary', description: 'Five percent first' },
    { label: 'Shadow', description: 'Mirror traffic only' },
  ],
};
const multi: Question = {
  question: 'Which checks should run?',
  header: 'Checks',
  multiSelect: true,
  options: [
    { label: 'Lint', description: '' },
    { label: 'Unit tests', description: '' },
    { label: 'Build', description: '' },
  ],
};

describe('toggleOption and setCustomAnswer', () => {
  it('replaces the choice of a single-choice question and clears the write-in', () => {
    let draft = setCustomAnswer(single, EMPTY_QUESTION_DRAFT, 'my own');
    draft = toggleOption(single, draft, 'Canary');
    expect(draft).toEqual({ selected: ['Canary'], custom: '' });
    draft = toggleOption(single, draft, 'Shadow');
    expect(draft.selected).toEqual(['Shadow']);
  });

  it('lets a typed answer replace the option of a single-choice question', () => {
    const draft = setCustomAnswer(single, { selected: ['Canary'], custom: '' }, 'Hold the release');
    expect(draft).toEqual({ selected: [], custom: 'Hold the release' });
  });

  it('keeps the option while the write-in is still blank', () => {
    const draft = setCustomAnswer(single, { selected: ['Canary'], custom: '' }, '  ');
    expect(draft.selected).toEqual(['Canary']);
  });

  it('toggles options of a multi-select question and keeps the write-in', () => {
    let draft = setCustomAnswer(multi, EMPTY_QUESTION_DRAFT, 'Docs');
    draft = toggleOption(multi, draft, 'Build');
    draft = toggleOption(multi, draft, 'Lint');
    draft = toggleOption(multi, draft, 'Build');
    expect(draft).toEqual({ selected: ['Lint'], custom: 'Docs' });
  });
});

describe('answerFor', () => {
  it('is the chosen label', () => {
    expect(answerFor(single, { selected: ['Shadow'], custom: '' })).toBe('Shadow');
  });

  it('is the typed text, trimmed, and it wins over an option', () => {
    expect(answerFor(single, { selected: ['Shadow'], custom: '  Something else ' })).toBe('Something else');
  });

  it('joins several labels with a comma in the order the options are listed', () => {
    expect(answerFor(multi, { selected: ['Build', 'Lint'], custom: '' })).toBe('Lint, Build');
  });

  it('appends the typed text to the labels of a multi-select question', () => {
    expect(answerFor(multi, { selected: ['Unit tests'], custom: 'Docs' })).toBe('Unit tests, Docs');
    expect(answerFor(multi, { selected: [], custom: 'Docs' })).toBe('Docs');
  });

  it('is empty when nothing was picked', () => {
    expect(answerFor(single, undefined)).toBe('');
    expect(answerFor(multi, EMPTY_QUESTION_DRAFT)).toBe('');
    expect(answerFor(single, { selected: [], custom: '   ' })).toBe('');
  });
});

describe('buildAnswers and allAnswered', () => {
  it('keys the answers by the exact question text', () => {
    const drafts = { 0: { selected: ['Canary'], custom: '' }, 1: { selected: ['Lint', 'Build'], custom: '' } };
    expect(buildAnswers([single, multi], drafts)).toEqual({
      'Which rollout strategy should I use?': 'Canary',
      'Which checks should run?': 'Lint, Build',
    });
    expect(allAnswered([single, multi], drafts)).toBe(true);
  });

  it('leaves unanswered questions out and blocks submit', () => {
    const drafts = { 0: { selected: ['Canary'], custom: '' } };
    expect(buildAnswers([single, multi], drafts)).toEqual({ 'Which rollout strategy should I use?': 'Canary' });
    expect(allAnswered([single, multi], drafts)).toBe(false);
    expect(allAnswered([single, multi], {})).toBe(false);
  });

  it('never allows submitting a request with no questions', () => {
    expect(allAnswered([], {})).toBe(false);
  });
});
