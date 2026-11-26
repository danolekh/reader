import { existsSync, statSync } from "fs";
import path from "path";
import { createHighlighter, type Highlighter } from "shiki";
import { openEpub, extractMetadata, type Epub } from "./epub";
import { renderHomePage, renderFilePage, renderNotFound } from "./render";

const TEXT_EXTENSIONS = new Set([
  ".xml", ".xhtml", ".html", ".htm", ".css",
  ".opf", ".ncx", ".svg",
]);

const IMAGE_EXTENSIONS = new Set([
  ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp",
]);

const FONT_EXTENSIONS = new Set([".ttf", ".otf", ".woff", ".woff2"]);

const SHIKI_LANG_MAP: Record<string, string> = {
  ".xml": "xml",
  ".xhtml": "html",
  ".html": "html",
  ".htm": "html",
  ".css": "css",
  ".opf": "xml",
  ".ncx": "xml",
  ".svg": "xml",
};

const RENDERABLE_EXTENSIONS = new Set([".xhtml", ".html", ".htm"]);

function isTextFile(name: string): boolean {
  const ext = path.extname(name).toLowerCase();
  return TEXT_EXTENSIONS.has(ext) || path.basename(name) === "mimetype";
}

function isRenderable(name: string): boolean {
  return RENDERABLE_EXTENSIONS.has(path.extname(name).toLowerCase());
}

// The real content-type for serving an entry raw, so the browser renders/loads
// it the way a reader would (HTML as HTML, CSS as CSS, images/fonts as binaries).
function rawContentType(name: string): string {
  const ext = path.extname(name).toLowerCase();
  const map: Record<string, string> = {
    ".html": "text/html; charset=utf-8",
    ".htm": "text/html; charset=utf-8",
    ".xhtml": "text/html; charset=utf-8", // served as text/html so browsers render it
    ".css": "text/css; charset=utf-8",
    ".svg": "image/svg+xml",
    ".xml": "application/xml; charset=utf-8",
    ".opf": "application/xml; charset=utf-8",
    ".ncx": "application/xml; charset=utf-8",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".bmp": "image/bmp",
    ".ttf": "font/ttf",
    ".otf": "font/otf",
    ".woff": "font/woff",
    ".woff2": "font/woff2",
  };
  return map[ext] || "application/octet-stream";
}

function getShikiLang(name: string): string | null {
  const ext = path.extname(name).toLowerCase();
  return SHIKI_LANG_MAP[ext] || null;
}

function getMimeType(name: string): string {
  const ext = path.extname(name).toLowerCase();
  const map: Record<string, string> = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".bmp": "image/bmp",
  };
  return map[ext] || "application/octet-stream";
}

function classifyBinary(name: string): string {
  const ext = path.extname(name).toLowerCase();
  if (IMAGE_EXTENSIONS.has(ext)) return "Image";
  if (FONT_EXTENSIONS.has(ext)) return "Font";
  return "Binary";
}

function escapeHtml(s: string): string {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function highlightText(content: string): string {
  const escaped = escapeHtml(content);
  const lines = escaped.split("\n").map((l) => `<span class="line">${l}</span>`).join("\n");
  return `<pre class="shiki" style="background-color:#24292e;color:#e1e4e8"><code>${lines}</code></pre>`;
}

async function main() {
  const filepath = process.argv[2];
  if (!filepath) {
    console.error("Usage: bun run dev <epub filepath>");
    process.exit(1);
  }

  const resolved = path.resolve(filepath);
  if (!existsSync(resolved)) {
    console.error(`File not found: ${resolved}`);
    process.exit(1);
  }

  const fileName = path.basename(resolved);
  const fileSize = statSync(resolved).size;
  const epub = openEpub(resolved);
  const meta = extractMetadata(epub);

  const highlighter = await createHighlighter({
    themes: ["github-dark"],
    langs: ["xml", "html", "css"],
  });

  const server = Bun.serve({
    port: 3000,
    fetch(req) {
      const url = new URL(req.url);
      const pathname = decodeURIComponent(url.pathname);

      if (pathname === "/favicon.ico") {
        return new Response(null, { status: 204 });
      }

      // Raw passthrough: serve an entry with its true content-type. The rendered
      // <iframe> points here, and the chapter's relative CSS/image/font requests
      // resolve back under /raw/ too — so the browser renders it faithfully.
      if (pathname.startsWith("/raw/")) {
        const rawName = pathname.slice("/raw/".length);
        const data = epub.readBinary(rawName);
        if (!data) return new Response("Not found", { status: 404 });
        return new Response(data, {
          headers: { "Content-Type": rawContentType(rawName) },
        });
      }

      if (pathname === "/") {
        return html(renderHomePage({ meta, entries: epub.entries, fileName, fileSize }));
      }

      const entryName = pathname.slice(1);
      const entry = epub.entries.find((e) => e.entryName === entryName);

      if (!entry) {
        return html(renderNotFound({ fileName, fileSize, attempted: entryName }), 404);
      }

      const renderable = isRenderable(entryName);
      const view =
        renderable && url.searchParams.get("view") === "rendered"
          ? "rendered"
          : "source";

      let highlightedHtml: string | null = null;
      let imageDataUri: string | null = null;
      let binaryType: string | undefined;

      // In "rendered" view the iframe does the work — skip building the source view.
      if (view === "source") {
        if (isTextFile(entryName)) {
          const content = epub.readText(entryName);
          if (content) {
            const lang = getShikiLang(entryName);
            if (lang) {
              highlightedHtml = highlighter.codeToHtml(content, {
                lang,
                theme: "github-dark",
              });
            } else {
              highlightedHtml = highlightText(content);
            }
          }
        } else if (IMAGE_EXTENSIONS.has(path.extname(entryName).toLowerCase())) {
          const data = epub.readBinary(entryName);
          if (data) {
            const mime = getMimeType(entryName);
            imageDataUri = `data:${mime};base64,${data.toString("base64")}`;
          }
        } else {
          binaryType = classifyBinary(entryName);
        }
      }

      return html(
        renderFilePage({
          fileName,
          fileSize,
          entryName,
          entrySize: entry.size,
          highlightedHtml,
          imageDataUri,
          binaryType,
          renderable,
          view,
          rawUrl: `/raw/${encodeURI(entryName)}`,
        })
      );
    },
  });

  console.log(`\nEPUB Previewer — ${fileName}`);
  console.log(`http://localhost:${server.port}\n`);
}

function html(body: string, status = 200): Response {
  return new Response(body, {
    status,
    headers: { "Content-Type": "text/html; charset=utf-8" },
  });
}

main();
