/**
 * Dictation through the browser's own speech recognition. Safari and Chrome
 * hand the audio to the platform service (Apple's or Google's), the same one
 * the on-screen keyboard's microphone uses; nothing goes through Pod. The
 * feature is simply absent where the browser has no recognizer.
 */

interface SpeechAlternative {
  transcript: string;
}
interface SpeechResult {
  readonly length: number;
  isFinal: boolean;
  [index: number]: SpeechAlternative;
}
interface SpeechResultList {
  readonly length: number;
  [index: number]: SpeechResult;
}
interface SpeechEvent {
  resultIndex: number;
  results: SpeechResultList;
}
interface SpeechErrorEvent {
  error: string;
}

interface Recognition {
  lang: string;
  continuous: boolean;
  interimResults: boolean;
  start(): void;
  stop(): void;
  abort(): void;
  onresult: ((event: SpeechEvent) => void) | null;
  onerror: ((event: SpeechErrorEvent) => void) | null;
  onend: (() => void) | null;
}

type RecognitionConstructor = new () => Recognition;

function constructor(): RecognitionConstructor | null {
  if (typeof window === 'undefined') return null;
  const api = window as unknown as {
    SpeechRecognition?: RecognitionConstructor;
    webkitSpeechRecognition?: RecognitionConstructor;
  };
  return api.SpeechRecognition ?? api.webkitSpeechRecognition ?? null;
}

export function dictationAvailable(): boolean {
  return constructor() !== null;
}

/** A word the recognizer is still unsure about is shown, then replaced by the final text. */
export interface DictationHandlers {
  /** Text recognized so far since the last `onFinal`, still subject to change. */
  onInterim(text: string): void;
  /** A settled passage. Append it to the draft and forget the interim text. */
  onFinal(text: string): void;
  /** The recognizer stopped, by itself or because `stop` was called. */
  onEnd(): void;
  onError(message: string): void;
}

export interface DictationSession {
  stop(): void;
}

const MESSAGES: Record<string, string> = {
  'not-allowed': 'Microphone access was refused. Allow it for this page and try again.',
  'service-not-allowed': 'This browser will not use its speech service on this page.',
  'audio-capture': 'No microphone was found.',
  network: 'The speech service could not be reached.',
};

/**
 * Start listening. Returns null when the browser has no recognizer, so the
 * caller can keep its button hidden.
 */
export function startDictation(handlers: DictationHandlers, lang?: string): DictationSession | null {
  const Ctor = constructor();
  if (!Ctor) return null;
  const recognition = new Ctor();
  recognition.lang = lang ?? navigator.language ?? 'en-US';
  recognition.continuous = true;
  recognition.interimResults = true;

  recognition.onresult = (event) => {
    let interim = '';
    for (let index = event.resultIndex; index < event.results.length; index += 1) {
      const result = event.results[index];
      if (!result) continue;
      const text = result[0]?.transcript ?? '';
      if (result.isFinal) handlers.onFinal(text.trim());
      else interim += text;
    }
    handlers.onInterim(interim.trim());
  };
  recognition.onerror = (event) => {
    // A pause in the speech is reported as an error by some browsers; it is not one.
    if (event.error === 'no-speech' || event.error === 'aborted') return;
    handlers.onError(MESSAGES[event.error] ?? `Dictation stopped: ${event.error}`);
  };
  recognition.onend = () => handlers.onEnd();

  try {
    recognition.start();
  } catch {
    // Already running in another view: treat it as a refusal rather than crashing.
    handlers.onError('Dictation is already running somewhere else.');
    return null;
  }
  return {
    stop: () => {
      try {
        recognition.stop();
      } catch {
        // Already stopped.
      }
    },
  };
}

/** Put a dictated passage into a draft: one space between sentences, nothing doubled. */
export function appendDictated(draft: string, text: string): string {
  const piece = text.trim();
  if (!piece) return draft;
  if (!draft) return piece;
  return /\s$/.test(draft) ? `${draft}${piece}` : `${draft} ${piece}`;
}
