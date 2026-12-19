function setLogType(logType) {
    document.getElementById("logsHeading").textContent = logType;
}

const hourSelect = document.getElementById('hours');
for (let h = 0; h < 24; h++) {
    const option = document.createElement('option');
    option.value = h.toString().padStart(2, '0');
    option.textContent = h.toString().padStart(2, '0');
    hourSelect.appendChild(option);
}

const minuteSelect = document.getElementById('minutes');
for (let m = 0; m < 60; m++) {
    const option = document.createElement('option');
    option.value = m.toString().padStart(2, '0');
    option.textContent = m.toString().padStart(2, '0');
    minuteSelect.appendChild(option);
}

const STORAGE_KEY = 'deviceConfig';
let currentUser = null;

// GNSS Receiver Configuration
let deviceType = null;
let coordinateMode = null;
let lat = null;
let lon = null;
let alt = null;
let average = null;
let resetBaseCoordinates = null;

// GNSS Operating Mode
let gnssMode = null;
let pcPort = null;          // PC (GNSS_NTRIP) mode: TCP port the PC connects to (5000-5099)
let pcLink = null;          // last PC connection status from /pc_link_status
let pcSavedType = null;
let pcLastTime = '', pcSameCount = 0;   // the device rewrites the status every 3 s; unchanged for 20 s = program not answering     // receiver type as saved on the device (PC status only means something when it is 'pc')
let burstWindow = null;
let burstInterval = null;

// Modem settings
let geodetic = null;

// Server Setting
let ip = null;
let port = null;
let mountPoint = null;
let user = null;
let password = null;

// Rover Setting
let rover_id = null;
let scan_start_time = null;
let scanInterval = null;

// Deviation reporting axis (along / transverse)
let axisEnable = null;
let axisAngle = null;
let tempEnable = null;
let structureType = null;
let tempDistance = null;
let tempRefTemp = null;
let tempCoeff = null;
let tempRefMode = null;        // "manual" | "auto"
let tempBaselineTemp = null;   // recorded by the device when the baseline is established (display only)

// Diagnostics
let debugEnable = null;

// FTP Settings
let ftpEnable = null;
let ftpIP = null;
let ftpPort = null;
let ftpUser = null;
let ftpPass = null;

// Data Storage
let maxRecPerFile = null;
let uploadFileAction = null;
let dateTimeFormat = null;

// Reporting Unit
let deviationUnit = null;
let baseReading = null;
let resetBaseReading = null;

// Elements
const loginPage = document.getElementById('loginPage');
const configPage = document.getElementById('configPage');
const loginForm = document.getElementById('loginForm');
const mainConfigForm = document.getElementById('mainConfigForm');
const configForm = document.getElementById('configForm');
const roverSettings = document.getElementById('roverSettings');
const baseCoordinatesSection = document.getElementById('baseCoordinatesSection');
const autoFixSection = document.getElementById('autoFixSection');
const manualFeedSection = document.getElementById('manualFeedSection');
const serverSetting = document.getElementById('serverSetting');
const deviceTypeRadios = document.querySelectorAll('input[name="deviceType"]');
const coordinateModeRadios = document.querySelectorAll('input[name="coordinateMode"]');

const DEFAULT_USERNAME = 'admin';
const DEFAULT_PASSWORD = 'admin';

function updateUTCClocks() {
    const now = new Date();
    const utcString =
            now.getUTCHours().toString().padStart(2, '0') + ":" +
            now.getUTCMinutes().toString().padStart(2, '0') + ":" +
            now.getUTCSeconds().toString().padStart(2, '0');

    const clockElement = document.getElementById('utcClock_datalogger');
    if (clockElement) {
        clockElement.textContent = utcString;
    }
}

updateUTCClocks();
setInterval(updateUTCClocks, 1000);

function loadSerialBadge() {
    var badge = document.getElementById('serialBadge');
    if (!badge)
        return;

    fetch('/load_serial')
            .then(function (r) {
                if (r.status === 200) {
                    return r.text().then(function (t) {
                        var sn = t.trim();
                        badge.textContent = 'SN: ' + sn;
                        badge.className = 'serial-badge ok';
                        badge.style.display = 'inline-block';
                    });
                } else if (r.status === 409) {
                    badge.textContent = 'TAMPERED';
                    badge.className = 'serial-badge tampered';
                    badge.style.display = 'inline-block';
                } else {
                    badge.textContent = 'SN: Not Updated';
                    badge.className = 'serial-badge not-set';
                    badge.style.display = 'inline-block';
                }
            })
            .catch(function () {
                badge.textContent = 'SN: Not Updated';
                badge.className = 'serial-badge not-set';
                badge.style.display = 'inline-block';
            });
}

window.addEventListener('load', loadGnssSettings);
window.addEventListener('load', loadSerialBadge);
window.addEventListener('load', loadAppVersion);

function loadAppVersion() {
    fetch('/get_version')
            .then(resp => resp.ok ? resp.text() : Promise.reject())
            .then(ver => {
                const el = document.getElementById('appVersion');
                if (el)
                    el.textContent = 'v' + ver.trim();
            })
            .catch(() => {
            });
}

// Show the axis-angle input + help only when the checkbox is ticked
function updateAxisAngleVisibility() {
    const cb = document.getElementById('axisEnable');
    const sec = document.getElementById('axisAngleSection');
    if (cb && sec)
        sec.style.display = cb.checked ? 'block' : 'none';
}
(function () {
    const cb = document.getElementById('axisEnable');
    if (cb)
        cb.addEventListener('change', updateAxisAngleVisibility);
})();

// Show the temperature-correction fields only when the checkbox is ticked
function updateTempVisibility() {
    const cb = document.getElementById('tempEnable');
    const sec = document.getElementById('tempSection');
    if (cb && sec)
        sec.style.display = cb.checked ? 'block' : 'none';
}
(function () {
    const cb = document.getElementById('tempEnable');
    if (cb)
        cb.addEventListener('change', updateTempVisibility);
})();

// Manual -> show the Reference Temperature box; Automatic -> show the recorded baseline value
function updateTempRefModeVisibility() {
    const sel = document.getElementById('tempRefMode');
    const manual = document.getElementById('tempRefManualGroup');
    const auto = document.getElementById('tempRefAutoGroup');
    if (!sel || !manual || !auto)
        return;
    const isAuto = sel.value === 'auto';
    manual.style.display = isAuto ? 'none' : 'block';
    auto.style.display = isAuto ? 'block' : 'none';
}
(function () {
    const sel = document.getElementById('tempRefMode');
    if (sel)
        sel.addEventListener('change', updateTempRefModeVisibility);
})();

function loadGnssSettings() {
    fetch('/load_gnss_receiver_settings')
            .then(resp => {
                if (!resp.ok)
                    throw new Error('Network response was not ok: ' + resp.status);
                return resp.text();
            })
            .then(txt => {
                if (!txt || txt.trim() === '' || txt.trim() === 'NO_DATA') {
                    console.log('No saved config found (server returned NO_DATA or empty).');
                    return;
                }

                const params = new URLSearchParams(txt.trim());

                deviceType = params.get('deviceType') || null;
                coordinateMode = params.get('coordinateMode') || null;
                lat = params.get('lat') || null;
                lon = params.get('lon') || null;
                alt = params.get('alt') || null;
                average = params.get('average') || null;

                gnssMode = params.get('gnssMode') || null;
                pcPort = params.get('pcPort') || null;
                pcSavedType = deviceType;
                if (document.getElementById('pcPort'))
                    document.getElementById('pcPort').value = pcPort || '5000';
                burstWindow = params.get('burstWindow') || null;
                burstInterval = params.get('burstInterval') || null;

                ip = params.get('ip') || null;
                port = params.get('port') || null;
                mountPoint = params.get('mountPoint') || null;
                user = params.get('user') || null;
                password = params.get('password') || null;

                rover_id = params.get('rover_id') || null;
                scan_start_time = params.get('scan_start_time') || null;
                scanInterval = params.get('scanInterval') || null;

                axisEnable = params.get('axisEnable') || null;
                axisAngle = params.get('axisAngle') || null;

                tempEnable = params.get('tempEnable') || null;
                structureType = params.get('structureType') || null;
                tempDistance = params.get('tempDistance') || null;
                tempRefTemp = params.get('tempRefTemp') || null;
                tempCoeff = params.get('tempCoeff') || null;
                tempRefMode = params.get('tempRefMode') || null;
                tempBaselineTemp = params.get('tempBaselineTemp') || null;

                debugEnable = params.get('debugEnable') || null;
                if (debugEnable !== null) {
                    const el = document.getElementById('debugEnable');
                    if (el)
                        el.checked = (debugEnable === "true");
                }

                ftpEnable = params.get('ftpEnable') || null;
                ftpIP = params.get('ftpIP') || null;
                ftpPort = params.get('ftpPort') || null;
                ftpUser = params.get('ftpUser') || null;
                ftpPass = params.get('ftpPass') || null;

                maxRecPerFile = params.get('maxRecPerFile') || null;
                uploadFileAction = params.get('uploadFileAction') || null;
                dateTimeFormat = params.get('dateTimeFormat') || null;

                geodetic = params.get('geodetic') || null;
                deviationUnit = params.get('deviationUnit') || null;
                baseReading = params.get('baseReading') || null;

                if (deviceType) {
                    const el = document.querySelector(`input[name="deviceType"][value="${deviceType}"]`);
                    if (el) {
                        el.checked = true;
                        updateDeviceTypeSections();
                    }
                }

                if (coordinateMode) {
                    const m = document.querySelector(`input[name="coordinateMode"][value="${coordinateMode}"]`);
                    if (m) {
                        m.checked = true;
                        updateCoordinateModeSections();
                    }
                }

                if (gnssMode) {
                    const modeEl = document.querySelector(`input[name="mode"][value="${gnssMode}"]`);
                    if (modeEl) {
                        modeEl.checked = true;
                        updateGnssModeSections();
                    }
                }

                if (burstWindow !== null && document.getElementById('burstWindow'))
                    document.getElementById('burstWindow').value = burstWindow;
                if (burstInterval !== null && document.getElementById('burstInterval'))
                    document.getElementById('burstInterval').value = burstInterval;

                if (average !== null && document.getElementById('averageDelay'))
                    document.getElementById('averageDelay').value = average;

                if (lat !== null && document.getElementById('latitude'))
                    document.getElementById('latitude').value = lat;
                if (lon !== null && document.getElementById('longitude'))
                    document.getElementById('longitude').value = lon;
                if (alt !== null && document.getElementById('altitude'))
                    document.getElementById('altitude').value = alt;

                if (ip !== null && document.getElementById('ipServer'))
                    document.getElementById('ipServer').value = ip;
                if (port !== null && document.getElementById('portServer'))
                    document.getElementById('portServer').value = port;
                if (mountPoint !== null && document.getElementById('mountPoint'))
                    document.getElementById('mountPoint').value = mountPoint;
                if (user !== null && document.getElementById('serverUser'))
                    document.getElementById('serverUser').value = user;
                if (password !== null && document.getElementById('serverPassword'))
                    document.getElementById('serverPassword').value = password;

                if (rover_id !== null && document.getElementById('roverID'))
                    document.getElementById('roverID').value = rover_id;

                if (scan_start_time !== null) {
                    const [hh, mm] = scan_start_time.split(":");
                    if (document.getElementById('hours'))
                        document.getElementById('hours').value = hh;
                    if (document.getElementById('minutes'))
                        document.getElementById('minutes').value = mm;
                }

                if (scanInterval !== null && document.getElementById('scanInterval'))
                    document.getElementById('scanInterval').value = scanInterval;

                if (axisEnable !== null) {
                    const el = document.getElementById('axisEnable');
                    if (el)
                        el.checked = (axisEnable === "true");
                }
                if (axisAngle !== null && document.getElementById('axisAngle'))
                    document.getElementById('axisAngle').value = axisAngle;
                updateAxisAngleVisibility();

                if (tempEnable !== null && document.getElementById('tempEnable'))
                    document.getElementById('tempEnable').checked = (tempEnable === "true");
                if (structureType !== null && document.getElementById('structureType'))
                    document.getElementById('structureType').value = structureType;
                if (tempDistance !== null && document.getElementById('tempDistance'))
                    document.getElementById('tempDistance').value = tempDistance;
                if (tempRefTemp !== null && document.getElementById('tempRefTemp'))
                    document.getElementById('tempRefTemp').value = tempRefTemp;
                if (tempCoeff !== null && document.getElementById('tempCoeff'))
                    document.getElementById('tempCoeff').value = tempCoeff;
                if (document.getElementById('tempRefMode'))
                    document.getElementById('tempRefMode').value = (tempRefMode === 'auto') ? 'auto' : 'manual';
                if (document.getElementById('tempBaselineDisplay')) {
                    const bt = Number(tempBaselineTemp);
                    document.getElementById('tempBaselineDisplay').textContent =
                            (tempBaselineTemp && tempBaselineTemp !== 'null' && !isNaN(bt)) ? (bt.toFixed(2) + ' °C') : 'not recorded yet';
                }
                updateTempVisibility();
                updateTempRefModeVisibility();

                if (ftpEnable !== null) {
                    const el = document.querySelector('#ftpUploadEnable');
                    if (el)
                        el.checked = (ftpEnable === "true");
                }

                if (ftpIP !== null && document.getElementById('ftpIp'))
                    document.getElementById('ftpIp').value = ftpIP;
                if (ftpPort !== null && document.getElementById('ftpPort'))
                    document.getElementById('ftpPort').value = ftpPort;
                if (ftpUser !== null && document.getElementById('ftpUser'))
                    document.getElementById('ftpUser').value = ftpUser;
                if (ftpPass !== null && document.getElementById('ftpPassword'))
                    document.getElementById('ftpPassword').value = ftpPass;

                if (maxRecPerFile !== null && document.getElementById('maxRecordPerFile'))
                    document.getElementById('maxRecordPerFile').value = maxRecPerFile;
                if (uploadFileAction !== null && document.getElementById('uploadFileAction'))
                    document.getElementById('uploadFileAction').value = uploadFileAction;
                if (dateTimeFormat !== null && document.getElementById('dateTimeFormat'))
                    document.getElementById('dateTimeFormat').value = dateTimeFormat;

                if (geodetic !== null) {
                    const el = document.querySelector('#geodetic');
                    if (el)
                        el.checked = (geodetic === "true");
                }

                if (deviationUnit !== null && document.getElementById('deviationUnit'))
                    document.getElementById('deviationUnit').value = deviationUnit;
                if (baseReading !== null && document.getElementById('baseReading'))
                    document.getElementById('baseReading').value = baseReading;

                console.log('Loaded settings from server:', Object.fromEntries(params.entries()));
            })
            .catch(err => {
                console.error('Failed to load saved settings:', err);
            });
}


