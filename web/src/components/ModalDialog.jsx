import { useEffect, useRef } from "react";
import "./ModalDialog.css";

// Keep open/close in the browser's top layer. React owns the contents only.
export default function ModalDialog({ onClose, busy = false, className = "", children, ...props }) {
  const ref = useRef(null);
  const mounted = useRef(false);
  useEffect(() => {
    const dialog = ref.current;
    mounted.current = true;
    // React's autoFocus focuses during mounting while the dialog is still closed.
    // Set the native attribute before showModal so the browser chooses the field.
    dialog.querySelector("[data-initial-focus]")?.setAttribute("autofocus", "");
    dialog.showModal();
    return () => { mounted.current = false; dialog.close(); };
  }, []);
  return <dialog {...props} ref={ref} className={`native-modal ${className}`}
    onCancel={event => { if (busy) event.preventDefault(); }}
    onClose={() => { if (mounted.current && !ref.current?.open) onClose(); }}>
    {children}
  </dialog>;
}
