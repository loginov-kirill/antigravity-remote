import { useData } from '../state/store.ts';

export function Toasts() {
  const toasts = useData((s) => s.toasts);
  const dismiss = useData((s) => s.dismissToast);
  if (!toasts.length) return null;
  return (
    <div className="toasts" role="status" aria-live="polite">
      {toasts.map((toast) => (
        <button key={toast.id} type="button" className="toast" data-level={toast.level} onClick={() => dismiss(toast.id)}>
          {toast.text}
        </button>
      ))}
    </div>
  );
}