function isValidDomainOrIP(value) {
    value = value.trim();
    const ipv4Regex = /^(25[0-5]|2[0-4]\d|1\d{2}|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d{2}|[1-9]?\d)){3}$/;
    const ipv6Regex = /^(([0-9a-fA-F]{1,4}):){7}([0-9a-fA-F]{1,4})$/;
    const domainRegex = /^(?!-)(?:[a-zA-Z0-9-]{1,63}\.)+[A-Za-z]{2,}$/;
    return ipv4Regex.test(value) || ipv6Regex.test(value) || domainRegex.test(value);
}


function loadConfiguration() {
    const savedConfig = localStorage.getItem(STORAGE_KEY);
    if (savedConfig) {
        const config = JSON.parse(savedConfig);
        deviceType = config.deviceType;

        const deviceRadio = document.querySelector(`input[name="deviceType"][value="${deviceType}"]`);
        if (deviceRadio)
            deviceRadio.checked = true;

        updateDeviceTypeSections();

        if (deviceType === 'base' && config.coordinateMode) {
            coordinateMode = config.coordinateMode;
            const coordRadio = document.querySelector(`input[name="coordinateMode"][value="${coordinateMode}"]`);
            if (coordRadio)
                coordRadio.checked = true;
            updateCoordinateModeSections();

            if (coordinateMode === 'auto' && config.averageDelay) {
                document.getElementById('averageDelay').value = config.averageDelay;
            }
        }
    } else {
        coordinateMode = null;
    }
}

function updateDeviceTypeSections() {
    if (deviceType === 'rover') {
        roverSettings.classList.remove('hidden');
        serverSetting.classList.remove('hidden');
        baseCoordinatesSection.classList.add('hidden');
    } else if (deviceType === 'base') {
        roverSettings.classList.add('hidden');
        baseCoordinatesSection.classList.remove('hidden');
        serverSetting.classList.remove('hidden');
        if (coordinateMode) {
            updateCoordinateModeSections();
        } else {
            autoFixSection.classList.add('hidden');
            manualFeedSection.classList.add('hidden');
        }
    } else {
        roverSettings.classList.add('hidden');
        baseCoordinatesSection.classList.add('hidden');
        serverSetting.classList.add('hidden');
    }
    document.getElementById('pcSection').classList.toggle('hidden', deviceType !== 'pc');
    pcApplyModeLock();
    if (deviceType === 'pc')
        loadPcLinkStatus();
    if (typeof navRefresh === 'function')
        navRefresh();
}

// PC (GNSS_NTRIP) mode is continuous only: lock the Burst option while PC is selected
function pcApplyModeLock() {
    const isPc = deviceType === 'pc';
    const burst = document.querySelector('input[name="mode"][value="burst"]');
    const cont = document.querySelector('input[name="mode"][value="continuous"]');
    if (burst) {
        burst.disabled = isPc;
        burst.closest('.radio-option').classList.toggle('disabled', isPc);
        if (isPc && burst.checked && cont) {
            cont.checked = true;
            gnssMode = 'continuous';
            updateGnssModeSections();
        }
    }
    document.getElementById('pcModeNote').classList.toggle('hidden', !isPc);
}

function pcFillHelp() {
    const ip = ovText('ipSettingAddress') || '-';
    const p = (document.getElementById('pcPort').value || '5000').trim();
    document.querySelectorAll('.pcIpShow').forEach(e => e.textContent = ip);
    document.querySelectorAll('.pcPortShow').forEach(e => e.textContent = p);
}

function pcTime(sec) {
    const d = new Date(Number(sec) * 1000);
    return isNaN(d) ? '' : d.toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'});
}

// text + level for the PC connection status (used by the Receiver group and the Overview)
function pcLinkText() {
    if (pcSavedType !== 'pc')
        return {level: 'info', text: 'Press Save to switch the device to TRANSPARENT mode. It starts waiting for GNSS_NTRIP within about 10 seconds.'};
    if (!pcLink)
        return {level: 'wait', text: 'Checking the PC connection...'};
    if (pcLink.stale)
        return {level: 'bad', text: 'The device program is not answering (status not updated). If this stays, restart the device.'};
    if (pcLink.state === 'off')
        return {level: 'wait', text: 'TRANSPARENT mode is starting...'};
    const port = pcLink.port || (document.getElementById('pcPort').value || '5000');
    if (pcLink.state === 'connected') {
        const by = {};                      // group the connections per PC address
        (pcLink.clients || '').split(';').filter(Boolean).forEach(c => {
            const p = c.split('@');
            const e = by[p[0]] || (by[p[0]] = {n: 0, since: Infinity});
            e.n++;
            if (p[1] && Number(p[1]) < e.since)
                e.since = Number(p[1]);
        });
        const who = Object.keys(by).map(ip => ip + ' (' + (by[ip].n > 1 ? by[ip].n + ' connections, ' : '')
                    + (isFinite(by[ip].since) ? 'since ' + pcTime(by[ip].since) : 'connected') + ')').join(', ');
        return {level: 'ok', text: 'GNSS_NTRIP connected from ' + (who || 'a PC') + ' on port ' + port + '.'};
    }
    if (pcLink.state === 'port_busy')
        return {level: 'bad', text: 'Port ' + port + ' is busy (used by another program). Choose another port between 5000 and 5099 and save.'};
    if (pcLink.state === 'listening')
        return {level: 'wait', text: 'Waiting for GNSS_NTRIP to connect on port ' + port + '.'};
    return {level: 'wait', text: 'TRANSPARENT mode is starting...'};
}

function loadPcLinkStatus() {
    pcFillHelp();
    if (deviceType !== 'pc')
        return;
    if (pcSavedType !== 'pc') {
        const s0 = pcLinkText();
        const b0 = document.getElementById('pcLinkStatus');
        b0.className = 'pc-status ' + s0.level;
        b0.textContent = s0.text;
        return;
    }
    fetch('/pc_link_status', {cache: 'no-store'})
            .then(r => r.ok ? r.text() : '')
            .then(t => {
                const o = {};
                (t || '').split('\n').forEach(l => {
                    const i = l.indexOf('=');
                    if (i > 0)
                        o[l.slice(0, i).trim()] = l.slice(i + 1).trim();
                });
                if (o.time && o.time === pcLastTime)
                    pcSameCount++;
                else
                    pcSameCount = 0;
                pcLastTime = o.time || '';
                o.stale = pcSameCount >= 4;
                pcLink = o.state ? o : null;
                const s = pcLinkText();
                const box = document.getElementById('pcLinkStatus');
                box.className = 'pc-status ' + s.level;
                box.textContent = s.text;
            })
            .catch(() => {});
}
setInterval(loadPcLinkStatus, 5000);
document.getElementById('pcPort').addEventListener('input', pcFillHelp);

function updateCoordinateModeSections() {
    if (coordinateMode === 'auto') {
        autoFixSection.classList.remove('hidden');
        manualFeedSection.classList.add('hidden');
    } else {
        autoFixSection.classList.add('hidden');
        manualFeedSection.classList.remove('hidden');
    }
}

function showPage(page) {
    loginPage.classList.add('hidden');
    configPage.classList.add('hidden');

    if (page === 'login') {
        loginPage.classList.remove('hidden');
        document.getElementById('loginError').classList.add('hidden');
        if (typeof navReset === 'function')
            navReset();
        window.scrollTo(0, 0);
        return;
    }
    configPage.classList.remove('hidden');
    if (page === 'config') {
        loadConfiguration();
        navGo('overview', true);
    } else if (page === 'receiver_server_logs') {
        navGo('logs', true);
        navLogTab('receiver_server_logsLink');
        loadLogs("server");
    } else if (page === 'receiver_logs') {
        navGo('logs', true);
        navLogTab('receiver_logsLink');
        loadLogs("log");
    } else if (page === 'download_data') {
        navGo('logs', true);
        navLogTab('downloadDataLink');
        loadDataFiles();
    }
}


