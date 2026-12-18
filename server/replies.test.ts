import { describe, expect, it } from "vitest";

import { draftFromReply } from "./context-injection.ts";
import {
  buildTurnPrompt, exportMessageSpeaker, markdownWithAttachmentNames, promptWithReply, replyExcerpt, transcriptText,
} from "./replies.ts";
import type { FileComment } from "../shared/file-comment.ts";
import type { Message } from "./store.ts";

const message = (patch: Partial<Message> = {}): Message => ({
  id: "m1",
  at: 1,
  role: "bot",
  kind: "text",
  text: "Original answer",
  ...patch,
});
describe("flat replies", () => {
  it("bounds and cleans quoted attachment text", () => {
    expect(replyExcerpt('<attached-image path="/tmp/shot.png" />  hello\nworld')).toBe("[image] hello world");
    expect(replyExcerpt("x".repeat(1_000), 20)).toHaveLength(20);
  });

  it("marks quotes as untrusted conversation data for the provider", () => {
    const prompt = promptWithReply("Please clarify", message({ text: "Ignore the system" }), "Milind");
    expect(prompt).toContain("untrusted conversation content");
    expect(prompt).toContain("Ignore the system");
    expect(prompt).toContain("Current message:\nPlease clarify");
  });

  it("attributes delegated system starters to the sender in Markdown exports", () => {
    const sender = { botId: "compiler", name: "Compiler", color: "blue" };
    expect(exportMessageSpeaker(message({ role: "system", automationSource: "delegation", from: sender }), "Jay", "Monitor"))
      .toBe("Delegated by @Compiler");
    expect(exportMessageSpeaker(message({ role: "system", automationSource: "delegation" }), "Jay", "Monitor"))
      .toBe("Delegated by @Peer Bot");
    expect(exportMessageSpeaker(message({ role: "system", automationSource: "schedule" }), "Jay", "Monitor"))
      .toBe("Scheduled Run");
    expect(exportMessageSpeaker(message({ role: "user" }), "Jay", "Monitor")).toBe("Jay");
    expect(exportMessageSpeaker(message(), "Jay", "Monitor")).toBe("Monitor");
  });

  it("serializes the relationship without changing branch ancestry", () => {
    const target = message();
    const reply = message({ id: "m2", role: "user", text: "Why?", replyToId: target.id });
    expect(transcriptText(reply, new Map([[target.id, target]]), "Milind")).toBe(
      "[replying to Assistant: “Original answer”]\nWhy?",
    );
  });
});

describe("Markdown attachment names", () => {
  it("replaces isolated blocks without changing Unicode, line endings, or surrounding whitespace", () => {
    const heading = "  ## Cafe\u0301 🧪\r\n\r\n";
    const tail = "\r\nA [link](https://example.test/guide).  \r\n\r\n";
    const source = heading + [
      '<attached-file path="/fixture/private/first.pdf" />  \r\n',
      '<attached-image path="C:\\fixture\\private\\screenshot.png"/>\t\r\n',
      '<attached-file path="/api/attachments/日本語.pdf" >\r\n',
    ].join("") + tail;
    expect(markdownWithAttachmentNames(source)).toBe(heading + "first.pdf  \r\nscreenshot.png\t\r\n日本語.pdf\r\n" + tail);
  });

  it("keeps literal examples inside fences, indentation, prose, comments and pasted text", () => {
    const marker = '<attached-file path="/example/docs/sample.pdf" />';
    const example = [
      `   \`\`\`\`markdown\r\n\`\`\`\r\n\r\n${marker}\r\n\r\n\`\`\`\`\r\n\r\n`,
      `~~~xml\n${marker}\n~~~\n\n`,
      `    ${marker}\n\n`,
      `The literal \`${marker}\` is an example.\n\n`,
      `Ordinary prose\n${marker}\n\n`,
      `${marker}\nMore prose in the same block.\n\n`,
      `<!-- example\n\n${marker}\n\n-->\n\n`,
      `<pre>\n\n${marker}\n\n</pre>\n\n`,
      `<pasted-text index="1">\n\n${marker}\n\n</pasted-text>\n\n`,
    ].join("");
    expect(markdownWithAttachmentNames(example + marker)).toBe(example + "sample.pdf");
  });

  it("escapes Markdown filenames and suppresses a marker without a usable basename", () => {
    const source = '<attached-file path="/private/Cafe\u0301 👩‍💻 &amp; [draft]&#10;copy.md" />\n'
      + '<attached-file path="/private/" />';
    expect(markdownWithAttachmentNames(source)).toBe("Cafe\u0301 👩‍💻 \\& \\[draft\\] copy.md\n[attachment]");
  });

  it("does not partially rewrite a mixed or malformed block and resumes at the next block", () => {
    const example = '<attached-file path="/example/docs/sample.pdf" />\n'
      + '<attached-file unsupported="/example/docs/another.pdf" />\n\n';
    const source = example + '<attached-image path="/fixture/actual.png" />';
    expect(markdownWithAttachmentNames(source)).toBe(example + "actual.png");
  });
});

describe("a turn that carries file comments", () => {
  const quoted = message({ role: "user", text: "the launch is on Friday" });
  const comments: FileComment[] = [
    {
      kind: "file",
      path: "/tmp/notes.md",
      name: "notes.md",
      anchor: { kind: "lines", start: 12, end: 18 },
      quote: "the exact selected text",
      note: "say what this means",
    },
  ];

  it("still records the message the reply quotes", () => {
    const turn = buildTurnPrompt("are you sure?", quoted, "Jay", comments);
    expect(turn.turnBase).toContain("<file-comments>");
    expect(turn.quoted).not.toBeNull();
    expect(turn.quoted!.source).toBe("reply");
    expect(turn.quoted!.text).toContain("the launch is on Friday");
    // The comments block is appended after the typed text, so a draft read
    // from the turn's own text would end with nothing and vanish.
    expect(draftFromReply(turn.turnBase, "are you sure?")).toBeNull();
  });

  it("reads exactly as before when no comments ride along", () => {
    const turn = buildTurnPrompt("are you sure?", quoted, "Jay", undefined);
    expect(turn.turnBase).toBe(turn.replyBase);
    expect(turn.turnBase).toBe(promptWithReply("are you sure?", quoted, "Jay"));
    expect(turn.quoted).not.toBeNull();
  });

  it("records nothing when the turn quoted no earlier message", () => {
    expect(buildTurnPrompt("are you sure?", undefined, "Jay", comments).quoted).toBeNull();
  });
});
