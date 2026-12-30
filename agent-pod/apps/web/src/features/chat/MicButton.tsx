import { memo, useEffect, useRef, useState } from 'react';
import clsx from 'clsx';
import { Mic } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { data } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { appendDictated, dictationAvailable, startDictation, type DictationSession } from './dictation.ts';

/**
 * Dictation into the composer. The button only exists where the browser has a
 * speech recognizer, which on a phone is the same service the keyboard uses.
 */
export const MicButton = memo(function MicButton({ sessionId }: { sessionId: Id }) {
  const [listening, setListening] = useState(false);
  const [interim, setInterim] = useState('');
  const sessionRef = useRef<DictationSession | null>(null);
  const available = dictationAvailable();

  useEffect(
    () => () => {
      sessionRef.current?.stop();
      sessionRef.current = null;
    },
    [],
  );

  if (!available) return null;

  const stop = () => {
    sessionRef.current?.stop();
    sessionRef.current = null;
    setListening(false);
    setInterim('');
  };

  const start = () => {
    const started = startDictation({
      onInterim: setInterim,
      onFinal: (text) => {
        setInterim('');
        const current = ui().drafts[sessionId] ?? '';
        ui().setDraft(sessionId, appendDictated(current, text));
      },
      onEnd: () => {
        sessionRef.current = null;
        setListening(false);
        setInterim('');
      },
      onError: (message) => data().toast('warn', message),
    });
    if (!started) return;
    sessionRef.current = started;
    setListening(true);
  };

  return (
    <button
      type="button"
      className={clsx('chat-round chat-mic', listening && 'chat-mic-on')}
      aria-pressed={listening}
      aria-label={listening ? 'Stop dictation' : 'Dictate'}
      title={listening ? (interim ? `Hearing: ${interim}` : 'Listening. Press to stop.') : 'Dictate'}
      onClick={() => (listening ? stop() : start())}
    >
      <Mic size={15} />
    </button>
  );
});
