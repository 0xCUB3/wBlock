const UPSTREAM_URL =
  "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=bpc-paywall-filter.txt&branch=master";

const OBJECT_KEY = "bpc-paywall-filter.txt";
const CANONICAL_CACHE_URL = "https://bpc-filter-proxy.internal/bpc-paywall-filter.txt";

// Served to any client that still hits the worker URL directly. Long enough
// that legacy installs cost a handful of invocations a day instead of thousands.
const LEGACY_CACHE_TTL = 6 * 60 * 60;
const UPSTREAM_TIMEOUT_MS = 15_000;
const MAX_UPSTREAM_BYTES = 20 * 1024 * 1024;

const UPSTREAM_HEADERS = {
  "User-Agent":
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
  Accept: "text/plain,*/*;q=0.9",
  "Accept-Language": "en-US,en;q=0.9",
  Referer: "https://gitflic.ru/",
  "Sec-Fetch-Dest": "document",
  "Sec-Fetch-Mode": "navigate",
  "Sec-Fetch-Site": "same-origin",
};

function looksLikeFilterList(body) {
  if (body.length < 1000) return false;
  const head = body.slice(0, 512).toLowerCase();
  if (head.startsWith("<!doctype") || head.startsWith("<html")) return false;
  if (
    body.includes("ddos-guard") ||
    body.includes("DDoS protection") ||
    body.includes("checking your browser")
  ) {
    return false;
  }
  return true;
}

async function readBoundedText(response, maxBytes) {
  const contentLength = Number(response.headers.get("content-length"));
  if (Number.isFinite(contentLength) && contentLength > maxBytes) {
    throw new Error(`upstream body exceeds ${maxBytes} bytes (${contentLength})`);
  }
  if (!response.body) {
    const text = await response.text();
    if (new TextEncoder().encode(text).byteLength > maxBytes) {
      throw new Error(`upstream body exceeds ${maxBytes} bytes`);
    }
    return text;
  }
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel();
        throw new Error(`upstream body exceeds ${maxBytes} bytes`);
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder("utf-8", { fatal: true }).decode(merged);
}

async function fetchUpstream() {
  const upstream = await fetch(UPSTREAM_URL, {
    headers: UPSTREAM_HEADERS,
    redirect: "follow",
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });
  if (!upstream.ok) {
    throw new Error(`upstream status ${upstream.status}`);
  }
  const body = await readBoundedText(upstream, MAX_UPSTREAM_BYTES);
  if (!looksLikeFilterList(body)) {
    throw new Error("upstream returned invalid content");
  }
  return body;
}

function etagMatches(ifNoneMatch, etag) {
  if (!ifNoneMatch || !etag) return false;
  const normalize = (value) => value.trim().replace(/^W\//i, "");
  const target = normalize(etag);
  return ifNoneMatch.split(",").some((token) => {
    const trimmed = token.trim();
    return trimmed === "*" || normalize(trimmed) === target;
  });
}

function shapeResponseForRequest(request, sourceResponse) {
  const headers = new Headers(sourceResponse.headers);
  const etag = headers.get("ETag");
  if (etagMatches(request.headers.get("If-None-Match"), etag)) {
    return new Response(null, { status: 304, headers });
  }
  if (request.method === "HEAD") {
    return new Response(null, { status: sourceResponse.status, headers });
  }
  return sourceResponse;
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

// Pulls the list from gitflic and writes it to R2 only when the content changed,
// so the object's ETag and Last-Modified stay stable between real updates and
// clients keep getting 304s.
async function refresh(env) {
  const body = await fetchUpstream();
  const digest = await sha256Hex(body);
  const existing = await env.BPC_BUCKET.head(OBJECT_KEY);
  if (existing?.customMetadata?.sha256 === digest) {
    return { changed: false, bytes: body.length };
  }
  await env.BPC_BUCKET.put(OBJECT_KEY, body, {
    httpMetadata: {
      contentType: "text/plain; charset=utf-8",
      cacheControl: `public, max-age=${LEGACY_CACHE_TTL}`,
    },
    customMetadata: { sha256: digest, fetchedAt: new Date().toISOString() },
  });
  return { changed: true, bytes: body.length };
}

export default {
  async scheduled(_event, env, ctx) {
    ctx.waitUntil(
      refresh(env).then(
        (r) => console.log(`bpc refresh: changed=${r.changed} bytes=${r.bytes}`),
        (err) => console.error(`bpc refresh failed: ${err.message}`)
      )
    );
  },

  // Legacy path for installs that still point at the worker URL. Serves the R2
  // copy through the edge cache; never talks to gitflic on the request path.
  async fetch(request, env, ctx) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: { Allow: "GET, HEAD" },
      });
    }

    const cache = caches.default;
    const cacheKey = new Request(CANONICAL_CACHE_URL, { method: "GET" });
    const cached = await cache.match(cacheKey);
    if (cached) {
      return shapeResponseForRequest(request, cached);
    }

    const object = await env.BPC_BUCKET.get(OBJECT_KEY);
    if (!object) {
      return new Response("filter list not yet mirrored", { status: 503 });
    }
    const response = new Response(object.body, {
      headers: {
        "Content-Type": "text/plain; charset=utf-8",
        "Cache-Control": `public, max-age=${LEGACY_CACHE_TTL}`,
        ETag: object.httpEtag,
        "Last-Modified": object.uploaded.toUTCString(),
        "Access-Control-Allow-Origin": "*",
      },
    });
    ctx.waitUntil(cache.put(cacheKey, response.clone()));
    return shapeResponseForRequest(request, response);
  },
};
