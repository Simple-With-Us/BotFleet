// Save a string to a file through a temporary object URL — the same shape
// team-files.ts uses for its Markdown and JSON exports. The anchor is appended
// to the document before it is clicked, because a detached anchor does not
// always start a download, and the object URL is revoked a second later so the
// browser has taken the blob first.
export function downloadTextFile(name: string, contents: string, mime = "text/plain;charset=utf-8"): void {
  const blob = new Blob([contents], { type: mime });
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = name;
  document.body.appendChild(link);
  link.click();
  link.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1_000);
}
