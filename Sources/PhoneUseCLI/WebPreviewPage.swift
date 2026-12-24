import PhoneUseKit

extension WebPreviewServer {
    /// Menu options for the buttons without a place of their own in the button row.
    static func moreButtons(_ buttons: [HardwareButton]) -> String {
        buttons.compactMap { button in
            let title: String? = switch button {
            case .home, .back, .appSwitch, .lock, .volumeUp, .volumeDown: nil
            case .action: "Action button"
            case .cameraControl: "Camera Control"
            case .siri: "Siri"
            case .screenshot: "Screenshot on device"
            }
            return title.map { "<option value=\"\(button.rawValue)\">\($0)</option>" }
        }.joined()
    }

    static let page = """
    <!doctype html><html lang="en"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="phoneuse-token" content="CONTROL_TOKEN">
    <title>PhoneUse</title><style>
    :root{color-scheme:dark;font:13px system-ui;background:#101114;color:#dce0e7}
    *{box-sizing:border-box}body{margin:0;min-height:100dvh;display:flex;flex-direction:column;align-items:center}
    header{height:40px;width:100%;padding:0 20px;display:flex;align-items:center;justify-content:space-between;color:#8e95a3;font-size:12px}
    header span:first-child{font-weight:600;letter-spacing:.04em}#connection{display:flex;align-items:center;gap:6px}
    #connection:before{content:'';width:5px;height:5px;border-radius:50%;background:#7b8290}
    #connection[data-live=true]:before{background:#65cf9b}
    main{flex:1;min-height:0;display:grid;place-items:center;width:100%;padding:4px 16px}
    #screen{--aspect:.46;width:min(calc(100vw - 32px),calc((100dvh - 132px)*var(--aspect)));aspect-ratio:var(--aspect);position:relative;
      border-radius:12px;overflow:hidden;background:#060709;box-shadow:0 12px 50px #0005;touch-action:none;user-select:none;cursor:crosshair}
    canvas,img{display:block;width:100%;height:100%} [hidden]{display:none!important}
    nav{display:flex;justify-content:center;align-items:center;gap:4px;padding:8px;border:1px solid #ffffff0d;background:#1a1c21;border-radius:14px;margin-top:12px}
    button{border:0;background:transparent;color:#bec5d0;border-radius:8px;height:34px;min-width:40px;padding:0 12px;font:inherit;cursor:pointer}
    button:hover{background:#ffffff0c;color:#fff}button:active{background:#ffffff16}button:focus-visible{outline:2px solid #9dbaf9;outline-offset:2px}
    button:disabled{opacity:.4;cursor:wait}.divider{height:18px;width:1px;background:#ffffff12;margin:0 4px}
    select{appearance:none;border:0;background:transparent;color:#bec5d0;border-radius:8px;height:34px;width:64px;padding:0 12px;font:inherit;cursor:pointer}
    select:hover{background:#ffffff0c;color:#fff}select:focus-visible{outline:2px solid #9dbaf9;outline-offset:2px}select:disabled{opacity:.4;cursor:wait}option{color:#111;background:#fff}
    #status{height:24px;line-height:24px;margin:0;color:#7e8796;font-size:11px}#status[data-error=true]{color:#f7a99b}
    @media(max-width:380px){nav{gap:0;padding:6px}button{padding:0 9px;min-width:34px}}
    </style><header><span>PhoneUse</span><span id="connection">Connecting</span></header>
    <main><div id="screen" aria-label="Phone screen: click, press and hold, or drag" title="Click, press and hold, or drag; Esc cancels">
    <canvas id="video" hidden></canvas><img id="fallback" alt="Phone screen" draggable="false" hidden>
    </div></main>
    <nav aria-label="Device buttons">
    <button data-button="back" ANDROID_HIDDEN title="Back">Back</button>
    <button data-button="home" title="Home">Home</button>
    <button data-button="app_switch" ANDROID_HIDDEN title="Recents">Recents</button><span class="divider"></span>
    <button data-button="volume_down" aria-label="Volume down" title="Volume down">Volume −</button>
    <button data-button="volume_up" aria-label="Volume up" title="Volume up">＋</button>
    <button data-button="lock" title="Lock / wake">Lock</button>
    <select id="more" aria-label="More buttons" title="More buttons"><option value="">More</option>MORE_BUTTONS</select><span class="divider"></span>
    <button id="reconnect" aria-label="Reconnect" title="Reconnect">↻</button></nav>
    <p id="status" role="status" aria-live="polite"></p><script>
    // The page is written in English. In a browser set to Simplified Chinese it reads from this
    // table, including the errors that the server sends.
    const chinese = /^zh(?!-(hant|tw|hk|mo))/i.test(navigator.language) ? {
      'Connecting':'连接中', 'Connected':'已连接', 'Waiting for the screen':'等待手机画面', 'Disconnected':'连接已断开',
      'Click ↻ to reconnect':'点击 ↻ 重新连接', 'Phone screen':'手机画面',
      'Phone screen: click, press and hold, or drag':'手机画面：点击、长按或拖动操作',
      'Click, press and hold, or drag; Esc cancels':'点击、长按或拖动；Esc 取消', 'Release to send; Esc cancels':'松开后执行；Esc 取消',
      'Device buttons':'设备按键', 'Back':'返回', 'Home':'主屏幕', 'Recents':'多任务', 'Volume −':'音量 −',
      'Volume down':'减小音量', 'Volume up':'增大音量', 'Lock':'锁屏', 'Lock / wake':'锁屏 / 唤醒',
      'More':'更多', 'More buttons':'更多按键', 'Action button':'操作按钮', 'Camera Control':'相机控制', 'Screenshot on device':'在设备上截屏',
      'Reconnect':'重新连接',
      'Working…':'操作中…', 'Canceled':'已取消', 'The operation failed':'操作失败', '{0} (not retried)':'{0}（未自动重试）',
      'The screen has rotated. Try again':'画面方向已变化，请重新操作',
      'Coordinates must be between 0 and 1':'坐标必须在 0 到 1 之间',
      'The screen size is missing. Reload the page':'缺少画面尺寸，请刷新网页',
      'A gesture must last between 50 and 2000 milliseconds':'手势时长必须在 50 到 2000 毫秒之间',
      'Unsupported button':'不支持的按键', 'Unsupported action':'不支持的操作',
      'The screen orientation does not match the input coordinates. Return to portrait or reconnect the device':'画面方向与输入坐标不一致，请恢复竖屏或重新连接设备',
      'The control token is invalid. Reload the page':'控制凭证无效，请刷新网页',
      'The device is busy with another operation. Try again shortly':'设备正在执行操作，请稍后重试'
    } : {};
    function t(text, value) { return (chinese[text] || text).replace('{0}', () => value); }
    if (Object.keys(chinese).length) {
      document.documentElement.lang = 'zh-CN';
      for (const element of document.querySelectorAll('body *:not(script,style)')) {
        for (const name of ['title','aria-label','alt'])
          if (element.hasAttribute(name)) element.setAttribute(name, t(element.getAttribute(name)));
        if (!element.children.length && element.textContent) element.textContent = t(element.textContent);
      }
    }
    </script><script id="controls">
    const screen = document.getElementById('screen');
    const status = document.getElementById('status');
    const more = document.getElementById('more');
    const buttons = [...document.querySelectorAll('button[data-button]'), more];
    const token = document.querySelector('meta[name="phoneuse-token"]').content;
    let busy = false, gesture = null;
    function message(text, error = false) { status.textContent = text; status.dataset.error = String(error); }
    async function send(command) {
      if (busy) return;
      busy = true; buttons.forEach(button => button.disabled = true); message(t('Working…'));
      try {
        const response = await fetch('/input', {method:'POST', headers:{'Content-Type':'application/json','X-PhoneUse-Token':token},body:JSON.stringify(command)});
        const result = await response.json();
        if (!response.ok) throw new Error(t(result.error || 'The operation failed'));
        message('');
      } catch (error) { message(t('{0} (not retried)', error.message), true); }
      finally { busy = false; buttons.forEach(button => button.disabled = false); }
    }
    function point(event) {
      const bounds = screen.getBoundingClientRect();
      return {x:Math.max(0,Math.min(1,(event.clientX-bounds.left)/bounds.width)),
              y:Math.max(0,Math.min(1,(event.clientY-bounds.top)/bounds.height))};
    }
    screen.addEventListener('pointerdown', event => {
      if (busy || gesture || event.button !== 0 || !event.isPrimary || !screen.naturalWidth) return;
      event.preventDefault(); screen.setPointerCapture(event.pointerId);
      gesture = {id:event.pointerId, start:point(event), at:performance.now(),
                 clientX:event.clientX, clientY:event.clientY, moved:false,
                 aspect:screen.naturalWidth/screen.naturalHeight};
      message(t('Release to send; Esc cancels'));
    });
    screen.addEventListener('pointermove', event => {
      if (gesture?.id !== event.pointerId) return;
      if (Math.hypot(event.clientX-gesture.clientX,event.clientY-gesture.clientY) > 8) gesture.moved = true;
    });
    screen.addEventListener('pointerup', event => {
      if (gesture?.id !== event.pointerId) return;
      const held = gesture, end = point(event); gesture = null;
      screen.releasePointerCapture(event.pointerId);
      if (Math.abs((screen.naturalWidth/screen.naturalHeight)/held.aspect-1) > .03) { message(t('The screen has rotated. Try again'),true); return; }
      const duration = Math.max(50,Math.min(2000,Math.round(performance.now()-held.at)));
      const base = {...held.start, aspect:held.aspect};
      if (held.moved || Math.hypot(event.clientX-held.clientX,event.clientY-held.clientY) > 8)
        send({...base, action:'swipe',toX:end.x,toY:end.y,duration});
      else if (duration >= 500) send({...base,action:'longpress',duration});
      else send({...base,action:'tap'});
    });
    function cancelGesture() {
      const held = gesture; gesture = null;
      if (held) { if (screen.hasPointerCapture(held.id)) screen.releasePointerCapture(held.id); message(t('Canceled')); }
    }
    screen.addEventListener('pointercancel', cancelGesture);
    screen.addEventListener('lostpointercapture', cancelGesture);
    screen.addEventListener('contextmenu', event => event.preventDefault());
    window.addEventListener('blur', cancelGesture);
    window.addEventListener('keydown', event => { if (event.key === 'Escape') cancelGesture(); });
    for (const button of buttons) if (button !== more)
      button.addEventListener('click', () => send({action:'press',button:button.dataset.button}));
    more.addEventListener('change', () => { const button = more.value; more.value = ''; send({action:'press',button}); });
    </script><script id="player">
    const canvas = document.getElementById('video'), fallback = document.getElementById('fallback');
    const connection = document.getElementById('connection');
    let socket = null, decoder = null, config = null, waitingKey = true, usingFallback = false, fallbackFailed = false;
    let frameWidth = 0, frameHeight = 0, lastFrameAt = performance.now();
    Object.defineProperties(screen, {naturalWidth:{get:()=>frameWidth}, naturalHeight:{get:()=>frameHeight}});
    const drawing = canvas.getContext('2d', {alpha:false, desynchronized:true});
    function dimensions(width,height) {
      frameWidth=width; frameHeight=height; screen.style.setProperty('--aspect',String(width/height));
    }
    function live(text) { connection.textContent=text; connection.dataset.live='true'; }
    function stopVideo() {
      if(socket) { socket.onclose=null; socket.onerror=null; socket.onmessage=null; socket.close(); socket=null; }
      if(decoder && decoder.state !== 'closed') decoder.close();
      decoder=null;
    }
    function useFallback() {
      if(usingFallback) return;
      usingFallback=true; stopVideo(); canvas.hidden=true; fallback.hidden=false;
      frameWidth=0; frameHeight=0;
      fallback.src='/stream.mjpeg'; connection.textContent=t('Waiting for the screen'); connection.dataset.live='false';
    }
    // Multipart images do not consistently dispatch load for every frame across browsers.
    setInterval(()=> {
      if(usingFallback && !fallbackFailed && fallback.naturalWidth) {
        dimensions(fallback.naturalWidth,fallback.naturalHeight); live(t('Connected'));
      } else if(!usingFallback && performance.now()-lastFrameAt > 5000) useFallback();
    },500);
    fallback.addEventListener('error',()=>{fallbackFailed=true;frameWidth=0;frameHeight=0;connection.textContent=t('Disconnected');connection.dataset.live='false';message(t('Click ↻ to reconnect'),true);});
    document.getElementById('reconnect').addEventListener('click',()=>location.reload());
    function recover() {
      waitingKey=true;
      if(decoder?.state === 'configured') { decoder.reset(); decoder.configure(config); }
      if(socket?.readyState === 1) socket.send('keyframe');
    }
    if(!('VideoDecoder' in window) || !drawing) useFallback();
    else {
      try {
        decoder=new VideoDecoder({
          output(frame) {
            try {
              if(canvas.width!==frame.displayWidth || canvas.height!==frame.displayHeight) {
                canvas.width=frame.displayWidth; canvas.height=frame.displayHeight;
              }
              drawing.drawImage(frame,0,0,canvas.width,canvas.height);
              dimensions(canvas.width,canvas.height); canvas.hidden=false; fallback.hidden=true;
              lastFrameAt=performance.now(); live(t('Connected'));
            } finally { frame.close(); }
          },
          error:useFallback
        });
        socket=new WebSocket('ws://'+location.host+'/video?token='+encodeURIComponent(token)); socket.binaryType='arraybuffer';
        socket.onclose=useFallback; socket.onerror=useFallback;
        socket.onmessage=event=> {
          try {
            if(typeof event.data === 'string') {
              const next=JSON.parse(event.data);
              if(next.type!=='config') return;
              if(!config || config.codec!==next.codec || config.codedWidth!==next.width || config.codedHeight!==next.height) {
                config={codec:next.codec,codedWidth:next.width,codedHeight:next.height,optimizeForLatency:true};
                decoder.reset(); decoder.configure(config); waitingKey=true;
              }
              return;
            }
            if(!config || event.data.byteLength<=9) return;
            const view=new DataView(event.data), key=view.getUint8(0)===1;
            if(decoder.decodeQueueSize>2) recover();
            if(waitingKey && !key) return;
            waitingKey=false;
            decoder.decode(new EncodedVideoChunk({type:key?'key':'delta',timestamp:Number(view.getBigUint64(1)),data:new Uint8Array(event.data,9)}));
          } catch { useFallback(); }
        };
      } catch { useFallback(); }
    }
    window.addEventListener('pagehide',stopVideo);
    </script></html>
    """
}
