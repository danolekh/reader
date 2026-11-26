import AdmZip from "adm-zip";
import path from "path";

export interface BookMeta {
  title: string;
  author: string;
  description: string;
  language: string;
  publisher: string;
  date: string;
  subjects: string[];
  coverImagePath: string;
}

export interface EpubEntry {
  entryName: string;
  isDirectory: boolean;
  size: number;
  compressedSize: number;
}

export interface Epub {
  entries: EpubEntry[];
  readText(entryName: string): string | null;
  readBinary(entryName: string): Buffer | null;
}

export function openEpub(filepath: string): Epub {
  const zip = new AdmZip(filepath);
  const zipEntries = zip.getEntries();

  const entries: EpubEntry[] = zipEntries.map((e) => ({
    entryName: e.entryName,
    isDirectory: e.isDirectory,
    size: e.header.size,
    compressedSize: e.header.compressedSize,
  }));

  return {
    entries,
    readText(entryName: string): string | null {
      const entry = zip.getEntry(entryName);
      if (!entry) return null;
      return entry.getData().toString("utf-8");
    },
    readBinary(entryName: string): Buffer | null {
      const entry = zip.getEntry(entryName);
      if (!entry) return null;
      return entry.getData();
    },
  };
}

function getOpfPath(epub: Epub): string | null {
  const container = epub.readText("META-INF/container.xml");
  if (!container) return null;
  const match = container.match(/rootfile[^>]*full-path="([^"]+)"/);
  return match ? match[1] : null;
}

function extractDcElement(opf: string, element: string): string {
  // Match <dc:element ...>content</dc:element>, handling attributes on the tag
  const re = new RegExp(`<dc:${element}[^>]*>([\\s\\S]*?)</dc:${element}>`, "i");
  const match = opf.match(re);
  return match ? match[1].trim() : "";
}

function extractAllDcElements(opf: string, element: string): string[] {
  const re = new RegExp(`<dc:${element}[^>]*>([\\s\\S]*?)</dc:${element}>`, "gi");
  const results: string[] = [];
  let match;
  while ((match = re.exec(opf)) !== null) {
    const val = match[1].trim();
    if (val) results.push(val);
  }
  return results;
}

function extractCoverPath(opf: string, opfDir: string): string {
  // EPUB 3: <item properties="cover-image" href="..."/>
  const epub3Match = opf.match(
    /<item[^>]*properties="[^"]*cover-image[^"]*"[^>]*href="([^"]+)"[^>]*\/?>/i
  );
  if (!epub3Match) {
    // Also check reversed attribute order
    const epub3AltMatch = opf.match(
      /<item[^>]*href="([^"]+)"[^>]*properties="[^"]*cover-image[^"]*"[^>]*\/?>/i
    );
    if (epub3AltMatch) {
      return resolveRelative(opfDir, epub3AltMatch[1]);
    }
  } else {
    return resolveRelative(opfDir, epub3Match[1]);
  }

  // EPUB 2: <meta name="cover" content="cover-id"/>
  const metaMatch = opf.match(
    /<meta[^>]*name="cover"[^>]*content="([^"]+)"[^>]*\/?>/i
  );
  if (!metaMatch) {
    // Reversed attribute order
    const metaAltMatch = opf.match(
      /<meta[^>]*content="([^"]+)"[^>]*name="cover"[^>]*\/?>/i
    );
    if (!metaAltMatch) return "";
    return lookupManifestHref(opf, opfDir, metaAltMatch[1]);
  }
  return lookupManifestHref(opf, opfDir, metaMatch[1]);
}

function lookupManifestHref(
  opf: string,
  opfDir: string,
  coverId: string
): string {
  // Find <item id="coverId" href="..."/>
  const escapedId = coverId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const itemMatch = opf.match(
    new RegExp(
      `<item[^>]*id="${escapedId}"[^>]*href="([^"]+)"[^>]*\\/?>`,
      "i"
    )
  );
  if (!itemMatch) {
    // Reversed attribute order
    const itemAltMatch = opf.match(
      new RegExp(
        `<item[^>]*href="([^"]+)"[^>]*id="${escapedId}"[^>]*\\/?>`,
        "i"
      )
    );
    if (!itemAltMatch) return "";
    return resolveRelative(opfDir, itemAltMatch[1]);
  }
  return resolveRelative(opfDir, itemMatch[1]);
}

function resolveRelative(opfDir: string, href: string): string {
  if (!opfDir) return href;
  return path.posix.join(opfDir, href);
}

export function extractMetadata(epub: Epub): BookMeta {
  const opfPath = getOpfPath(epub);
  if (!opfPath) {
    return emptyMeta();
  }

  const opf = epub.readText(opfPath);
  if (!opf) {
    return emptyMeta();
  }

  const opfDir = path.posix.dirname(opfPath);
  const normalizedOpfDir = opfDir === "." ? "" : opfDir;

  return {
    title: extractDcElement(opf, "title"),
    author: extractDcElement(opf, "creator"),
    description: stripHtml(extractDcElement(opf, "description")),
    language: extractDcElement(opf, "language"),
    publisher: extractDcElement(opf, "publisher"),
    date: extractDcElement(opf, "date"),
    subjects: extractAllDcElements(opf, "subject"),
    coverImagePath: extractCoverPath(opf, normalizedOpfDir),
  };
}

function stripHtml(text: string): string {
  return text.replace(/<[^>]+>/g, "").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&#39;/g, "'");
}

function emptyMeta(): BookMeta {
  return {
    title: "",
    author: "",
    description: "",
    language: "",
    publisher: "",
    date: "",
    subjects: [],
    coverImagePath: "",
  };
}
