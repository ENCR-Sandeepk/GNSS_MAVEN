// Preview server for the new UI: serves gnss_preview/ with SAMPLE data. Nothing reaches a device.
const http = require('http'), fs = require('fs'), path = require('path');
const ROOT = process.argv[2] || __dirname;
const now = () => Math.floor(Date.now() / 1000);
let t0 = 0, mode = '', last = '';
const CFG = new URLSearchParams({deviceType:'rover', coordinateMode:'auto', average:'24hr', gnssMode:'continuous',
  burstWindow:'10min', burstInterval:'1hr', ip:'ntrip.example.com', port:'2101', mountPoint:'BASE01', user:'rover01',
  password:'demo1234', rover_id:'R01', scan_start_time:'00:00', scanInterval:'15min', axisEnable:'true', axisAngle:'45',
  tempEnable:'false', structureType:'bridge', tempDistance:'', tempRefTemp:'', tempCoeff:'', tempRefMode:'manual',
  debugEnable:'false', ftpEnable:'true', ftpIP:'192.168.1.100', ftpPort:'21', ftpUser:'gnss', ftpPass:'demo',
  maxRecPerFile:'10', uploadFileAction:'archive', dateTimeFormat:'yyyy-MM-dd HH:mm:ss', geodetic:'true',
  deviationUnit:'mm', baseReading:'24hr', pcPort:'5000'});
