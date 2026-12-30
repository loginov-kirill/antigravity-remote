import type { Question } from '@pod/protocol';

/** What the user picked or typed for one question. */
export interface QuestionDraft {
  /** Labels of the chosen options. */
  selected: string[];
  /** The write-in field. */
  custom: string;
}

export const EMPTY_QUESTION_DRAFT: QuestionDraft = { selected: [], custom: '' };

/** Pick an option: a radio replaces the choice and the write-in, a checkbox toggles. */
export function toggleOption(question: Question, draft: QuestionDraft, label: string): QuestionDraft {
  if (!question.multiSelect) return { selected: [label], custom: '' };
  const selected = draft.selected.includes(label)
    ? draft.selected.filter((existing) => existing !== label)
    : [...draft.selected, label];
  return { ...draft, selected };
}

/** Type into the write-in field. For a single-choice question the typed answer replaces the option. */
export function setCustomAnswer(question: Question, draft: QuestionDraft, custom: string): QuestionDraft {
  if (!question.multiSelect && custom.trim()) return { selected: [], custom };
  return { ...draft, custom };
}

/**
 * The answer sent for one question: the chosen label, several labels joined
 * with ", " (in the order the options are listed), or the typed text.
 */
export function answerFor(question: Question, draft: QuestionDraft | undefined): string {
  if (!draft) return '';
  const custom = draft.custom.trim();
  if (!question.multiSelect) return custom || (draft.selected[0] ?? '');
  const labels = question.options.map((option) => option.label).filter((label) => draft.selected.includes(label));
  if (custom) labels.push(custom);
  return labels.join(', ');
}

/** The `answers` map of a question response, keyed by the exact question text. */
export function buildAnswers(
  questions: readonly Question[],
  drafts: Readonly<Record<number, QuestionDraft | undefined>>,
): Record<string, string> {
  const answers: Record<string, string> = {};
  questions.forEach((question, index) => {
    const answer = answerFor(question, drafts[index]);
    if (answer) answers[question.question] = answer;
  });
  return answers;
}

/** Submit is allowed once every question has an answer. */
export function allAnswered(
  questions: readonly Question[],
  drafts: Readonly<Record<number, QuestionDraft | undefined>>,
): boolean {
  return questions.length > 0 && questions.every((question, index) => answerFor(question, drafts[index]) !== '');
}
