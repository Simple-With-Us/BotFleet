// The chat text size control, in the General settings pane.
//
// The choice is a reading size, not account state:  it stays on this device
// and applies to the transcript at once.
import {
  CHAT_TEXT_SIZES,
  saveChatTextSize,
  useChatTextSize,
  type ChatTextSizeId,
} from "@/lib/chat-text-size";
import { cn } from "@/lib/cn";

export function ChatTextSizePicker() {
  const active = useChatTextSize();

  const choose = (id: ChatTextSizeId) => saveChatTextSize(id);

  return (
    <div role="radiogroup" aria-label="Chat Text Size" className="grid gap-2 sm:grid-cols-2">
      {CHAT_TEXT_SIZES.map((size) => {
        const selected = size.id === active;
        return (
          <button
            key={size.id}
            type="button"
            role="radio"
            aria-checked={selected}
            onClick={() => choose(size.id)}
            className={cn(
              "flex items-center justify-between gap-3 rounded-xl border px-3 py-2 text-left transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent/40",
              selected
                ? "border-accent bg-accent/10 text-ink ring-1 ring-accent/30"
                : "border-hairline/50 bg-inset text-ink-secondary hover:border-hairline hover:bg-raised hover:text-ink",
            )}
          >
            <span className="text-[13px] font-medium">{size.name}</span>
            <span className="text-[11.5px] text-ink-secondary">{Math.round(size.scale * 100)}%</span>
          </button>
        );
      })}
    </div>
  );
}
