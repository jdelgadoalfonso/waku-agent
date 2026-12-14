## The compile-time embed of `data/static/` and the static serving
## that answers from it (or from a checkout on disk): the asset
## table the compiler freezes in, the exact-name lookups over it,
## and `serveStatic`/`serveIndex`. Moved verbatim out of
## `dashboard.nim` (module-split slice 2, T3); `dashboard.nim`
## imports and re-exports this module so `import dashboard` keeps
## every name it had. `staticTypes` and `contentTypeFor` moved with
## the serving half they belong to.

import std/algorithm
import std/os
import std/strutils

import ./deps

const
  staticTypes* = [
    (".css", "text/css"),
    (".js", "text/javascript"),
    (".svg", "image/svg+xml"),
    (".html", "text/html; charset=utf-8"),
    (".woff2", "font/woff2"),
  ]
    ## Port of Python's `STATIC_TYPES`: the dashboard serves its own
    ## fonts instead of fetching them, hence `.woff2`.

proc contentTypeFor*(name: string): string =
  ## Port of `STATIC_TYPES.get(target.suffix, "application/octet-stream")`.
  let dot = name.rfind('.')
  let suffix = if dot >= 0: name[dot .. ^1] else: ""
  for (ext, ctype) in staticTypes:
    if suffix == ext:
      return ctype
  return "application/octet-stream"

# ---------------------------------------------------------------------------
# Compile-time asset embed (9a-1) — the dashboard frontend in the binary.
#
# `data/static/` holds 62 files / ~600 KB (largest: `style.css`,
# 67 KB) and EVERY one of them embeds byte-identically, the three
# `.woff2` fonts included: `staticRead` keeps raw bytes, so there is no
# escaping, no codegen pass and NO asset left behind for size or format.
# The checkout is only ever READ. Nothing under `design/` is edited
# (AGENTS.md rule 8), and LICENSE-BRAND's "included and unmodified"
# still holds: the design copies reach the binary exactly as they sit on
# disk, never copied into `nim/` and never touched.
#
# The walk happens in the VM, so the checkout must exist when the
# COMPILER runs. Compiling without one (a source drop with no
# `data/static/`) is not a build error: the table comes out empty
# and the SPA routes answer with the same missing-frontend 404 Python
# gives. At RUN time no binary needs a checkout either way — the served
# bytes are the literals below, never a path.
#
# The directory is data, not code: it sits at `data/static` beside the
# provider registry because the Nim port reads it and the frozen Python
# half only serves it. `pyproject.toml` force-includes it back to
# `waku/ops/static` inside the wheel, which is the only place that path
# still exists.

const
  staticCheckoutDir = currentSourcePath().parentDir / ".." / ".." / ".." /
    "data" / "static"
    ## This module's own checkout, derived from this file's path so the
    ## walk works from any working directory and any relative compile.

proc collectStaticAssets(root: string): seq[StaticAsset] {.compileTime.} =
  ## `(name, bytes)` for every file under `root`, name-sorted so the
  ## table order is the same on every machine. Compile-time only: the
  ## literals it reads reach the binary, the proc never does.
  proc byName(a, b: StaticAsset): int = cmp(a.name, b.name)
  result = @[]
  for found in walkDirRec(root, relative = true):
    result.add((name: found.replace(DirSep, '/'),
      body: staticRead(root / found)))
  result.sort(byName)

const
  embeddedStaticAssets = collectStaticAssets(staticCheckoutDir)
  embeddedStaticCount* = embeddedStaticAssets.len
    ## How many files the compiler froze. The suite walks the checkout
    ## and holds the two counts equal, so an asset added but not
    ## embedded fails loudly instead of serving a quiet 404.

proc embeddedAsset*(name: string): (bool, string) =
  ## `(true, bytes)` for a checkout-relative asset name, `(false, "")`
  ## when the embed has no such file. An exact match is traversal-safe
  ## by construction: `..`, a leading `/`, a backslash and the empty name
  ## are simply not keys, so there is nothing to confine and no path to
  ## read.
  for asset in embeddedStaticAssets:
    if asset.name == name:
      return (true, asset.body)
  return (false, "")

proc embeddedIndex*(): (bool, string) =
  ## The SPA shell from the embed — what `serveIndex` answers with when
  ## there is no checkout on disk.
  embeddedAsset("index.html")

proc embeddedStaticNames*(): seq[string] =
  ## Every checkout-relative name in the embed, name-sorted (the suite
  ## compares it against its own walk of the checkout).
  for asset in embeddedStaticAssets:
    result.add(asset.name)

proc serveStatic*(staticDir, reqPath: string): (int, string, string) =
  ## Port of `_serve_static`: strip the query, confine to `staticDir`
  ## (a resolved path outside it is a 404, never a read), map the
  ## content type, serve with no-cache semantics left to the HTTP layer.
  ## With no `staticDir` the same route answers from the compile-time
  ## embed, whose exact-name lookup is the confinement that half.
  var path = reqPath.split('?')[0]
  const prefix = "/static/"
  if not path.startsWith(prefix):
    return (404, "text/plain", "not found")
  let name = path[prefix.len .. ^1]
  if staticDir.len == 0:
    let (embedded, body) = embeddedAsset(name)
    if not embedded:
      return (404, "text/plain", "not found")
    return (200, contentTypeFor(name), body)
  let target = absolutePath(staticDir / name)
  let root = absolutePath(staticDir)
  if target != root and not target.startsWith(root & DirSep):
    return (404, "text/plain", "not found")
  if not fileExists(target):
    return (404, "text/plain", "not found")
  return (200, contentTypeFor(name), readFile(target))

proc serveIndex*(staticDir: string): (int, string, string) =
  ## The `else` branch of `do_GET`: every non-API path renders the SPA.
  ## Python would 500 on a missing `index.html`; the port 404s instead
  ## (a missing frontend is a deployment bug, not a traceback). With no
  ## `staticDir` the shell comes from the compile-time embed.
  if staticDir.len == 0:
    let (embedded, body) = embeddedIndex()
    if not embedded:
      return (404, "text/plain", "not found")
    return (200, "text/html; charset=utf-8", body)
  let index = staticDir / "index.html"
  if not fileExists(index):
    return (404, "text/plain", "not found")
  return (200, "text/html; charset=utf-8", readFile(index))