async function loadLogs(type) {
    const logsContainer = document.getElementById('logsContainer');
    logsContainer.innerHTML = "<b>Loading...</b>";

    try {
        const response = await fetch(`/list?type=${type}`);
        const text = await response.text();

        logsContainer.innerHTML = text;

        const links = logsContainer.querySelectorAll("a");
        links.forEach(link => {
            link.addEventListener("click", async function (event) {
                event.preventDefault();
                // Safe: handles filenames that contain "="
                const href = this.getAttribute("href");
                const file = href.slice(href.indexOf("=") + 1);
                loadLogFile(file, type);
            });
        });

    } catch (err) {
        logsContainer.innerHTML = `<span style="color:red">Error loading log list</span>`;
        console.error(err);
    }
}

async function loadLogFile(filename, type) {
    const logsContainer = document.getElementById('logsContainer');
    logsContainer.innerHTML = "<b>No file found...</b>";

    try {
        const response = await fetch(`/view?file=${filename}`);
        const text = await response.text();
        logsContainer.innerHTML = "";

        const fileName = document.createElement("div");
        fileName.className = "log-entry";

        // Use textContent (not innerHTML) to prevent XSS from malicious filenames
        const h2 = document.createElement('h2');
        h2.className = 'label-text';
        h2.textContent = filename;
        fileName.appendChild(h2);
        logsContainer.appendChild(fileName);

        const lines = text.split("\n");
        lines.forEach(line => {
            if (line.trim() === "")
                return;

            const logEntry = document.createElement("div");
            logEntry.className = "log-entry";

            // Use textContent (not innerHTML) to prevent XSS from malicious log content
            const lineSpan = document.createElement('span');
            lineSpan.className = 'log-time';
            lineSpan.textContent = line;
            logEntry.appendChild(lineSpan);

            logsContainer.appendChild(logEntry);
        });

        const logEntry = document.createElement("div");
        logEntry.className = "log-entry";

        const span = document.createElement("span");
        span.className = "log-time";

        const backBtn = document.createElement("button");
        backBtn.className = "btn";
        backBtn.textContent = "Back";
        backBtn.onclick = () => loadLogs(type);

        span.appendChild(backBtn);
        logEntry.appendChild(span);
        logsContainer.appendChild(logEntry);

    } catch (err) {
        logsContainer.innerHTML = `<span style="color:red">Error loading file</span>`;
        console.error(err);
    }
}


loginForm.addEventListener('submit', (e) => {
    e.preventDefault();
    const username = document.getElementById('loginUsername').value.trim();
    const password = document.getElementById('loginPassword').value;

    if (username === DEFAULT_USERNAME && password === DEFAULT_PASSWORD) {
        currentUser = username;
        loadGnssSettings();
        showPage('config');
    } else {
        const err = document.getElementById('loginError');
        err.classList.remove('hidden');
        err.textContent = 'Invalid username or password';
    }
});

deviceTypeRadios.forEach(radio => {
    radio.addEventListener('change', (e) => {
        deviceType = e.target.value;
        updateDeviceTypeSections();
    });
});

coordinateModeRadios.forEach(radio => {
    radio.addEventListener('change', (e) => {
        coordinateMode = e.target.value;
        updateCoordinateModeSections();
    });
});

const modeRadios = document.querySelectorAll('input[name="mode"]');
modeRadios.forEach(radio => {
    radio.addEventListener('change', (e) => {
        gnssMode = e.target.value;
        updateGnssModeSections();
    });
});

function updateGnssModeSections() {
    const burstSettings = document.getElementById('burstModeSettings');
    if (gnssMode === 'burst') {
        burstSettings.classList.remove('hidden');
    } else {
        burstSettings.classList.add('hidden');
    }
    // Scan Interval + Scan Start Time apply only in Continuous mode (rover section
    // itself is already hidden for base). In Burst mode the schedule comes from the
    // burst window/interval, so hide them.
    const scanTiming = document.getElementById('scanTimingSection');
    if (scanTiming)
        scanTiming.style.display = (gnssMode === 'burst') ? 'none' : 'block';
}


function saveMainConfiguration() {

    const userPattern = /^[a-zA-Z0-9_]{3,32}$/;
    const mountPattern = /^[A-Za-z][A-Za-z0-9_-]{2,31}$/;

    const deviceTypeChecked = document.querySelector('input[name="deviceType"]:checked');

    if (!deviceTypeChecked) {
        showCustomAlert("Error", 'Please select a Receiver Type before saving.');
        return;
    }

    const selectedDeviceType = deviceTypeChecked.value;
    const config = {deviceType: selectedDeviceType};
    deviceType = selectedDeviceType;

    if (selectedDeviceType === 'pc') {
        const pv = document.getElementById('pcPort').value.trim();
        const pn = Number(pv);
        if (!/^\d+$/.test(pv) || pn < 5000 || pn > 5099) {
            showCustomAlert("Error", 'PC connection port must be a number from 5000 to 5099.');
            return;
        }
        pcPort = String(pn);
        const cont = document.querySelector('input[name="mode"][value="continuous"]');
        if (cont)
            cont.checked = true;          // PC mode is continuous only
    }

    // Diagnostics (applies to both base and rover)
    const dbgEl = document.getElementById('debugEnable');
    debugEnable = dbgEl ? dbgEl.checked : false;

    const modeChecked = document.querySelector('input[name="mode"]:checked');
    gnssMode = modeChecked ? modeChecked.value : null;

    if (gnssMode === 'burst') {
        burstWindow = document.getElementById('burstWindow').value;
        burstInterval = document.getElementById('burstInterval').value;
    } else {
        burstWindow = null;
        burstInterval = null;
    }

    if (selectedDeviceType === 'base') {
        const coordinateModeChecked = document.querySelector('input[name="coordinateMode"]:checked');
        const mode = coordinateModeChecked ? coordinateModeChecked.value : 'auto';
        config.coordinateMode = mode;
        coordinateMode = mode;

        if (mode === 'auto') {
            const averageDelay = document.getElementById('averageDelay').value;
            if (!averageDelay) {
                showCustomAlert("Error", 'Please select an Average Delay value before saving.');
                return;
            }
            average = averageDelay;
            config.averageDelay = averageDelay;
        } else {
            const latitude = document.getElementById('latitude').value.trim();
            const longitude = document.getElementById('longitude').value.trim();
            const altitude = document.getElementById('altitude').value.trim();

            if (!latitude || !longitude || !altitude) {
                showCustomAlert("Error", 'Please fill in all coordinate fields (Latitude, Longitude, Altitude) before saving.');
                return;
            }
            lat = latitude;
            lon = longitude;
            alt = altitude;
        }
    }

    if (selectedDeviceType === 'rover' || selectedDeviceType === 'base') {

        const ipServer = document.getElementById('ipServer').value.trim();
        const portServer = document.getElementById('portServer').value.trim();
        const mPoint = document.getElementById('mountPoint').value.trim();
        const serverUser = document.getElementById('serverUser').value.trim();
        const serverPassword = document.getElementById('serverPassword').value.trim();

        if (!ipServer || !portServer || !mPoint || !serverUser || !serverPassword) {
            showCustomAlert("Error", 'Please fill in all Server Settings fields before saving.');
            return;
        }

        // Accept both IP addresses and domain names (NTRIP servers commonly use domains)
        if (!isValidDomainOrIP(ipServer)) {
            showCustomAlert("Error", 'Please enter a valid IP address or hostname for Server Settings (e.g., 192.168.1.100 or ntrip.example.com).');
            return;
        }

        const portNum = Number(portServer);
        if (isNaN(portNum) || portNum < 1 || portNum > 65535) {
            showCustomAlert("Error", 'Please enter a valid port number for Server Settings (1–65535).');
            return;
        }

        if (!mountPattern.test(mPoint)) {
            showCustomAlert("Error", 'Mount Point should start with a letter and be 3–32 characters (letters, digits, underscore, hyphen).');
            return;
        }

        // Only enforce minimum length for password (special chars like @ are valid in NTRIP credentials)
        if (serverPassword.length < 3) {
            showCustomAlert("Error", 'Password must be at least 3 characters long for Server Settings.');
            return;
        }

        const resetBase = document.getElementById('resetBaseCoordinates').checked;

        ip = ipServer;
        port = portServer;
        mountPoint = mPoint;
        user = serverUser;
        password = serverPassword;
        resetBaseCoordinates = resetBase;
    }

    if (selectedDeviceType === 'rover') {

        const roverID = document.getElementById('roverID').value.trim();
        if (!roverID) {
            showCustomAlert("Error", 'Please enter Rover ID before saving.');
            return;
        }

        if (!userPattern.test(roverID)) {
            showCustomAlert("Error", 'Rover ID should be 3–32 characters (letters, numbers, underscore only).');
            return;
        }

        rover_id = roverID;

        const hh = document.getElementById('hours').value;
        const mm = document.getElementById('minutes').value;
        const scanInt = document.getElementById('scanInterval').value;

        // Scan timing is only shown/used in Continuous mode; don't block a Burst save on it.
        if (gnssMode !== 'burst') {
            if (!hh) {
                showCustomAlert("Error", 'Please select HH value of Scan Start Time before saving.');
                return;
            }
            if (!mm) {
                showCustomAlert("Error", 'Please select MM value of Scan Start Time before saving.');
                return;
            }
            if (!scanInt) {
                showCustomAlert("Error", 'Please select Scan Interval value before saving.');
                return;
            }
        }
        scan_start_time = `${(hh || "00").toString().padStart(2, "0")}:${(mm || "00").toString().padStart(2, "0")}`;
        scanInterval = scanInt || "1min";

        // Deviation reporting axis (along / transverse)
        const axisEnableChecked = document.getElementById('axisEnable').checked;
        axisEnable = axisEnableChecked;
        if (axisEnableChecked) {
            const axisAngleVal = document.getElementById('axisAngle').value.trim();
            const angleNum = Number(axisAngleVal);
            if (axisAngleVal === "" || isNaN(angleNum) || angleNum < 0 || angleNum > 360) {
                showCustomAlert("Error", 'Please enter a valid Reference Axis Azimuth (0–360 degrees) before saving.');
                return;
            }
            axisAngle = axisAngleVal;
        } else {
            axisAngle = "0";
        }

        // Temperature correction
        tempEnable = document.getElementById('tempEnable').checked;
        structureType = document.getElementById('structureType').value;
        tempRefMode = document.getElementById('tempRefMode').value === 'auto' ? 'auto' : 'manual';
        if (tempEnable) {
            const d = document.getElementById('tempDistance').value.trim();
            const r = document.getElementById('tempRefTemp').value.trim();
            const c = document.getElementById('tempCoeff').value.trim();
            if (d === "" || isNaN(Number(d)) || Number(d) < 0) {
                showCustomAlert("Error", 'Please enter a valid Distance from Fixed Bearing (m).');
                return;
            }
            if (!axisEnableChecked) {
                showCustomAlert("Error", 'Temperature correction needs the Deviation Reporting Axis. Please enable it and '
                        + 'enter the Reference Axis Azimuth from the fixed bearing towards the rover.');
                return;
            }
            if (tempRefMode === 'manual' && (r === "" || isNaN(Number(r)))) {
                showCustomAlert("Error", 'Please enter a valid Reference Temperature (°C), or choose Automatic.');
                return;
            }
            if (c === "" || isNaN(Number(c))) {
                showCustomAlert("Error", 'Please enter a valid Structure Thermal Coefficient (PPM/°C).');
                return;
            }
            tempDistance = d;
            tempRefTemp = (r === "" || isNaN(Number(r))) ? (tempRefTemp || "0") : r;
            tempCoeff = c;
        } else {
            tempDistance = tempDistance || "0";
            tempRefTemp = tempRefTemp || "0";
            tempCoeff = tempCoeff || "0";
        }

        const ftpUploadEnable = document.getElementById('ftpUploadEnable').checked;
        const ftpIpAddr = document.getElementById('ftpIp').value.trim();
        const ftpPortNum = document.getElementById('ftpPort').value.trim();
        const ftpUsr = document.getElementById('ftpUser').value.trim();
        const ftpPassword = document.getElementById('ftpPassword').value.trim();

        if (!ftpIpAddr || !ftpPortNum || !ftpUsr || !ftpPassword) {
            showCustomAlert("Error", 'Please fill in all FTP Settings fields before saving.');
            return;
        }

        if (!isValidDomainOrIP(ftpIpAddr)) {
            showCustomAlert("Error", 'Please enter a valid host for FTP Settings (e.g., 192.168.1.100 or ftp.example.org).');
            return;
        }

        const portNumber = Number(ftpPortNum);
        if (isNaN(portNumber) || portNumber < 1 || portNumber > 65535) {
            showCustomAlert("Error", 'Please enter a valid port number for FTP Settings (1–65535).');
            return;
        }

        // Only enforce minimum length for FTP password (special chars are valid)
        if (ftpPassword.length < 3) {
            showCustomAlert("Error", 'Password must be at least 3 characters long for FTP Settings.');
            return;
        }

        ftpEnable = ftpUploadEnable;
        ftpIP = ftpIpAddr;
        ftpPort = ftpPortNum;
        ftpUser = ftpUsr;
        ftpPass = ftpPassword;

        const maxRecordPerFile = document.getElementById('maxRecordPerFile').value;
        const uploadFileAct = document.getElementById('uploadFileAction').value;
        const dtFormat = document.getElementById('dateTimeFormat').value;

        if (!maxRecordPerFile || !uploadFileAct || !dtFormat) {
            showCustomAlert("Error", 'Please select all Data Storage options before saving.');
            return;
        }
        maxRecPerFile = maxRecordPerFile;
        uploadFileAction = uploadFileAct;
        dateTimeFormat = dtFormat;

        const geodeticEnable = document.getElementById('geodetic').checked;
        const devUnit = document.getElementById('deviationUnit').value;
        const initialReading = document.getElementById('baseReading').value;

        if (!devUnit || !initialReading) {
            showCustomAlert("Error", 'Please select all Reporting options before saving.');
            return;
        }

        const isChecked = document.getElementById('resetBaseReading').checked;

        geodetic = geodeticEnable;
        deviationUnit = devUnit;
        baseReading = initialReading;
        resetBaseReading = isChecked;
    }

    const data =
            encodeData("gnssMode", gnssMode) + "&" +
            encodeData("burstWindow", burstWindow) + "&" +
            encodeData("burstInterval", burstInterval) + "&" +
            encodeData("deviceType", deviceType) + "&" +
            encodeData("pcPort", pcPort) + "&" +
            encodeData("coordinateMode", coordinateMode) + "&" +
            encodeData("lat", lat) + "&" +
            encodeData("lon", lon) + "&" +
            encodeData("alt", alt) + "&" +
            encodeData("average", average) + "&" +
            encodeData("resetBaseCoordinates", resetBaseCoordinates) + "&" +
            encodeData("ip", ip) + "&" +
            encodeData("port", port) + "&" +
            encodeData("mountPoint", mountPoint) + "&" +
            encodeData("user", user) + "&" +
            encodeData("password", password) + "&" +
            encodeData("rover_id", rover_id) + "&" +
            encodeData("scan_start_time", scan_start_time) + "&" +
            encodeData("scanInterval", scanInterval) + "&" +
            encodeData("axisEnable", axisEnable) + "&" +
            encodeData("axisAngle", axisAngle) + "&" +
            encodeData("tempEnable", tempEnable) + "&" +
            encodeData("structureType", structureType) + "&" +
            encodeData("tempDistance", tempDistance) + "&" +
            encodeData("tempRefTemp", tempRefTemp) + "&" +
            encodeData("tempCoeff", tempCoeff) + "&" +
            encodeData("tempRefMode", tempRefMode) + "&" +
            encodeData("tempBaselineTemp", tempBaselineTemp) + "&" +
            encodeData("debugEnable", debugEnable) + "&" +
            encodeData("ftpEnable", ftpEnable) + "&" +
            encodeData("ftpIP", ftpIP) + "&" +
            encodeData("ftpPort", ftpPort) + "&" +
            encodeData("ftpUser", ftpUser) + "&" +
            encodeData("ftpPass", ftpPass) + "&" +
            encodeData("maxRecPerFile", maxRecPerFile) + "&" +
            encodeData("uploadFileAction", uploadFileAction) + "&" +
            encodeData("dateTimeFormat", dateTimeFormat) + "&" +
            encodeData("deviationUnit", deviationUnit) + "&" +
            encodeData("baseReading", baseReading) + "&" +
            encodeData("geodetic", geodetic) + "&" +
            encodeData("resetBaseReading", resetBaseReading);

    fetch('/save_gnss_receiver_settings', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: data
    })
            .then(res => res.text())
            .then(msg => {
                pcSavedType = deviceType;
                pcLink = null;
                if (deviceType === 'pc')
                    loadPcLinkStatus();
                navMarkSaved();
                showCustomAlert("Success", msg);
            })
            .catch(err => alert("Error saving GNSS Receiver Settings: " + err));
}

