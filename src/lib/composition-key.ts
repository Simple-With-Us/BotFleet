import type { KeyboardEvent as ReactKeyboardEvent } from "react";

/** Some WebKit versions end composition just before the confirming keydown.
 * The legacy IME key code still identifies that event. */
export function isCompositionKey(event: KeyboardEvent): boolean {
  return event.isComposing || event.keyCode === 229;
}

/** Leave candidate selection to the text input without passing the key on to
 * a surrounding modal, the command palette or a window shortcut. */
export function keepCompositionKey(event: ReactKeyboardEvent): boolean {
  if (!isCompositionKey(event.nativeEvent)) return false;
  event.stopPropagation();
  return true;
}
