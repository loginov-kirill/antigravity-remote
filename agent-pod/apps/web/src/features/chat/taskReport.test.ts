import { describe, expect, it } from 'vitest';
import type { NoticeItem } from '@pod/protocol';
import { taskReportOf } from './taskReport.ts';

const read = (text: string, code = 'task') =>
  taskReportOf({ id: 'n', seq: 1, ts: 0, kind: 'notice', level: 'info', code, text } satisfies NoticeItem);

describe('taskReportOf', () => {
  it('reads how a task ended and what it printed', () => {
    expect(read('Task task-200 finished: line one\nline two')).toEqual({
      title: 'Background task 200 finished',
      detail: 'line one\nline two',
      outcome: 'done',
    });
    expect(read('Task task-191 failed with code 1: closed')).toMatchObject({
      title: 'Background task 191 failed with code 1',
      outcome: 'failed',
    });
    expect(read('Task task-3 finished.')).toMatchObject({ detail: '', outcome: 'done' });
    expect(read('Task task-3 canceled.')).toMatchObject({ title: 'Background task 3 canceled', outcome: 'canceled' });
    expect(read('Background command still running after 45s: npm test')).toEqual({
      title: 'Background task still running after 45s',
      detail: 'npm test',
      outcome: 'running',
    });
  });

  it('reads reports mirrored before they had their own code', () => {
    expect(
      read("Task task-175 finished: The tool's output was truncated due to being too long. You can find...", 'system'),
    ).toMatchObject({ title: 'Background task 175 finished', detail: '' });
    expect(read('Task id "c1/task-12" was canceled with result:\nTool execution was canceled', 'system')).toMatchObject({
      title: 'Background task 12 canceled',
    });
    expect(read('Background command is still running after 90s: pytest -q', 'system')).toMatchObject({ detail: 'pytest -q' });
  });

  it('leaves every other notice alone', () => {
    expect(read('The screenshots are up to date.', 'system')).toBeNull();
    expect(read('Task task-1 finished.', 'compact')).toBeNull();
  });
});