function encodeData(key, value) {
    return encodeURIComponent(key) + "=" + encodeURIComponent(value);
}

document.getElementById('logoutLink').addEventListener('click', () => {
    currentUser = null;
    deviceType = null;
    coordinateMode = null;
    loginForm.reset();
    mainConfigForm.reset();
    configForm.reset();
    showPage('login');
});


document.getElementById('receiver_server_logsLink').addEventListener('click', () => {
    setLogType("Receiver Server Logs");
    showPage('receiver_server_logs');
});

document.getElementById('receiver_logsLink').addEventListener('click', () => {
    setLogType("Receiver Logs");
    showPage('receiver_logs');
});

document.getElementById('downloadDataLink').addEventListener('click', () => {
    setLogType("Download Data");
    showPage('download_data');
});

// ---- Download Data: list CSV files (not-yet-uploaded first, then uploaded) ----
function formatBytes(n) {
    n = Number(n) || 0;
    if (n < 1024)
        return n + " B";
    if (n < 1024 * 1024)
        return (n / 1024).toFixed(1) + " KB";
    return (n / (1024 * 1024)).toFixed(2) + " MB";
}

function dataFileSection(title, subtitle, files, emptyText) {
    const sec = document.createElement('div');
    sec.style.marginBottom = '18px';

    const h = document.createElement('div');
    h.className = 'section-title';
    h.textContent = title + " (" + files.length + ")";
    sec.appendChild(h);

    if (subtitle) {
        const s = document.createElement('div');
        s.style.cssText = 'font-size:12px;color:#6b7684;margin:-4px 0 8px;';
        s.textContent = subtitle;
        sec.appendChild(s);
    }

    if (files.length === 0) {
        const e = document.createElement('div');
        e.style.cssText = 'font-size:13px;color:#8a93a0;padding:6px 0;';
        e.textContent = emptyText;
        sec.appendChild(e);
        return sec;
    }

    const ul = document.createElement('ul');
    ul.style.cssText = 'list-style:none;margin:0;padding:0;';
    files.forEach(f => {
        const li = document.createElement('li');
        li.style.cssText = 'padding:6px 4px;border-bottom:1px solid #eef0f4;display:flex;justify-content:space-between;align-items:center;gap:10px;';

        const a = document.createElement('a');
        // server sends Content-Disposition: attachment -> the browser downloads it
        a.href = '/download?dir=' + encodeURIComponent(f.state) + '&file=' + encodeURIComponent(f.name);
        a.setAttribute('download', f.name);
        a.textContent = f.name;              // textContent: no HTML injection from file names
        a.style.cssText = 'color:#3f4ea8;text-decoration:none;font-family:Consolas,monospace;font-size:13px;word-break:break-all;';
        li.appendChild(a);

        const meta = document.createElement('span');
        meta.style.cssText = 'font-size:12px;color:#8a93a0;white-space:nowrap;';
        meta.textContent = (f.state === 'current' ? 'being recorded · ' : '') + formatBytes(f.size);
        li.appendChild(meta);

        ul.appendChild(li);
    });
    sec.appendChild(ul);
    return sec;
}

async function loadDataFiles() {
    const box = document.getElementById('logsContainer');
    box.innerHTML = "<b>Loading...</b>";
    try {
        const resp = await fetch('/list_data', {cache: 'no-store'});
        if (!resp.ok)
            throw new Error('HTTP ' + resp.status);
        const text = await resp.text();

        const files = text.split('\n').map(l => l.trim()).filter(l => l).map(l => {
            const p = l.split('\t');
            return {state: p[0], name: p[1] || '', size: p[2] || 0};
        }).filter(f => f.name);

        const byNameDesc = (a, b) => (a.name < b.name ? 1 : a.name > b.name ? -1 : 0);   // newest first
        const notUploaded = files.filter(f => f.state === 'current' || f.state === 'pending').sort(byNameDesc);
        const uploaded = files.filter(f => f.state === 'uploaded').sort(byNameDesc);

        box.innerHTML = "";
        const hint = document.createElement('div');
        hint.style.cssText = 'font-size:13px;color:#3a4653;margin-bottom:14px;';
        hint.textContent = 'Click a file name to download it to this computer. Newest files are listed first.';
        box.appendChild(hint);

        box.appendChild(dataFileSection('Not Yet Uploaded',
                'Waiting for FTP upload, or still being recorded.',
                notUploaded, 'No files waiting — everything has been uploaded.'));

        const sep = document.createElement('hr');
        sep.style.cssText = 'border:none;border-top:2px solid #d5daf5;margin:6px 0 18px;';
        box.appendChild(sep);

        const deleteMode = (uploadFileAction === 'delete');
        box.appendChild(dataFileSection('Uploaded',
                'Already sent to the FTP server (kept on the device for 90 days).',
                uploaded,
                deleteMode
                ? 'None kept: Upload File Action is set to "Delete After Upload", so files are removed from the device once uploaded.'
                : 'No uploaded files on the device yet.'));
    } catch (err) {
        box.innerHTML = '<span style="color:red">Error loading data file list</span>';
        console.error(err);
    }
}


