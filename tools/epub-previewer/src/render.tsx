import { Fragment } from "react";
import { renderToString } from "react-dom/server";
import path from "path";
import type { BookMeta, EpubEntry } from "./epub";

interface TreeNode {
  name: string;
  fullPath: string;
  size?: number;
  children: Map<string, TreeNode>;
}

function formatSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function buildTree(entries: EpubEntry[]): TreeNode {
  const root: TreeNode = { name: "", fullPath: "", children: new Map() };

  const files = [...entries]
    .filter((e) => !e.isDirectory)
    .sort((a, b) => a.entryName.localeCompare(b.entryName));

  for (const entry of files) {
    const parts = entry.entryName.split("/").filter(Boolean);
    let current = root;

    for (let i = 0; i < parts.length; i++) {
      const part = parts[i];
      if (!current.children.has(part)) {
        const fp = parts.slice(0, i + 1).join("/");
        current.children.set(part, {
          name: part,
          fullPath: fp,
          children: new Map(),
        });
      }
      current = current.children.get(part)!;
      if (i === parts.length - 1) {
        current.size = entry.size;
      }
    }
  }

  return root;
}

function htmlShell(body: string, title: string): string {
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>${escapeHtml(title)}</title>
<script src="https://cdn.tailwindcss.com"></script>
<style>
  .shiki { margin: 0; padding: 1rem; border-radius: 0.375rem; overflow-x: auto; font-size: 0.8125rem; line-height: 1.5; }
  .shiki code { counter-reset: step; counter-increment: step 0; }
  .shiki code .line::before { content: counter(step); counter-increment: step; width: 3ch; margin-right: 1.5ch; display: inline-block; text-align: right; color: rgba(115,138,148,.4); }
</style>
</head>
<body class="bg-zinc-950 text-zinc-100">${body}</body>
</html>`;
}

function escapeHtml(s: string): string {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function Header({
  fileName,
  fileSize,
  entryName,
  entrySize,
}: {
  fileName: string;
  fileSize: number;
  entryName?: string;
  entrySize?: number;
}) {
  return (
    <header className="h-12 flex items-center px-4 bg-zinc-900 border-b border-zinc-800 shrink-0 gap-2">
      <a href="/" className="text-zinc-100 hover:text-blue-400 font-medium text-sm">
        {fileName}
      </a>
      <span className="text-zinc-500 text-sm">
        {formatSize(fileSize)}
      </span>
      {entryName && (
        <>
          <span className="text-zinc-600">{"/"}</span>
          <span className="text-zinc-300 text-sm font-mono">{entryName}</span>
          {entrySize !== undefined && (
            <span className="text-zinc-500 text-sm">
              {formatSize(entrySize)}
            </span>
          )}
        </>
      )}
    </header>
  );
}

function MetadataSection({ meta }: { meta: BookMeta }) {
  const fields: [string, string | string[]][] = [
    ["Title", meta.title],
    ["Author", meta.author],
    ["Language", meta.language],
    ["Date", meta.date],
    ["Publisher", meta.publisher],
    ["Subjects", meta.subjects],
    ["Cover", meta.coverImagePath],
    ["Description", meta.description],
  ];

  const visible = fields.filter(([, v]) =>
    Array.isArray(v) ? v.length > 0 : !!v
  );

  if (visible.length === 0) return null;

  return (
    <section className="mb-8">
      <h2 className="text-sm font-semibold mb-3 text-zinc-400 uppercase tracking-wide">
        Metadata
      </h2>
      <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1.5">
        {visible.map(([label, value]) => (
          <Fragment key={label}>
            <dt className="text-zinc-500 text-sm">{label}</dt>
            <dd className="text-zinc-200 text-sm">
              {label === "Cover" && typeof value === "string" ? (
                <a
                  href={`/${value}`}
                  className="text-blue-400 hover:text-blue-300"
                >
                  {value}
                </a>
              ) : Array.isArray(value) ? (
                value.join(", ")
              ) : (
                String(value)
              )}
            </dd>
          </Fragment>
        ))}
      </dl>
    </section>
  );
}

function FileTreeNode({ node }: { node: TreeNode }) {
  const children = [...node.children.values()];
  if (children.length === 0) return null;

  return (
    <ul className="ml-4 space-y-0.5">
      {children.map((child) => {
        const isDir = child.children.size > 0;
        return (
          <li key={child.name}>
            {isDir ? (
              <>
                <span className="text-zinc-400 text-sm font-mono">
                  {child.name}/
                </span>
                <FileTreeNode node={child} />
              </>
            ) : (
              <a
                href={`/${encodeURI(child.fullPath)}`}
                className="text-blue-400 hover:text-blue-300 text-sm font-mono group"
              >
                {child.name}
                <span className="text-zinc-600 ml-1.5 group-hover:text-zinc-500">
                  {formatSize(child.size!)}
                </span>
              </a>
            )}
          </li>
        );
      })}
    </ul>
  );
}

export function renderHomePage(params: {
  meta: BookMeta;
  entries: EpubEntry[];
  fileName: string;
  fileSize: number;
}): string {
  const tree = buildTree(params.entries);

  const body = renderToString(
    <div className="h-dvh flex flex-col">
      <Header fileName={params.fileName} fileSize={params.fileSize} />
      <main className="flex-1 overflow-y-auto p-6">
        <div className="max-w-3xl mx-auto">
          <MetadataSection meta={params.meta} />
          <section>
            <h2 className="text-sm font-semibold mb-3 text-zinc-400 uppercase tracking-wide">
              Files
            </h2>
            <FileTreeNode node={tree} />
          </section>
        </div>
      </main>
    </div>
  );

  return htmlShell(body, `${params.fileName} — EPUB Previewer`);
}

function ViewToggle({ entryName, view }: { entryName: string; view: "source" | "rendered" }) {
  const base = "px-3 py-1 text-sm font-medium transition-colors";
  const active = "bg-blue-600 text-white";
  const idle = "bg-zinc-900 text-zinc-400 hover:text-zinc-200";
  const href = `/${encodeURI(entryName)}`;
  return (
    <div className="mb-4 inline-flex rounded-md overflow-hidden border border-zinc-700">
      <a href={href} className={`${base} ${view === "source" ? active : idle}`}>
        Source
      </a>
      <a href={`${href}?view=rendered`} className={`${base} ${view === "rendered" ? active : idle}`}>
        Rendered
      </a>
    </div>
  );
}

export function renderFilePage(params: {
  fileName: string;
  fileSize: number;
  entryName: string;
  entrySize: number;
  highlightedHtml?: string | null;
  imageDataUri?: string | null;
  binaryType?: string;
  renderable?: boolean;
  view?: "source" | "rendered";
  rawUrl?: string;
}): string {
  const view = params.view ?? "source";
  const body = renderToString(
    <div className="h-dvh flex flex-col">
      <Header
        fileName={params.fileName}
        fileSize={params.fileSize}
        entryName={params.entryName}
        entrySize={params.entrySize}
      />
      <main className="flex-1 overflow-y-auto p-6">
        <div className="max-w-5xl mx-auto">
          {params.renderable && (
            <ViewToggle entryName={params.entryName} view={view} />
          )}
          {view === "rendered" && params.rawUrl ? (
            <iframe
              src={params.rawUrl}
              title={params.entryName}
              className="w-full h-[82vh] bg-white rounded border border-zinc-800"
            />
          ) : params.highlightedHtml ? (
            <div
              dangerouslySetInnerHTML={{ __html: params.highlightedHtml }}
            />
          ) : params.imageDataUri ? (
            <div className="flex justify-center">
              <img
                src={params.imageDataUri}
                alt={params.entryName}
                className="max-w-full max-h-[80vh] object-contain rounded"
              />
            </div>
          ) : (
            <div className="flex items-center justify-center h-32 bg-zinc-900 rounded-lg border border-zinc-800">
              <span className="text-zinc-400 text-sm">
                {params.binaryType || "Binary"} file —{" "}
                {formatSize(params.entrySize)}
              </span>
            </div>
          )}
        </div>
      </main>
    </div>
  );

  return htmlShell(body, `${params.entryName} — ${params.fileName}`);
}

export function renderNotFound(params: {
  fileName: string;
  fileSize: number;
  attempted: string;
}): string {
  const body = renderToString(
    <div className="h-dvh flex flex-col">
      <Header fileName={params.fileName} fileSize={params.fileSize} />
      <main className="flex-1 overflow-y-auto p-6">
        <div className="max-w-3xl mx-auto text-center mt-20">
          <p className="text-zinc-400 text-lg">File not found in EPUB</p>
          <p className="text-zinc-600 text-sm mt-2 font-mono">
            {params.attempted}
          </p>
          <a
            href="/"
            className="text-blue-400 hover:text-blue-300 text-sm mt-4 inline-block"
          >
            Back to overview
          </a>
        </div>
      </main>
    </div>
  );

  return htmlShell(body, `Not Found — ${params.fileName}`);
}
