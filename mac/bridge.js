// Loaded before the page's own script: gives the page of the Windows version (WebView2) what it expects from its host.
(() => {
  const listeners = { message: [], sharedbufferreceived: [] };
  const post = o => webkit.messageHandlers.fv.postMessage(JSON.stringify(o));
  const tell = (type, e) => listeners[type].forEach(f => f(e));
  window.chrome = { webview: {
    postMessage: post,
    // the paths of the dropped files are taken by the program itself (native/app.mm), a page does not get them
    postMessageWithAdditionalObjects: post,
    addEventListener: (type, f) => listeners[type].push(f),
  } };
  // preview: Windows shares memory with the page; here each picture is fetched from the program, one at a time
  const W = 640, H = 360, size = W * H * 4, both = new Uint8Array(size * 2);
  let ready = false, busy = false, again = false;
  async function frame() {
    if (busy) { again = true; return; }
    busy = true;
    try {
      const b = await (await fetch('/preview')).arrayBuffer();
      if (b.byteLength === size) {
        if (!ready) { ready = true; tell('sharedbufferreceived', { additionalData: { width: W, height: H }, getBuffer: () => both.buffer }); }
        both.set(new Uint8Array(b));
        tell('message', { data: { type: 'frame', half: 0 } });
      }
    } catch { }
    busy = false;
    if (again) { again = false; frame(); }
  }
  window.fvMessage = m => { if (m.type === 'frame') frame(); else tell('message', { data: m }); };
})();