showPage('login');

function showCustomAlert(title, message) {
    document.getElementById("alertTitle").innerText = title;
    document.getElementById("alertMessage").innerText = message;
    document.getElementById("customAlertOverlay").style.display = "flex";
}

function closeCustomAlert() {
    document.getElementById("customAlertOverlay").style.display = "none";
}

function openAxisInfo() {
    document.getElementById("axisInfoOverlay").style.display = "flex";
}

function closeAxisInfo() {
    document.getElementById("axisInfoOverlay").style.display = "none";
}

function openTempInfo() {
    document.getElementById("tempInfoOverlay").style.display = "flex";
}

function closeTempInfo() {
    document.getElementById("tempInfoOverlay").style.display = "none";
}

// ---- IP Settings ----
function loadIpSetting() {
    fetch('/load_ip_setting')
            .then(resp => {
                if (!resp.ok)
                    throw new Error('No IP settings found');
                return resp.text();
            })
            .then(txt => {
                if (!txt || txt.trim() === '' || txt.trim() === 'NO_DATA')
                    return;
                // Guard against HTML response from an outdated server binary
                if (txt.trim().startsWith('<'))
                    return;

                // Line 1: "IP:PORT"; following lines (newer format): netmask= / gateway= / dns=
                const lines = txt.trim().split(/\r?\n/);
                const savedIp = (lines[0] || '').split(':')[0].trim();
                const opt = {};
                lines.slice(1).forEach(l => {
                    const i = l.indexOf('=');
                    if (i > 0)
                        opt[l.slice(0, i).trim()] = l.slice(i + 1).trim();
                });

                if (savedIp && document.getElementById('ipSettingAddress'))
                    document.getElementById('ipSettingAddress').value = savedIp;
                if (document.getElementById('ipSettingMask'))
                    document.getElementById('ipSettingMask').value = opt.netmask || '255.255.255.0';
                if (document.getElementById('ipSettingGateway'))
                    document.getElementById('ipSettingGateway').value = opt.gateway || '';
                if (document.getElementById('ipSettingDns'))
                    document.getElementById('ipSettingDns').value = opt.dns || '';

                if (savedIp) {
                    var statusDiv = document.getElementById('ipSettingStatus');
                    statusDiv.style.display = 'block';
                    statusDiv.style.background = '#d4edda';
                    statusDiv.style.color = '#155724';
                    statusDiv.textContent = 'Current Ethernet IP: ' + savedIp + '  /  ' + (opt.netmask || '255.255.255.0')
                            + (opt.gateway ? '   Gateway: ' + opt.gateway : '');
                }
            })
            .catch(function () {
                // No IP settings saved yet — normal on first boot
            });
}

function saveIpSetting() {
    var ipAddr = document.getElementById('ipSettingAddress').value.trim();
    var portNum = '2000';

    if (!ipAddr) {
        showCustomAlert("Error", "Please enter an IP address.");
        return;
    }

    var ipPattern = /^(25[0-5]|2[0-4]\d|1\d{2}|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d{2}|[1-9]?\d)){3}$/;
    if (!ipPattern.test(ipAddr)) {
        showCustomAlert("Error", "Please enter a valid IP address (e.g., 192.168.10.100).");
        return;
    }

    var mask = (document.getElementById('ipSettingMask').value || '255.255.255.0').trim();
    var gw = document.getElementById('ipSettingGateway').value.trim();
    var dns = document.getElementById('ipSettingDns').value.trim();

    var toInt = function (s) {
        return s.split('.').reduce(function (a, o) {
            return ((a << 8) >>> 0) + parseInt(o, 10);
        }, 0) >>> 0;
    };
    if (!ipPattern.test(mask)) {
        showCustomAlert("Error", "Please enter a valid Subnet Mask (e.g., 255.255.255.0).");
        return;
    }
    var m = toInt(mask), prefix = 0;
    while (prefix < 32 && (m & (0x80000000 >>> prefix)))
        prefix++;
    if ((prefix < 32 && ((m << prefix) >>> 0) !== 0) || prefix < 8 || prefix > 30) {
        showCustomAlert("Error", "Subnet Mask is not valid (use e.g. 255.255.255.0).");
        return;
    }
    var ipI = toInt(ipAddr);
    var first = ipI >>> 24;
    if (first === 0 || first === 127 || first >= 224) {
        showCustomAlert("Error", "This IP address cannot be used.");
        return;
    }
    if ((ipI & 0xFFFFFF00) >>> 0 === toInt('192.168.50.0')) {
        showCustomAlert("Error", "192.168.50.x is reserved for the Wi-Fi hotspot. Please choose another IP.");
        return;
    }
    var host = (ipI & ~m) >>> 0;
    if (host === 0 || host === ((~m) >>> 0)) {
        showCustomAlert("Error", "That IP is the network/broadcast address for this subnet. Please choose another.");
        return;
    }
    if (gw) {
        if (!ipPattern.test(gw)) {
            showCustomAlert("Error", "Please enter a valid Gateway, or leave it blank.");
            return;
        }
        if (((toInt(gw) & m) >>> 0) !== ((ipI & m) >>> 0) || toInt(gw) === ipI) {
            showCustomAlert("Error", "The Gateway must be in the same subnet as the IP address.");
            return;
        }
    }
    if (dns && !ipPattern.test(dns)) {
        showCustomAlert("Error", "Please enter a valid DNS Server, or leave it blank.");
        return;
    }

    var data = encodeData('ip', ipAddr) + '&' + encodeData('port', portNum) + '&' + encodeData('mask', mask)
            + '&' + encodeData('gw', gw) + '&' + encodeData('dns', dns);

    fetch('/save_ip_setting', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: data
    })
            .then(function (res) {
                return res.text().then(function (t) {
                    if (!res.ok)
                        throw new Error(t);
                    return t;
                });
            })
            .then(function (msg) {
                showCustomAlert("Saved",
                        "The board is applying the new Ethernet IP now (about 10 seconds); data logging restarts briefly.\n\n"
                        + "If you are connected by cable, open http://" + ipAddr + ":8080 to continue.\n"
                        + "Fallback (always available): http://10.10.0.1:8080");
                var statusDiv = document.getElementById('ipSettingStatus');
                statusDiv.style.display = 'block';
                statusDiv.style.background = '#d4edda';
                statusDiv.style.color = '#155724';
                statusDiv.textContent = 'Current Ethernet IP: ' + ipAddr + '  /  ' + mask + (gw ? '   Gateway: ' + gw : '');
            })
            .catch(function (err) {
                showCustomAlert("Error", "Failed to save IP settings: " + err);
            });
}

window.addEventListener('load', loadIpSetting);

// ---- Wi-Fi Hotspot ----
function loadHotspot() {
    fetch('/load_hotspot', {cache: 'no-store'})
            .then(r => (r.ok ? r.text() : ''))
            .then(t => {
                const el = document.getElementById('hotspotSsid');
                if (!el)
                    return;
                const m = /^ssid=(.*)$/m.exec((t || '').trim());
                el.textContent = (m && m[1]) ? m[1] : 'unknown';   // textContent: no HTML injection
            })
            .catch(() => {});
}

function saveHotspot() {
    const p1 = document.getElementById('hotspotPassword').value;
    const p2 = document.getElementById('hotspotPassword2').value;
    if (!p1 && !p2) {
        showCustomAlert("Info", "Password not changed (both fields are empty).");
        return;
    }
    if (p1.length < 8 || p1.length > 63) {
        showCustomAlert("Error", "The hotspot password must be 8 to 63 characters.");
        return;
    }
    if (!/^[\x20-\x7E]+$/.test(p1)) {
        showCustomAlert("Error", "Use only standard letters, digits and symbols in the password.");
        return;
    }
    if (p1 !== p2) {
        showCustomAlert("Error", "The two passwords do not match.");
        return;
    }
    fetch('/save_hotspot', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: encodeData('password', p1)
    })
            .then(res => res.text().then(t => {
                    if (!res.ok)
                        throw new Error(t);
                    return t;
                }))
            .then(() => {
                document.getElementById('hotspotPassword').value = '';
                document.getElementById('hotspotPassword2').value = '';
                showCustomAlert("Saved", "Hotspot password saved. The hotspot restarts in a few seconds; "
                        + "reconnect your phone with the new password.");
            })
            .catch(err => showCustomAlert("Error", "Failed to save hotspot password: " + err.message));
}

window.addEventListener('load', loadHotspot);

// ---- Test Communication (2 min) notes ----
function updateTestModeNotes() {
    [['averageDelay', 'baseTestNote'], ['baseReading', 'roverTestNote']].forEach(([sel, note]) => {
        const s = document.getElementById(sel), n = document.getElementById(note);
        if (s && n)
            n.style.display = (s.value === 'test2min') ? 'block' : 'none';
    });
}
window.addEventListener('load', () => setTimeout(updateTestModeNotes, 1500));   // after the config is loaded

// ---- Internet via Wi-Fi ----
function loadWifiInternet() {
    fetch('/load_wifi', {cache: 'no-store'})
            .then(r => (r.ok ? r.text() : ''))
            .then(t => {
                const el = document.getElementById('wifiCurrent');
                if (!el)
                    return;
                const m = /^ssid=(.*)$/m.exec(t || '');
                const ssid = m ? m[1] : '';
                el.textContent = ssid ? ssid : 'none (Wi-Fi internet off)';   // textContent: no HTML injection
                document.getElementById('wifiSSID').value = ssid;
            })
            .catch(() => {});
}

function postWifiInternet(ssid, pass, okMsg) {
    fetch('/save_wifi', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: encodeData('wifiSSID', ssid) + '&' + encodeData('wifiPassword', pass)
    })
            .then(res => res.text().then(t => {
                    if (!res.ok)
                        throw new Error(t);
                    return t;
                }))
            .then(() => {
                document.getElementById('wifiPassword').value = '';
                loadWifiInternet();
                showCustomAlert("Saved", okMsg);
            })
            .catch(err => showCustomAlert("Error", "Failed to save Wi-Fi network: " + err.message));
}

function saveWifiInternet() {
    const ssid = document.getElementById('wifiSSID').value.trim();
    const pass = document.getElementById('wifiPassword').value;
    if (!ssid || ssid.length > 32 || !/^[\x20-\x7E]+$/.test(ssid)) {
        showCustomAlert("Error", "Enter the Wi-Fi network name (1 to 32 standard characters).");
        return;
    }
    if (pass && (pass.length < 8 || pass.length > 63 || !/^[\x20-\x7E]+$/.test(pass))) {
        showCustomAlert("Error", "The Wi-Fi password must be 8 to 63 standard characters.");
        return;
    }
    postWifiInternet(ssid, pass, "Wi-Fi network saved. The device connects within about a minute "
            + "and then uses Wi-Fi for internet.");
}

function turnOffWifiInternet() {
    postWifiInternet('', '', "Wi-Fi internet turned off. Ethernet / USB-Ethernet / Modem are used for internet.");
}

window.addEventListener('load', loadWifiInternet);

