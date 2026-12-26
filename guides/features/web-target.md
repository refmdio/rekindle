# Web Target

The Web target compiles the selected Rust UI plugin to WebAssembly and
publishes the JavaScript, WebAssembly, and public files as one immutable
generation.

## Development

The Phoenix installer adds `Rekindle.DevServer` to the development endpoint.
The first request starts the Web builder and client watcher, and successful
builds are published below `.rekindle/dev`. The browser runtime detects a new
generation only after it is complete. A failed build leaves the previous
generation active.

Auxiliary Web workers configured on the target are built and published in the
same generation. Worker build or binding failure prevents the generation from
becoming active.

Run one build without the development server:

```console
mix rekindle.build web
```

## Production

```console
mix rekindle.build web --release
```

By default, generations are published below:

```text
priv/static/rekindle/web/<generation>/
priv/static/rekindle/entry.js
```

Set the top-level `:public_dir` option to an absolute path to publish below
another host-controlled static directory.

The entry module imports and starts the selected complete generation. It is
replaced only after that generation has been published, and stale compressed
sidecars (`entry.js.gz` and `entry.js.br`) are removed so older pre-compressed
assets cannot shadow the new generation. The installer adds a static endpoint
at `/rekindle`, appends development building to `assets.build`, and prepends
the release build to `assets.deploy` before `phx.digest`. Published generations
remain available until the host removes them. Phoenix may add digested and
compressed derivatives to the published files.

### Release WebAssembly optimization (`wasm-opt`)

Set `wasm_opt: true` (or `wasm_opt: [args: [...]]`) on the `:web` target or
individual `:workers` to optimize generated `.wasm` binaries during `--release`
builds with Binaryen's `wasm-opt`. Run `mix rekindle.setup web` to install the
pinned Binaryen release into Rekindle's versioned user cache, and
`mix rekindle.doctor` to verify it. Development builds always skip `wasm-opt`.

## Browser requirements

Every built-in template runs with WebGL2. GPUI uses WebGPU instead when the
browser provides it. Browser graphics APIs can require hardware acceleration
and a supported adapter.

WebGPU requires a secure context. `http://localhost` is treated as potentially
trustworthy, but an HTTP address accessed from another device is not, so GPUI
falls back to WebGL2 there. Use HTTPS for remote development and deployment.