const pcT0 = now();
// PC (GNSS_NTRIP) link status, SAMPLE only: 25 s waiting, then 60 s connected, repeating.
// Port 5050 shows the "port busy" case.
function pcStatus() {
  const port = CFG.get('pcPort') || '5000';
  if (port === '5050') return `state=port_busy\nport=${port}\n`;
  const c = (now() - pcT0) % 85;
  if (c < 25) return `state=listening\nport=${port}\nclients=\n`;
  return `state=connected\nport=${port}\nclients=192.168.10.50@${now() - (c - 25)}\nlast_data=${now()}\ntime=${now()}\n`;
}
function status() {
  const n = now(), e = n - t0;
  const s = 'installed_version=1.9.0\nstaged_version=\nlast_check=2026-12-18 13:49:02\nlast_result=OK 1.9.0\nupdater=3\nnow=' + n + '\n';
  const prog = (step, steps, name, det, pf, pt, st, est, max, fe, fm, run) =>
    `run=${run}\nrun_auto=0\nrun_start=${t0}\nstep=${step}\nsteps=${steps}\nstep_name=${name}\ndetail=${det}\ndetail_pct=\npct_from=${pf}\npct_to=${pt}\nstep_start=${st}\nstep_est=${est}\nstep_max=${max}\nfuture_est=${fe}\nfuture_max=${fm}\n`;
  if (mode === 'check') {
    if (e < 4) return 'state=CHECKING\n' + s + prog(1, 3, 'Connecting to the update server', 'Reading the version list (channel stable)', 0, 10, t0, 5, 80, 10, 90, 'check');
    mode = ''; last = `result_level=ok\nresult_msg=Up to date. Version 1.9.0 is the newest version. (preview)\nresult_time=${n}\n`;
  }
  if (mode === 'file') {      // SAMPLE install from uploaded files: 6 steps in about 30 s
    const S = [[0, 'Reading the uploaded files', 'manifest + signature', 0, 5], [4, 'Checking the package', 'signature OK, checksum OK', 5, 15],
               [9, 'Checking the files', 'compiling the web server', 15, 30], [14, 'Waiting for a safe moment', 'max 2 min', 30, 40],
               [18, 'Installing', 'backup made, copying files', 40, 60], [22, 'Checking the new version', 'program and web server running', 60, 100]];
    if (e < 30) { let i = S.length - 1; while (S[i][0] > e) i--; const x = S[i];
      return 'state=INSTALLING 1.9.3\n' + s + prog(i + 1, 6, x[1], x[2], x[3], x[4], t0 + x[0], 5, 60, 30 - e, 300, 'install'); }
    mode = ''; last = `result_level=ok\nresult_msg=Version 1.9.3 installed and working (from uploaded files, took 4 min 31 s). (preview)\nresult_time=${n}\n`;
  }
  if (mode === 'install') {
    if (e < 4) return 'state=CHECKING\n' + s + prog(1, 6, 'Connecting to the update server', 'Reading the version list', 0, 5, t0, 5, 80, 170, 500, 'install');
    mode = ''; last = `result_level=ok\nresult_msg=Up to date. Version 1.9.0 is the newest version - nothing to install. (preview)\nresult_time=${n}\n`;
  }
  return 'state=IDLE\n' + s + (last || `result_level=ok\nresult_msg=Version 1.9.0 installed and working.\nresult_time=${n - 3600}\n`);
}
const TXT = (res, t, code) => { res.writeHead(code || 200, {'Content-Type': 'text/plain', 'Cache-Control': 'no-store'}); res.end(t); };
http.createServer((req, res) => {
  const u = req.url;
  if (req.method === 'POST') {
    let b = ''; req.on('data', d => b += d);
    req.on('end', () => {
      if (u === '/update_request') { mode = b.includes('install_file') ? 'file' : b.includes('install') ? 'install' : 'check'; t0 = now(); return TXT(res, 'OK'); }
      if (u.startsWith('/upload_update')) return TXT(res, 'OK ' + b.length + ' bytes (PREVIEW: kept nowhere)');
      if (u === '/save_gnss_receiver_settings') { new URLSearchParams(b).forEach((v, k) => { if (CFG.has(k)) CFG.set(k, v); }); }
      TXT(res, 'Saved (PREVIEW: nothing was sent to a device).');
    });
    return;
  }
  if (u.startsWith('/load_gnss_receiver_settings')) return TXT(res, CFG.toString());
  if (u.startsWith('/load_serial')) return TXT(res, 'GN2412-0007');
  if (u.startsWith('/get_version')) return TXT(res, '1.9.0');
  if (u.startsWith('/load_ip_setting')) return TXT(res, '192.168.10.100:2000\nnetmask=255.255.255.0\ngateway=\ndns=');
  if (u.startsWith('/load_hotspot')) return TXT(res, 'ssid=GN2412-0007');
  if (u.startsWith('/load_wifi')) return TXT(res, 'ssid=');
  if (u.startsWith('/update_status')) return TXT(res, status());
  if (u.startsWith('/pc_link_status')) return TXT(res, pcStatus());
  if (u.startsWith('/list_data')) return TXT(res, 'current\tR01_2026-12-18_14.csv\t2048\npending\tR01_2026-12-18_13.csv\t40960\nuploaded\tR01_2026-12-18_12.csv\t40960\nuploaded\tR01_2026-12-18_11.csv\t40960\n');
  if (u.startsWith('/list')) {
    const t = u.includes('server') ? 'server' : 'gnss';
    res.writeHead(200, {'Content-Type': 'text/html'});
    return res.end([1, 2, 3].map(i => `<a href="/view?file=${t}_2026-12-1${9 - i}.log">${t}_2026-12-1${9 - i}.log</a><br>`).join(''));
  }
  if (u.startsWith('/view')) return TXT(res, '2026-12-18 13:00:01 INFO Receiver started (sample)\n2026-12-18 13:00:05 INFO NTRIP connected (sample)\n2026-12-18 13:15:00 INFO Record saved (sample)\n');
  let f = path.join(ROOT, decodeURIComponent(u.split('?')[0]));
  if (u === '/' ) f = path.join(ROOT, 'index.html');
  if (!f.startsWith(ROOT) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end(); }
  const ct = f.endsWith('.css') ? 'text/css' : f.endsWith('.js') ? 'application/javascript' : 'text/html';
  res.writeHead(200, {'Content-Type': ct, 'Cache-Control': 'no-store'}); fs.createReadStream(f).pipe(res);
}).listen(8095, '127.0.0.1', () => console.log('UI preview on http://127.0.0.1:8095'));