// ---- Software Update (OTA) ----
// The updater writes /run/gnss-update/status (via GET /update_status):
//   state, versions, now (board clock), result_level/result_msg/result_time,
//   and while a run is active: run, step, steps, step_name, detail, detail_pct,
//   pct_from/pct_to, step_start, step_est/step_max, future_est/future_max.
// The bar and the time remaining move every second between two polls.
const OTA_STATE_TEXT = {
    IDLE: 'Up to date / idle',
    CHECKING: 'Checking for update...',
    STAGED: 'New version downloaded, waiting to install',
    WAITING: 'Waiting for a safe moment to install...',
    INSTALLING: 'Installing...',
    CONFIRMING: 'Installed, checking that everything works...',
    REQUESTED: 'Request sent, starting...'
};
const OTA_BUSY = ['CHECKING', 'WAITING', 'INSTALLING', 'CONFIRMING', 'REQUESTED'];
const OTA_LOST_SEC = 300;          // no answer this long while busy -> ask to reload
let otaTimer = null;               // next poll
let otaTick = null;                // 1 s redraw of bar + countdown
let otaSnap = null;                // {o: parsed status, at: Date.now() when received}
let otaBusy = false;
let otaReqAt = 0;                  // when a button was pressed (ms)
let otaFailSince = 0;              // first failed poll while busy (ms), 0 = connected
let otaOffset = null;              // PC clock - board clock (s); smallest value seen = best estimate
let otaLastKey = '', otaLastPct = 0;   // the bar never moves back within one step
let otaModalOpen = false;          // dialog shown (page behind it is locked)
let otaModalDone = false;          // dialog shows the final result + OK button
let otaModalSince = 0;             // board time (s) when this page sent its request

function otaParse(t) {             // first key wins (server puts state=REQUESTED first)
    const o = {};
    (t || '').split('\n').forEach(l => {
        const i = l.indexOf('=');
        if (i > 0) {
            const k = l.slice(0, i).trim();
            if (!(k in o))
                o[k] = l.slice(i + 1).trim();
        }
    });
    return o;
}

function otaFmt(sec) {
    sec = Math.max(0, Math.round(sec));
    const m = Math.floor(sec / 60), s = sec % 60;
    return m ? m + ' min ' + (s < 10 ? '0' : '') + s + ' s' : s + ' s';
}

function otaNum(v, d) {
    const n = parseFloat(v);
    return isNaN(n) ? d : n;
}

function otaSet(id, v) {
    const el = document.getElementById(id);
    if (el)
        el.textContent = v || '–';     // textContent: no HTML injection
}

function otaButtons(disabled) {
    ['otaCheckBtn', 'otaInstallBtn'].forEach(id => {
        const b = document.getElementById(id);
        if (b)
            b.disabled = disabled;
    });
    if (typeof otaFileButton === 'function')
        otaFileButton();
}

function otaFillResult(box, level, msg, epoch) {
    const lvl = ['ok', 'info', 'error'].includes(level) ? level : 'info';
    const when = epoch ? new Date(epoch * 1000).toLocaleString() : '';
    box.className = 'ota-result ' + lvl;
    box.textContent = (lvl === 'ok' ? '✔ ' : lvl === 'error' ? '✖ ' : 'ℹ ') + msg + (when ? '  (' + when + ')' : '');
    box.style.display = 'block';
}

function otaShowResult(o) {
    const box = document.getElementById('otaResult');
    if (!box)
        return;
    const msg = o ? o.result_msg : '';
    if (!msg || otaBusy) {
        box.style.display = 'none';
        return;
    }
    otaFillResult(box, o.result_level, msg, otaNum(o.result_time, 0));
}

// ---- dialog: runs started from a page (and any rollback) lock the page ----
// Automatic runs can wait up to 3 h for a safe moment, so they stay inline.
function otaWantModal(o) {
    if (otaReqAt)
        return true;
    return !!(o && o.run && (o.run_auto !== '1' || o.run === 'rollback'));
}

function otaOpenModal() {
    if (otaModalOpen && !otaModalDone)
        return;
    otaModalOpen = true;
    otaModalDone = false;
    document.getElementById('otaModalSlot').appendChild(document.getElementById('otaProgress'));
    document.getElementById('otaModalResult').style.display = 'none';
    document.getElementById('otaModalFooter').style.display = 'none';
    document.getElementById('otaModalNote').style.display = 'block';
    document.getElementById('otaModal').style.display = 'flex';
    document.body.classList.add('ota-modal-open');
}

function otaFinishModal(level, msg, epoch) {     // run ended: show result + OK in the dialog
    if (!otaModalOpen || otaModalDone)
        return;
    otaModalDone = true;
    document.getElementById('otaProgress').style.display = 'none';
    document.getElementById('otaModalNote').style.display = 'none';
    otaFillResult(document.getElementById('otaModalResult'), level,
            msg || 'Finished. See "Last result" on the page.', epoch);
    document.getElementById('otaModalFooter').style.display = 'block';
    document.getElementById('otaModalOk').focus();
}

function otaCloseModal() {
    if (!otaModalOpen)
        return;
    otaModalOpen = false;
    otaModalDone = false;
    otaModalSince = 0;
    document.getElementById('otaInlineSlot').appendChild(document.getElementById('otaProgress'));
    document.getElementById('otaModal').style.display = 'none';
    document.body.classList.remove('ota-modal-open');
    otaDraw();     // an automatic run may still be going: show it inline
}

document.addEventListener('keydown', e => {      // Esc closes only a finished dialog
    if (e.key === 'Escape' && otaModalOpen && otaModalDone)
        otaCloseModal();
});

// draw the progress box from the last snapshot, extrapolated to "now"
function otaDraw() {
    const box = document.getElementById('otaProgress');
    if (!box)
        return;
    if (!otaBusy) {
        box.style.display = 'none';
        return;
    }
    box.style.display = 'block';
    const o = otaSnap ? otaSnap.o : {};
    const lost = otaFailSince ? (Date.now() - otaFailSince) / 1000 : 0;

    if (!o.run) {        // request sent, updater not started yet
        box.classList.remove('rollback');
        otaSet('otaProgTitle', 'Starting...');
        otaSet('otaProgPct', '0 %');
        document.getElementById('otaBarFill').style.width = '0%';
        otaSet('otaProgStep', 'Request sent to the device');
        otaSet('otaProgDetail', lost ? 'Web server not answering - reconnecting...' : 'Waiting for the updater to start');
        otaSet('otaProgTime', '');
        return;
    }

    // "now" in the status is when the board WROTE it (can be seconds old), so use
    // the PC clock corrected by the board/PC clock difference instead
    const boardNow = Date.now() / 1000 - (otaOffset === null ? 0 : otaOffset);
    const elapsed = Math.max(0, boardNow - otaNum(o.step_start, boardNow));
    const est = otaNum(o.step_est, 0), max = Math.max(otaNum(o.step_max, est), est);
    const pf = otaNum(o.pct_from, 0), pt = otaNum(o.pct_to, 100);
    let frac;
    if (o.detail_pct !== undefined && o.detail_pct !== '')
        frac = otaNum(o.detail_pct, 0) / 100;
    else
        frac = est > 0 ? Math.min(0.99, elapsed / est) : 0;
    let pct = Math.min(100, Math.max(0, Math.floor(pf + (pt - pf) * frac)));
    const key = o.run + ':' + o.run_start + ':' + o.step;
    if (key === otaLastKey)
        pct = Math.max(pct, otaLastPct);
    otaLastKey = key;
    otaLastPct = pct;

    const title = o.run === 'check' ? 'Checking for a new version'
            : o.run === 'rollback' ? 'Problem found - restoring the previous version'
            : (o.run_auto === '1' ? 'Automatic update running' : 'Installing update');
    box.classList.toggle('rollback', o.run === 'rollback');
    otaSet('otaProgTitle', title);
    otaSet('otaProgPct', pct + ' %');
    document.getElementById('otaBarFill').style.width = pct + '%';
    otaSet('otaProgStep', 'Step ' + o.step + ' of ' + o.steps + ': ' + (o.step_name || ''));

    const det = document.getElementById('otaProgDetail');
    if (lost >= OTA_LOST_SEC) {
        det.textContent = 'Lost contact with the device for ' + otaFmt(lost) + '. Please reload the page.';
        det.classList.add('ota-prog-warn');
        if (otaModalOpen)       // never trap the user behind the dialog
            document.getElementById('otaModalFooter').style.display = 'block';
    } else if (lost > 0) {
        det.textContent = 'Web server restarting - reconnecting... (the update continues on the device)';
        det.classList.add('ota-prog-warn');
    } else {
        det.textContent = o.detail || '';
        det.classList.remove('ota-prog-warn');
    }

    const fe = otaNum(o.future_est, 0), fm = otaNum(o.future_max, fe);
    let txt;
    if (elapsed <= est + 3) {
        const rem = Math.max(0, est - elapsed) + fe;
        const remMax = Math.max(0, max - elapsed) + fm;
        txt = 'Time remaining: about ' + otaFmt(rem) + (remMax > rem + 5 ? '  (at most ' + otaFmt(remMax) + ')' : '');
    } else {
        txt = 'Taking longer than usual - at most ' + otaFmt(Math.max(0, max - elapsed) + fm) + ' more';
    }
    otaSet('otaProgTime', txt);
}

function otaSchedule(ms) {
    clearTimeout(otaTimer);
    otaTimer = setTimeout(loadOtaStatus, ms);
}

function loadOtaStatus() {
    if (otaUploading) {            // the page itself draws the upload; the device is not busy yet
        otaSchedule(2000);
        return;
    }
    fetch('/update_status', {cache: 'no-store'})
            .then(r => (r.ok ? r.text() : ''))
            .then(t => {
                otaFailSince = 0;
                if (!t) {
                    otaSet('otaState', 'Updater not installed');
                    otaBusy = false;
                    otaReqAt = 0;
                    otaButtons(false);
                    otaDraw();
                    otaFinishModal('error', 'The software updater is not installed on this device.', 0);
                    return;
                }
                const o = otaParse(t);
                if (o.now) {
                    const off = Date.now() / 1000 - otaNum(o.now, 0);
                    if (otaOffset === null || off < otaOffset)
                        otaOffset = off;
                }
                const st = o.state || '';
                const word = st.split(' ')[0];
                otaSet('otaVersion', o.installed_version);
                otaSet('otaState', (OTA_STATE_TEXT[word] || st) + (st.indexOf(' ') > 0 ? ' (' + st.split(' ')[1] + ')' : ''));
                otaSet('otaLastCheck', o.last_check);
                otaSet('otaLastResult', o.last_result);
                otaUpdaterVer = otaNum(o.updater, 0);
                otaFileShow();
                // a button press is "busy" for a few seconds even before the device answers
                const justSent = otaReqAt && (Date.now() - otaReqAt < 4000);
                otaBusy = !!o.run || OTA_BUSY.includes(word) || justSent;
                otaSnap = {o: o, at: Date.now()};
                if (otaBusy && otaWantModal(o))
                    otaOpenModal();
                if (!otaBusy) {
                    otaReqAt = 0;
                    if (otaModalOpen && !otaModalDone) {
                        const rt = otaNum(o.result_time, 0);
                        if (otaModalSince && rt && rt < otaModalSince - 5)
                            otaFinishModal('error', 'The device did not report a result for this request. Please try again.', 0);
                        else
                            otaFinishModal(o.result_level, o.result_msg, rt);
                    }
                }
                otaButtons(otaBusy);
                otaShowResult(o);
                otaDraw();
                clearInterval(otaTick);
                if (otaBusy)
                    otaTick = setInterval(otaDraw, 1000);
                otaSchedule(otaBusy ? 2000 : 60000);
            })
            .catch(() => {
                // the UI server restarts during an update that changes it
                if (otaBusy && !otaFailSince)
                    otaFailSince = Date.now();
                otaDraw();
                otaSchedule(otaBusy ? 3000 : 15000);
            });
}

