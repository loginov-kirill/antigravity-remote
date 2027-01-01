// Dictation into a text field of the editor or of the panel for selected text.
// Safari's own dictation shows the words while you talk. Where it is missing or refuses to work, the
// sound is recorded and the Mac writes it down after the stop.
(() => {
  if (globalThis.AGWVoice) return;

  const core = globalThis.AGWEditorCore;
  const { ask } = globalThis.AGWKit;
  const Speech = globalThis.SpeechRecognition || globalThis.webkitSpeechRecognition;

  // `isOpen` tells whether anybody still waits for the words, `showMic` redraws the button.
  globalThis.AGWVoice = ({ input, fit, say, showMic, lang, isOpen, hint }) => ({
    session: null,
    recording: null,
    liveFails: !Speech,
    wanted: false,
    // A recording the Mac has not written down yet, kept so that a lost connection loses no words.
    unsent: null,
    before: '',
    phrases: [],
    cuts: [],

    show() {
      input.value = core.dictatedText(this.before, this.phrases, this.cuts);
      fit();
    },

    cut(n) {
      if (!this.wanted) return;
      if (this.recording) {
        this.recording.cuts.push({ n, at: Date.now() - this.recording.started });
        return;
      }
      const phrase = Math.max(0, this.phrases.length - 1);
      this.cuts.push({ n, phrase, offset: (this.phrases[phrase] || '').length });
      this.show();
    },

    forget(n) {
      this.cuts = this.cuts.filter((c) => c.n !== n);
      if (this.recording) this.recording.cuts = this.recording.cuts.filter((c) => c.n !== n);
    },

    start() {
      this.unsent = null;
      if (this.liveFails) {
        this.record();
        return;
      }
      this.wanted = true;
      this.listen();
      showMic();
      say(hint);
    },

    listen() {
      this.before = input.value;
      this.phrases = [];
      this.cuts = [];
      const session = new Speech();
      session.lang = lang();
      session.continuous = true;
      session.interimResults = true;
      session.onresult = (event) => {
        if (this.session !== session) return;
        this.phrases = [...event.results].map((r) => r[0].transcript);
        this.show();
      };
      session.onerror = (event) => {
        if (['not-allowed', 'service-not-allowed', 'language-not-supported', 'audio-capture'].includes(event.error)) {
          this.session = null;
          this.liveFails = true;
          if (this.wanted) this.record();
        }
      };
      session.onend = () => {
        if (this.session !== session) return;
        this.session = null;
        // The recogniser stops by itself after a pause. Keep going until the button is tapped.
        if (this.wanted && isOpen()) this.listen();
        else { this.wanted = false; showMic(); }
      };
      this.session = session;
      try {
        session.start();
      } catch {
        this.session = null;
        this.liveFails = true;
        this.record();
      }
    },

    async record() {
      this.wanted = true;
      showMic();
      let stream;
      try {
        stream = await navigator.mediaDevices.getUserMedia({ audio: true });
        const type = ['audio/mp4', 'audio/webm'].find((t) => MediaRecorder.isTypeSupported(t));
        const recorder = new MediaRecorder(stream, { mimeType: type, audioBitsPerSecond: 48000 });
        const chunks = [];
        recorder.ondataavailable = (event) => chunks.push(event.data);
        recorder.start();
        this.recording = { recorder, stream, chunks, cuts: [], started: Date.now() };
        // Nobody dictates an edit for three minutes. This is a microphone somebody forgot.
        this.recording.limit = setTimeout(() => this.stop(), 180000);
      } catch {
        if (stream) stream.getTracks().forEach((t) => t.stop());
        this.wanted = false;
        this.unavailable();
        return;
      }
      if (!this.wanted || !isOpen()) this.stop();
      else say('Recording. Tap the microphone again to finish.');
    },

    async finishRecording() {
      const { recorder, stream, chunks, cuts, started, limit } = this.recording;
      this.recording = null;
      clearTimeout(limit);
      const length = Math.max(1, Date.now() - started);
      // Safari ends a recording by itself when something else takes the microphone. What was said
      // before that is still here, and waiting for another end would never finish.
      if (recorder.state !== 'inactive') {
        await new Promise((resolve) => {
          recorder.onstop = resolve;
          setTimeout(resolve, 3000);
          recorder.stop();
        });
      }
      stream.getTracks().forEach((t) => t.stop());
      if (!isOpen()) return;
      if (!chunks.some((chunk) => chunk.size)) {
        say('The microphone recorded nothing. Try again or type.', true);
        return;
      }
      const bytes = new Uint8Array(await new Blob(chunks).arrayBuffer());
      let binary = '';
      for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
      this.unsent = { audio: btoa(binary), cuts, length };
      await this.writeDown();
    },

    async writeDown() {
      const { audio, cuts, length } = this.unsent;
      say('Writing down what you said');
      const reply = await ask({ kind: 'voice', audio, lang: lang() });
      // Silence stays silence, only a recording that never got through is worth another try.
      if (reply.ok || !reply.retry || !isOpen()) this.unsent = null;
      if (!isOpen()) return;
      if (!reply.ok) {
        say(`${reply.error || 'Could not understand the recording'}${this.unsent ? '. Your voice is kept, tap again to retry.' : ''}`, true);
        return;
      }
      // The Mac returns no word times, so a mark goes to the same share of the text as of the time.
      this.before = input.value;
      this.phrases = [reply.text];
      this.cuts = cuts.map(({ n, at }) => ({ n, phrase: 0, offset: Math.round((reply.text.length * at) / length) }));
      this.show();
      say('');
    },

    // Resolves after the last words have arrived.
    stop() {
      this.wanted = false;
      showMic();
      if (this.recording) return this.finishRecording();
      if (this.unsent && isOpen()) return this.writeDown();
      const { session } = this;
      if (!session) return Promise.resolve();
      return new Promise((resolve) => {
        const done = () => { clearTimeout(limit); resolve(); };
        const limit = setTimeout(() => { if (this.session === session) this.session = null; resolve(); }, 1500);
        session.addEventListener('end', done, { once: true });
        session.stop();
      });
    },

    unavailable() {
      showMic();
      input.focus();
      say('Safari gave no microphone here. Tap the microphone on the keyboard instead.', true);
    },
  });
})();