function otaRequest(action) {
    if (otaBusy)
        return;
    const msg = action === 'install'
            ? 'Check for a new version and install it now?\n\nData logging stops for about 1-3 minutes. '
            + 'If anything fails, the old version is restored automatically.'
            : 'Check the update server for a new version now?';
    if (!confirm(msg))
        return;
    // open the dialog at once: it locks the page and shows "Starting..."
    otaReqAt = Date.now();
    otaModalSince = otaReqAt / 1000 - (otaOffset === null ? 0 : otaOffset);   // board clock
    otaBusy = true;
    otaSnap = null;
    otaButtons(true);
    otaShowResult(null);
    otaOpenModal();
    otaDraw();
    clearInterval(otaTick);
    otaTick = setInterval(otaDraw, 1000);
    fetch('/update_request', {
        method: 'POST',
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: encodeData('action', action)
    })
            .then(res => res.text().then(t => {
                    if (!res.ok)
                        throw new Error(t);
                    return t;
                }))
            .then(() => {
                otaReqAt = Date.now();
                otaSchedule(1000);
            })
            .catch(err => {
                otaReqAt = 0;
                otaBusy = false;
                otaButtons(false);
                clearInterval(otaTick);
                otaFinishModal('error', 'Could not send the request to the device (' + err.message
                        + '). Nothing was changed. Please try again.', 0);
                otaSchedule(2000);
            });
}

window.addEventListener('load', loadOtaStatus);

// ---------------------------------------------------------------------
// Install from files (when the update server is down): the 3 files of one
// release folder are uploaded to the device, then the updater checks them
// exactly like files from the server (signature, checksum, version) and
// installs them with the normal dialog / health check / rollback.
// ---------------------------------------------------------------------
let otaUpdaterVer = 0;          // updater version on the device (3+ can install from files)
let otaUploading = false;
let otaFileSet = null;          // {tar, man, sig, version, channel}
const OTA_FILE_MAX = 64 * 1024 * 1024;

function otaFileShow() {
    const ok = otaUpdaterVer >= 3;
    document.getElementById('otaFileNeedsUpdater').classList.toggle('hidden', ok);
    document.getElementById('otaFileArea').classList.toggle('hidden', !ok);
    otaFileButton();
}

function otaFileButton() {
    document.getElementById('otaFileBtn').disabled = !(otaUpdaterVer >= 3 && otaFileSet && !otaBusy && !otaUploading);
}

function otaFileMsg(level, text) {
    const b = document.getElementById('otaFileCheck');
    b.className = 'pc-status ' + level;
    b.textContent = text;
}

function otaManifest(text) {
    const o = {};
    text.split(/\r?\n/).forEach(l => {
        const i = l.indexOf('=');
        if (i > 0)
            o[l.slice(0, i).trim()] = l.slice(i + 1).trim();
    });
    return o;
}

document.getElementById('otaFiles').addEventListener('change', e => {
    const files = Array.from(e.target.files || []);
    otaFileSet = null;
    document.getElementById('otaFilesLabel').textContent = files.length ? files.map(f => f.name).join(', ') : 'No files chosen';
    if (!files.length) {
        document.getElementById('otaFileCheck').classList.add('hidden');
        otaFileButton();
        return;
    }
    const man = files.find(f => f.name === 'manifest.txt');
    const sig = files.find(f => f.name === 'manifest.txt.sig');
    const tar = files.find(f => /^gnss_update_[0-9.]+\.tar\.gz$/.test(f.name));
    if (files.length !== 3 || !man || !sig || !tar) {
        otaFileMsg('bad', 'Please choose exactly these 3 files from one release folder: gnss_update_<version>.tar.gz, manifest.txt and manifest.txt.sig.');
        otaFileButton();
        return;
    }
    if (tar.size > OTA_FILE_MAX || man.size > 4096 || sig.size > 4096) {
        otaFileMsg('bad', 'A file is too big for an update package (max 64 MB).');
        otaFileButton();
        return;
    }
    man.text().then(t => {
        const m = otaManifest(t);
        if (m.package !== tar.name || String(tar.size) !== m.size || !m.version) {
            otaFileMsg('bad', 'These files do not belong together (the manifest describes ' + (m.package || 'another package')
                    + '). Choose the 3 files of ONE release folder.');
        } else {
            otaFileSet = {tar: tar, man: man, sig: sig, version: m.version, channel: m.channel || ''};
            const inst = document.getElementById('otaVersion').textContent.trim();
            otaFileMsg('info', 'Version ' + m.version + (m.channel ? ' (' + m.channel + ' release)' : '') + ', package '
                    + fmtSize(tar.size) + '. Installed now: ' + (inst || '-') + '. The device checks the signature before installing.');
        }
        otaFileButton();
    }).catch(() => {
        otaFileMsg('bad', 'Could not read manifest.txt.');
        otaFileButton();
    });
});

function fmtSize(b) {
    return b >= 1048576 ? (b / 1048576).toFixed(1) + ' MB' : Math.max(1, Math.round(b / 1024)) + ' KB';
}

// upload one file with progress (fetch cannot report upload progress)
function otaPut(file, onProgress) {
    return new Promise((resolve, reject) => {
        const x = new XMLHttpRequest();
        x.open('POST', '/upload_update?file=' + encodeURIComponent(file.name));
        x.setRequestHeader('Content-Type', 'application/octet-stream');
        x.upload.onprogress = e => onProgress(e.loaded);
        x.onload = () => (x.status === 200 ? resolve(x.responseText) : reject(new Error(x.responseText || ('HTTP ' + x.status))));
        x.onerror = () => reject(new Error('the device did not answer'));
        x.timeout = 15 * 60 * 1000;
        x.ontimeout = () => reject(new Error('the upload took too long'));
        x.send(file);
    });
}

function otaUploadDraw(sent, total, t0) {
    const pct = total ? Math.min(100, Math.floor(sent * 100 / total)) : 0;
    const el = id => document.getElementById(id);
    el('otaProgress').style.display = 'block';
    el('otaProgress').classList.remove('rollback');
    el('otaProgTitle').textContent = 'Uploading version ' + otaFileSet.version;
    el('otaProgPct').textContent = pct + ' %';
    el('otaBarFill').style.width = pct + '%';
    el('otaProgStep').textContent = 'Sending the files to the device';
    el('otaProgDetail').textContent = fmtSize(sent) + ' of ' + fmtSize(total);
    const dt = (Date.now() - t0) / 1000;
    if (sent > 0 && dt > 1) {
        const left = Math.max(0, Math.round((total - sent) / (sent / dt)));
        el('otaProgTime').textContent = 'Upload: about ' + (left >= 60 ? Math.floor(left / 60) + ' min ' : '') + (left % 60) + ' s left. Then the device checks and installs (about 5 min).';
    } else {
        el('otaProgTime').textContent = 'Starting the upload...';
    }
}

async function otaFileInstall() {
    if (!otaFileSet || otaBusy || otaUploading)
        return;
    const f = otaFileSet;
    if (!confirm('Upload version ' + f.version + ' to the device and install it now?\n\n'
            + 'Data logging stops for about 1-3 minutes. If anything fails, the old version is restored automatically.'))
        return;
    otaUploading = true;
    otaBusy = true;
    otaButtons(true);
    otaFileButton();
    otaShowResult(null);
    otaReqAt = Date.now();
    otaModalSince = otaReqAt / 1000 - (otaOffset === null ? 0 : otaOffset);
    otaOpenModal();
    clearInterval(otaTick);
    const files = [f.tar, f.man, f.sig];
    const total = files.reduce((a, x) => a + x.size, 0);
    const t0 = Date.now();
    let done = 0;
    try {
        otaUploadDraw(0, total, t0);
        for (const file of files) {
            await otaPut(file, n => otaUploadDraw(done + n, total, t0));
            done += file.size;
        }
        otaUploadDraw(total, total, t0);
        const res = await fetch('/update_request', {
            method: 'POST',
            headers: {'Content-Type': 'application/x-www-form-urlencoded'},
            body: encodeData('action', 'install_file')
        });
        if (!res.ok)
            throw new Error(await res.text());
        otaUploading = false;
        otaReqAt = Date.now();
        otaSnap = null;
        otaDraw();
        otaTick = setInterval(otaDraw, 1000);
        otaSchedule(1000);
    } catch (err) {
        otaUploading = false;
        otaReqAt = 0;
        otaBusy = false;
        otaButtons(false);
        otaFileButton();
        otaFinishModal('error', 'The upload failed (' + err.message + '). Nothing was changed on the device. Please try again.', 0);
        otaSchedule(2000);
    }
}

// =====================================================================
// Menu navigation: the settings are split into groups (views). Only one
// group is shown at a time. Groups that are saved with "Save" (device
// configuration) are marked when they have unsaved changes; leaving such a
// group asks Save / Discard / Stay.
// =====================================================================
var navCurrent = 'overview';
var navDirty = new Set();
var navPending = null;
var navLogsLoaded = false;

function navView(name) {
    return document.querySelector('.view[data-view="' + name + '"]');
}

function navAvailable(name) {
    const v = navView(name);
    const h = v ? v.parentElement.closest('.hidden') : null;   // a hidden group inside the app (not the hidden app page itself)
    return !!v && (!h || !h.closest('.main'));
}

function navGo(name, force) {
    if (!force && name !== navCurrent && navDirty.size > 0 && navDirty.has(navCurrent)) {
        navAskLeave(name);
        return;
    }
    if (!navAvailable(name))
        name = 'overview';
    document.querySelectorAll('.view').forEach(v => v.classList.toggle('active', v.dataset.view === name));
    document.querySelectorAll('.nav-item').forEach(a => a.classList.toggle('active', a.dataset.view === name));
    navCurrent = name;
    const v = navView(name);
    document.getElementById('viewTitle').textContent = v.dataset.title.replace('&amp;', '&');
    navClose();
    window.scrollTo(0, 0);
    navInfo();
    if (name === 'overview')
        navOverview();
    if (name === 'logs' && !navLogsLoaded) {
        navLogsLoaded = true;
        setLogType('Server logs');
        navLogTab('receiver_server_logsLink');
        loadLogs('server');
    }
}

function navLogTab(id) {
    navLogsLoaded = true;
    document.querySelectorAll('.seg-btn').forEach(b => b.classList.toggle('active', b.id === id));
}

// hide menu entries of groups that do not apply to the selected receiver type
function navRefresh() {
    document.querySelectorAll('.nav-item').forEach(a => {
        a.style.display = navAvailable(a.dataset.view) ? '' : 'none';
    });
    if (navCurrent && !navAvailable(navCurrent))
        navGo('overview', true);
}

function navSetDirty(name, on) {
    if (on)
        navDirty.add(name);
    else
        navDirty.delete(name);
    document.querySelectorAll('.nav-item').forEach(a => a.classList.toggle('dirty', navDirty.has(a.dataset.view)));
    document.querySelectorAll('.view[data-save="config"]').forEach(v => {
        const d = navDirty.has(v.dataset.view);
        const bar = v.querySelector('.savebar');
        if (!bar)
            return;
        bar.classList.toggle('dirty', d);
        bar.querySelector('.savebar-msg').textContent = d ? 'Unsaved changes' : 'All changes saved';
    });
}

function navMarkSaved() {
    Array.from(navDirty).forEach(n => navSetDirty(n, false));
    if (navPending) {
        const p = navPending;
        navPending = null;
        navGo(p, true);
    }
}

function navAskLeave(target) {
    navPending = target;
    navClose();
    const t = navView(navCurrent).dataset.title.replace('&amp;', '&');
    document.getElementById('navLeaveMsg').textContent =
            'You changed settings in "' + t + '" and did not save them yet.';
    document.getElementById('navLeaveOverlay').style.display = 'flex';
}

function navLeaveAnswer(a) {
    document.getElementById('navLeaveOverlay').style.display = 'none';
    if (a === 'save') {
        saveMainConfiguration();          // on success navMarkSaved() moves on
    } else if (a === 'discard') {
        const p = navPending;
        navPending = null;
        Array.from(navDirty).forEach(n => navSetDirty(n, false));
        loadGnssSettings();               // put the saved values back
        navGo(p, true);
    } else {
        navPending = null;
    }
}

function navReset() {
    navPending = null;
    navLogsLoaded = false;
    if (navDirty)
        Array.from(navDirty).forEach(n => navSetDirty(n, false));
    navCurrent = 'overview';
    navClose();
}

function navOpen() {
    document.body.classList.add('nav-open');
}
function navClose() {
    document.body.classList.remove('nav-open');
}

// serial / version chips in the top bar (copied from the login page badges)
function navInfo() {
    const sb = document.getElementById('serialBadge');
    const top = document.getElementById('topSerial');
    if (sb && top) {
        top.textContent = sb.textContent || 'SN: –';
        top.className = 'chip ' + (sb.className.indexOf('tampered') >= 0 ? 'chip-bad'
                : sb.className.indexOf('not-set') >= 0 ? 'chip-warn' : '');
    }
    const v = document.getElementById('appVersion');
    const tv = document.getElementById('topVersion');
    if (v && tv)
        tv.textContent = v.textContent || '';
}

// ---- Overview cards (read from the loaded fields; textContent only) ----
function ovText(id) {
    const e = document.getElementById(id);
    if (!e)
        return '';
    return ((e.value !== undefined && e.tagName !== 'B' && e.tagName !== 'SPAN') ? e.value : e.textContent).trim();
}
function ovSelText(id) {
    const e = document.getElementById(id);
    return (e && e.selectedIndex >= 0) ? e.options[e.selectedIndex].text : '';
}
function ovCard(view, title, rows, state, hint) {
    if (!navAvailable(view))
        return null;
    const c = document.createElement('button');
    c.type = 'button';
    c.className = 'ov-card';
    c.onclick = () => navGo(view);
    const h = document.createElement('div');
    h.className = 'ov-card-head';
    const t = document.createElement('span');
    t.textContent = title;
    const st = document.createElement('span');          // status dot + hover hint
    st.className = 'ov-status';
    const dot = document.createElement('i');
    dot.className = 'ov-dot ' + (state || 'ok');
    st.appendChild(dot);
    if (hint) {
        st.dataset.hint = hint;
        st.setAttribute('aria-label', hint);
    }
    h.appendChild(t);
    h.appendChild(st);
    c.appendChild(h);
    if (hint && state && state !== 'ok') {                // phones (no hover): show the reason as a line
        const hl = document.createElement('div');
        hl.className = 'ov-hint ' + state;
        hl.textContent = hint;
        c.appendChild(hl);
    }
    rows.forEach(r => {
        if (!r)
            return;
        const row = document.createElement('div');
        row.className = 'ov-row';
        const k = document.createElement('span');
        k.textContent = r[0];
        const v = document.createElement('b');
        v.textContent = r[1] || '–';
        row.appendChild(k);
        row.appendChild(v);
        c.appendChild(row);
    });
    const more = document.createElement('div');
    more.className = 'ov-more';
    more.textContent = 'Open \u203A';
    c.appendChild(more);
    return c;
}

function navOverview() {
    const dt = document.querySelector('input[name="deviceType"]:checked');
    const md = document.querySelector('input[name="mode"]:checked');
    const cm = document.querySelector('input[name="coordinateMode"]:checked');
    const type = dt ? dt.value : '';
    const burst = md && md.value === 'burst';
    const typeName = type === 'pc' ? 'TRANSPARENT' : (type ? type.toUpperCase() : 'Not set');
    const pcs = pcLinkText();

    // device header
    const head = document.getElementById('ovDevice');
    head.innerHTML = '';
    const items = [
        ['Serial number', (document.getElementById('serialBadge').textContent || '–').replace(/^SN:\s*/, '')],
        ['Software version', (document.getElementById('appVersion').textContent || '–')],
        ['Receiver type', typeName],
        ['Operating mode', md ? (burst ? 'Burst' : 'Continuous') : 'Not set']
    ];
    items.forEach(i => {
        const d = document.createElement('div');
        d.className = 'ov-stat';
        const k = document.createElement('span');
        k.textContent = i[0];
        const v = document.createElement('b');
        v.textContent = i[1];
        d.appendChild(k);
        d.appendChild(v);
        head.appendChild(d);
    });

    const g = document.getElementById('ovGrid');
    g.innerHTML = '';
    const otaState = ovText('otaState');
    const cards = [
        type === 'pc' ?
        ovCard('receiver', 'Receiver', [
            ['Type', typeName],
            ['PC port', (pcLink && pcLink.port) || ovText('pcPort') || '5000'],
            ['GNSS_NTRIP', pcLink && pcLink.state === 'connected' ? 'Connected' : pcLink && pcLink.state === 'port_busy' ? 'Port busy' : 'Not connected']
        ], (pcs.level === 'ok' || pcs.level === 'bad') ? pcs.level : 'warn', pcs.text) :
        ovCard('receiver', 'Receiver', [
            ['Type', typeName],
            type === 'base' ? ['Base co-ordinates', cm ? (cm.value === 'auto' ? 'Auto fix (' + ovSelText('averageDelay') + ')' : 'Manual') : 'Not set'] : null
        ], type && type !== 'stop' ? 'ok' : 'warn',
            !type ? 'Receiver type is not set' : type === 'stop' ? 'Receiver is stopped (type STOP)' : 'Receiver is running as ' + type.toUpperCase()),
        ovCard('mode', 'Operating mode', [
            ['Mode', md ? (burst ? 'Burst' : 'Continuous') : 'Not set'],
            burst ? ['Window / interval', ovSelText('burstWindow') + ' / ' + ovSelText('burstInterval')] : null,
            ['Debug logging', document.getElementById('debugEnable').checked ? 'On' : 'Off']
        ], document.getElementById('debugEnable').checked ? 'warn' : 'ok',
            document.getElementById('debugEnable').checked ? 'Debug logging is on: logs grow fast. Turn it off for field use.' : 'Normal logging'),
        ovCard('ntrip', 'NTRIP server', [
            ['Server', ovText('ipServer') ? ovText('ipServer') + ':' + ovText('portServer') : ''],
            ['Mount point', ovText('mountPoint')]
        ], ovText('ipServer') ? 'ok' : 'warn',
            ovText('ipServer') ? 'NTRIP server is set' : 'No NTRIP server address set'),
        ovCard('ftp', 'FTP upload', [
            ['Upload', document.getElementById('ftpUploadEnable').checked ? 'On' : 'Off'],
            ['Server', ovText('ftpIp')]
        ], document.getElementById('ftpUploadEnable').checked ? 'ok' : 'warn',
            document.getElementById('ftpUploadEnable').checked ? 'FTP upload is on' : 'FTP upload is off: data stays on the device'),
        ovCard('measure', 'Measurement', [
            ['Rover ID', ovText('roverID')],
            burst ? null : ['Scan interval', ovSelText('scanInterval')],
            ['Temperature correction', document.getElementById('tempEnable').checked ? 'On' : 'Off']
        ], ovText('roverID') ? 'ok' : 'warn',
            ovText('roverID') ? 'Rover ID is set' : 'No rover ID set'),
        ovCard('data', 'Data & reporting', [
            ['Deviation unit', ovSelText('deviationUnit')],
            ['Base reading', ovSelText('baseReading')]
        ], 'ok', 'Settings OK'),
        ovCard('eth', 'Ethernet', [
            ['IP address', ovText('ipSettingAddress')],
            ['Gateway', ovText('ipSettingGateway') || 'none']
        ], 'ok', 'Ethernet address is set'),
        ovCard('hotspot', 'Wi-Fi hotspot', [
            ['Name', ovText('hotspotSsid')]
        ], 'ok', 'Hotspot is set'),
        ovCard('wifi', 'Wi-Fi internet', [
            ['Network', ovText('wifiCurrent')]
        ], /none/.test(ovText('wifiCurrent')) ? 'off' : 'ok',
            /none/.test(ovText('wifiCurrent')) ? 'Not connected to a Wi-Fi network' : 'Connected to Wi-Fi'),
        ovCard('update', 'Software update', [
            ['Installed', ovText('otaVersion')],
            ['Status', otaState]
        ], /ROLLBACK|ERROR|FAIL/i.test(otaState) ? 'bad' : 'ok',
            /ROLLBACK|ERROR|FAIL/i.test(otaState) ? 'Last update failed: open Software Update' : 'Software update OK')
    ];
    cards.forEach(c => {
        if (c)
            g.appendChild(c);
    });
}

(function navInit() {
    document.querySelectorAll('.nav-item').forEach(a => a.addEventListener('click', e => {
            e.preventDefault();
            navGo(a.dataset.view);
        }));
    document.getElementById('navToggle').addEventListener('click', () =>
        document.body.classList.contains('nav-open') ? navClose() : navOpen());
    document.getElementById('navBackdrop').addEventListener('click', navClose);
    // only real user input marks a group as changed (loading values does not fire events)
    document.querySelectorAll('.view[data-save="config"]').forEach(v => {
        ['input', 'change'].forEach(ev => v.addEventListener(ev, e => {
                if (e.isTrusted)
                    navSetDirty(v.dataset.view, true);
            }));
    });
    window.addEventListener('beforeunload', e => {
        if (navDirty.size > 0) {
            e.preventDefault();
            e.returnValue = '';
        }
    });
    document.addEventListener('keydown', e => {
        if (e.key === 'Escape')
            navClose();
    });
    // keep the overview and the top-bar chips fresh (version / update status change)
    setInterval(() => {
        if (!configPage.classList.contains('hidden')) {
            navInfo();
            if (navCurrent === 'overview')
                navOverview();
        }
    }, 5000);
    navRefresh();
})();
